# FrameStation — Architecture

A self-hosted photo and video library for a family, running on a Synology NAS,
with native clients for iOS, iPadOS, macOS, and tvOS.

Replaces Synology Photos entirely. Not a wrapper around it.

---

## 1. Scope and scale

| | |
|---|---|
| Users | 3–4 family members; 2 heavy contributors |
| Library | 500–800 GB → est. **~100,000 photos + ~3,000 videos** |
| NAS | Synology DS920+ (Celeron J4125, 4 cores, QuickSync), **8 GB RAM**, DSM 7.2+ |
| Deployment | Private. One NAS, one household. Not distributed to other people. |
| Clients | iOS + iPadOS (full), macOS (everything but Photos backup), tvOS (view-only) |
| Remote access | Existing DDNS + port forward + Let's Encrypt cert, via DSM reverse proxy |

Deliberately **out of scope for v1**: face recognition, object/semantic search,
end-to-end encryption, sharing outside the household, web client.

---

## 2. Decisions locked

| Decision | Choice | Rationale |
|---|---|---|
| Backend | Swift/Vapor service + Postgres 16, in Container Manager | File Station API cannot express query, attribution, delta sync, or notifications at 100k scale |
| Storage | Content-addressed blobs (SHA-256), one DSM shared folder | Free dedupe, idempotent/resumable uploads, space membership is a DB row not a file path |
| Per-user folders | **No** | Would force every family member to be a DSM account and bake space membership into the filesystem |
| Filesystem | Btrfs volume | Snapshots + checksums; hardlinked browsable tree costs nothing |
| Images | libvips + libheif | 4–8× faster and far lower memory than ImageMagick |
| Derivative format | JPEG, not HEIC | Encoding HEIC needs an x265 encoder the container otherwise doesn't carry; at 256 px the saving is a few KB. HEIC *decode* still works — that's libheif |
| Metadata authority | Device wins on capture time and dimensions; server fills the rest | `PHAsset.creationDate` is reliable where EXIF is often absent, wrong, or timezone-naive |
| Video | Own ffmpeg build in container | DSM's HEVC licensing removal doesn't apply; QuickSync via `/dev/dri` when needed |
| Transcoding | A stream ladder for every video over 2.5 Mbps that is shown as a video (not a Live Photo's motion): 1080p, 720p, 432p and 270p H.264 in one-second HLS pieces, queued at upload, built in the background one at a time on two of the four cores, newest video first | A 4K original stutters on cellular, and so did the single 1080p copy that came before (median 6 Mbps, two to four times Synology's 720p copies). A J4125 takes minutes per clip, too long to wait through on pressing play. Nobody is waiting on the ladder itself, so it never holds up a thumbnail |
| Auth | **DSM credentials exchanged server-side for a device token** | One password per person, managed in DSM. The app sends them once over TLS; the server validates against DSM on localhost and returns its own token. The Keychain stores the token, never the password — so a stolen phone is not a compromised NAS account, and DSM's API is never exposed |
| Per-user data | One database, one library per user, plus a browsable per-user folder tree | Separate databases per user would make Family Shared impossible — you cannot join across databases, so shared spaces, attribution, and cross-user dedup all break |
| Video playback | Direct play of the original over HTTP Range at home; the stream ladder away, or where home Wi-Fi can't keep up | At home AVPlayer streams and seeks the 4K original with no quality loss. Away, it picks a size piece by piece from what the link delivers: through a simulated 5 Mbps link with a 150 ms round trip, playing in 1.2 s with no stalls, where the 1080p copy stalled 13 times in 25 s |
| Device deletions | NAS copy is **kept** | The NAS is the archive of record; that's the point |
| Push | APNs direct from container | Household deployment — the `.p8` key never leaves your NAS |
| Search v1 | Metadata only, place first | Place is populated automatically at import; tags are not, so tag search waits on keyword extraction. Face/semantic search deferred; no ML runtime in the container |
| Reverse geocoding | Offline, GeoNames cities1000 baked into the image | The alternative is 100,000 API requests carrying the family's complete location history to a third party |

### DSM as the identity provider

The app collects a DSM username and password **once**, at sign-in, and posts
them to FrameStation over TLS. The server calls `SYNO.API.Auth` on
`127.0.0.1:5000` — never over the network — and on success creates or matches a
FrameStation user and returns a device token.

What this buys: family members use the password they already have, and accounts
are managed in DSM's user list.

What it deliberately avoids: DSM credentials stored on the device, DSM's API
reachable from the internet, and a lost phone escalating into NAS access. The
Keychain holds only the FrameStation token, which is scoped to this app and
revocable server-side without touching the DSM account.

**A token is good until it's ended,** here rather than in DSM, which is asked
only at sign-in. What ends one (`DeviceController`):

- Signing out. The app tells the NAS, not only itself.
- **Signed-In Devices**, in Settings on every device: a person's own list, and
  Sign Out beside each, for a device that's lost. It is signed out at its next
  request, and clears what it kept of the library.
- Marking the person deleted (`users.deleted_at`), which ends all of theirs.

Ending one leaves the device's row, since uploads point at it, with a
`token_hash` no token can have.

**Wrong passwords are limited here** (`SignInThrottle`), because DSM's Auto
Block can't: every attempt reaches DSM from this server, so blocking the address
would stop the whole family signing in. The limits stay under Auto Block's
default for that reason, and leave room for the house, so that somebody guessing
from the internet can't keep anyone at home from signing in. The address comes
from the last entry the reverse proxy adds to `X-Forwarded-For`; without one,
only the limits for everybody hold.

The invite-code flow stays on the server, for tests and a demo. The apps'
sign-in screens dropped it on December 28: a Synology account is the only way
in from there.

### Backend language

**Swift + Vapor 4.** One language across server and clients, authored and
debugged in Xcode, and — the real prize — a shared `FrameStationAPI` package of
request/response types imported by *both* the server and the apps, so an API
contract change becomes a compile error on both sides instead of a runtime
surprise.

Go was the earlier pick on the theory that its libvips bindings mattered. That
argument doesn't survive contact: video work is an `ffmpeg` shell-out in either
language, libvips is reachable from Swift through C interop, and a solo
maintainer being unable to set a breakpoint in their own server is a larger
ongoing cost than a slightly heavier runtime. On a J4125 serving four users,
neither the image size nor the runtime overhead is measurable.

**No Fluent.** The schema in §5 is written as explicit DDL and the interesting
queries — timeline bucket aggregation, `change_log` deltas, advisory locks —
are ones an ORM actively obstructs. The server uses **PostgresKit/SQLKit**
directly with hand-written SQL migrations.

---

## 3. Sizing

Derived from ~103,000 assets:

| Item | Size | Notes |
|---|---|---|
| Originals | 500–800 GB | Stored verbatim, never re-encoded |
| `thumb-256` + `thumb-512` | **~7 GB** | Generated eagerly at ingest |
| `preview-2048` | up to ~40 GB | Generated **lazily** on first full-screen view, LRU-capped |
| Postgres | ~250 MB | ~2 KB/row including EXIF JSON, plus indexes |
| ThumbHash | 2.5 MB total | 25 bytes/asset, ships inside the timeline manifest |

**Import cost on the J4125:** the hashing pass is disk-bound — 800 GB at
~175 MB/s ≈ 75 minutes. Eager 256/512 thumbnails across 4 cores add roughly
1–2 hours. Deferring `preview-2048` is what keeps this an overnight job rather
than a multi-day one.

**Memory during import.** Four vips lanes thumbnailing 24 MP HEICs can reach
~400 MB each, plus Postgres and the Vapor process. The 8 GB in this machine
makes that comfortable; on the stock 4 GB it would have been a real OOM risk
and the lane count would have needed capping via
`FRAMESTATION_DERIVATION_LANES`.

**Queue order.** Thumbnails go ahead of everything, and a photo with none yet
goes ahead of a rebuild. A restart re-queues missing thumbnails, including
ones whose job ran out of tries, before any lane starts, so the lanes' first
claims see them. Only one lane at a time builds a cellular copy, held to two
of the four cores (`taskset` on Linux), so photos always have three lanes and
half the processor. A big video backlog drains about half as fast as it
would on all four. And a photo opened before its thumbnail is made gets one
then and there, at full priority, so its tile isn't gray when you go back to
the grid.

**Video thumbnails carry a version.** `Derivatives.videoThumbnailVersion` is 5,
an HDR clip's tone-mapped poster. A plain poster, every SDR clip's and any HDR
clip that fell back, keeps 4 (`plainVideoThumbnailVersion`) and is never redone.
At boot, `enqueueMissingThumbnails` requeues the videos below 5 that are HDR or
not yet measured, and only on a machine that can tone-map; every video below 4
is requeued as before. Photos keep their own number.

---


## 3a. Decision: the files are canonical, the database is an index

**Status:** accepted, supersedes the content-addressed model in §4.

### What changed

Photos are stored at a real, human path and *that file is the photo*:

    /volume1/homes/<dsm user>/Photos/Personal/YYYY/MM/IMG_4821.heic
    /volume1/homes/<dsm user>/Photos/Shared/<Space>/YYYY/MM/IMG_9001.jpg

The database is an index over those files, rebuildable by scanning them. It is
no longer the only thing that knows what a file is.

Previously the canonical store was content-addressed — `blobs/ab/cd/<sha256>.heic`
— and the browsable tree was a derived view built from database rows. That
inverted Synology Photos, where the files are the truth and the index is a
cache that can be rebuilt.

### Why

The deciding argument was not familiarity, it was backups.

Synology's own tooling — Hyper Backup, Snapshot Replication, Btrfs snapshots —
operates on folders. When photos are real files in real folders, the household
can protect them with software they already run and already trust, and the
answer to "what happens if the database dies" stops being interesting. A
rebuildable index cannot be a single point of failure.

Under the old model, losing `pgdata` left 6 TB of hash-named files with no way
to tell what any of them were. Every byte of every photo survived and the
library was still gone. No amount of care in the application could fix a design
where the only copy of "this file is a photo of your son's birthday" lived in
one Postgres volume.

### What it costs

Cross-user storage deduplication. If two family members hold the same photo it
is stored twice, once in each home directory. Synology has this same property —
homes are independent — and at this household's scale it is a rounding error.
Cross-user *transfer* dedup was already removed for a security reason (§ "an
asset id is not a capability"), so this only affects disk.

Within a single library, an identical file uploaded twice by the *backup engine*
is still skipped: the local queue records that a `PHAsset` has been backed up.
A photo backed up automatically and then shared manually will produce two
copies, which is what Synology does, and is a deliberate match rather than an
oversight.

### Deletion must be remembered

If someone removes a photo from their library in the app while it still exists
in their iPhone, the next backup run must not upload it again. "Not on the
server" is not the same as "never backed up", and conflating them makes deleted
photos resurrect.

The local queue answers this while it exists. It does not survive a reinstall,
so the server keeps a tombstone: a soft-deleted placement records the source
asset, and probe reports it so a freshly installed app does not re-upload
something the user deliberately removed.

### Rebuilding the index

"Rebuildable by scanning them" was a claim until it was executed. It is now a
command:

    FrameStationServer rebuild --homes /volume1/homes --shared /volume1/FrameStation

It walks `<user>/Photos` in each home and each folder under the
shared root, and turns what it finds back into users, libraries, assets and
placements. Nothing is copied: `storage_path` points at the file where it
already lies. Accounts are recreated from the home directory names and keyed on
`dsm_username`, so DSM sign-in adopts them rather than making a second account
for the same person. Re-running skips what it already indexed, which makes it
both resumable and a way to pick up files dropped into the library by hand.
Files come back in the grid items an import makes of them (`ImportGrouping`):
every file in a folder carrying the same Live Photo identifier is one, grouped
once the last of the folder is in, and a folder a stopped run left is grouped
by the next.

A shared library, which the tree files in every member's home at
`Photos/Shared/<Space>`, comes back as the one library rather than as a copy
in each member's own. Each photo is indexed once: the shared root's copy if an
older version left one there, else the owner's, else whoever has it. Every
other member's copy is recorded as their File Station copy (`browse_entries`),
so leaving still takes it out of their home. The copy indexed is never
recorded that way, because the tree unlinks an entry's file, and it's the only
one; so it stays in its holder's home even if they leave, and a rename moves
only the copies around it (`BrowseTreeWorker.relocateRenamed`).

An album shared with people has a folder in `Photos/Shared` too, and on disk
nothing tells it from a library's. The server writes down which are albums, in
`album-folders.json` beside the blobs (`AlbumFolderRecord`), and a rebuild
leaves those folders alone and says so. Their photos come back with the
libraries they came from. One that was only in an album stays in its folder,
and is in the app again once somebody adds it. Without that file, an album
comes back as a shared library.

`Scripts/smoke-rebuild.sh` is the proof, against its own database: drop the
schema entirely, run the command, and check that the library comes back —
right photos in the right libraries, EXIF dates and dimensions read off the
files, SHA-256 matching the bytes on disk, Live Photos and their exports in
one item each, a shared library from its members' homes as one library, and
`@eaDir`, `#recycle` and everything outside `Photos` correctly left out.

**What does not come back.** Favorites, ratings, tags, captions and albums are
in the database and nowhere else; a folder has no place to keep them. A shared
library's members come back from the folders: its owner, and everyone whose
home holds its folder, since the tree puts it only in members' homes and takes
it out of the home of anyone who leaves. Anybody can make that folder in their
own home, though, so the command lists who came back in each library to be
checked, and someone with no home on the NAS has to be added again. A library
only under the shared root comes back with its owner alone: that folder says a
library exists and what it is called, but not who was in it, and guessing that
hands someone a library they may never have been in. Photo ids are new, so
every client refetches. The command prints all of this rather than implying a
clean recovery.

The photos survive a database loss. The annotations do not, and that is the
honest boundary of the decision: the argument for files-as-truth was never that
nothing is lost, it was that *the photos* are never lost.

### What survives from the old design

The chunked resumable upload protocol, the probe/commit handshake, EXIF and
media probing, derivation, ThumbHash, timeline bucketing, spaces, albums, and
the security model are all unchanged. SHA-256 is still computed and stored —
it is how a re-upload is recognized and how integrity can be checked — it just
no longer decides where the file lives.

## 4. Storage layout

One DSM shared folder, one service account. No per-user folders.

```
/volume1/framestation/
  blobs/ab/cd/abcd1234….heic          ← SHA-256 named, 2-level shard
  derivatives/ab/cd/abcd1234…/
      thumb-256.heic
      thumb-512.heic
      preview-2048.heic               ← lazy
      poster.jpg                      ← video: sharpest of its opening frames (Derivatives.extractPoster)
      stream-v1/                      ← video: the stream ladder (StreamLadder) — master.m3u8,
                                        and for each size a playlist and one .m4s it reads by range
  incoming/<uploadSessionId>/         ← upload.data, each chunk written in place
  pgdata/
```

**An HDR clip's poster is tone-mapped to SDR.** Its range (HLG or PQ, as
`HDRVideo.range` reads it) is run through zscale and tonemap
(`Derivatives.toneMapFilter`: mobius, with HDR reference white at 203 nits),
and the frame is fit to at most 2048 px before it's written. Untoned, an
iPhone clip's poster came out gray and flat; he caught it on an album cover
(2026-11-25). If this machine's ffmpeg can't tone-map, checked once at boot or
failing on a clip, the poster is written exactly as before and the clip stays
at version 4, to be retried by a boot that can. Each boot logs whether HDR
posters are tone-mapped. `FRAMESTATION_HDR_POSTERS=off|on` skips the check.
The Dockerfile fails the image build if its ffmpeg lacks zscale or tonemap, or
if the chain doesn't put HLG white and 18% gray in range.

### Browsable trees

Each person sees their own library in DSM, and the shared spaces they belong
to beside it, in two folders:

```
/volume1/homes/<DSM user>/Photos/Personal/2026/07/…              ← private
/volume1/homes/<DSM user>/Photos/Shared/<Space Name>/2026/07/…   ← shared
```

These are **reflinks** (`cp --reflink`), not hardlinks. Measured on the DS920+:
`/volume1/FrameStation` and `/volume1/homes` report different device numbers
(49 vs 40) because Synology makes every shared folder its own Btrfs subvolume,
and **hardlinks cannot cross subvolumes** — `ln` fails with `Invalid cross-device
link`. Reflinks can, and were verified working there — on the host. Inside the
server's container a clone must also stay within a single mount, which the
blob store and the homes, mounted separately, are not. So clones go through one
extra mount of the whole volume (`CloneRoute`, DEPLOY.md). Until that existed,
in October 2026, every copy in the tree was an empty file.

Reflinks are the better primitive anyway: they share extents so the space cost
is near zero, but they diverge on write. With a hardlink, editing the copy in
File Station would silently corrupt the canonical blob.

Privacy comes from DSM itself — `homes/<user>` is private to that user and to
administrators, the same mechanism Synology Photos uses for its personal space.
The trees are a view, not the source of truth: deleting a file in File Station
does not remove it from FrameStation.

**Originals are stored byte-for-byte.** Re-encoding destroys HDR gain maps,
ProRAW, depth data, and Live Photo pairing. There is no case where the server
rewrites an original.

---


### Capture timezone: EXIF first, device offset only as a fallback

`PHAsset.creationDate` is an absolute instant, not a wall clock. Photos builds it
by reading the file: when EXIF carries `OffsetTimeOriginal` that offset is
authoritative, and when it does not, Photos interprets the naive timestamp in the
*device's* timezone. So neither value alone is right for every asset.

The client therefore sends two fields. `capturedTZOffset` is the offset the file
itself records; `capturedTZOffsetFallback` is the uploading device's offset for
that date (`secondsFromGMT(for:)`, so DST is handled — a March 2011 photo resolves
to EST, not EDT). Derivation resolves them as
`COALESCE(captured_tz_off, <exif>, tz_off_fallback)` and recomputes
`local_captured_at` afterward.

This matters because `local_captured_at` is what the timeline buckets on. An
earlier build sent the phone's current offset as if it were fact, which overwrote
real EXIF metadata: a Tokyo photo taken at 08:00 on May 20 landed under May 19
19:00 — the wrong day, not merely the wrong hour.


### Push: batching is the feature

Forty photos finishing their evening backup would be forty notifications, and a
family turns those off permanently after one night of it. `activity_sessions`
accumulates counts per (space, user) while uploads keep arriving; the sweeper
closes a session once it has been idle (default five minutes, `FRAMESTATION_ACTIVITY_IDLE_SECONDS`)
and sends exactly one summary. Past 200 items `is_bulk` trips and the message
collapses to "Martin backed up 8,240 items" so a first-run device backup doesn't
announce itself photo by photo.

Closing and notifying are separate steps: the claiming `UPDATE` sets `closed_at`
so a second sweeper can't pick the session up, and `notified_at` records that the
push actually went out.

Push degrades rather than fails. With no `.p8` configured the client logs what it
would have sent and reports success, which is what lets the smoke tests verify
wording and fan-out without Apple credentials — and means a misconfigured NAS
drops notifications instead of wedging the sweeper.

Two things that are easy to get wrong and are handled explicitly: ES256 wants the
raw `r||s` signature (`rawRepresentation`), not the DER form Apple rejects; and a
sandbox token sent to the production host comes back `BadDeviceToken`, so the
environment travels with the token and the client reports it per build
configuration.


### The silent push: waking a backup iOS has forgotten about

The second thing push is for, and the one that took longest to admit was
missing. A backup runs inside the windows iOS grants: a `BGProcessingTask`, and a
shorter `BGAppRefreshTask` that comes more often. iOS grants both on its own
schedule — often overnight on charge, sometimes not for most of a day. A first
backup of a few thousand photographs therefore arrives in fits and starts across
days, and the person watching it concludes the
app has stopped. Synology's client has had a `content-available` push for exactly
this since the beginning; `BackupNudger` is ours.

It needs a fact the server cannot derive. The queue lives on the phone, so from
the NAS's side a device with four thousand items left and one that finished an
hour ago are the same silence. The phone therefore reports: `PUT
/v1/devices/backup-state` with what it still has outstanding, written to
`devices.backup_pending`. Nothing else reads that column, and a device that never
reports is simply never woken.

The restraint is the design. Apple meters background pushes to a handful an hour
per device and deprioritizes apps that spend them on nothing, so a device is a
candidate only if it *said* it has work, is a phone or an iPad, has been quiet
for a while (`FRAMESTATION_BACKUP_QUIET_SECONDS`, default fifteen minutes) with
no upload arriving, and has not been nudged inside the cooldown
(`FRAMESTATION_BACKUP_NUDGE_COOLDOWN_SECONDS`, default thirty). `backup_nudges`
counts attempts and stops at `FRAMESTATION_BACKUP_NUDGE_LIMIT` (six); *any*
report resets it to zero. So a phone that answers earns more attempts and one
that is switched off, out of the house or has Background App Refresh disabled
costs a handful of pushes and is then left alone. `Scripts/smoke-nudge.sh` checks
each of those gates individually.

Two consequences worth stating. A silent push needs a token but no notification
permission and displays nothing, so the app registers for remote notifications
whatever was said to the banner prompt — gating registration on authorization
meant somebody who declined banners also quietly gave up having their backup
rescued. And the background task now *awaits* the run before reporting itself
complete: it used to start the work and call `setTaskCompleted` within
milliseconds, which told iOS the window had been used while nothing had been
sent, so every window was thrown away and the record showed a long line of
successful background runs. A window iOS ends first is the one exception: that
is answered at once, because an app that keeps iOS waiting is ended.

Delivery is best-effort by definition — Apple may delay, coalesce or drop it, and
none of that comes back. Nothing here is required for a backup to finish; the
scheduled windows carry on underneath.


### Why playback URLs are signed rather than bearer-authenticated

AVPlayer fetches media itself, outside the `URLSession` the rest of the API uses,
so it cannot carry the bearer token. The documented alternative is an
`AVAssetResourceLoaderDelegate`, but a hand-written one has to reimplement byte
ranges correctly — and it still wouldn't help AirPlay, where an Apple TV fetches
the URL on its own and never sees a header we set. Since tvOS is a target and
AirPlay is the obvious way to watch these on a television, the URL has to stand
on its own.

So `GET /v1/assets/:id/playback` mints a URL carrying `u`, `exp` and an
HMAC-SHA256 `sig` over all three. The user is inside the signed message, so
substituting another id invalidates the signature rather than granting access,
and membership is re-checked when the URL is redeemed — revoking someone takes
effect immediately rather than at expiry.

The tradeoff, stated plainly: a signed URL appears in the server's access log. It
is scoped to one asset, expires, and the log lives on the same NAS as the blobs
it points at.

A link lasts by its clip: twice its length and ten minutes more, never under ten
minutes or over four hours (`PlaybackToken.lifetime(durationMS:)`). The ladder's
always did. The original's was five minutes until 2026-12-28, so a longer clip
was given a fresh link, and with it a fresh player item, every five minutes, and
an Apple TV went black for each one.

**A ladder's sound is the first track ffmpeg can read** (`Derivatives.audioTrack`),
not simply the first. An iPhone clip with Spatial Audio carries it (`apac`, which
ffmpeg has no decoder for) beside ordinary stereo, in some clips ahead of it, and
those got no ladder at all until 2026-12-29. A clip with sound and none of it
readable still gets none, and plays from its original: a silent copy would be
worse. AAC is copied as it is, except out of a transport stream, where it is
encoded again.

**Keeping a clip playing when its link stops working.** A link stops working in
three ordinary ways: it runs out (across a long pause, while the player keeps
fetching the clip a piece at a time), the server restarts (the signing key is per boot
unless `FRAMESTATION_STREAM_SECRET` pins it, so every update throws away every
link), or the phone changes networks under it. None of them fails the player.
Refused, AVPlayer asks again with the same dead link a dozen times a second and
stalls for good, with nothing in its status or its error log to say why —
measured on the dev server restarted mid-clip. So `VideoPlaybackModel` handles it
itself:

- A link that won't see the clip out is renewed *before* playing or resuming —
  a neighbor made ready minutes ago, or a long pause.
- A stall is asked about directly: one byte of the clip by the same link.
  Refused means fetch a fresh link and carry on from the same moment in the same
  player; answered means the network is just slow, or the clip is stuck (below);
  no answer means the NAS is still coming back, so it asks again every three
  seconds.
- Reconnecting shows the spinner, never an error. Only after about half a minute
  of failed attempts — or a minute stalled with no answer — does "Can't Play
  This Video" appear, now with Try Again, and the connection monitor seeing the
  NAS again starts it by itself.

**A clip that is stuck, with the NAS answering.** A waiting clip is watched for as
long as it waits (`waitItOut`). While any of it keeps arriving it is slow, and
left alone. With nothing arriving for ten seconds (`StuckWatch`) it is started
afresh, once: a new link in a new player, and at home the original if it was on
the ladder. Stuck again for fifteen, it says "Can't Play This Video" with Try
Again, which left and right on a television's remote move on from, its player
being hidden meanwhile. Nothing the old clip does after that starts it again: Try
Again, play, the NAS coming back or returning to it does. An original stepping
down with none of it here has had its fresh start in that, and the player timing
out with nothing counts as stuck too; counted apart, the two kept starting each
other over for a minute and a half. The player counts a segment only once it is
whole, so where it reports a slow link (under 2 Mbps) the wait is forty-five
seconds instead. Until 2026-12-29 the app stopped looking once the NAS had
answered, so such a clip kept its spinner for good, on every device. It was found
on an Apple TV: all three clips it held failed in the same instant, and the next
one opened loaded its ladder's playlists and never asked for the video. A
television used to put every fresh link in the player it had, and now a clip that
failed or got stuck has a new one there too. Why they failed together is under
"Video on an Apple TV". What playback does is written to the system's log as well (subsystem
`com.michaelromero.FrameStation`, category `playback`), which a sysdiagnose of the
television carries; TestFlight builds have no other way to say. It holds times,
codes and sizes, never a link or a name.

The stream path is checked end to end before any image is published:
`smoke-m1a.sh` (run by `smoke-image.sh` in CI) fetches a link and real byte
ranges through it, and `smoke-m2.sh` does the same for both representations.
That gap is how an October 2026 server change shipped with no video playing
anywhere: the stream query decoded a row it no longer selected every column of,
while every other request — and so every other check — went on answering.

Direct play at home: on a home network the file streams as-is and a seek
fetches only the bytes being watched. Away from home an app that asks
(`adaptive=1`) gets a stream ladder instead, `kind` "adaptive" in
`PlaybackURLResponse`, at the same call site: an HLS playlist of sizes built in
the background (`StreamLadder`), signed in the path rather than the query
because every piece a playlist names resolves against the playlist's own
address. An app from before ladders never asks, and gets what it always did.

**Which of the two, and when that changes.** Auto asks `NetworkLocality`, which
reads it off the address the NAS answered from. Three things happen to it since
2026-12-28:

- A move to another network throws the answer away and asks `/health` for a new
  one, on every device. It used to stand until some request corrected it.
- A clip playing the original when the answer becomes "not here" carries on from
  the same moment on the ladder. It used to keep the version it opened with, so
  one started on Wi-Fi and carried out of the house asked for 51 Mbps over
  cellular to its end.
- An original that can't be kept up with at home does the same: two stalls
  within a minute (`StallTally`), or still waiting four seconds after the NAS has
  answered. A stall in the five seconds after a skip isn't counted, since what was
  skipped to had yet to be fetched. Counted, a few quick presses of the remote put
  a clip on the ladder, and every one after it for ten minutes. Clips get the ladder there for the next ten minutes or until the
  device moves (`noteStruggle`), and then the original again.

Only ever down within a clip: one that comes home partway through finishes on the
ladder. Quality first never steps down, and a clip whose ladder won't open at
home goes back to its original.


### Background backup leans on the resumable protocol, not on bookkeeping

Chunks go out through a background `URLSession`, so a transfer in flight when
iOS suspends or kills the app still completes. The useful property falls out of
the upload protocol rather than from any state the client keeps: a chunk that
lands after we're gone is recorded server-side, so the next run's `probeUpload`
returns `.partial` with exactly the chunks still missing. Nothing is replayed,
nothing is lost, and there is no durable per-chunk ledger to keep in sync.

That's why the upload can `await` a background task: if the continuation dies
with the process, the work still finishes. The `await` is a convenience for the
common case, not the correctness mechanism.

**A whole file goes to iOS at once.** iOS sends a background task at full speed
after the app is suspended only if it was queued while the app was in front; one
queued from the background is discretionary and can wait hours for Wi-Fi and
power. On 11-26 that made a 1.74 GB video take five hours over cellular: the app
queued two chunks at a time, so every later chunk was queued from the background.
So `FileUpload.handOffChunks` queues every chunk of a file while the app is in
front, and the NAS commits the file itself when the last one lands
(`upload-autocommit`, below). A chunk that does get queued from the background is
tagged so and queued again when the app comes back (`promoteDeferredChunks`).
Backups under "Only While Charging" still send a couple of chunks at a time,
since iOS can't be told to wait for a charger.

**Two queues.** A background session sends strictly in the order its tasks were
queued and ignores task priority, so with one session every photo queued after a
video waited for all of it (three minutes behind 417 MB in the 12-04 lab).
`BackgroundTransfers.Lane` puts one-chunk files in one session and the chunks of
anything bigger in another, each with its own connections, so photos share the
link with a video instead of queueing behind it. Over HTTP/2, which DSM's proxy
speaks, each session is one connection and iOS runs several of its chunks at
once (about seven in the lab); the per-host connection limits only bite over
HTTP/1.1.

**A run that stops waiting leaves the chunks with iOS.** An outage or leaving
Focused Backup lets queued chunks finish. A refused chunk stops the rest of
that sender's chunks, including those carrying a rejected token. The next probe
finds them by their task description (`fs-chunk <upload> <index>`, optionally
`deferred` and `backup`) and waits on them. Two copies of the same photo can
share an upload. A manual upload adopting a backup chunk removes its backup
mark. Pause, switching backup off or a setting that stops a file only cancels
chunks marked `backup`, including those left with iOS after a run ends.
Manual uploads and older unmarked chunks are left alone.

**A refused or dropped chunk goes again by itself.** Five times with nothing else
of the file landing in between, two seconds apart and doubling
(`FileUpload.land`, `BackgroundTransfers.resend`). Before that, one refusal ended
the file's run, and the next try exported and hashed the whole video again to
send the one chunk. "Stops the rest" above is what happens when that doesn't
help.

Chunks the app sends on its own connection (the Mac, and iOS while the app is
running on in the background) also slow down after a drop: one at a time, then
one more for every round that lands (`ChunkPace`). All together they never got a
16 MB chunk across between cuts four seconds apart. iOS paces its own queue, but
after an outage it waits up to half a minute and more between tries, so when the
NAS is back and nothing in a queue has moved for three seconds, the app queues
its chunks again (`BackgroundTransfers.retryStalledChunks`). With a drop every
few seconds that isn't enough, since iOS tries four together each time. So for
files added by hand, while iOS's queue stands still and the app is running, the
app takes chunks back one at a time and sends them itself (`watchForStalls`).
The one it has goes back to iOS when the app is left.

**Photos added by hand.** The + on iPhone and iPad (`PendingUploads`) and files
dropped on the Mac (`MacUploads`) share one rule, `AddRetry`. While the NAS can't
be reached they wait, however long that is, and it costs a file nothing. A file
is given up on after failing three times by itself, or when its transfer breaks
five times with the NAS there and nothing more getting across, and then it's
kept with a Try Again. The Mac holds off sleep while files are moving, and for
15 minutes into an outage.

On iOS 26 and later, adding a video or more than ten items asks for a
`BGContinuedProcessingTask` (`AddingTime`), so the app keeps running after it's
left and the Lock Screen shows how far it has got. Files it starts then go over
its own connection, two chunks at a time, and not to iOS's queue: iOS treats
whatever is queued from the background as discretionary, granted time or not.
When the time ends, by iOS or by someone stopping it, chunks already with iOS
still go and the rest waits for the app to be opened.

Wake-ups use two kinds of request, and both run the same wake-up
(`BackupRuntime.wake`). A `BGProcessingTask` gets minutes and can require external
power, which is what a backlog needs; iOS decides when, typically overnight on
charge. A `BGAppRefreshTask` gets about half a minute, but iOS grants it far more
often through the day, which is enough to notice new photos and start the small
ones. The next pair is booked at the start of each wake-up, not the end. Booked
at the end, a window iOS ended early, or a wake-up that found the phone signed
out, left nothing booked, and background backup stopped until the app was
opened. When iOS ends a window before
the run finishes, the task is answered at once and the run carries on, as a
silent push's does. Scheduling is torn down when backup is paused or switched off so the
app isn't woken to do nothing.


### Isolation: an asset id is not a capability

Two related holes, found by review and fixed together.

`probeUpload` used to answer `.have` for any matching SHA-256 anywhere on the
server. That is an existence oracle — anyone holding a copy of a photo could
confirm a family member also had it — and the response carried the asset id,
which `link` would then place into the caller's own space with no check that
they could already see it. Chained: 404 on the original, probe for the id, link
it, 200. Reproduced before fixing.

Both now scope to the caller. `probe` only reports `.have` for an asset already
placed in one of their spaces; `link` requires the same. Storage dedup is
untouched — the blob store is content-addressed, so identical bytes still land
on one blob — and only the *transfer* saving is lost, and only when two people
upload the same file. Correct isolation is worth more than one skipped upload
on a home network.

The general rule this establishes: **holding an identifier must never be
sufficient to read the thing it names.** Every read path re-derives access from
`space_members`. That matters most for features not built yet — an album API or
a share link that surfaces asset ids would otherwise have quietly become a read
primitive.

Non-membership answers 404, not 403, so a refused request can't be used to
confirm that a space or asset exists.


### Albums: Personal or Shared

Two kinds, chosen on New Album with a Personal | Shared switch, and an album
never moves between them. The switch's note says who will see the album and
which section of the Albums page it will be in, and the page keeps the two
apart: personal albums under **Albums** ("Only you can see these"), shared
ones under **Shared Albums**, each beneath the shared library it belongs to.
Where a person should look is never a guess.

**Personal**, the default (`albums.space_id` null). It belongs to a *person*,
not to a library. Nobody else can read one, list one, or learn that it exists,
including members of a shared library whose photos it contains. An album like
this is how you organize, not something you publish.

**Shared** (a "family album" in the code; `space_id` set, migration 0031)
belongs to a shared library, and every member sees it. It holds only that
library's photos. Adding one from your own library shares it in first: a copy
in the library, the original untouched, and the usual "added photos" notice to
the family. This runs through `MediaEditController.shareIn`, the same code as
Add to Shared Library, so the two paths can't drift. Contributors add. The
album's creator or the library's owner renames or deletes it. A photo in it is
taken out by whoever added it, the creator or the owner. Viewers only look.
Leaving the library takes its albums off your list; they stay for everyone
still in it.

A shared *library* is everything its members share; a shared *album* is a set
of those photos with a name. On the Albums page both are the same card under
Shared Albums, each library followed by its own albums. A library's card has
its most recently added photo for a cover, sent with the album list
(`?shared=true` adds `libraries`) rather than on `/me`, so it's as fresh as the
albums beside it. Menus that put photos into a library say "Shared Library".

**Cards say a name and a date** (his ask, 2026-12-28: "just too many words").
Trips, Holidays & Occasions, the "From" rows, the screens their titles open and
Memories' own screen show the date part of the server's line
(`CollectionSummary.dateLine`), and nothing where it has none. The place, the
people and the video count stay in that line and show at the top of the open
album. A card under Shared Albums is its name alone. Over the Years and its
years, your own albums and Utilities keep the lines they had.

The app learns that the NAS has shared albums from the list itself, and keeps
that across launches: a NAS that sends library cards has them. If New Album
opens before the app has heard, it asks, so the Personal | Shared switch is
never missing for someone about to make their first shared album.

For both kinds, `album_assets` references a `space_asset` (the placement)
rather than the bare asset, and every read re-checks membership. So a personal
album may draw from a shared library, and leaving that library takes those
photos back out of the album rather than leaving a private window into a space
you were removed from. Adding a placement you can't see isn't an error: the
insert matches no row and nothing happens, which also means it can't be used to
probe whether an id exists. Anything that would confirm an album exists is a
404 to someone who can't see it.

Old apps keep working: the list includes family albums only when asked
(`?shared=true`), so an app from before them never files one under "Your
Albums". The app offers a family album only after the server has said it has
them (`includesFamilyAlbums`), so an older server can't quietly make one
private.

Choose **Edit** in an album's grid to rename it, change who can see it, or
delete it. Anyone without permission sees who can make those changes.

On December 26, 2026, at the owner's request, we removed **Manage Shared
Libraries** from every device. The app no longer creates shared libraries.
On iPhone, iPad, and Mac, open a shared library and choose **Edit** in its
grid. The owner can rename the library and manage people and roles. Other
members can leave. Apple TV no longer offers library management. No device
offers deletion of a whole shared library because that would take the
family's photos from everyone at once.

Deleting an album deletes the collection, never the photos, and the app asks
first, saying so. Covers must be a photo the album actually contains, or the
cover field becomes a way to display an arbitrary asset.
`Scripts/smoke-family-albums.sh` checks every role against both kinds.

As of December 26, 2026, albums shared with people or in a shared library
show the most recent addition, preferring ready thumbnails, then photos
over videos. Personal albums keep their saved cover, including imported
covers. Stacked items still count and can stay on the cover. If the saved
cover becomes unavailable, the first accessible item in album order
takes its place until it returns. The server chooses from visible items
on each read and leaves the saved cover alone. Empty albums have no cover.


### The File Station tree

Blobs are named by hash — right for storage, meaningless to someone opening a
folder. A second, human-readable tree mirrors every placement:

    /volume1/homes/<dsm user>/Photos/Personal/YYYY/MM/IMG_4821.heic
    /volume1/homes/<dsm user>/Photos/Shared/<Space>/YYYY/MM/IMG_9001.jpg

Opening `Photos` shows Personal and Shared, and nothing else of FrameStation's.
Since the end of 2026 both are there for everyone with a home, even with nothing
in them (`BrowseTreeWorker.keepHalves`), and Shared holds a folder for each
shared library a person is in and for each album shared with them or by them.
Personal copies used to sit loose at the root of `Photos`. Since October 2026
the browse-tree worker moves those into `Personal` by rename, which keeps
anything edited in File Station. It then removes the folders they leave once
those are empty, allowing for Synology's `@eaDir` cache. See
`BrowseTreeWorker.relocatePersonal` and `Scripts/smoke-browse-personal.sh`.

Entries are **reflinks**. Hardlinks cannot cross Synology's per-shared-folder
Btrfs subvolumes at all (§4), reflinks cost nothing until written, and they
diverge on write — someone editing a photo in File Station gets their own copy
instead of silently corrupting the canonical blob every other member reads.

The fallback chain is reflink → hardlink, and never a full copy, which would
quietly double disk usage. When neither can be made, the tree pauses and says so
once. Each copy is made under a temporary name and renamed into place, so a
failure leaves nothing behind. It once left an empty file, counted as placed,
for every copy on the NAS. The tree now refills any empty copy it finds.

Built after derivation, not at commit, because the YYYY/MM folder comes from the
capture date and that only exists once the media probe has read the EXIF.

Two things it needs that nothing else does. The container must run as **root**
to write into `/volume1/homes` and to `chown` each file to its DSM owner —
without the chown the tree appears but belongs to root and nobody can edit it.
And it is **off by default** (`FRAMESTATION_BROWSE_TREE=1`), because running as
root is a real escalation and should be a decision, not a side effect of
upgrading. `docker-compose.yml` leaves that root only the three capabilities
those two jobs need.

An account created by invite rather than DSM login has no home directory to
write into, so its placements are passed over. They used to be marked with a
`browse_error` and never looked at again, which also kept them from anyone who
joined the library later. Once the account signs in with DSM, its copies are
made.

**A person's home is found in any capitalization.** DSM signs `gavin rivera` in
as `Gavin Rivera`, but the NAS's disk keeps the two apart. The name used to be
saved as it was typed, so the tree made a second home beside the real one and
filed that person's copies there, with the homes root's permissions rather than
their own (found 2026-12-30). Sign-in now saves the name as the home folder
spells it (`HomeFolder`), and each sweep checks the names saved before that
(`BrowseTreeWorker.adoptRealHomes`, `rehome`). Misfiled copies are cloned into
the real home rather than moved, so they get its permissions and keep any edit.
The other folder goes once it's empty. When two folders match, the real one is
whichever the server didn't make. The server's belongs to the account it runs
as and holds only `Photos/Personal` and `Photos/Shared`. If that doesn't settle
it, nothing moves and the log says so.
`Scripts/smoke-browse-homes.sh` covers it.

**A shared library's folder follows its name.** Renaming one renames
`Photos/Shared/<name>` in every member's home. It used to change only the
database, so the old folder stayed and later photos went into a second one. A
sweep step, `relocateRenamed`, finds copies filed under a name their library no
longer has and moves them. Where the old folder holds nothing of another
library's, it moves the whole folder in one rename, which is instant and keeps
anything a member added there. Where the new name is already a folder, it moves
them one by one. Leaving a library takes its photos out of your home, as it
always did, and now the folders that empties too.
`Scripts/smoke-browse-rename.sh` covers both.

**An album shared with people has a folder like a library's.** Until December
31, 2026 it had none, so an album everyone saw in the app was nowhere to be
found in File Station. Now `Photos/Shared/<album>` is in the home of everyone in
it, its owner included, and follows its name, its photos and its people as a
library's does. An album nobody else is in has no folder, and neither does one
inside a shared library: their photos are already in Personal, or in that
library's folder. The copies are reflinks, so an album takes up no more space.

Two albums can have one name, or a library's, and each gets a folder of its own:
the second is `Beach Trip (2)`. Numbers are worked out for each person from what
they're in themselves, so one never hints at an album they can't see. A library
always keeps its plain name, and so does the album that already has it. See
`SharedFolders` and `Scripts/smoke-browse-albums.sh`.

## 5. Database

One Postgres instance, one schema, all users. The core idea is separating the
**immutable file** (`assets`) from **its placement in a space**
(`space_assets`).

```sql
CREATE TABLE users (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  display_name  text NOT NULL,
  avatar_sha256 text,
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE devices (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name        text NOT NULL,             -- "Liam's iPhone"
  platform    text NOT NULL,             -- ios | ipados | macos | tvos
  apns_token  text,
  apns_env    text,                      -- sandbox | production
  token_hash  text NOT NULL,             -- auth token, hashed
  last_seen_at timestamptz
);

CREATE TABLE spaces (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind       text NOT NULL CHECK (kind IN ('personal','shared')),
  name       text NOT NULL,
  created_by uuid NOT NULL REFERENCES users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE space_members (
  space_id  uuid NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
  user_id   uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  role      text NOT NULL DEFAULT 'contributor',
  joined_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (space_id, user_id)
);

-- The file. Immutable, deduplicated, space-agnostic.
CREATE TABLE assets (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sha256          text NOT NULL,          -- indexed, not unique since 0014: a shared copy is its own row
  byte_size       bigint NOT NULL,
  media_type      text NOT NULL,          -- photo | video
  mime            text NOT NULL,
  width           int, height int,
  duration_ms     int,
  captured_at     timestamptz,            -- from EXIF, falls back to file mtime
  captured_tz_off int,                    -- seconds; preserves local wall time
  lat             double precision,
  lon             double precision,
  place_name      text,                   -- offline reverse geocode
  place_version   int NOT NULL DEFAULT 0, -- the Geocoder rules place_name was named under (0029)
  destination     text,                   -- the name a place goes by, where not its town's (0028)
  destination_version int NOT NULL DEFAULT 0, -- the Destinations list it was filed under
  camera_make     text, camera_model text, lens text,
  iso             int, aperture real, shutter text, focal_len real,
  exposure_bias   real,                   -- the "0 ev" field
  dynamic_range   text,                   -- standard | hdr. A photo's from gain-map presence; a video's from its transfer, HLG or PQ being hdr. Read when its poster is made, and by the ladder, so every video is measured
  orientation     int,
  is_raw          boolean NOT NULL DEFAULT false,
  live_group_id   uuid,                   -- shared by the still + paired video
  stacked_under   uuid REFERENCES assets, -- shown through that one, off the grid (0034)
  burst_id        text,                   -- PHAsset.burstIdentifier; drives stacks
  burst_pick      boolean NOT NULL DEFAULT false,  -- user/auto-selected representative
  thumbhash       bytea,                  -- ~25 bytes
  exif            jsonb,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX ON assets (captured_at DESC);
CREATE INDEX ON assets (live_group_id) WHERE live_group_id IS NOT NULL;

-- The placement. This is where attribution lives.
CREATE TABLE space_assets (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  space_id            uuid NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
  asset_id            uuid NOT NULL REFERENCES assets(id),
  uploaded_by_user_id uuid NOT NULL REFERENCES users(id),
  uploaded_at         timestamptz NOT NULL DEFAULT now(),
  source_device_id    uuid REFERENCES devices(id),
  source_local_id     text,               -- PHAsset.localIdentifier, a hint only
  on_device           boolean NOT NULL DEFAULT true,
  description         text,
  rating              smallint CHECK (rating BETWEEN 0 AND 5),
  deleted_at          timestamptz,
  UNIQUE (space_id, asset_id)
);

CREATE INDEX ON space_assets (space_id, uploaded_at DESC);

-- Favorites are per-user, not per-item. In a shared space "Mom favorited this"
-- and "I favorited this" are different facts. Degenerates correctly in a
-- personal space, where there is only ever one member.
CREATE TABLE space_asset_favorites (
  space_asset_id uuid NOT NULL REFERENCES space_assets(id) ON DELETE CASCADE,
  user_id        uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  favorited_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (space_asset_id, user_id)
);

CREATE TABLE tags (
  id       uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  space_id uuid NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
  name     text NOT NULL,
  UNIQUE (space_id, name)
);

CREATE TABLE space_asset_tags (
  space_asset_id uuid NOT NULL REFERENCES space_assets(id) ON DELETE CASCADE,
  tag_id         uuid NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
  PRIMARY KEY (space_asset_id, tag_id)
);

CREATE TABLE change_log (
  seq        bigserial PRIMARY KEY,
  space_id   uuid NOT NULL,
  entity     text NOT NULL,               -- space_asset | space | member
  entity_id  uuid NOT NULL,
  op         text NOT NULL,               -- insert | update | delete
  at         timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX ON change_log (space_id, seq);

CREATE TABLE activity_sessions (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  space_id   uuid NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
  user_id    uuid NOT NULL REFERENCES users(id),
  photo_count int NOT NULL DEFAULT 0,
  video_count int NOT NULL DEFAULT 0,
  is_bulk    boolean NOT NULL DEFAULT false,
  opened_at  timestamptz NOT NULL DEFAULT now(),
  last_at    timestamptz NOT NULL DEFAULT now(),
  closed_at  timestamptz
);
```

Every user gets exactly one `personal` space at creation. "Family Shared" is
just a `shared` space — which means additional shared spaces (Trip 2026, Kids)
cost nothing structurally, even if the UI only exposes one for now.

**`space_assets.uploaded_by_user_id` is the "who uploaded this" requirement.**
It's correctly per-placement: if you add a photo I took to Family Shared, the
*placement* is attributed to you.

### change_log ordering gotcha

`bigserial` values are handed out at INSERT time, not COMMIT time. Two
concurrent uploads can commit out of sequence order, so a client polling
`since=N` can permanently miss a row that committed after a higher `seq` was
already visible — which shows up as photos that mysteriously never appear.

Fix: take a Postgres **advisory lock keyed on `space_id`** around the
change_log insert so sequence assignment and commit are serialized per space.
Contention is irrelevant at 4 users. Clients must also apply changes
**idempotently** so replaying a range is harmless.

---

## 6. HTTP API

All under `/v1`, bearer token auth, JSON except blob transfer.

```
POST   /v1/auth/redeem            { inviteCode, deviceName, platform } → token
PUT    /v1/devices/push-token     { apnsToken, env }
GET    /v1/devices                                   → where this account is signed in
DELETE /v1/devices/:id | others | current            → ends those sign-ins

GET    /v1/spaces                                    → spaces + membership
GET    /v1/spaces/:id/timeline?zoom=year|month|day   → bucket list + counts + places
GET    /v1/spaces/:id/timeline/:bucket               → packed item array
GET    /v1/spaces/:id/changes?since=<seq>            → delta + newCursor
GET    /v1/library/timeline?zoom=year|month|day      → the same, every library you're in (All Photos)
GET    /v1/library/timeline/:bucket
GET    /v1/library/changes?since=<seq>

GET    /v1/assets/:id                                → full metadata + uploader
GET    /v1/assets/:id/thumb?size=256|512
GET    /v1/assets/:id/preview
GET    /v1/assets/:id/original                       → Range-capable
GET    /v1/hls/:id/:user/:expires/:signature/:file   → a stream ladder's playlists and pieces

POST   /v1/uploads/probe          { sha256, byteSize } → have | need | partial
PUT    /v1/uploads/:sid/chunk/:n                       → raw bytes
POST   /v1/uploads/:sid/commit    { spaceId, metadata } → assetId

POST   /v1/spaces/:id/assets/:assetId                  → link existing blob (share)
DELETE /v1/spaces/:id/assets/:assetId                  → soft delete

GET    /v1/spaces/:id/places                           → place names + counts
GET    /v1/spaces/:id/search?place=&offset=&limit=     → paged matches + total
```

### Timeline manifest

The scale driver. `GET /v1/spaces/:id/timeline` returns only buckets and counts
— a few KB — which is enough for the client to compute the **entire** scroll
geometry and a correct fast-scrubber without loading one image. Buckets are then
fetched on demand as the user scrolls.

`zoom` returns the same shape at year, month, or day granularity, which is what
backs the Year / Month / Day segmented control. Day buckets also carry a
`place` string (the dominant reverse-geocoded location for that day) so section
headers can read `Jul 18 · Culpeper County, Virginia` without a second request.

Each item in a bucket is packed small:

```
id (16B) | capturedAt (8B) | aspectRatio (f32) | mediaType (1B) | thumbhash (25B)
```

≈ 55 bytes/item, so a 400-photo month is ~22 KB. ThumbHash renders an instant
colored placeholder with zero additional network.

### Delta sync keeps its promise

A day, once loaded, is never refetched for the life of the session, and the
snapshot carries it into the next launch — so a change that doesn't arrive
stays wrong. Three rules close that:

- **The cursor only moves by applying changes.** A manifest load keeps it while
  days are held, so a snapshot restored at launch replays what changed while
  the app was closed. A cursor ahead of the server's means the database was
  rebuilt; the days go and sync starts over.
- **Every page.** `/changes` pages at 500 with `hasMore`; the client follows it
  to the end (a fresh start past ten pages).
- **Counts heal the rest.** After each manifest, a loaded day whose item count
  disagrees with the server's is refetched in place. Whatever caused the drift —
  a lost write, a re-dated photo, a truncated snapshot — it corrects itself.

Writers keep their half: anything that changes a photo's day or membership
appends to `change_log` in the same transaction as the change.

### All Photos

`/v1/library/…` answers the same three questions over every library the caller
is in (`FamilyAlbums.libraries(of:)`, read on each request: membership is the
whole access check), with capability `all-libraries`. See ALL-PHOTOS.md.

- **Each file once.** Copies are asset rows of their own with the same
  SHA-256. The one shown is in the first library (your own, then shared
  libraries by name, then shared albums), then the oldest placement, then the
  lowest id. Deleted placements, Live Photo motion files and stacked files
  leave the next eligible copy in line. A parallel hash anti-join on
  `assets_sha256`; nothing is stored, and no migration was needed. Two copies
  in one library (a `--keep-copies` import) show once here, twice in the
  library.
- **`otherLibraries`** on each item names the caller's other libraries
  holding the file. Only these routes set it, so old payloads are unchanged.
- **Changes are told as All shows them.** Each changed placement becomes a
  `delete` for every copy of its file that isn't shown, then an `insert` of the
  one that is, so deleting your copy brings the family's in and the family
  adding a file you have brings no tile. The cursor is still `change_log.seq`.
- **One cursor, many locks.** `ChangeLog.append` orders commits within a
  library, not across them, so the feed and manifest read only up to a
  horizon no open writer can land behind (`ChangeHorizon`: try each
  library's lock, shared and without waiting, and give writers up to 157 ms).
- At 70,000 photos of your own and 30,000 of the family's, in a release build
  on the Mac: the manifest takes 1.7–2× your library's at every zoom (day
  340–360 ms against 190–200), a day's page 3–7 ms, 500 changes 27–32 ms
  against 10. `SCALE=1 Scripts/smoke-all-photos.sh` measures it again.

### Upload protocol

1. Client hashes the original → `POST /uploads/probe`.
2. `have` → skip straight to a `POST /spaces/:id/assets/:assetId` link. This is
   what makes duplicate family photos and retries nearly free.
3. `need` / `partial` → upload chunks from the returned offset.
4. `commit` → server re-verifies the hash, moves `incoming/` → `blobs/`,
   extracts EXIF, enqueues thumbnails, inserts `assets` + `space_assets` +
   `change_log` in one transaction.

   Or the server does it itself (`upload-autocommit`, migration 0044): a probe
   may carry the commit request, and the chunk that completes the file commits
   it before answering. The client's own `commit` afterwards gets the stored
   result. One finisher at a time, by `commit_claimed_at` (claims expire after
   ten minutes and are cleared at startup); others wait for its result. Each
   chunk's arrival is kept for 90 days in `upload_chunk_arrivals`, which is how
   an upload's timing is read back afterwards.

**Large files must be client-chunked.** iOS background `URLSession` upload
tasks cannot resume mid-file — a failed transfer restarts from zero, which
means a 350 MB video on a flaky connection may never complete. Files are split
into uniform **16 MB chunks**, each its own background task, and each written
straight into its place in one staged file as it arrives, so commit verifies
and renames rather than copying. This is not optional at 3,000 videos. Chunking is uniform rather
than threshold-gated: a small photo is simply a one-chunk upload, so there is no
second code path to get wrong.

**4 MB on cellular or a hotspot**, a Mac's included, for files over 16 MB. iOS opens about seven
chunks at once and feeds them a few at a time, and DSM's proxy gives up on one
that has waited a minute for its next byte. At 10 Mbps that refused the last of
seven 16 MB chunks, and at 5 Mbps three of them. A chunk that's cut off also
starts over: simulated at 3 Mbps with the connection dropping every 45 seconds,
4 MB chunks delivered the file and 8 MB ones never landed one. A probe may ask for a size
(`chunkSize`, `UploadChunkSize`); the server answers with the one it agreed to,
and a session keeps its size for life, since its bitmap counts in it. An older
app never asks and gets 16 MB, and so does a newer one asking an older server.

**On disk before "stored".** The file is synced, then renamed into place, then
the folders that name it are synced, and only then is the commit recorded and
answered (`BlobStore.store`). Without it a power cut in the half minute after
could lose a video whose phone had been told it was safe, and the next probe
would still say `have`. The staged bytes are pushed to the disk as they arrive
(`startWriting`), so the wait at the end is for the last few; the log says how
long it was.

Chunk receipt is tracked as a **bitmap in `upload_sessions.received_mask`**,
updated with Postgres `set_bit()` so parallel chunk PUTs cannot lose bits to a
read-modify-write race. A resumed `probe` returns exactly the missing indices.

**One copy per library.** `UploadController.record` writes every upload's
photo, whether committed from chunks or sent whole. It takes a transaction-level
advisory lock on the library and the file's hash, and records nothing new when
that library already holds the bytes. Two uploads of one file used to race past
their probes and both land, the same photo twice in the grid. That race is real
now that iOS uploads in the background while the app may be uploading the same
photo itself.

### Background uploads

`POST /v1/uploads/background` takes a photo in one request: the whole body is
the file, and what a commit would say travels in an `X-FrameStation-Upload`
header (`BackgroundUploadRequest`, base64url JSON). iOS sends these for the app
through PhotoKit's background upload extension, which is how a photo reaches the
NAS minutes after it's taken with the app closed.

- The body streams to the blob store's staging area, hashed as it arrives, in
  4 MB writes on the thread pool, so a long video never sits in memory. DSM's
  reverse proxy passes it through unbuffered and without a size cap
  (`client_max_body_size 0`, `proxy_request_buffering off`).
- It follows the probe's rules, then ends the way `commit` does: a photo
  removed on purpose isn't brought back, and one the person already has in any
  library is linked rather than stored again.
- The answer is in headers, which is all of a response the extension gets to
  read: `X-FrameStation-Result` (`stored`, `have` or `removed`) and
  `X-FrameStation-Asset-ID`.
- Not resumable by iOS. iOS first asks with `OPTIONS` whether the server speaks the
  draft resumable-upload protocol, and gets a 501. Saying yes would mean a 104
  answer mid-request, which DSM's proxy can't be relied on to pass. So iOS
  sends each file whole and starts again if a transfer drops; a long video that
  keeps failing is left to the app's chunked upload.
- What arrived before a transfer dropped isn't wasted, though. From 16 MB up it
  is kept for 14 days (`interrupted_uploads`, migration 0048), under the phone
  and the photo's id on it. The app's next probe for that photo starts its
  session with those bytes in place and is told only the rest is missing. They
  are never trusted: the finished file is hashed as any other is. If it doesn't
  match, the session starts again from nothing.
- `/health` lists `background-upload` in `capabilities`, so the app turns the
  feature on only against a server that has it.

`Scripts/smoke-background-upload.sh` covers it: 50 checks, including three
copies racing, a race against a chunked upload's commit, and a long video cut
off partway that the app then finishes.

**The phone's half** is `FrameStation-BackgroundUpload`, an ExtensionKit
extension at the `com.apple.photos.background-upload` extension point (iOS 27;
`BackgroundUploadExtension`). iOS runs it when the library gains photos and
conditions allow. Each run:

1. retries what failed in transit, once;
2. records what finished, for the app, and acknowledges it;
3. makes a job for each photo added since its mark, plus a Live Photo's motion
   under one group id, then moves the mark past them;
4. queues again the files iOS couldn't send, once each has waited its turn.

iOS retries a failed job once and then lets it go, and at first that was the
end of it for the extension too: the file got a row in the app's queue and
waited for the app. A NAS that was down for a day left a day of photos on a
phone nobody had opened. The extension now keeps a list of those files in its
progress and makes a new job for each on a later run, under the group id a Live
Photo's pair first went with. `BackgroundRetry` (FrameStationKit, with tests)
says when: a quarter of an hour after the first failure, doubling to half a day,
ten failures or a week at most. The waits are there because a run is no sign
the trouble has passed: iOS runs the extension when a photo is taken. Only a
refused sign-in is never tried again. A bad answer is, because with the server
stopped it's the NAS's reverse proxy that answers. Apple doesn't document
whether a file may have a second job once its first was acknowledged; nothing
in the API prevents it, and it stays unproven until seen on a phone.

It compiles the app's own `PhotoLibraryScanner` and `UploadDescriptor`, so it
sends the same files with the same details the app would. It shares three
things with the app through the app group (`BackgroundUploadShared`): a copy
of the sign-in in the group's keychain, what backup covers, and its progress.

The two never send the same photo on purpose:

- The app moves the extension's mark forward whenever it reads the library
  itself, so the extension only sends photos the app hasn't seen.
- At each catch-up and run, the app takes in the extension's results
  (`BackgroundUploads.absorb`), marking those rows done. That way it never
  reads and hashes a photo just to learn the NAS has it. A Live Photo half that
  failed is queued under the group id its other half went with.
- Right before the app sends a file, it cancels any job iOS hasn't finished
  for it.
- When the app's own upload of a file lands, it takes that file off the
  extension's list of failures (`BackgroundUploads.sent`), so it isn't queued
  again.

When both send anyway, the advisory lock above keeps one copy.

It's on only when backup is enabled and unpaused, with full library access, against a NAS whose
`/health` lists the capability, at the address the build declared. That
address is iOS's `BackgroundUploadURLBase`, fixed at build time: it comes from
`BACKGROUND_UPLOAD_HOST` in the gitignored `Config/Local.xcconfig`, because the
repo is public. "Wi-Fi Only" maps to `preventsExpensiveNetworkAccess`. "Only
While Charging" keeps it off, since iOS can't hold these jobs for a charger and
the overnight `BGProcessingTask` already does. Each build has its own app group
(`group.com.michaelromero.FrameStation`, `.dev` for Debug).

To test without waiting for iOS's own schedule, turn on Settings → Developer →
Photos → Resource Upload Test Mode on the phone (iOS 27), with a development
build run from Xcode. It doesn't work in the simulator. Apple's forums
reported that on iOS 26.4 the extension wasn't scheduled while iCloud Photos
was on, which Apple called a bug; it's untested on iOS 27.

### JSON coding contract

`FrameStationAPI.FrameStationCoding` supplies the encoder and decoder for **both**
sides. Neither the server nor a client may construct a bare `JSONEncoder`.

The defaults disagree in a way that fails silently: Vapor encodes `Date` as
ISO8601, a stock `JSONDecoder` uses `.deferredToDate` (seconds since 2001). A
client built on defaults sends `774662400` where the server expects
`"2026-07-24T19:28:00Z"`, and the only symptom is a 400 on every commit carrying
a capture date.

---

## 7. Push notifications

Never push per-asset.

On each successful commit, upsert an `activity_sessions` row keyed
`(space_id, user_id)` and bump the counts. A sweeper closes any session idle
for **5 minutes**, then sends **one** APNs push to every member of the space
except the actor:

> Martin added 10 photos and 2 videos to Family Shared

Use `apns-collapse-id` per session and a `thread-id` per space so repeat pushes
coalesce in Notification Center rather than stacking.

Sessions flagged `is_bulk` (initial import, or count over ~200) collapse to a
single summary — otherwise the first device backup notifies the whole family
about 8,000 photos.

APNs is outbound-only on 443, so this works fine behind NAT with no inbound
exposure.

---

## 8. iOS backup engine

The hardest part of the project. Constraints, not preferences:

- **`URLSession` with a background configuration** is the only mechanism that
  survives app termination, and background uploads must be **file-based**
  (`uploadTask(with:fromFile:)`). Each asset is exported to temp storage via
  `PHAssetResourceManager.writeData(for:toFile:)` before it can be sent, which
  costs disk and time. Reserve headroom and clean up aggressively.
- **`BGProcessingTaskRequest`** for catch-up scans — opportunistic, typically
  on charger + Wi-Fi. Not guaranteed. `BGAppRefreshTaskRequest` runs the same
  wake-up for about half a minute, more often through the day.
- **`PHPhotoLibrary.fetchPersistentChanges(since:)`** (iOS 16+) with a persisted
  `PHPersistentChangeToken` is what detects edits, deletions, and additions that
  happened **while the app was dead**. Handle `persistentChangeTokenExpired` by
  falling back to a full rescan.
- **Optimize iPhone Storage** means originals may not be local. Set
  `PHAssetResourceRequestOptions.isNetworkAccessAllowed = true` and expect slow,
  metered downloads from iCloud before you can upload anything.
- **Limited photo library access breaks backup entirely.** Detect it and say so
  plainly in the UI rather than silently backing up 12 photos.
- **`PHAsset.localIdentifier` is not stable** across restores or device
  migrations. Content hash is the real identity; `localIdentifier` is a local
  cache hint only.
- **Live Photos are two `PHAssetResource`s.** Upload both, join with
  `live_group_id`.

A durable queue in SwiftData holds pending work across launches: asset local id,
content hash, export state, chunk progress, retry count, last error. The engine
is a state machine over that table, not an in-memory pipeline — it must survive
being killed mid-upload at any point.

**Settings:** Backup goes to the personal library. Pause survives relaunch
separately from settings. Photos and edits still queue, but background windows,
NAS nudges and Photos upload jobs stop. Resume or starting Focused Backup scans
again. Toggling backup or signing out clears Pause. Changing Wi-Fi Only or
Only While Charging restarts transfers with new request options. Narrowing the
backup rule or turning on Photos Only holds excluded files while others continue.

"Wi-Fi Only" is enforced by the engine as well as by iOS. A send waits until the
network path has reported at all and says it is unmetered, so a cold background
launch can't send on the permissive default before the path has answered. A
backup waiting for Wi-Fi starts when the phone moves from cellular to Wi-Fi while
the app is running (`ConnectionMonitor.onUnmetered`). The reconnect hook doesn't
cover that move, because the NAS stays reachable over cellular.

### Asset states shown in the UI

| State | Meaning |
|---|---|
| Backed up | On device **and** on NAS |
| Archived | On NAS only — removed from device, deliberately kept here |
| Pending | On device, not yet uploaded |

### Free Up Space — dropped

**Not building this.** The plan was: select backed-up assets → server confirms
hash match via `/verify` → batched `PHAssetChangeRequest.deleteAssets`.

Dropped on 2026-08-10. Leaving photos on the phone until storage runs low, then
bulk-deleting them in Apple Photos, is easy enough that the feature does not earn
what it costs — and what it costs is high, because it is the one feature that
deletes the only copy of something. Recovering from a bug in it is not a support
call, it is a lost decade.

That also drops the `/verify` endpoint.

**`Archived` survives this**, though. It is produced by Axis A — someone
deleting in Apple Photos while the NAS copy is kept — which still happens and
has nothing to do with this feature. What it never gains is a way for *this
app* to put an item there. It is a storage-location fact, which is why it does
not belong in `UploadState`: that enum tracks how far an upload got
(pending/uploading/uploaded), not where the bytes ended up.

---

## 9. Clients

One Swift package, `FrameStationKit`: models, API client, sync engine, blob cache,
ThumbHash decoding. XcodeGen project layout, same as ReelStation.

| Platform | Role |
|---|---|
| iOS | Full — backup, browse, upload, share |
| iPadOS | Full, sidebar layout |
| macOS | Browse, edit, share, and upload files (`MacUploads`). Same sidebar layout as iPadOS. No Photos backup. |
| tvOS | View-only, 10-foot layout. A television is for watching: since December 30, 2026, at the owner's request, nothing there changes the library. It has no Favorite, no adding to a shared library and no Recently Deleted; a photo has Info, and a video Info, Previous and Next. Hearts given on a phone still show, and so does the Favorites album. The library runs in the same order as on the phone, oldest at the top and open on the newest, and photos and page titles scroll off the top of the screen (`TVPhotoGrid`, `underScreenTitle`). The tab bar stays up over the library as it scrolls. The year and month you're at stand beside the photos in large type (`TVTimelineBrowser`). Going through rows in a hurry, by holding Up or Down or swiping, opens a list of years and months on a sheet of glass there, as Right from the end of a row does; the photos follow the remote through it, a click or Left stays, and Back returns to the photo it was opened from. The sheet slides in from the edge and back out, and moves without fading, since half-clear glass draws as a flat gray; a shade behind it keeps the type readable, so the glass itself is clear. One highlight glides from line to line, and what's pressed while the list is still arriving counts. The grid is a collection view (`TVPhotoGrid`), since a SwiftUI lazy stack offers the remote the whole library's height and one press of Up in 40,000 photos took half a minute. Under the newest day are the count, Personal \| All and the zoom (`TVGridEnd`). Left and right turn the photos, with the grid keeping up behind, so Back is to the photo on screen (`TVGridController.follow`). Signing in is laid out like ReelStation's (`TVSignInView`), and More and Cache Management like the Apple TV's own Settings (`TVSettingsPage`). No bell or Recent Activity since December 2026. Focus is drawn by `contentButton` in `TVFocus`: album cards use the system's lift and shine, and settings, search suggestions and the viewer's round buttons are glass that turns white. Pages draw their own background (`TVPageBackground`), since the system's follows the television's light or dark while a menu is open. No slideshow yet. |

### Grid performance

At 100k items, `LazyVGrid` still stutters. Use a `UICollectionView` with
compositional layout wrapped in `UIViewControllerRepresentable`:

- Justified-grid layout computed from aspect ratios in the manifest, before any
  image loads.
- ThumbHash placeholder painted immediately; real thumbnail swaps in on arrival.
- Two-tier cache: `NSCache` of decoded images + bounded LRU on disk.
- Downsample at decode with `CGImageSourceCreateThumbnailAtIndex` +
  `kCGImageSourceThumbnailMaxPixelSize` — never decode full-size into memory.
- Cancel in-flight requests on cell reuse. HTTP/2 keep-alive to the NAS.

### Media types come from the device, not from the file

*Added 2026-09-01.* The Media Types row on the Albums page originally decided
two of its categories by inference — a screenshot was "a PNG no camera took", a
panorama was "twice as wide as it is tall". Both are wrong in both directions:
anything *saved* rather than photographed is a PNG no camera took, a screenshot
marked up and re-saved as JPEG falls out, a cropped panorama stops being one,
and a screen recording could never appear at all because the predicate only
looked at photos.

`PHAsset.mediaSubtypes` has carried the real answer since capture, and
`PhotoLibraryScanner` was already reading that exact property to pair Live
Photos. It now travels on `CommitUploadRequest.mediaSubtypes` into
`assets.media_subtypes` (a `text[]`, GIN-indexed — see migration 0020), which
made Screenshots and Panoramas exact and added Screen Recordings, Slo-mo,
Time-lapse, Portrait and Cinematic for free.

Two things worth remembering:

- **Nothing is backfilled.** The information does not exist server-side, so the
  only available backfill would freeze the old guesses into a column that reads
  as authoritative. Rows with an empty array fall back to the old heuristic,
  and *only* those rows — `CollectionsController.subtypeFilter` guards the
  fallback with `media_subtypes = '{}'`. Without that guard, a photograph the
  device explicitly did not call a screenshot would still be caught by the
  guess, and the fix would have bought nothing.
- **Live Photo and burst stay out of the array.** They already travel as
  `live_group_id` and `burst_id`, which carry the grouping a flag cannot.

`MediaSubtype` raw values are written into the database and matched by SQL
string literals, so renaming a case silently empties an album rather than
failing to build. `MediaSubtypeTests` pins them.

**Social Media** (2026-12-27) appears after Screenshots in your own library.
Migration 0047 recognizes TikTok videos and Facebook photos by the start of
an entry's value in the metadata dump, including when an import or upload
copies that dump. These stay in the album with curation off. With it on,
the album also includes screenshots your phone or the NAS recognized as posts.
The card and its pages use the same test. “Not Social Media” hides the file by
hash for you alone and survives Delete AI Data, which clears the readings.

### Search v1 — place, built

Metadata only, and it's nearly free. **Place is done**; date ranges,
camera/lens, media type and uploader are the obvious next axes on the same
machinery.

Place names come from an **offline** GeoNames `cities1000` lookup (~10 MB in
the container) — no external geocoding API, so the family's location history
never leaves the NAS. That is also why place went first: `place_name` is
filled in at import for every photo carrying GPS, so search works across a
whole library the day it ships.

`GET /places` returns distinct names with counts, commonest first, and the
screen opens on that list rather than on an empty box — a search field asks
you to guess what the app knows, a list of places tells you. Typing filters
the list; submitting runs a substring match, so "Virginia" finds every county
in it.

Matching is `ILIKE '%…%'` with `%`, `_` and `\` escaped. A leading wildcard
cannot use a btree index; at this scale a sequential scan over one text column
is milliseconds, and `pg_trgm` is one migration away if that stops being true.
Paging is by offset rather than keyset — simpler, and the failure mode is a row
shifting between pages if the library changes mid-scroll.

### Places go by their own names

The town dataset names the nearest town big enough to be in it. For the places
a family remembers best, that's the wrong answer. Walt Disney World's parks sit
nearest three different suburbs, so four days there came out as "Four days in
Florida". Duck is too small for the dataset, so a week there was "Seven days in
Southern Shores". Old Faithful is "West Yellowstone, Montana".

`Destinations` is a short, hand-made list of those places, each drawn as a few
circles over the ground it covers. It has two kinds:

- **Destinations** are places the towns can't name: theme parks, national
  parks, the Outer Banks, the Las Vegas Strip and a couple of ski resorts. A
  photo inside one is filed under its name in `assets.destination`, beside its
  town in `place_name`. The town stays, so it can still be searched. Day
  headers, trips, Places, search and the Information panel all read
  `COALESCE(destination, place_name)` (`TimelineController.placeName`), so a
  place has the same name everywhere.
- **Areas** are clusters of real towns that a trip moving between them is
  called by: Orlando, the Smokies, the Florida Keys, Cape Cod, Lake Tahoe and
  Hawaii's islands. Their photos keep their towns, so a day in Kissimmee still
  says Kissimmee. Only a trip's title uses the area, and searching "orlando"
  finds the photos inside it.

The list only helps where it has an entry. Two rules help everyone else's
travels, wherever they go:

- **A city's neighborhoods are named for the city.** The dataset lists Times
  Square, Paris's arrondissements, London's boroughs and Rome's Celio as places
  of their own. So a day by the Eiffel Tower was headed "Paris 16 Passy", and
  four days in Paris came out as "Four days in Île-de-France", because no one
  piece held enough of them. `Geocoder` folds a place into a city three ways:
  the dataset marks it a section (`PPLX`) and the city's reach covers it, which
  grows with the city's size; it shares a municipality's own code, as the
  arrondissements share Paris's; or it lies inside a capital's own division,
  close in. The rules are tight on purpose. In the US the deepest code is a
  township, so a shared code alone would have made Levittown "Hempstead". About
  10,500 of the dataset's 171,000 places are folded.
- **A trip abroad is named for its country.** Nobody calls a week in Rome and
  Florence "Lazio and Tuscany". At home a trip still takes its state. Countries
  whose provinces are what people go to (Canada, Australia, New Zealand, the
  UK) keep them abroad too: "Ten days in Scotland".

**A region's name can be shared between countries.** 53 region names are, and
the first in the list used to win: "Florida" was Puerto Rico's municipality and
"Montana" Bulgaria's province. A Clearwater and Orlando trip came out "Puerto
Rico Beach Trip 2012" (he caught it 2026-11-25). Now a trip's country comes from
its place labels. A label the geocoder wrote is matched whole first
(`Geocoder.country(ofLabel:)`, through `countryOfSharedRegionLabel`). Any other
label goes by the country where most people live in a region of that name.
`Scripts/smoke-destinations.sh` checks that two days in Bozeman and Missoula
are "Montana Trip 2019", not Bulgaria's.

A trip is named the way the family would name the album: where, what kind
of stay, and the year. "OBX Beach Week 2025", "WDW Vacation 2025", "Asheville
Weekend 2024". Never how many days it was: nobody says "seven days in the
Outer Banks" (his word, 2026-11-10), and the dates under the title say it.
Where is the most particular place that holds:

1. a destination with half its photos, on at least half its days, by what a
   family calls it (`Place.nickname`: OBX, WDW, Vegas, Universal, Glacier):
   "WDW Vacation 2025";
2. a town with three quarters of them: "Asheville Trip 2024";
3. an area with three quarters of them: "Orlando Vacation 2024";
4. at home, a state with three quarters of them, or two that hold them between
   them: "Utah and Arizona Vacation 2024";
5. abroad, the country, two countries or, for three or more, the continent:
   "Europe Vacation 2023";
6. otherwise it isn't a trip, unless it's three days or more with 18 moments
   in them, which is a "Road Trip 2021": Las Vegas, the Grand Canyon and
   Yosemite, a day each.

**A day is away when most of its photos were taken away,** 80 km or more from
home, never by where its photos average out. Five days of the cat at home
with a few photos from far away arriving each day averaged out to a town
nobody was in, and became "Trip 2022" (his library, 2026-11-10). A trip's
place and covers come from its photos taken away; the morning at home before
leaving isn't where it was.

The kind of stay (`tripKind`) comes from what the person's devices saw, then
from what the place is, then from how long it was:

- a wedding or a graduation: "Charleston Wedding 2023";
- the beach, seen in the photos or at a beach place (the Outer Banks, Myrtle
  Beach): "Beach Week" for five days or more, "Beach Weekend", "Beach Trip";
- a lake, seen in the photos (the lake house): "Lake Week", "Lake Weekend",
  "Lake Trip", without saying "Lake" twice at a place named for its lake:
  "Lake Anna Weekend 2022";
- a ski place: "Ski Trip"; a theme park: "Vacation", or "Weekend";
- golf, camping, hiking, boating, snow or a theme park the place doesn't say:
  "Golf Trip" and the like;
- otherwise five days or more is a "Vacation", two or three over a weekend a
  "Weekend", and anything else a "Trip".

A week or less over a holiday is named for it, year last like every trip:
"Christmas in Asheville 2023". The holidays a family travels for (Christmas,
New Year's, Thanksgiving, Easter, the Fourth) count away from home whatever
the photos show: Christmas at the beach has no tree, and is still "Christmas
in Clearwater Beach 2012" (his word, 2026-11-10). At home a holiday still has
to look like itself. The page reads a trip's place back from its name (`tripPlace`), for
one trip per place in its rows and for "A year ago you were in the Outer
Banks", which says the place in full.

**A featured photo says what its day was** (`FeaturedDays`): a day of a trip
is that trip, or the holiday there, "Christmas in Clearwater Beach 2012"; a
day the person named is their name; a holiday at home is "Christmas 2012"; a
day that was an occasion is that occasion, and a day whose photos showed an
event is that event, "Birthday party", even one too short to be an album.
Only a day that was none of those is its place or its date. The place is the
day's own where the photo has none, and the trip, the name and the event are
any of them, however long ago: the page's own occasions are only the newest
sixty, and Gavin at his 2013 cake read "September 25, 2013 · with Gavin" for
it (2026-12-14). Its people's names follow as Holidays & Occasions gives
them: "Gavin's Birthday". Where no photo that day says where it was, a
holiday a family travels for is still its name: "Christmas 2012".

**Trips taken every year are a tradition.** The same name less its year in
three years or more is an Over the Years card of its own: "OBX Beach Week ·
Every July · 6 years". Each year is that year's trip, opening as it does under
Trips. Counted over every trip the library holds, not only the latest forty
that See All lists (`tripTraditions`).

Photos are filed wherever coordinates are written: upload, import, rebuild and
a location edit. A boot-time pass (`PlaceFiling`) names every photo again whose
`place_version` is behind `Geocoder.version` or whose `destination_version` is
behind `Destinations.version`. So changing either is a server update: bump the
version, and the library is named again on the next start. The pass runs in
batches with a pause between them, so it never holds up the app's requests.
Town names now come from the same coordinates the row keeps (the device's, when
it sent some). They used to come only from the file's own GPS tags, so a photo
whose position the phone knew but the file didn't carry got no town.
`Scripts/smoke-destinations.sh` covers the filing, the names and the trip rules.

Loading the dataset is part of the server's start, so it has to be quick. The
cities file is read byte by byte rather than split into strings line by line,
and the release build loads all of it, neighborhoods folded, in about 0.2 s on
an M-series Mac. That's faster than the old loader, which did less.

One known limit: a family that lives inside a destination, on the Outer Banks
say, sees its name on every day at home rather than its town's.

**Tags are not searchable yet, and cannot be until the importer keeps them.**
`MediaProbe.exifTags` requests a fixed list that does not include `-Keywords`
or `-Subject`, so IPTC keywords in the originals are discarded. Tags exist only
where somebody typed one in the app, so a tag search today would open on an
empty vocabulary. Keyword extraction plus a backfill is the prerequisite.

### Search by what's in a photo

What a person's own iPhone recognized (see "Curated albums" below) is
searchable, and what the NAS recognized in the photos no iPhone or iPad of
theirs has read. That fixes the empty-vocabulary problem a tag search has: the
vocabulary is what's actually in the photos.

- **Stored for search.** Each analyzed photo stores `terms`: its tags plus the
  Vision labels seen at confidence 0.4 or more. It also stores `words`: those
  terms and the words inside them, so "cake" finds `birthday_cake`. Both
  columns have GIN indexes, so "every photo with a dog" is an index lookup at
  100,000 photos.
- **`GET …/things`** lists the terms in a library with counts, commonest first,
  like `/places`. It leaves out labels true of nearly everything ("outdoor",
  "sky") unless they're typed.
- **`GET …/search?q=`** reads what was typed word by word, and every word has
  to match:
  - a four-digit year narrows to that year;
  - any other word may mean what's in the photo or where it was taken, and
    either counts, so "Duck" finds the bird and the town rather than guessing;
  - a month name may also mean the month;
  - two words that are one Vision label ("birthday cake") are taken together.

  `place=` is unchanged for older apps, and newer apps send both parameters, so
  an older server still answers with a place search.

It's per person, like everything curation stores. A photo counts once that
person's devices have analyzed it, or the NAS has for them, and with curation
off, a word means only a place or a month.

**The NAS fills in (2026-12-31).** An iPad reads mostly while the app is open, so
in a library of tens of thousands of photos search missed most of them. Each
photo now goes by one reading: the devices' where one of them has looked, the
NAS's where none has, as days on the Albums page already did
(`SearchReading`). A device's blank, with no label and no looks score, isn't a
look. Someone the NAS doesn't analyze is searched as before.

### Curated albums — devices observe, the NAS decides

The Albums page's trips and occasions were worked out from dates and
coordinates alone. In a person's own library they now also use what that
person's devices saw in the photographs: a birthday party, a beach day,
whether Christmas looked like Christmas.

**Inference happens on the family's own devices and NAS, never in a cloud.**
The phone runs Apple's Vision framework on each photo's 512-pixel thumbnail and
sends back what Vision named, with confidences: `birthday_cake 0.92`. For the
few photos the NAS calls a birthday it can also send one number, the age
written in them (below). Apple's Private Cloud Compute model, new in the
iOS 27 SDK, is remote inference and is never used.

On 2026-12-27 Mike approved reading the text in your own screenshots on
your iPhone to tell whether each is a social media post. The phone reader
(step 2) uses Vision on the 512-pixel thumbnail first. Only an unsure answer
warrants making a full-screen preview on the NAS. Still unsure counts as
“not social”. Two signs have to agree, one specific to the platform, and
signs of private content such as a conversation rule the screenshot out.
The phone takes turns, a batch of photos and then a batch of the newest
unread screenshots among those it has done, so a big library doesn't wait for
all of it (2026-12-30). Until then screenshots came last.
Only the platform name or “not social” goes back for each id. The text stays
in memory for the read and is never sent, stored or logged. Curation must
be on. People can be off. One Vision fails on is left unread, not called
“not social” (2026-12-31).

On 2026-12-31 he approved the NAS reading them too, since a phone reads only
while its app is open. The analyzer finds the words, and the server decides by
the same rules (`SocialPost`, one module for both) and forgets them. It keeps
the platform name or “not social” (`nas_social`). See
[NAS-ANALYSIS.md](NAS-ANALYSIS.md) §10.

Since November 2026 the NAS also looks for itself, because faces need more
pixels than a thumbnail and videos need the file. Pinned open models run in a
container of their own that has no network. It's in shadow mode for now: it
stores what it sees without changing the page. Its scenes are scored into the
same labels and tags the phones send (`nas_observations`). Search uses them for
photos the phones haven't read. A person can preview the Albums page and search
built from them alone, with nothing saved, and can compare the two readings in
the Information panel. The faces it finds are grouped into People on the Albums
page, which the person names and corrects on their iPhone, iPad or Mac. See
[NAS-ANALYSIS.md](NAS-ANALYSIS.md), which is also the security design for face
data.

**Meaning is decided on the NAS, in one table.** `CurationVocabulary` maps
labels to tags (cake and candles → `birthday`) and tags to occasions, with a
version number. Tuning it after feedback is a server update rather than an app
update, and the server re-derives stored tags at boot, so no photo is analyzed
twice because a rule changed. It writes 500 photos per statement, so a page
is one commit: one per photo kept the NAS's disks waiting once a photo, and
vocabulary 6 was still being read after fifteen minutes (2026-11-11), the
Albums page half old rules and half new meanwhile. On this Mac, 20,000 photos
went from 9.3 s to 3.0 s, and from 20,000 commits to 40. The NAS's own
scoring writes its pages the same way. Only one thing ever writes an album
(the server), so two devices analyzing the same photos can't produce two
albums.

**What's stored is per person and keyed by the file.** `media_observations` holds
one row per (person, SHA-256): the labels, an aesthetic score, a utility flag
for screenshots and documents, people and animal counts, the derived tags, and
for a birthday photo the age written in it, if any (`written`). A screenshot
can carry a platform (`social`). A reading version without a platform
means the phone read it and found no post.
The hash survives `rebuild`, which assigns new asset ids. The server reads it
from the asset row and never accepts one from a client, so a hash is never a
way to ask whether a photo exists.

A row lasts as long as the person holds the file. Once no library they belong
to has it, not even in Recently Deleted, `RetentionWorker`'s hourly pass
removes the row, so a photo deleted for good doesn't leave its labels and
search terms behind. Any library counts, shared ones and shared albums
included, because covers there read the person's own observations. The same
pass takes the NAS's own analysis, its faces and the names given them, once
no library the person belongs to still holds the file. It doesn't need the
analyzer running to do it. The pass is paced for the J4125: a page of a
thousand rows, each checked with a few index lookups, then a pause twice as
long as the page took.

Two settings on `users`, both on by default, apply to every one of the person's
devices at once. One switches curation off entirely; the page is then exactly
what it was before. The other switches holiday albums off, including in trip
names. Deleting a person's AI data removes their rows and nothing else.

**Holidays have to look like themselves.** Once enough of a day has been
analyzed, a holiday stays only if its photos show the evidence the vocabulary
asks for: a tree or decorations for Christmas, a costume or jack-o'-lantern for
Halloween, a gathering for Thanksgiving. Not every family celebrates every
holiday, and the date alone said otherwise. A day not analyzed yet keeps the
date-only rule, so the page doesn't thin out while a library is being worked
through.

**Your albums take in the family's photos.** With `family=1` (newer apps send
it; older apps see exactly what they did), your trips and occasions also take
in photos from the shared libraries and shared albums you're in, taken the same
day and nearby. Each file shows once, your copy first, and nothing is copied. A
**From Family Shared** row, right after Trips, shows albums found in a shared
library that you weren't at; it's built on each visit and never saved. People
counts and pages cover every library you're in, too. A shared library's own
Albums page is unchanged: its albums hold its own photos. The rules are in
CURATED-ALBUMS.md §12.

**On the phone, never in the way.** `CurationRunner` (iOS 18 and later)
analyzes while the app is open, starting a few seconds after launch. It
holds back on cellular, in Low Power Mode, while the device runs warm and
while backup is uploading, and fetches thumbnails outside the image cache so
browsing never loses its cached tiles to analysis. Once caught up it reads the
birthday photos' writing, then screenshots in batches of 24. New photos and
birthday readings get another turn before each screenshot batch. The analyzer itself,
`FrameStationAnalysis`, is a package target with no dependency on the
networking client. `AnalysisBoundaryTests` fails the build if that changes, or
if the Private Cloud Compute model appears anywhere. The Information panel
shows what was detected in each photo, so the reading can be judged photo by
photo.

**And overnight, with the app closed (2027-01-01).** A library of tens of
thousands of photos might never be finished by an app somebody has to have
open. So when the app is put away it asks iOS for a `BGProcessingTask` of its
own (`CurationScheduler`), on a charger and with a network, and reads in it
until it's caught up, held back or out of time. Each window books the next
before it starts. Backup has windows of its own, and still goes first when
both are running. iOS decides when and for how long, and gives no time to an
app not opened for a week, swiped away in the app switcher, or with Background
App Refresh off.

What a photo is reported to show is final, so the background is stricter. iOS
keeps the GPU from an app there, so Vision is held to the Neural Engine and the
CPU, which gave the same answers on all 126 photos compared. A photo Vision
can't read there is left for the open app. Three in a row end the window.

There's no simulator for these windows. The proof is the NAS's own record: a
night's readings are the `media_observations` rows whose `observed_at` falls in
it, by `device_id`.

**A photo Vision fails on is never reported as blank (2027-01-01).** The open
app used to send it as showing nothing, and that was final: no device looked
again, and search went by the blank and ignored what the NAS had seen. Now it
gets a second try, as screenshots already did, and is otherwise left unread
until the app's next launch. So does the writing in a birthday photo. After 100
failures the trouble is Vision's, and the rest wait for that launch too. Only a
photo whose thumbnail is missing, or so damaged it doesn't open as a picture, is
still sent as blank. No launch would ever read it, and the library would never
be finished. Blanks already stored stay, and older apps still send them, so
search doesn't count one as a look (`SearchReading`).

### Every album has a reason

His word on 2026-11-10, after a page with "Birthday on July 5" (the lake the
day after the Fourth) and a weekend away that was a burst of nine shots, a
photo saved twice and a candy board: "Curated albums should have a purpose."
An album the page makes has to say what it is, and be worth opening.

- **It says what it is.** A trip is somewhere away from home. An occasion is a
  holiday, a name the person gave a day, or an event their devices saw. A
  tradition is a holiday, a name, an event, or a birthday. A date that's
  merely busy says nothing of why, and isn't an album.
- **It's worth opening,** counted in moments, the minutes with photos in
  them, since a burst is one thing seen once and a photo saved twice is one
  photo: three for an occasion or a year of a tradition, two for a holiday,
  six for a trip. A day the person named is theirs, however few.
- **Kept albums meet it too.** One an older version made and kept goes when
  it doesn't (below).
- **An outing says what it was,** by Vision's own word: Bowling, Ice skating,
  Roller skating, Go-karts, Climbing, Fishing. "Game day" is only for a game,
  never for an outing that happens to be a sport with balls in it: a family's
  bowling night was "Game day in West Gate" (vocabulary 5, 2026-11-10).
- **A day is what most of it shows.** A wedding, a graduation or a birthday
  names a day however little of it they took. Otherwise, of everything that
  clears its bar, the theme most of the photos show wins, and "Game day" only
  names a day nothing else does. Vision calls life jackets "sport" and
  "sports equipment", so "sport" alone is no longer a game, and nothing on or
  by the water is one: Memorial Day on a pontoon boat was "Game day" when the
  first rule in the list won (vocabulary 6, 2026-11-11).
- **Days on the water:** "Lake day" (boats, docks, life jackets, skiing and
  tubing, which Vision calls "watersport", swimming at a lake), "Boating" off
  a lake, "Beach day", "Pool day". At a place named for its lake, they're at
  it: "Lake day at Lake Anna".
- **Kept events are judged again.** A kept event album whose days their
  devices have looked at, and in which today's rules find no event, goes. One
  that's still an event takes today's name: "Game day" became "Lake day".
- **An event's album is the event,** not the day it fell on (`EventScope`).
  The day splits into stretches wherever photos pause for half an hour. The
  stretches whose photos show the event stay, and so does a stretch beside
  them within 90 minutes at the same place (within a kilometer, where the
  photos say where they were), such as people arriving an hour before the
  cake. Everything else that day goes: a
  morning at the pool across town, a photo that evening. A day the person
  named is theirs, whole. The card's count, covers and people, the album
  itself and its highlights all read the same stretches. Keys stay whole
  days, so kept albums match as before.
- **A birthday is whoever's at the cake.** It's whoever the photos showing
  the cake are most of, in two at least and half of those with anyone named
  in them, and a photo of them alone behind the candles counts for more than
  one they're standing in. A child of the family in nearly as many wins over
  an adult, since a child's parents are at their cake too. Birthdays known
  from other years settle what isn't plain. Twins, a tie, or somebody the
  owner hasn't named leave the title as it was. The owner's own is named
  since 2026-12-30. The whole of it is in `NAS-ANALYSIS.md`, "Whose day it
  was".
- **How old they turned is what the cake says.** A child of the family gets
  an age: a son, daughter, grandchild, niece, nephew or cousin, never a parent
  or the owner. Since 2026-12-31 so does anyone else not said to be grown,
  where the cakes of several years agree (CURATED-ALBUMS.md §13). A cupcake brought to a parent at a restaurant says
  nothing about anyone's age (the user's example, 2026-11-10).
  - *On the phone:* for someone with People on, once the regular pass has
    caught up, the phone reads the writing in the photos the NAS calls a
    birthday, never a screenshot (`PhotoAnalyzer.readNumbers`). It reads the
    full-screen copy, since a lone "2" candle can't be read at 512 pixels. It
    sends one whole number from 1 to 18 or none, never the writing
    (`media_observations.written`, with its own version, so a change to
    the age rules only rereads birthday photos).
  - *What says nothing:* a photo whose writing might not be about an age says
    nothing at all. That covers another number ("40", "2026", "3:45"), two
    different ages (candles read apart, or two children's cakes), a date, "6
    months" and an anniversary. A plain candle looks like a "1" to a text
    reader, so a bare "1" or "11" in digits says nothing on its own; "1st"
    and "ONE" do count.
  - *On the NAS:* each number is counted over the cake photos that show the
    child or show no one named, so a sibling's cake doesn't count. It has to
    be in two of them at least, and in more of them than any other number.
    It's never younger than the time the child has been in the library, and
    never a 4 on the Fourth of July.
  - *First appearance:* without a number from the cake, the age is how many
    years it's been since the child first appears in the library, where
    that's within three weeks of a whole year (their arrival). When the two
    disagree, the cake wins (decided 2026-11-10): first appearance is a year
    off for anyone first photographed at their own first birthday.

### Curated albums are kept as the rules improve

The page works its trips and occasions out afresh on every visit, and the rules
behind them keep changing: better place names, holidays that need evidence,
events the phone learns to see. Left at that, each improvement could retitle,
split or quietly drop an album someone had come to know. Apple's Photos keeps
its memories and trips across iOS updates, and `CuratedAlbums` does the same.
**Improvements may rename, refine and add. They may not drop,** except an album
with no reason to be one. Since 2026-11-11 that's judged by today's rules: an
album the app made and kept has to fit them, or it goes (his word: "it does
not make sense ... that we keep any outdated albums that do not fit the current
rules"). Albums and names people made never go.

**Saved the first time it's shown.** `curated_albums` holds one row per album,
per person, per library, under a stable id. Trips are saved, and so are
occasions that are something: a holiday, a name the person gave a day, an
event. The prompts to name a date ("Birthday on April 5") aren't saved,
because they're questions.

**Still found, it follows the rules.** A better name is the point of an
improvement, so a kept album takes the new title. A small change in dates is
the same album. It matches identical dates first, then the most days in
common, closest first.

**No longer found, it stays as it was.** It keeps its last title, and its
photos are counted again on each visit. It goes only when:

- none of its photos are left. While they're all in Recently Deleted it waits,
  and restoring them brings it back;
- a trip now covers its days, and shows those photos;
- it was a day the person named and they took the name back. That's their
  decision, not a rule change;
- it was a holiday, and the person's own analysis finds by today's rules
  that the day doesn't look like it (no tree on Christmas). Shown before
  analysis, a holiday is `provisional` and waits for that analysis. A holiday
  an earlier reading confirmed goes the same way when a later reading, or a
  stricter vocabulary, disagrees (since 2026-11-11; it used to stay);
- it was an event, and today's rules find no event in any of its days, which
  the person's analysis has looked at. One that's still an event takes
  today's name: a lake day kept as "Game day" became "Lake day" (2026-11-11);
- it's too thin to open: fewer moments than an album of its kind needs (see
  "Every album has a reason"), unless the person named it. Its photos in
  Recently Deleted count, so deleting some for a while doesn't let it go;
- it's a trip today's rules no longer find, and its days aren't a trip by
  them either: most of them not away, or nowhere in particular. "Trip 2022"
  lingered that way after the rules stopped making it (his word,
  2026-11-10). One whose days still make a trip takes today's name instead,
  so an old "Five days in Orlando" becomes "Orlando Vacation 2024". A trip
  from further back than the thousand days away the rules read stays as it
  was.

An album from a setting the person switched off (holidays, or curation) waits
until the setting is back on. A prompt never takes a kept album's place.

**Per person, and it leaves with them.** Rows are keyed by library and person,
like the page. Leaving a shared library deletes the person's rows for it, and
deleting their AI data deletes their event albums. `hidden` marks an album the
person removed, which is never shown or found again. Nothing in the app sets it
yet.

**Cheap on every visit.** One indexed read. Writes happen only when something
changed, as one statement per kind. A kept album's photos are counted with a
single pass over the library, joined by day rather than by date range.

**Keys are day ranges** (`2025-03-10..2025-03-13`), and matching relies on
that. Changing how trips or occasions are keyed needs a migration of this
table; otherwise every album would show twice. `Scripts/smoke-kept-albums.sh`
plays rule changes against a library and checks nothing a person saw is lost.

### Over the Years

What comes round every year, each with all its years: every Christmas as one
card, a day somebody named for every year, the date a library is photographed
most years. The NAS sends `traditions`. Each tradition's `years` are ordinary
`.day` cards keyed by their days (a trip's are its `.trip` cards), so a year
opens the way every card on the page does. The latest 25 years run oldest
first, read as a story the way the library itself runs (his word, 2026-11-10).
`YearlyPatterns` (`Traditions.swift`) plans them from one pass over day counts,
before the occasions query, so that query also brings back every year of each.

**December 26, 2026.** Today's traditions come first, then holidays that ended
in the past two weeks, most recent first. The rest follow by `next`, which
still means the next occurrence. Christmas ends December 25 and New Year's
ends January 1.

Four kinds, tried in order, each day belonging to one:

1. **Holidays,** grouped into families: Christmas Eve and Christmas are one
   Christmas, New Year's Eve and New Year's Day one New Year's. A quiet day
   can join its neighbor if the photos fit and neither day belongs to a trip.
   A day with its own name or event stays separate. The extra day can't
   establish a tradition.
2. **A name for every year** (`occasion_names` with no year).
3. **The same event about the same week every year,** such as a birthday party
   held the weekend nearest a birthday: event days by kind, clustered on the
   year as a circle (±14 days), about once a year. A season of pool days isn't
   one.
4. **A date with something on it.** A date photographed in three of its years
   is a tradition only for what its photos show happening on it. A birthday
   in two of its years (cake, or a birthday party within three days, or
   parties held around it with their middle within four days) makes it
   "Birthday on April 5". Any other event names it only by happening on the
   date itself in two of its years: concerts *around* August 10 don't make
   August 10 a concert. A date that's merely busy every year isn't one: until
   2026-11-10 a binomial test made those "Every year on August 14", an album
   of photos with nothing in common. Nor is a date within two days of a family
   holiday (Christmas, New Year's, Thanksgiving, Easter, the Fourth) in most of
   its years, which is busy because of the holiday.

**Minimums are about proof.** Two years make a holiday or a named day a
tradition, since what the day is is already known; three for anything found in
the photos. A holiday also has to be confirmed by its own photos in two years,
or stand out from the weeks around it (0.02), so a Memorial Day that happened to
have photos twice isn't one. Each year needs the moments a Holidays & Occasions
card does, so a burst of fireworks alone isn't a year of the Fourth. A crowd alone doesn't confirm one when the photos
show something else the crowd was there for: a Memorial Day volleyball
tournament, a birthday party on Mother's Day. A wedding or a graduation that
falls on a date is never a year of that date's pattern.

**December 26, 2026.** In shadow mode, the NAS can confirm a holiday
your devices ruled out. Its reading must meet the same thresholds on its
own. A gathering or meal alone doesn't qualify. The year counts toward
a tradition. Events your devices found and trip names stay the same.

**Each card once.** A card in Holidays & Occasions that is a year of a tradition
carries that tradition's id (`CollectionSummary.tradition`), and an app showing
Over the Years leaves it out there: Christmas 2023 is under Christmas, and
Holidays & Occasions holds what happened once (`wideDays`, `onceOccasions`). An
app from before Over the Years ignores the field and keeps every card where it
was.

**Every bar is the library's own:** its median day, its neighbors, its years.
Nothing is tuned to one family. Holidays & Occasions asks to name a date only
where rule 4 found it, by the same name. Under the old rule (busy once, a few
photos in three years) an 18-year, 41,000-photo library was asked about 53
dates, 50 of them coincidences.

**Worked out on every visit, never stored,** so next year joins as soon as its
photos arrive, and nothing here can take a kept album's place. Optional on the
wire: an older app ignores it, and a newer app talking to an older NAS draws no
section. `Scripts/smoke-traditions.sh` covers it.

### One Albums page on every device

*Added 2026-11-24.* The Albums page is Photos' Collections on iPhone, iPad,
Mac and Apple TV alike: one implementation (`AlbumsView.page`) built from one
set of pieces (`CollectionsPieces.swift`), where the phone used to draw a
column of list rows and the Mac a page of its own in a different order.

- **The order** is the same everywhere: Memories, Pinned, People, Albums,
  Shared Albums, Trips, Holidays & Occasions, Over the Years, Media Types,
  Utilities. A TV's Utilities leave out Recently Deleted, which is for
  putting photos back.
- **Each section's title** has a › that opens the whole section as a grid of
  bigger cards, two across on a phone, as Photos does (since 2026-11-25; it
  used to show only where a section had more than fit). A section with
  nothing in it has none, so it never opens an empty screen. Every one of
  those screens holds its covers still (`HoldsCovers`). Shared Albums is
  pushed by value (`AlbumsRoute`), so a card on it opens on top of it. A
  round button folds the section away, kept per device in
  `albums.collapsedSections`. A TV's sections don't fold.
- **Cards** carry their names on the picture (`CollectionTile`). People are
  rounded-square face cards (`PersonTile`): the NAS's crops are square, and a
  taller card cut from one showed a face from ear to ear. Media Types and
  Utilities are compact rows with counts (`CollectionsPill`). A section with
  nothing in it says what will be there (`CollectionsEmptyCard`).
- **Sizes come from the width** (`CollectionsLayout`). A phone fits three small
  or two medium cards between its margins. Its rows scroll sideways and come
  to rest on a card, with the next one peeking in at the edge, and its compact
  rows sit in sideways columns wider than half the screen. Anything wider fits
  as many cards as there's room for at about one size. A Mac shows one row of
  each section, with the rest behind its title.
- **Left out on purpose:** Photos' Groups, reordering, layout sizes and
  sorting. Each is a setting somebody would have to look after.

### The row the Albums page opens on

Photos opens on a row of featured memories and photos to swipe through, a
fresh set each day, and this page does the same under Memories: cards along
the top that scroll sideways, square on a phone with the next one peeking in,
wider than tall on an iPad, a Mac and a TV, each saying why it's there. It used
to be one card a day, and in a young library that was the same handful in
turn. The NAS sends `featured`, up to six cards, in this order:

1. **Tied to today:** On This Day, the trip you were on this week in an earlier
   year, a holiday coming up ("CHRISTMAS IS COMING UP"). These come first.
2. **The day's highlights:** the latest trip, last season, the latest holiday
   or occasion, a place you haven't been in a while (one of the first three
   such places), and one older trip and one older occasion. They're drawn from
   that wider pool and shuffled. The season is named with its year ("Fall
   2026", "Winter 2025–26"), never "Last fall", which to an American in
   December means the fall of the year before.
3. **Featured photos:** at most two, dealt into random places after the cards
   tied to today. These are photos the person's own phone rated well, never a
   screenshot or a receipt, at least a month old, from two different days. Each
   opens the day it was taken. They appear only where the person's devices have
   analyzed the library, since without their ratings "featured" would mean
   "random".

A photo never opens the row while there's an album to, and two photos never sit
side by side while an album can go between them. A photo never comes from a day
an album in the row already holds, so the NAS offers six from different days and
one can give way. No set of photos appears twice in the row, and none of them
repeats in the sections below. `hero` is the row's first card, which is all an
older app draws. `Scripts/smoke-kept-albums.sh` checks the row.

**Dealt, not turned.** The whole row is shuffled by a generator seeded from the
date and the library (`DailyDeal` in `CollectionsController`). It's the same all
day, on every device and for everyone in the library, and new tomorrow. Before,
the row turned the same four cards round by one each day, and he asked for it to
be more random (2026-11-24).

**Covers hold still.** Covers no longer change with the date. Ties between
equally good photos are broken by a fixed `coverSeed`, frozen on the covers
shown on November 24, 2026, the last day they turned. A cover now
changes only when its album's photos do: its photo deleted, or a better one
added. Shared libraries and Recently Added keep showing their newest
photo, as before.

**December 26, 2026. Over the Years covers show the occasion.** For the
main card, one query checks every eligible photo on the days in the year
keys against the ordered signs in `CurationVocabulary.coverSigns`. It runs
only with personal curation enabled. Device tags count, and NAS tags count
when NAS analysis is on or in shadow mode. Either reading can rule out a utility
image. Only live, visible photos with thumbnails qualify, and only the
burst pick and the part of the day inside `EventScope` where those apply.

A preferred sign wins first, then a clear one (a strong label at 0.5 or
higher, or both readings agree), then `CoverGrade` favors a named person,
any face, a good-looking photo, then any photo. Faces count only with
People on, at least 40 pixels across, sure enough for People and inside
the card's square. Within a year, confidence, face size and `coverSeed`
break ties. Confidence uses the strongest matching strong label, falling
back to supporting labels. Between years, the fixed `coverTurn` breaks ties. A year
without a sign follows those with one and keeps its old pick from the
day's best few, with the largest face breaking ties at the same level.
The main card gets up to five years. If it names someone missing from the
lead, `showing` prefers a portrait of them with the sign. Year cards and
yearly trips kept their previous rules until December 31, 2026, when every
card of the person's own began to choose its cover by what's in the photo:
`CardCovers.swift`, and CURATED-ALBUMS.md §13.4.

**The app holds still too.** The page used to draw its saved copy, ask the NAS
as you arrived, and swap the answer in while you were looking. Now every screen
that draws these covers (the page, its See All lists, Media Types, Over the
Years) registers with the two stores (`HoldsCovers`). While any of them is up,
a new answer brings its counts, titles and added or removed cards, but the top
row and every cover already drawn stay as they are. The full answer waits while
its new covers are fetched into memory (`CoverWarmer`). It goes up once nothing
shows the page, about 0.6 s after the last screen goes, or at once when the
window leaves the foreground. It goes straight up when nothing is drawn yet,
after a change made on this device (`AppSession.editRevision`, which leaves out
backup uploads), or on a pull to refresh. The page is also asked for from the
root at launch and each time the app comes back (`RootTabView`, the Mac's
sidebar), so it's usually current before anyone opens it.

**Covers carry their versions.** Every cover now comes with its thumbnail
version: `CollectionSummary.coverVersions` and `Tradition.coverVersions`, index
for index with `coverAssetIDs`, and `AlbumDTO.coverVersion` and
`SharedLibrarySummary.coverVersion`. The collections page fills them with one
lookup over every cover (`CollectionsController.thumbVersions(of:on:)`), and
the album list does the same. The app caches and fetches covers by version, as
the grid does, so a cover made again reaches every device. Before, covers were
asked for at version 0 and a stale one stayed cached forever. The fields are
optional, so the NAS and the apps can ship in either order; a fixed cover
needs both. Full-screen previews (`ThumbnailLoader.preview` and `previewURL`)
carry the item's version the same way, and a video's preview is drawn from its
poster.

`Scripts/smoke-albums-steady.sh` checks that covers hold across days and that
the row is dealt as described.

---

## 9a. UI reference

Two reference points: Apple Photos for the detail/info experience, Synology
Photos for the library and backup shell. Where they disagree, Apple wins.

### Library shell

- **Space switcher in the nav title** — `Photos ⌄ / Personal Space`. Tapping the
  chevron switches Personal ↔ Family Shared. This is Synology's pattern and it
  maps exactly onto our `spaces` model.
- **Backup status banner** pinned above the grid — `Photo Backup Complete` with a
  disclosure chevron into a detail screen. Live state during a run
  (`Backing up 1,204 of 8,331`), and it is where per-item failures and retries
  surface. Synology's vanishes and offers no error detail; ours must not.
- **Section headers carry date + place** — `Jul 18 · Culpeper County, Virginia`.
  Served by the `place` field on day buckets, so no extra request. Since
  October 2026 it names every area the bucket's photos came from, not only the
  commonest: places within about 15 miles merge under the one with the most
  photos, and farther ones are listed, as in `Sep 26 · Reston and Richmond` or
  `Reston, Richmond and 1 more`. A day lists them in the order it visited them,
  and a month or year leads with where most of it was spent (`HeaderPlaces`,
  `Scripts/smoke-day-places.sh`).
- **A day spent in more than one area is drawn area by area.** The manifest
  sends each area's full name and photo count (`TimelineBucket.areas`), so the
  grid lays the day out before it loads, and each photo of the day says which
  area it's in (`TimelineItem.area`). Every area after the first opens with a
  quieter place line, and each area's photos run in time order. That holds for
  one person's day trip and for two family members in two cities alike. A
  photo with no place joins the area of the same person's photo taken closest
  in time, and only if that person has none that day, the closest photo of
  anyone's. Swiping and autoplay follow the same order. Both fields are
  optional, so an older app shows the day in time order as it always did.
- **Year / Month / Day / Folders** segmented control. Backed by
  `timeline?zoom=`; each zoom is a different bucket granularity and grid density.
- **Grid overlays** — video duration with a play glyph (`12:08 ▶`), stack count
  badge (`9 ▤`) for bursts.
- **Tabs** — Photos, Albums, Sharing, More.

### Photo detail

Full-bleed image on black. Top bar carries back, **AirPlay/cast** (we ship a
tvOS app — casting a photo to the living room is a first-class use), and
overflow. Bottom action bar: Share, Favorite, Info, **Add to Family Shared**,
Delete. That fourth action is the one neither reference app has and it is the
whole point of this product.

Bursts render as a filmstrip above the action bar with a stack-count button,
matching Synology's stack browser.

### Video controls

On iPhone, iPad and Mac, the playback controls are one dark glass capsule above
the action bar. While idle it holds play/pause, a thin knobless track and mute.
Dragging the track grows the capsule and shows the elapsed time, with hundredths,
at the left and the total length at the right; the rest of the viewer chrome fades
while you scrub. The drag is relative, so touching down doesn't jump the playhead.
On iPhone and iPad, double-tapping either half of the video skips 10 seconds.

On Mac the same bar takes clicks and drags: click the track to jump, drag to scrub.
Space or K plays and pauses, J and L skip 10 seconds, the left and right arrows skip
5 seconds, comma and period step a frame, and M mutes. Those keys are ignored while
a text field is being edited, and ⌘← and ⌘→ still move between videos.

On tvOS the clip plays full screen in `AVPlayerViewController` (`TVPlayerView`), so
the Siri Remote works natively: click or Play/Pause, left and right to skip, swipe to
scrub, and Menu hides the transport and then leaves. The bottom action bar is hidden
for video, and its actions (Favorite, Info, Previous and Next — the photo or
clip on either side — and Add to Shared Space) appear as custom menu items in the transport bar.

That controller is on screen before its clip has a player, holding the poster, and
stays through each change of clip. With nothing on the page to take the remote, it
stayed with the tab bar behind: on a link a second and a half slower, one Back left
the app, five times out of five, and skipping did nothing.

An HDR clip's adjustable version has no size in standard range, so an Apple TV set to
an SDR picture can turn it down (AVFoundation error -11868); the original plays instead,
converted for the screen.

### Video on an Apple TV

Every app's sound there goes through one process of the system's (`audiomxd`), which
tvOS ends when it takes more than a few dozen megabytes. Every player the app has fails
in the same instant, and so does any new one for about three seconds (-11800, "The
operation could not be completed"). The television's own low-memory reports have it
ended for that on 2026-12-29, a minute after FrameStation was opened, and started again
earlier that day in the second three clips failed together. The NAS was answering both
times. The likely trigger is an iPhone's Spatial Audio track (`apac`), which the
television plays in preference to the stereo one recorded beside it, and it began the
day clips were first described to the sound system as movies. So, following how the
code behind Apple Photos treats its players:

- **Stereo, chosen before the clip goes in a player** (`TVItemSound.chooseStereo`). Only
  on the television, and only of the original: the ladder is stereo already. Spatial
  Audio still plays on the other devices.
- **Sound for the clip on screen only.** One getting ready has its sound tracks off.
- **Two clips at most, the one on screen and the next.** Leaving a clip closes it, and
  leaving the app closes both; coming back opens the one on screen again where it was,
  paused. Paused instead of closed, they kept some 150 MB behind other apps. The players
  themselves are emptied and used again (`TVPlayers`).
- **Plain playback, not a movie's** (`.playback`, `.default`). A clip takes the sound when
  it plays, keeps it from one clip to the next, and the viewer gives it back as it closes
  (`giveBackSound`), so music it stopped is told it can carry on.
- **If the sound system goes down anyway**, that is nobody's fault but its own
  (`TelevisionSound.wentDown`): the clip waits three seconds and carries on from the same
  moment, up to three times, without spending the tries kept for a bad link.

No simulator has that process, so none of this can be proved on one: only that the
Spatial Audio track is never switched on, that nothing is held, and that a clip comes
back from the same error.

### Information panel

Modeled on Apple Photos, which is far richer than Synology's (theirs shows no
camera, no lens, no exposure, and no map at all). Top to bottom:

| Block | Source | Notes |
|---|---|---|
| Face bubbles over image | *deferred* | Leave the slot so adding faces later isn't a redesign |
| Caption | `space_assets.description` | Inline "Add a Caption", not a modal |
| Look Up / Live Text | *not built* | VisionKit `ImageAnalysisInteraction`: on-device, public API, zero server work — near-free parity with a marquee Apple feature |
| Date · time + filename | `assets.captured_at` + tz offset | `Saturday • Jul 4, 2026 • 3:55 PM`, editable |
| **Added by** | `space_assets.uploaded_by_user_id`, `uploaded_at` | **Shared spaces only.** Avatar + name + relative time |
| Camera card | `assets` EXIF columns | See below |
| Map card | `assets.lat/lon/place_name` | MapKit snapshot, photo as the annotation pin, place name |
| Storage status | `space_assets.on_device` | Backed up / Archived / Pending, plus the `browse/` path |

The camera card, rendered from columns we already store:

```
Apple iPhone 16 Pro Max                          JPEG
Main Camera — 24 mm ƒ1.78
24 MP • 4284 × 5712 • 6.2 MB                 STANDARD
ISO 64  |  24 mm  |  0 ev  |  ƒ1.78  |  1/268 s
```

The **Added by** row is the requirement that motivated this whole project and
neither reference app has it. In Personal Space it is suppressed; in Family
Shared it sits directly under the date block, above the camera card, because in
a shared library "who put this here" outranks "what lens shot it."

### Settings

Adopted from Synology, with the gaps filled:

| Setting | Notes |
|---|---|
| Backup enable | Master toggle |
| Backup destination | Which space. Synology hardcodes Personal; we allow Family Shared |
| Wi-Fi only | Adopt |
| Back up videos | Synology's "Photos Only" inverted — no double negative |
| **Charging only** | Missing from Synology. Matters at 800 GB |
| Favorites sync | Two-way with Apple Photos via `PHAsset.isFavorite`; last-write-wins by timestamp |
| Sort order | Ascending/descending by date taken |
| Show dates and locations | Overlay toggle for full-screen browsing |
| Playback quality ✅ | Auto / Quality first / Speed first, Synology's words. Auto plays the original at home and the stream ladder away, or at home on Wi-Fi that can't keep up; Speed first holds the ladder to 720p. The slideshow follows it too |
| **Auto Play Next Video** ✅ | When a clip ends, continue to the next video, into the next day too, so a trip plays through (`daysThroughNextVideo`; since 12-28, before that it stopped at the end of the day). Replaced a "Play All Videos" slideshow mode — watching a day's clips isn't a mode you pick up front, it's what you want after tapping the first one |
| Cache management ✅ | Size readout, cap (250 MB / 500 MB / 1 GB / 2 GB, default 500), clear. Backs the bounded LRU disk cache. No "unlimited" option: that is the bug it exists to close, not a preference |
| Deletion settings | See below — **two axes, not one** |

**Removed on December 26, 2026: what was only there for the App Store.** The app
is for the family through TestFlight, so Blocked People, Report, Block, Delete
Account and the Terms of Use line are gone, along with their server routes and
capabilities. Migration 0046 tells every device about photos an old report or
block had hidden. The tables stay, unused, and a "Former member" keeps their
photos in the shared libraries.

**Not adopting: "Play Content Over HTTP."** Synology offers it as a workaround
for self-signed certificates, but it is a security downgrade dressed as a
convenience toggle. We have a real Let's Encrypt certificate through the DSM
reverse proxy, and ReelStation's existing fingerprint-pinning trust flow is a
strictly better fallback.

### Viewer gestures follow Photos, not a video feed

Horizontal swipe pages between items, in order, video to photo to video. That
gesture is not to be repurposed.

Skipping to the next clip is a **button** in the viewer chrome, not a gesture.
An earlier pass had swipe-up for the next video and swipe-down for the previous,
which is the Reels convention dressed up as an obvious one. Photos spends up on
the info panel and down on dismissing; claiming both to buy one invented gesture
is a bad trade, and neither is ours to take.

Two things had to be fixed for that split to hold, and one of them was my own
testing. The zoom navigation transition installs an interactive dismiss that
took a rightward drag before the pager's scroll view saw it — the data source
was never asked for the previous page and the swipe popped the viewer back to
the grid. Making the dismiss recognizers wait for the pager's pan
(`claimHorizontalDrags`) settles that: a horizontal drag is one the pan
recognizes, so it pages; a vertical one it fails, so the dismiss runs.

`updateUIViewController` also must not touch the pager mid-drag. During an
interactive transition `viewControllers.first` already reports the *incoming*
page, so a SwiftUI update — and a playing video causes plenty — would decide the
pager was in the wrong place and call `setViewControllers` back to the start of
the swipe, canceling it a frame before it committed. Hence `isTransitioning`.

**Only one video plays at a time**, and that is enforced by `VideoPreloader.playOnly`
rather than by the player view disappearing. The pages near the one on screen are
kept, so a page scrolling away does not reliably tear its player down — a clip
left running off-screen keeps its audio going and plays itself to the end, so
returning to it lands on a black frame at `-0:00`. On an Apple TV it closes the
others instead of pausing them (see "Video on an Apple TV").

**A closed viewer closes its videos.** `AVPlayer` keeps itself alive until its
time observer is removed, and a notification block that names its item keeps the
item. Nothing removed either when the viewer closed, so every clip watched stayed
open until the app was quit, and coming back to the app made the NAS answer for
all of them at once: 46 on 2026-12-29. `PlayerClock` and `Watch` end with the
model that holds them. The pager keeps two pages each side of the one on screen
and lets the rest go.

### Deletion has two independent axes

Synology's single "Deletion Settings" screen conflates them:

- **Axis A — user deletes in Apple Photos.** *Decided:* the NAS copy is kept.
- **Axis B — user deletes inside our app.** *Decided (2026-08-10):* NAS only.
  Nothing this app does removes a file from someone's phone.

### Where a removed file goes

*Revised 2026-09-01.* Deleting is now **one column write** — `deleted_at` — and
two background passes read it:

1. **The browse-tree reconciler** withdraws the copy from every member's home on
   its next sweep. That is what makes the photograph deleted as far as File
   Station is concerned, and it is the same stale pass that handles somebody
   leaving a shared space.
2. **`RetentionWorker`** purges the blob and its derivatives at
   `Retention.days` (29), hourly, and only once **no other placement still
   wants those bytes**. The same pass then removes what was seen in files
   people no longer hold: by their devices (see "Curated albums"), and by the
   NAS's analyzer, faces and the names given them included, whether or not
   the analyzer is running.

That last clause is load-bearing. `assets.sha256` is **not unique** — sharing a
photograph makes a second asset row over the same blob — so a purge that
unlinked on expiry alone would blank the photograph everywhere else it still
legitimately lives.

The same hourly pass sweeps abandoned uploads: an unfinished upload untouched
for 14 days goes with its staging folder, and so does any folder in `incoming/`
that no unfinished upload owns and nothing has written to for 2 days.

**What this replaced, and why.** Deleting used to call
`AssetController.moveToRecycleBin`, moving the file into `#recycle` beside
itself at the moment you pressed delete. Three things were wrong with it:

- Nothing ever aged anything out. Recently Deleted was a room with no exit.
- It moved the **blob**, so bytes other copies depended on went into a bin.
- It left the copies in people's homes untouched, so a "deleted" photograph was
  still sitting in File Station for every member.

The section this replaces warned that `#recycle` is DSM's own folder name and
DSM empties it on a schedule the app knows nothing about — *"a hazard for a
30-day promise… retention must not depend on a DSM setting nobody remembers."*
That was right, and it is why the bytes now stay in the blob store, where only
FrameStation touches them, and why the 29 days is a number the app can keep.
`recycled_path` remains on the table as a record of where the old path put
files; nothing reads it.

Day 29 is **deletion, not a hand-off to DSM's bin** — decided deliberately. The
container is mounted at `/volume1/docker/framestation`, one level *below* the
share root, so `/volume1/docker/#recycle` is not reachable from inside it. The
29 days is the safety net; DSM snapshots are the backstop behind it.

**Every library has Recently Deleted,** shared ones included. They were once
left to File Station, but removing a shared photograph withdraws every member's
copy straight past DSM's recycle bin, so that left shared deletions with no way
back. Any contributor may put a photograph back, whoever removed it, since that
loses nothing. Deleting one permanently takes what removing it took: having
added it, or owning the library (`SpacePermissions.mayRemove`).

**The app shows them as one folder.** The server answers for one library at a
time; the app asks for yours, every shared library you can add to and every
album shared with people, and puts the answers together
(`RecentlyDeletedFolder`), with the All Photos badge on what's shared. Each item
is recovered to, or deleted from, the library it was in, by that library's
rules. An album shared with people holds copies of its own, so a photo deleted
from one is still in the library it came from, and only the album's copy waits
out the 29 days.

A Live Photo is removed, restored and purged as one thing — the video half goes
with its still (migration 0025 caught up the ones deleted before it did). So is
anything an import stacked under a photo (`stacked_under`, migration 0034): the
JPEG exports and Instagram copies Synology Photos showed as part of the same
item, which no grid shows on their own (`ImportGrouping`).

---

## 10. Deployment

`docker-compose.yml` in Container Manager: `framestation` (Swift/Vapor) +
`postgres:16` + `analyzer` (Python and ONNX Runtime, no network, reached only
over a Unix socket; see [NAS-ANALYSIS.md](NAS-ANALYSIS.md)). The service binds
to `127.0.0.1:8080` only.

The server is built for **linux/amd64** (the DS920+ is x86-64) via a multi-stage
Dockerfile, from an arm64 Mac. Buildx handles the cross-compile; expect the
Swift build stage to be slow under emulation, so build on the NAS itself or
enable a native amd64 builder.

Expose it through **DSM's reverse proxy** (Control Panel → Login Portal →
Advanced → Reverse Proxy): source `yourhost.synology.me:8443` → destination
`localhost:8080`, with the **existing Let's Encrypt certificate** assigned. One
additional router port forward, no new cert, no self-signed trust prompt.
Keep DSM auto-block and the firewall on.

Secrets (Postgres password, APNs `.p8`, key id, team id) live in a gitignored
`.env` beside the compose file, never in the repo.

### TLS: one hostname, valid everywhere

**There is no plain-HTTP path in this app**, on LAN or remote. That is a harder
line than ReelStation draws — `NASCredentials.streamOverHTTP` defaults to `true`
and sends LAN media bytes over port 5000 in the clear, because VLCKit and
AVPlayer use their own TLS stacks, never see `CertificateTrustDelegate`, and
reject DSM's self-signed certificate. That is the same workaround as Synology's
"Play Content Over HTTP" toggle, for the same reason.

FrameStation avoids it structurally: traffic terminates at the DSM reverse proxy
on a real Let's Encrypt certificate, which AVPlayer accepts natively.

This is not optional polish. **Background `URLSession` uploads run
out-of-process in `nsurlsessiond`**, where custom server-trust overrides are
unreliable — the app may not even be running to answer the challenge. A
self-signed certificate would make the backup engine fail intermittently and
opaquely. A publicly-valid certificate is a hard requirement for M5.

**Use split-horizon DNS so the same hostname works at home.** A LAN connection
to `nas.local` or a bare IP will not match a certificate issued for
`yourhost.synology.me`. Resolve that public hostname to the NAS's LAN IP from
inside the house — via DSM's DNS Server package or a router DNS override — so
clients use one hostname everywhere: valid TLS, full LAN speed at home, no NAT
hairpin, no second certificate.

NAT loopback is the fallback if split-horizon isn't available, but many consumer
routers don't support it and it caps throughput by bouncing traffic through the
router. ReelStation already hit this: a `.synology.me` login broke previews and
playback at home while API calls worked.

ReelStation's `CertificateTrustDelegate` and `CertificateTrustStore` were to come
over as a foreground fallback for a misconfigured or expired certificate. They
never did: nothing in the app accepts a certificate the system doesn't trust.

---

## 11. Milestones

Ordered so the library is populated **before** the mobile backup engine exists —
the phones then only ever push the delta. Building backup first would mean weeks
of watching progress bars before anything is evaluable.

| # | Milestone | Outcome |
|---|---|---|
| **M0** ✅ | Container skeleton | Postgres + Vapor + invite/token auth + health check. Schema, migration runner, and `/health`, `/v1/auth/redeem`, `/v1/me`, `/v1/devices/push-token` built and verified against a live Postgres 16. Remaining: deploy to the NAS behind the reverse proxy. |
| **M1a** ✅ | Upload protocol | Content-addressed blob store, hash-first idempotent probe, resumable 16 MB chunking, hash-verified commit, dedup, browse-tree hardlinks, advisory-locked `change_log`, activity rollup. 33 end-to-end assertions green. |
| **M1b** ✅ | Media pipeline | EXIF (exiftool), video probe + poster frames (ffmpeg/ffprobe), thumbnails (libvips), ThumbHash, resumable derivation queue, thumb/preview/original serving. 33 end-to-end assertions green. **Offline reverse geocode deferred** — `place_name` is still null. |
| **M2** ✅ | Import existing library | `import` CLI: resumable walk, `@eaDir`/`#recycle` exclusion, batched exiftool, Live Photo pairing, dedup, reflink (default), copy or hardlink placement. Since October 2026 it keeps original filenames, skips what the destination already holds (removals included), and gives every library its own row over shared bytes. `Scripts/smoke-m2.sh`: 44 assertions, on its own database and server. |
| **M3** 🟡 | Timeline | **Server done** — manifest at year/month/day zoom, per-bucket items, delta sync, asset detail with camera card + attribution. 34 assertions green. **Client** — sectioned grid with ThumbHash placeholders, two-tier thumbnail cache, Keychain credentials, space switcher, full-screen viewer, and the Information panel (camera card, MapKit location, per-user favorites, Added-by attribution). Offline reverse geocoding via a bundled GeoNames dataset. **Remaining:** `UICollectionView` swap for 100k scale. |
| **M4** ✅ | Spaces | Create shared spaces, household directory, owner-gated membership and rename, "Add to Family Shared" from the viewer, per-member contribution counts. 34 assertions green. |
| **M5** 🟡 | iOS backup engine | **Foreground pass done** — Photos authorisation (including an explicit limited-access warning), full library scan, durable SwiftData queue that survives termination, export → streamed SHA-256 → probe → chunked send → commit, dedup via content hash, retry cap, settings screen and grid status banner. Verified in the simulator: 11 library items → 10 blobs (a duplicate linked rather than re-sent), EXIF/GPS/place names/ThumbHashes/attribution all intact. **Background transfers done** — every chunk goes through a background `URLSession`, and a `BGProcessingTask` wakes the app to keep going. **Remaining:** `PHPersistentChangeToken` incremental rescan, Live Photo pairing, and server-side reflink placement into `/volume1/homes/<user>/…` (needs the container running as root). |
| **M5b** ✅ | DSM login | Server-side credential exchange against `SYNO.API.Auth`, account + personal space created on first sign-in, `dsm_uid` recorded for home-directory placement. Invite flow retained as fallback. |
| **M5c** ✅ | Picker + share | Multi-select grid of recent library items with numbered badges and video durations, uploading straight into the current space. Shares the M5 upload path (`AssetUploader`) rather than duplicating it, so both routes commit identical metadata. Verified end to end: 3 items into Family Shared with attribution, place names, and the timeline refreshing behind the sheet. |
| **M7** ✅ | Video playback | Direct play of the stored file over HTTP Range — no transcode, so a J4125 serves 4K without breaking a sweat. Signed short-lived playback URLs (HMAC-SHA256), because AVPlayer fetches media outside our URLSession and an AirPlay receiver fetches it from another device entirely. `Accept-Ranges` now advertised. AVKit `VideoPlayer` on all three platforms, autoplaying like Photos. 26 assertions. |
| **M8** ✅ | Fast scroller | Scrubber down the trailing edge: a resting indicator that follows scroll position, and a drag that jumps the grid with a `MMM yyyy` pill beside the thumb. Bucket mapping is weighted by item count, not bucket index. Excluded on tvOS, which has no `DragGesture`; since December 2026 it has a list of years and months for the remote (`TVTimelineBrowser`). |
| **M6** 🟡 | Push | **Built and verified without Apple credentials.** Token registration on the device row, ES256 JWT signing via swift-crypto (no new dependency), a sweeper that closes idle `activity_sessions` and sends one summary per burst, uploader excluded, personal spaces silent, dead tokens dropped on 410. Notification delivery, copy, and tap-to-open-space verified in the simulator with `simctl push`. 28 assertions green. **Remaining:** a real `.p8` key and an actual APNs round-trip, which needs an Apple Developer account and a physical device. |
| **M6b** ✅ | Activity inbox | Bell in the top-left with an unread badge, recent shared-space contributions with relative times, tap-to-open the space, and Clear All. Reads the same `activity_sessions` rows the sweeper closes, so the inbox works even when push is unconfigured or declined. Per-user read watermark on `users.activity_read_at`. 15 further assertions. |
| **M9** ✅ | Bad connections | `TransferFailure` classifies every failure as unreachable / authentication / the item's own fault, and only the last spends one of an item's three retries — losing the network used to burn the whole queue's budget in seconds and park it behind a Retry button. `ConnectionMonitor` turns that into a banner separating "you're offline" from "your NAS isn't answering", clears itself once `/health` returns, and resumes the queue. Reporting hangs off `FrameStationClient` so browsing counts too. 10 unit tests; verified in the simulator across kill, banner, auto-clear, and drain. |
| **M10** ✅ | Offline | Timeline manifest and loaded buckets persist to Application Support, and the last `/v1/me` is remembered so a valid token no longer needs a round trip to render — launching out of range used to show a **sign-in form**. Image cache is finally bounded: a real LRU with a 250 MB/500 MB/1 GB/2 GB cap, plus the Cache Management screen. A 401 clears all three. |
| **M11** ✅ | Search: place | `/places` and `/search`, the search screen, and the magnifier left of `+`. Verified against real geocoded coordinates — typing "California" matched two different place names. |
| **M12** ✅ | Video continuation | "Play All Videos" removed in favour of an Auto Play setting. **Auto-advance works**: a finished clip rolls into the next one from the same day and plays. The cause of the old failure was `TabView(.page)` — it builds pages lazily and silently ignores a programmatic selection to a page it has not built, so the destination never existed. Replaced with a `UIPageViewController` representable, which also gives the preload hook. Next videos are prepared while the current one plays (`VideoPreloader`), so arriving costs no round trip. Skip-to-next is a button in the viewer chrome; macOS and tvOS get Previous/Next. Horizontal paging works both ways, video to photo to video, verified on device. |
| **M13** ✅ | Recently Deleted | Every library — see §9a. 29-day window owned by `RetentionWorker`, per-tile countdown, Select with Recover All / Delete All, restore via the reconciler |
| **M14** ✅ | macOS / iPadOS / tvOS | Shared package. The Mac does everything but Photos backup; the Apple TV is view-only |
| — | ~~Free Up Space~~ | **Dropped** 2026-08-10, was M7. See §8 |

---

## 12. Deferred

- ~~Face recognition and grouping~~ is under way since 2026-11-05. The NAS
  analyzes faces, scenes and video keyframes in shadow mode, and People is
  built: grouping, naming, "Is this Emma?", relationships, who's in each
  photo and correcting it, albums named for the people in them ("Rivera
  Thanksgiving 2023"), and a switch that turns it all off. See [NAS-ANALYSIS.md](NAS-ANALYSIS.md).
- Semantic/object search. The NAS's scene embeddings would make
  natural-language search possible; nothing uses them for that yet.
- Tag search — blocked on the importer keeping IPTC keywords, see §9.
- Memories / on-this-day.
- Sharing outside the household (public links).
- Pinning ("keep this album on my device"). The timeline snapshot and the
  image cache already make a library browsable offline; pinning is the
  stronger promise that a *specific* set is guaranteed there.
- Web client.
- End-to-end encryption — would eliminate server-side thumbnails and search.
- **Free Up Space — dropped**, not deferred. See §8.

Albums, tags and ratings were on this list and are now built.
