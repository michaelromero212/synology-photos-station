# NAS analysis and faces: design and security

**Status:** shadow mode, running on the NAS since 2026-11-05. The NAS analyzes
and the server stores the results. Since phase 2 (§7), what the scenes mean can
be judged on the phone, photo by photo and as a preview of the whole Albums
page. Since phase 3, the people it finds are on the Albums page, to name and
correct. Nothing else changes for anyone until they switch it on. Since
2026-12-31 it can also read screenshots, for the Social Media album (§10).

This is the "separate explicit product/security design" that
[CURATED-ALBUMS-SPEC.md](CURATED-ALBUMS-SPEC.md) §36 requires before anything
identifies a person. It covers the analyzer, what is stored, and the rules for
face data.

The decisions behind it, from 2026-11-05:
- **Faces are in.** The user names people, the system learns who they are over
  time, and albums are renamed or created around them.
- **Photos and videos both.**
- **Identical on every device:** iPhone, iPad, Mac and Apple TV.
- **Low maintenance.**
- **Nothing on the Albums page breaks.**

The deciding half stays exactly as it is: `CurationVocabulary`, kept albums,
Over the Years and the featured row. What changes is what does the looking.

---

## 1. Why the NAS looks, not the phones

- **Faces need pixels.** The phones analyze the 512-pixel thumbnail, where a
  face in a group photo can be a couple dozen pixels across. Measured on the
  family library: looking at 640 pixels instead of 1,280 misses about one face
  in seven.
- **Videos need the file**, and the NAS already has every original on its own
  disks. Doing this on phones would mean downloading the library to them.
- **Apple offers apps no face identity API.** Vision in the iOS 27.2 SDK finds
  faces but can't say whose they are, and PhotoKit doesn't expose Photos'
  People.
- **One analyzer means one answer.** The NAS reads each file once, so every
  device draws the same page by construction, and the Mac and Apple TV never
  need an analyzer of their own.

## 2. Measured on the DS920+

Measured on 2026-11-05. The sample was 80 photos and 8 videos from one person's
own folders. The run used two threads at nice 10, while the stream-ladder
rebuild held about two cores at nice 17.

| Per photo, 2 threads | Time |
|---|---|
| Open and shrink to 1,280 px | 0.28 s |
| Find faces (YuNet, 1,280 px) | 0.23 s |
| Recognize faces (SFace, 0.09 s each, 2.3 per photo) | 0.21 s |
| Read the scene (SigLIP 2 B/32) | 0.69 s |
| **Total** | **about 1.4 s** |

- **A video takes about 13 s:** 12 keyframes at about 0.18 s each to decode,
  plus the per-frame work.
- **The first pass over all 69,241 files** (8,250 of them videos) takes about
  53 hours on one 2-thread lane. That's about 2.2 days, more than half of it
  videos.
- **New uploads:** 100 photos take about 2.5 minutes, and a one-minute 4K clip
  about 16 s.
- **Four threads ran slower than two** on the busy NAS. The analyzer uses two.
- **Same answer every time:** bit-for-bit identical across repeated runs and
  across 1, 2 and 4 threads, for every model.
- **Memory:** about 0.76 GB for the scene model's session (the weights plus a
  prepacked copy), and under 0.1 GB for the face models.
- **Not tried:** the J4125's graphics chip and its hardware video decoder. Both
  need root access to `/dev/dri`, and at these speeds neither is needed.

## 3. Models

| Role | Model | License | Pinned source | SHA-256 |
|---|---|---|---|---|
| Scene | SigLIP 2 base, patch 32, 256 px, vision tower | Apache 2.0 | `onnx-community/siglip2-base-patch32-256-ONNX` @ `7efccb86`, `onnx/vision_model.onnx` | `0ddb7507…cdcc9719` |
| Find faces | YuNet 2023mar | MIT | `opencv/face_detection_yunet` @ `3cc26e7f` | `8f2383e4…ed2552fa4` |
| Recognize faces | SFace 2021dec | Apache 2.0 | `opencv/face_recognition_sface` @ `3d708243` | `0ba9fbfa…87c34e79` |
| Find lines of text | PP-OCRv5 mobile, detector | Apache 2.0 | `PaddlePaddle/PP-OCRv5_mobile_det_onnx` @ `e6f4fa85` | `a4319856…f597b6e61d` |
| Read a line | PP-OCRv5 mobile, English, and its alphabet | Apache 2.0 | `PaddlePaddle/en_PP-OCRv5_mobile_rec_onnx` @ `3fafbc3b` | `b5f833df…8eabc557f`, `27e91d05…8b441067` |

The full hashes are in `Analyzer/models.json`.

- **Where the SigLIP 2 file comes from:** it's Hugging Face's own ONNX
  conversion of Google's checkpoint. It was checked against an export made
  here from Google's original weights (`google/siglip2-base-patch32-256` @
  `94dffa8c`, safetensors). On 12 synthetic inputs the worst cosine was
  1.00000000 and the worst difference 6.7e-6.
- **Integrity:** every file is checked against its SHA-256 when the image is
  built and again each time the analyzer starts. It refuses to run with
  anything else.
- **Accuracy claims:** SFace's 99.4% is on LFW, adult celebrity faces. That
  says little about young children or siblings. Those are judged on the
  family's own photos, in shadow mode.

Not used:
- **InsightFace's models:** their license is non-commercial research only.
- **Apple's MobileCLIP2 weights:** a research license.
- **OpenAI's CLIP:** SigLIP 2 is newer, Apache-licensed, and scores each label
  on its own yes/no scale. That fits how `CurationVocabulary`'s thresholds
  work.
- **The int8 versions:** they moved SigLIP's answers to a cosine of 0.74 from
  the full model's, and the int8 face models ran four to five times slower on a
  CPU without VNNI.
- **SigLIP 2 B/16:** about 3x slower here, so the first pass would take 4.6
  days. Because names attach to faces rather than to the scene model, moving to
  it later re-runs only the scene pass.

## 4. The analyzer

It has its own image (`ghcr.io/michaelromero212/framestation-analyzer`) and
its own container. It runs Python 3.12 with ONNX Runtime, OpenCV, PyAV, and
Pillow with pillow-heif. Every Python package is installed from a lock file,
checked by hash.

**Confinement:**
- **No network at all** (`network_mode: none`). It can't reach the internet,
  the LAN, the database, DSM or the server's port.
- **One way in:** a Unix socket in a Docker volume that only it and the server
  mount. The server asks "analyze this file" and the analyzer answers with
  numbers. Asked to read a screenshot, it answers with the lines of text (§10).
  It handles one request at a time.
- **Reads originals, never writes them.** The homes, the shared media folder
  and the blob store are each mounted read-only. A request names a path; the
  analyzer resolves it, symlinks included, and refuses anything that isn't a
  regular file under one of those roots.
- **Root, with only what it needs.** It runs as root, because DSM's home
  folders are private to each person, but with every capability dropped except
  the two that pass file permissions (`DAC_READ_SEARCH`, `DAC_OVERRIDE`). With
  every mount and the root filesystem read-only, that comes to reading. On top
  of that: `no-new-privileges`, a
  read-only root filesystem, a small tmpfs, a 2 GB memory cap, two threads,
  and nice 19, so the app, thumbnails and the stream ladder all come first.
- **Writes nothing.** Photos and frames are decoded in memory.
- **No telemetry.** ONNX Runtime ships Microsoft's telemetry, on by default:
  process, device and model details sent to
  `mobile.events.data.microsoft.com`. The analyzer switches it off before
  ONNX Runtime loads (`ORT_DISABLE_TELEMETRY`). The self-test fails if it
  keeps anything, and CI checks the container's log for it. On the NAS the
  container has no network to send on anyway. Found 2026-11-05 on the first
  deploy, from a line in the analyzer's log. The test runs before that fix, on
  the Mac and on the NAS host, had network, so they may have sent those
  details. Never photos or results: ONNX Runtime only ever sees tensors.
- **Fails closed.** If it crashes or is stopped, the server keeps serving, logs
  once that the analyzer is unreachable, and tries again with backoff.

**What it does:**
- **Photos:** decodes HEIC (iOS 18 HDR gain-map HEICs included), JPEG, PNG,
  TIFF, WebP and MPO, applies orientation, and shrinks the long side to 1,280.
  Faces: YuNet at 1,280 px, then SFace on each face, aligned to its five
  landmarks. Scene: the whole photo squashed to 256 × 256, which is how SigLIP
  was trained.
- **Videos:** keyframes only, about one every 5 seconds and at most 12 per
  clip, spread across longer clips, with the video's rotation applied. Each
  frame gets the same face and scene treatment. Decoding every frame of a 4K60
  clip runs at about 4 s per second of video on this CPU; a keyframe takes
  0.18 s.
- **What comes back, per frame:** a 768-number scene embedding. **Per face:**
  the box and five landmarks as fractions of the frame, the detector's score,
  the face's size in pixels, a sharpness measure, and a 128-number embedding.
- **Deterministic:** fixed model files, a fixed order, no randomness and a
  fixed thread count.

## 5. What the server stores

- **`nas_analysis`:** one row per person and file (`user_id`, `sha256`), like
  `media_observations`. It holds:
  - the analyzer version and model ids;
  - a status (done, failed or skipped), plus an error code that is never a path
    or anything about the contents;
  - the frame count, the scene embeddings as float32, the face count, and how
    long the analysis took.
- **`nas_faces`:** one row per face. It holds the frame, the time in the video,
  the box, landmarks, score, size and sharpness, and the embedding, sealed
  (§6).
- **`nas_observations`:** what the scenes mean, in the phones' words. It has
  the same columns as `media_observations`, so the page and search can read
  either. Derived, and made again when the concepts, the calibration or the
  vocabulary change. **`nas_calibration`:** a threshold per label, with the
  overlap it was measured on. See §7, phase 2.
- **`nas_social`** and **`users.nas_screenshots`** (0049): which of a person's
  screenshots are social posts, and whether the NAS reads them (§10).
- **`users.self_checks`:** how each rule that works by itself does in this
  person's library, by rule: on, held to more, or off, with how many days or
  faces were asked about and how many were wrong. Never which.
- **`learned_names`** (0051): days, and the owner's own words for days like
  them (`CURATED-ALBUMS.md` §15).
- **`users.nas_analysis`:** `off`, `shadow` or `on`, off by default.
  - `shadow` analyzes and stores, and changes nothing anyone sees.
  - `on` is for when results start feeding the Albums page.
- **The server is the only writer.** It hands the analyzer one file at a time,
  from every library the person is in: their own first, then the shared
  libraries and shared albums, newest first. A file another member has already
  analyzed at the same analyzer version and models is copied, not read again.
  The scene is copied as is, and each face template is opened in memory and
  sealed again under the new person's key. Only where the copy lacks templates
  the person needs (the other member has People off) is the file read again.
  A file waits until its thumbnails are made, and the video half of a Live
  Photo is skipped like everywhere else. A file that fails is tried three
  times, six hours apart.
  A file the analyzer stops on three times in a row is set aside
  (`analyzer-stopped`), so a crash can't hold up the rest of the library.
- **Keyed by the file's hash**, which the server reads from the asset row. The
  hash survives `rebuild`, and a client never supplies one.

## 6. Face data is biometric

The rules:

1. **It never leaves the NAS.** No endpoint returns a face embedding, now or
   later. Apps receive names, counts, which photos, and pictures of faces
   cropped from photos the person can see: their own library, or a shared
   library or shared album they're in.
2. **Sealed at rest.** Every embedding is encrypted with AES-GCM under a key in
   `secrets/` (root-only, like the push key) and bound to its own row. A
   database dump, or a copy of `pgdata`, doesn't carry usable face templates.
   Losing the key loses nothing that can't be recomputed: the analyzer runs
   again.
3. **Per person.** A person's faces come from every library they're in, and
   are compared only with their own people. Faces from the family's photos only
   join people they named (or marked "This is me"); they never start a person.
   Nothing compares two people's faces, and nothing answers "who is this?"
   about an image from outside the NAS.
4. **Never logged.** Logs carry counts, timings and a hash prefix: never a box,
   a landmark, an embedding, a name or a path.
5. **Gone when the person says so.** "Delete AI data" deletes it along with the
   device labels, and so does deleting the account. A photo deleted for good
   takes its faces, and the names given to them, with it within the hour,
   whether or not the analyzer is running. Retention follows every library the
   person belongs to: a file's analysis stays while any of them holds it, and
   goes when the file is deleted for good or the person leaves the shared
   library. Turning curation off stops analysis.
6. **Names, in the People phase, belong to the person who gave them.** One
   person's "Mom" is someone else's "Grandma".
   - A name attaches to a face in a photo (the file and the box), not to the
     model's numbers, so a model upgrade keeps it.
   - Two people the user named are never merged automatically.
7. **Consent before analysis.** It started with one library, the NAS owner's,
   switched on from the command line, and no one else's was read until the
   People switch was in the apps (build 22). Since then it's on by default,
   like holidays.
   - **Everyone gets it (decided 2026-12-30).** Whatever one person's app does,
     the rest of the family's does too. Each library is still started from the
     command line, one at a time (§8). Someone's switch shows in the app only
     once theirs has been, so they're told first what it does and where to
     turn it off.
   - **People off** forgets who anyone is: the person's people, names and
     relationships are deleted, and so is every face template, whose event
     each album was, how matching by age did, and the names learned for days
     (which are worked out again without who's in them). Each face
     keeps only its box, which is how many people a photo has, not who.
     Nothing analyzed while it's off keeps a template.
   - **People on** again has the NAS read the library for faces once more,
     newest first.
   - **Family photos, scanned for everyone (decided 2026-12-16).** A family
     member's photos in a shared library are scanned for faces for every other
     member in it, even when the person who shared them has People off. People
     off covers your own People page and the faces in your own library. The
     app's People setting says: "Turn off People and your NAS stops recognizing
     faces for you. Faces in photos you add to a shared library can still be
     recognized for the others in it."

**What this raises.** The `/volume1/docker` share gives Everyone read access
(found 2026-10-23). `pgdata`, `.env` and `secrets/` are private, but database
dumps saved beside them are not. Sealing keeps future dumps from carrying
usable templates. Removing Everyone from that share should still happen before
faces are used for anything.

**Threat model:**
- **A photo crafted to exploit a decoder:** whatever runs, runs in the
  analyzer. That process has no network, no writable files outside a tmpfs and
  no capabilities beyond reading. The server checks the shape and size of
  every answer before storing it.
- **A family member with a DSM account:** they can't read `pgdata` or
  `secrets/`. Once the share is fixed, they can't read dumps either.
- **The server itself, compromised:** it already holds every photograph.
  Sealing protects copies of the data, not the running server.
- **Someone using the app:** no endpoint exposes faces. People endpoints act
  only on the caller's own people and faces, for photos in libraries they
  belong to.

## 7. Rollout

1. **Shadow (now).** The analyzer runs and the server stores; the page doesn't
   change. One library first, then everyone's (§6, rule 7).
   `FrameStationServer analysis status` shows progress.
2. **Scenes into albums (built).** What a scene means is put in the phones'
   own words, so every rule, search word and suggestion works unchanged.
   - **Concepts.** `Analyzer/concepts.json` holds the 243 Vision labels the
     vocabulary and search use, each as a phrase SigLIP reads after "This is
     a photo of". `Analyzer/tools/make_concepts.py` runs SigLIP 2's text side
     on them once, on a Mac, into
     `Server/Sources/FrameStationServer/Resources/scene-concepts.json`. It
     uses the same pinned conversion as the vision tower, with Google's
     original `logit_scale` and `logit_bias`, read from the checkpoint by
     byte range. Before writing, it checks that its pieces give the full
     model's logits: the worst difference was 6e-6 over 36 pairs.
   - **Scores.** For each stored scene the server computes SigLIP's own
     logit per label (`scale × cos + bias`). A video counts as showing what
     its strongest keyframe shows. The labels then go through the same
     `CurationVocabulary` rules into `nas_observations`, which has the same
     columns as the phones' `media_observations`. `people_count` is the
     faces in the frame with the most, counting only faces of at least 24 px.
   - **Calibration.** The vocabulary's thresholds were written for Vision's
     confidences, and SigLIP's are on another scale.
     - Per label, the server finds the logit at which the NAS tags as many
       photos as Vision did, on photos both a phone and the NAS analyzed. That
       logit reads as 0.3. Vision decides how many; SigLIP decides which.
     - It's held between SigLIP probabilities of 0.0005 and 0.02. A label too
       rare to measure takes 0.002.
     - Those numbers are low because SigLIP 2's are: on the dev library's 105
       photos, the best probability per photo had a median of 0.002. At 0.002,
       half the photos had a label, 1.2 on average and 7 at most.
     - Calibration runs on the NAS once 300 photos overlap, and again as the
       overlap grows by a quarter, at most every 6 hours.
   - **Judging.**
     - The Information panel shows "Seen by your NAS" under "Detected on your
       device", for the person's own analysis only. It gives labels, tags and
       a count of people, never anything about faces.
     - Curated Albums settings show the NAS's progress and a **Preview Albums
       from Your NAS** switch (`users.nas_preview`). While it's on, the Albums
       page and search are built from the NAS's analysis alone, on every one of
       the person's devices, and nothing is saved or renamed (`CuratedAlbums
       .persists`). Off, the page is exactly as it was.
     - That page shows two bars, "Your NAS" and "Your iPhone and iPad", under
       a line that says "Still analyzing" or "Up to date"
       (`CurationProgress`). For one build (98) the NAS's was the only one,
       because a device reads only while the app is open or overnight while
       charging, and its bar looked stuck beside the NAS's. People missed it,
       so each bar now says what it's for and when it moves.
     - "Up to date" needs both bars full and nothing left behind them: the
       status also counts screenshots (§10) and what the NAS still has to read
       in the libraries and albums they share. A file the NAS gave up on
       counts as done, and one due to be read again doesn't. An older NAS
       doesn't send those counts, so the app never says "Up to date" for it.
     - Since 2026-12-31 search doesn't wait for the preview: a photo none of
       the person's devices has read, or that one came back blank on, is found
       by the NAS's words (`SearchReading`; ARCHITECTURE.md, "Search by what's
       in a photo").
     - Covers, highlights and featured photos keep Vision's aesthetic scores
       throughout.
   - **On.** `users.nas_analysis = 'on'` makes the NAS's analysis the page's
     source for good, saving as usual. No switch in the app sets it yet.
   - **Moments.** Since 2026-12-30, five phrases that aren't Vision's, which
     has no word for them: someone blowing out the candles, sitting behind the
     cake, opening birthday presents, a graduate in a cap and gown, a bride
     and groom (`CurationVocabulary.momentLabels`). They say whose day it was,
     not what the day was, and nobody searches for them. Adding words takes
     only the text side of the model: the tool checks that the ones already
     there come out as they were (exactly, for all 224), and the scenes
     already stored are scored again without reading a photo again. No phone
     says how many to expect, so they aren't calibrated;
     `analysis album-titles --compare` counts them on a real library.
   - **Occasions.** Since 2026-12-31, 15 phrases for whole occasions Vision
     has no word for: a recital, a baby shower, the first day of school
     (`CurationVocabulary.occasions`; the list is in `CURATED-ALBUMS.md` §13).
     Their bars were set on 8,190 public photos labeled by people (Open
     Images). Trick-or-treating was tried and left out: it was
     too weak on those photos. The same day added the 19 Vision labels
     that vocabularies 5 and 6 use and this list had missed (bowling, go-karts,
     docks, life jackets and others), so until then the NAS couldn't see
     those events.
   - **A new list is measured again.** An update that brings new words
     recalibrates once, on the photos both have read (`nas_calibration
     .concepts`). Before, a library both had finished never would.
   - **Tests.** `Scripts/smoke-nas-scoring.sh`: 34 checks, with a stand-in
     analyzer whose scene vectors are solved to match one concept each.
     Scaling a concept's own vector instead would match dozens of others,
     because the first 224 share a median cosine of 0.84.
3. **People (built).** Faces grouped per person, named by the person, and an
   occasional "Is this Emma?" (shipped 2026-11-05, build 21). Then, from
   2026-11-09:
   - **Who they are.** A relationship per person, in the word the owner picks:
     Partner, Child, Parent, Sibling, Grandparent, Grandchild, Aunt or Uncle,
     Niece or Nephew, Cousin, In-Law, Family, Friend, each in its usual words
     (Mom, Dad or Parent). And "This Is Me", for one person at most. Never
     guessed. Family and the owner come first on the People row.
   - **Who's in a photo.** The Information panel lists the people in a photo
     or video, left to right, and "Who Is This?" corrects a face: someone in
     People, someone new, or nobody ("Not Emma"). In a video, the NAS keeps
     a person's faces in every frame together, so they all move. Every
     answer is learned from: the face joins who the person is to the NAS,
     and is never put back with someone the owner said it isn't.
   - **No Together.** Two people often photographed together had their own
     row under People, as Photos keeps groups. The owner found it one section
     too many on a page that already had a lot going on (2026-11-09), so the
     page doesn't offer it. People's names go into the albums the page
     already has instead. The album of two still opens for an app drawing a
     page it saved before.
   - **Named for who it was** (the owner asked for it short and clever, never
     a list of names). As the owner names people, the albums the library
     made take them in. Nothing is guessed beyond the photos and what the
     owner said, and a name the owner gave an album is never touched.
     - A birthday party, a graduation, a wedding or a game that's plainly
       somebody's is named for them: "James's Birthday", "Emma's
       Graduation", "Sam & Alex's Wedding", "Jack's Soccer Game". The place
       moves to the line under it. Whose it was goes by the photos that show
       it (the next point), and only where nobody is in those by who the
       day's photos are of: in at least three and half of them, and twice as
       many as anyone else. Since 2026-12-31 so are a recital, a first day of
       school, a prom, a baptism, a First Communion, a quinceañera, a baby
       shower and a science fair.
     - **Whose day it was** (`WhoseDay.swift`, the owner's ask, 2026-12-30:
       "blowing out candles or sitting in front of the cake"). Being in a
       photo of the cake says someone was there. Being who the photo is *of*,
       alone in it or with a face taking up two and a half times as much of
       it as any other, says more, and more again with the candles lit
       (`CurationVocabulary.moments`). A child in nearly as many still wins
       over an adult. A party like it in two other years, within a week of
       the same date, says when someone's birthday is: that settles a party
       that isn't plain, and rules them out of one more than six weeks away.
       It stays "Birthday party" for twins, for a tie, for someone behind the
       cake the owner hasn't named, and for a friend's party, where more of
       the cake's photos are of a face the NAS doesn't know.
     - The owner's own birthday is named too, where a photo at the cake is of
       them ("Pat's Birthday", decided 2026-12-30; it was left as it was
       until then, since an owner beside the cake is mostly a parent leaning
       in). Never with an age.
     - A graduation is whoever the photos of the cap and gown are most of, by
       half as much again as anyone else. A wedding is the two people alone
       together in the photos of the dress, never two guests. A game is
       whoever is in half the photos that show it, never the owner.
     - The owner's phone and the NAS each say what a photo shows, and inside
       an event either is enough. A birthday, graduation or wedding the phone
       missed altogether is one when the NAS saw its moment, with somebody in
       it, in as many photos as the phone would have needed; a birthday, only
       with the cake in them, since families open presents around Christmas.
     - With a child's age where it's plain: "Celebrating James's 2nd
       Birthday". Only for someone the owner called their child, grandchild,
       niece, nephew or cousin, first photographed at least two months into
       the library (which is when they arrived), and a whole number of years
       from then to within three weeks, 1 to 18. Since 2026-12-31 the cakes
       of several years come before that, and don't need a relationship: see
       `CURATED-ALBUMS.md` §13.3.
     - Over the Years: a birthday that's plainly the same child's every year
       becomes "James's Birthday", and each year takes its age.
     - Christmas (Eve, Day), Thanksgiving, Easter and the Fourth of July take
       the last name most of the people there share ("Dalton Christmas 2023"),
       or "Family" for three or more of the owner's family. Halloween plainly
       one child's is "James's Halloween 2023".
     - Otherwise, one or two people who are the focus (each in a third of
       the photos) go in the line under the title, by first name: "with
       James and Grandma". Three or more are never listed; since 2026-12-31
       they can be "with the Cousins" or "with the Daltons" (`company`).
       Since 2026-12-28 that line shows in the open album, not on its card.
     - A card shows whoever it names (`showing`, 2026-12-14, after "Gavin's
       Birthday" showed two other people and a dog). Its cover is a photo of
       the first person it names, their face big enough to be them (40
       pixels) and where the card shows it, with the others it names where a
       photo has them too, at the moment itself where there's one (behind
       the candles, in the cap and gown), then at the cake on a birthday, then
       the good-looking photos and the bigger face. A cover that already shows
       them stays, unless there's one of them at the moment; a featured photo
       always does. An event that names nobody leads with somebody at its
       moment too. Every card on the page, Over the Years and its
       years included, from one look at those people's photos. Since
       2026-12-31 a card that names nobody chooses its cover by what's in it
       too: `CURATED-ALBUMS.md` §13.4.
     - All of it is added as the page is drawn and never saved, so it follows
       names as they change and goes when People does.
   - **Level faces.** A face tilted in its photo (someone lying down, a baby
     held, a selfie from above) is turned upright in its circle by the line
     between its eyes, to the nearest quarter turn.
   - **A clean headshot in each circle** (his ask, 2026-11-10), so who it is
     shows at a glance (`PeopleController.covers`). A clean face is surely
     theirs (confirmed, or placed at a likeness of 0.6 or more). It is level
     (within 15°) and facing the camera (the nose within a fifth of the
     eyes' distance of the point between them). It is at least 90 pixels
     across in the analyzer's render with a score of 0.8, from a photo
     rather than a video frame or a screenshot, with room around it for the
     circle inside the photo. Of those, the circle shows one from the last
     two years the person was photographed, so a child looks like they do
     now. Then one whose photo has pixels enough for the big face at the
     top of their own page (768), counted in the photo's own pixels, since
     a face filling a small photo is still a small picture (2026-12-16: 59
     of 121 big faces were under 600 pixels and drawn soft). Then the
     sharpest for them, the biggest, the most like them, from a photo their
     phone rated well. Someone with no clean face gets their best one
     anyway. A face small in its photo is cut from a bigger render of it
     (up to 4,096 pixels, never past the photo's own size), so the circle
     is real pixels rather than enlarged ones.
   - **Cut inside the picture, as clear as a thumbnail** (2026-12-16). A
     circle is square around the face, moved in from the photo's edge, and
     from any pure-black bars along it too: Snapchat, TikTok and screenshots
     of video save a picture of another shape into a frame with bars, and a
     circle cut across one had a black band in it (a screenshot of
     someone's page; 6 of the NAS's 1,193 circles). A dark part of the
     picture, a night sky, is only nearly black and stays in
     (`FaceCrop.pictureArea`: the bars measured 0.0 to 0.7, the darkest real
     edges 5 or more). Faces are turned to sRGB, sharpened after shrinking
     and saved at Q90, as the grid's thumbnails are; before, an iPhone's
     Display P3 faces came out duller than their photos. Crop version 6,
     and 7 for a face cut from an HDR video, whose frame is tone-mapped the
     way posters are, at full size (2026-11-25, `FaceCrop.hdrVideoVersion`).
     Cutting a face anew deletes its older circles.
   - **Circles cut ahead** (`FaceCropWarmer`, 2026-11-10). Cutting a circle
     takes a second or more on the NAS's Celeron, and version 4 made every
     circle new, so scrolling People showed gray circles filling in a few
     at a time (his screenshot). After each grouping pass, which includes
     the first one after the server starts, everyone People lists has their
     circle cut, in list order, one at a time at background priority
     (`nice` 15). A circle already cut is a file check. The server logs
     "cut N of M face circles". The apps ask again for a circle that
     didn't come, while it's on screen (1, 2, 4, 8 and 16 seconds apart).
     A circle scrolled away before its turn leaves the loader's line, so
     the circles on screen come first.
   - **Question faces cut ahead too** (2026-11-16). "Is this Emma?" faces
     were cut only when asked for, and a quick yes or no outran them: the
     circle sat gray until its face came (his screenshot, at 28 of 50).
     The same pass now cuts every named person's question faces after
     everyone's circle, in the order the questions ask them
     (`PeopleController.suggestedFaces`, shared with the endpoint). The log
     line reads "cut N of M face circles, L large ones and Q of A question
     faces". The app also waits for the first face before the first
     question shows, and fetches the face on screen and the next four at
     once.
   - **Two sizes** (2026-11-16, "faces just need to show up clear and
     quickly"). A face is cut at 256 pixels for the small circles and,
     with `?size=768`, at up to 768 for the big ones (someone's page, "Is
     this Emma?": 224 points, 672 pixels on a phone, which the 256 one
     drew 2.6 times over). Only those two are made; any other size asked
     for gets one of them. The large one is never enlarged past the
     photo's own pixels. The question faces are cut large, and everyone's
     large circle after them. A NAS lists `large-faces` in `/health`; the
     apps ask for the large size only then, so an older NAS's small face
     is never kept as the large one. A big circle shows the small face it
     has while its large one comes.
   - **A photo's rotation tag, once.** The NAS's vips (8.12, in the server
     image) leaves a photo's rotation tag on the picture it has already
     stood up. So the crop's last step mustn't obey it (`--no-rotate`).
     Without that, every tagged photo's face was turned twice: sideways for
     a portrait iPhone JPEG, upside down for a HEIC tagged 180°. vips 8.18 on
     a Mac clears the tag, which is why the local tests didn't see it.
     `Scripts/smoke-image.sh` checks it in the image that ships. Crops went
     to version 3 for it (4 since the bigger render below), so neither the
     NAS nor a device keeps serving the old ones.
   - **The People switch** (§6, rule 7), in Curated Albums settings.
   - **Grouping.** `PeopleClusterer` compares each face with each person's
     average face (cosine on SFace's numbers), among one person's own faces
     and people only. Since 2026-12-16 those faces include the family's
     photos in the shared libraries and shared albums they're in; a face from
     one of those joins only someone they named or marked "This is me", never
     waits, and so never starts a person (§6, rule 3).
     - At 0.50 or closer, a face joins that person (0.56 for a face under
       40 px, which is blurrier).
     - At 0.40 to someone named, it becomes a question for them, at most 60
       each. These are about one face that has no group. A whole unnamed
       group is asked about once, at 0.45; see Asking, below.
     - The rest wait. Four alike in three files become a new, unnamed
       person, and unnamed people at 0.62 become one.
     - Only faces with a detection score of 0.85 and at least 24 px count.
     - The person's word is final: two faces in one frame are never one
       person, a "no" is never asked again, the NAS never merges two named
       people, and nothing confirmed is undone. Only the owner changes
       their own answer: merging two people themself takes back an earlier
       "no" for those faces (see Asking).
     - Names are in `people` and who is whose in `person_faces` (migration
       0038), keyed by file and face rather than by a face row, so a name
       outlives a model upgrade.
     - Looks, below, sort each person's own faces by these same rules, behind
       a switch.
   - **Looks (built 2026-11-12, off until switched on).**
     - Why: one average face blurs a person who looks different over the
       years, such as a toddler and the same child at eight, or with and
       without glasses. When the owner merged a small group into a big named
       person, the average stayed almost all the big look. New faces of the
       small look then fell under 0.50 and started yet another unnamed group.
       The owner kept answering "Same Person" for someone already named.
     - What: each grouping pass sorts each person's own faces into looks, by
       the same rules that group strangers. A face joins a look at 0.50, and
       looks at 0.62 become one. A look counts once it has four faces in
       three files. A new face may join a person by their closest look as
       well as by their average. The bars are unchanged: 0.50, or 0.56 for a
       face under 40 px.
     - Guard: a look other than the person's main one (the look with the most
       faces) is set aside if it is at least as like someone else as it is
       like the main look. Someone else is anyone the owner named, or anyone
       in a photo with the person. An unnamed group that is never seen with
       them may be one more look of theirs, so it doesn't count as someone
       else. This keeps a few of a sibling's faces that crept in from pulling
       in the rest of the sibling. A look set aside is simply not used.
     - Looks are worked out afresh each pass and never stored, so they also
       recover merges the owner made before this existed. No migration.
   - **Folding (same switch).**
     - An unnamed group folds into a named person when it is at least 0.62
       like them, the same bar at which two unnamed groups become one, by
       their average or any of their looks. It must also be at least 0.08
       clear of every other named person.
     - The averages must point to the same person as the looks. A look is
       tighter than an average and scores higher, so one look can lift a
       group over the bar for someone the averages don't point to. On the
       owner's library (2026-11-12) a 33-photo group was 0.49 like one
       person by average and 0.64 like another by a look. Such a group is
       left for the owner to say.
     - Never when the two share a photo, since they can't be one person. Never
       when the owner said a face of the group isn't that person. Never a
       hidden person, on either side.
     - Two named people are still never merged.
     - A fold can make another possible, so after a pass that merged anyone
       the NAS runs another at the next interval, at most ten in a row.
     - A group between 0.45 and 0.62 gets one question for the whole group;
       see Asking, below.
   - **Ages (built 2026-12-31, same switch, `PeopleAges.swift`).**
     - Why: a face changes most in the years a family photographs it most.
       A second child with few baby photos looks more like their older sister
       at three than like themselves at nine, so their photos at three went to
       her or to nobody. The date says who it was: she was eight by then.
     - What: a face is also compared with how each named person looked around
       that day, the average of their faces within nine months of it, where
       there are four or more. The bar is the same 0.50 (0.56 small). Of two
       people it could be, the one it's like at that time comes first. And a
       face that only just looks like someone at some age (under 0.62), and
       not as they were then (under 0.40), isn't given to them.
     - Mistakes already made mustn't spread. A face counts toward someone's
       age only where it's also like them in the two years either side, or the
       owner said it's them. An age as like somebody else at that same time as
       like its own person is left out.
     - A group folds by age as it does by a look. One that doesn't look like
       someone as they were then is a question, not a fold, unless it's them
       beyond doubt at another age (0.80): old prints scanned in one evening
       all carry the wrong date.
     - **It proves itself first, in each library.** Once a day the pass takes
       up to 800 faces somebody confirmed, 800 it placed and 800 somebody said
       no to, and asks about each again as if it had never been placed, with
       ages and without. It's used only where it's no more often wrong, no
       less often right, and moves at most one placed face in 200. The answer
       is in the log and in `analysis self-check "<name>"`. With 113,000
       faces it took 0.7 s, on a cloud machine rather than the NAS.
     - Measured on made-up faces only, of two children as alike as brothers
       and sisters get, in eight situations, 300 times each. Placing him at
       three when he has few photos from then went from 235 right and 24 given
       to her to all 300 right. With none of him from then, 106 went to her
       without ages and none with them. With five of his already filed as
       hers, 126 right became 300. With both at once, 276 wrong became 36.
       It was worse in one: a new baby, with five of the baby's photos filed as
       his sister's, went to her 103 times where it was 91. It hasn't been
       measured on real children.
     - `Scripts/smoke-people-ages.sh` is that family in a real server.
   - **Asking (built 2026-11-12, same switch).**
     - Why: on the owner's library, folding took 3 of 101 unnamed groups.
       Another 22 sat between 0.45 and 0.62 from someone named. Each needed
       the owner to open the circle, tap Add Name, type the name and confirm
       "Same Person".
     - What: each pass, an unnamed group that didn't fold and is at least
       0.45 like a named person it could be (by their average or a look) is
       recorded as maybe them. Never one it shares a photo with, never one
       the owner said a face of the group isn't, never a hidden one. One
       candidate per group: the closest.
     - Stored in `people.maybe_id` and `people.maybe_similarity` (migration
       0041). Set afresh each pass, and cleared when there is nothing to ask.
       With looks off, everything is cleared.
     - The People list carries it as `PersonSummary.maybe`: the named
       person's id, name and face key, never the likeness. Older apps ignore
       it.
     - Where it shows: a group with a question takes one of the 18 suggested
       places ahead of the other suggested people, closest first, so the page
       never grows and the questions come first. Beyond 18, a group keeps its
       usual place and its question.
     - Yes merges the whole group into the named person. No gives each of the
       group's faces a rejected row for that person, so the NAS never puts
       those faces with them, folds the group into them, or asks about them
       again. The next pass may ask about the next closest person.
     - The owner's latest word wins. When the owner merges two people (Merge
       With…, Same Person, or Yes), the absorbed group's own faces become the
       survivor's, even where the owner earlier said they weren't. A No tapped
       by mistake can be put right that way. The NAS's own merges and folds
       never override the owner.
     - Someone marked "This Is Me" is treated as named even without a name:
       never asked about, and never merged away by the NAS.
     - Naming a group clears its question.
   - **The switch.** `FRAMESTATION_PEOPLE_LOOKS=1` in the server's
     environment. Off, grouping is exactly as before. The server leaves it
     off unless told; `docker-compose.yml` turns it on (since 2026-11-12,
     after the owner checked the dry run's folds on his own library), and
     `FRAMESTATION_PEOPLE_LOOKS=0` in `.env` turns it back off.
   - **The dry run.** `analysis people-matches "<name>"` (§8) now also shows
     what a pass with looks on would do: the faces it would place, the groups
     it would fold and into whom, each named person's looks, and how long the
     pass took. It reads only.
   - **Tests.** `Scripts/smoke-people-looks.sh` reproduces the repeat with
     looks off, where a merged-in look's new photos start a new unnamed
     person. It shows that with looks on the group folds in and new photos
     join on their own. `Scripts/smoke-people-asks.sh` covers the questions:
       who is asked about, yes, no, the next candidate after a no, a merge
       after a no, and that looks off clears them.
   - **Cost.** A first pass grows with the square of the faces waiting, since
     most strangers are a group of one.
     - On a Mac, release build, stand-in faces with four in ten strangers: a
       first pass took 0.26 s for 10,000 faces, 1.6 s for 25,000 and 4.1 s
       for 40,000.
     - A pass after that doesn't compare the same strangers with each other
       again (2026-12-30). Two that aren't alike never will be, so the server
       remembers who was left on their own, in memory, until it restarts.
       With 113,000 faces, about what the largest library here will have,
       and most people known, that's 1.5 s where every pass took 11 s.
     - Before the faces sat in one buffer, with each average's length kept
       and the same-frame check made only for a winner, 10,000 took 5.6 s.
     - It runs on a utility queue, off the clusterer's actor, so naming
       someone never waits on it.
     - It regroups at most every 15 minutes while the NAS is still working
       through a library, and within a minute of anything the person
       decides.
     - `analysis time-grouping <faces>` times it on the NAS itself (§8).
   - **Endpoints.** They answer for any library the caller belongs to, reading
     only the caller's own people and faces there, with a 404 otherwise:
     - `GET people`;
     - `PUT people/:id` names someone;
     - `POST people/:id/merge`;
     - `POST people/:id/remove`, which is "Not Emma";
     - `GET` and `POST people/:id/suggestions`, the questions and the answers;
     - `POST people/:id/maybe` answers the question for a whole group: yes or
       no, with the named person the app showed;
     - `POST people/hide` takes people off People or puts them back, up to
       500 at once (`HidePeopleRequest`), and `GET people/hidden` lists those
       taken off; see Removing, below;
     - face pictures at `people/:id/face` and `assets/:id/faces/:ordinal`,
       cropped on the NAS from the person's own photo at 256 px and kept
       beside the thumbnails; each listed person's is cut ahead, after each
       grouping pass.

     A person's photos are the collection kind `person`, newest first, 300 to
     a page.
   - **Apps.** People sits on the Albums page under Pinned on every device,
     as a row of rounded-square face cards with names on them (`PersonTile`).
     It comes from `CollectionsResponse.people`, which older apps ignore.
     - The People page is a grid of the same cards, three across a phone.
     - A person's page is the collection grid under a big face card, their
       name and count, and "Add Name". For someone named with photos to
       check, it shows "Found 12 more photos · Is this Emma?" with Review.
     - On iPhone, iPad and Mac it also has Rename, Merge With…, and
       "Not Emma" on a long press.
     - Typing a name someone already has asks whether they're the same
       person.
     - The Apple TV shows the people and their names, without editing.
     - An unnamed card with a question shows the first name and a question
       mark ("Emma?"). The People page asks the first such question in a
       banner at the top, "Is this Emma?" with Yes and ✕ (No). The person's
       own page asks it the same way above the photos, and Add Name stays for
       when it's someone else. The Apple TV doesn't show questions.
   - **Removing (built 2026-12-15, his ask).** The owner can take anyone off
     People: a pet, a stranger at a party, someone they'd rather not name.
     - Stored in `people.hidden`, there since 0038; no migration. Nothing
       else about them changes, so put back they have their name,
       relationship and "This Is Me" again.
     - Their faces stay theirs, so the NAS goes on putting new photos of them
       with them, out of sight, rather than making someone new of them. When
       a pass finds two unnamed groups are one and either was taken off, the
       one left is off too (`PeopleClusterer.write`), so the dog doesn't come
       back as the group its newer photos made.
     - While off: not on People or the Albums page's row; never asked about
       ("Is this Emma?", for a face or a whole group), never folded into or
       out of; no album named for them; and a photo's Information panel
       leaves their face out rather than showing it as Unknown. Their own
       page still opens, and their photos stay in the library.
     - Apps: Select on the People page (and More People), pick faces,
       Remove, with a question that says where they'll be. Or Remove from
       People on a card's long press or right-click, on the People page or
       the Albums page's row, or in the ••• menu of their own page. They wait
       under Removed People, the same grid with Add Back in place of Remove:
       a row at the bottom of More People, or of People when nobody is behind
       More People, so People ends in one row (his ask, the same day). The
       question says which. Only against a NAS that lists
       `ServerCapability.hidePeople`; the Apple TV only shows People.
     - Tests: `Scripts/smoke-people-remove.sh` (47 checks, port 8113).
   - **Shadow mode included.** People shows for anyone the NAS analyzes,
     shadow or on. It replaces nothing the phones do, so there's nothing to
     preview it against.
   - **Tests.** `Scripts/smoke-people.sh` runs 69 checks with a stand-in
     analyzer whose faces are made-up vectors around known people. A face
     cut from a gradient photo, where color follows position, proves which
     way a crop was turned.
4. **Phones stop.** Once the NAS covers a library, the server stops handing
   that person's phones analysis work. No app update is needed.

## 8. Operating it

- **Compose:** an `analyzer` service and an `analyzer-run` volume for its
  socket. The server finds it through `FRAMESTATION_ANALYZER_SOCKET`; unset,
  analysis is off. Deploy steps are in [DEPLOY.md](DEPLOY.md).
- **Commands:**
  - `FrameStationServer analysis status`: who is enrolled, progress, and the
    analyzer's models.
  - `analysis enroll <person>`: starts shadow mode for one library.
  - `analysis remove <person>`: stops it and deletes what was stored.
  - `analysis screenshots on|off|compare <person>`: reads one person's
    screenshots, stops and deletes the readings, or compares them with what
    their iPhone found. `everyone` in place of a name is everyone enrolled.
  - `analysis verify <person>`: counts how many of the person's faces open
    with the key in `secrets/`, for after a restore.
  - `analysis time-grouping <faces>`: times People's grouping on made-up
    faces, a first pass and the one after, then the daily check of matching
    by age and a pass that uses it. Reads and writes nothing.
  - `analysis self-check "<name>"`: what the daily check finds in one library,
    for matching faces by age and for each event the NAS finds by itself.
    Reads and writes nothing.
  - `analysis people-matches "<name>"`: reports which unnamed people look like
    someone named, and what a pass with looks on would do. Reads and writes
    nothing.
- **People** regroup at most every 15 minutes while a library's faces are
  still coming in (`FRAMESTATION_PEOPLE_SETTLE`, in seconds), and within a
  minute of a decision.
- **Stopping it:** `docker compose stop analyzer`. The server waits for it.
- **A model change:** bump `ANALYZER_VERSION` in `Analyzer/analyzer/core.py`.
  The server re-analyzes older rows in the background, newest first. The text
  reader has a version of its own, `READER_VERSION` in `text.py`, so a change
  there reads the screenshots again and nothing else.
- **A library update** (the lock, Python or the base image): prove the new set
  on the J4125 before it ships, with real faces. Leave `ANALYZER_VERSION` alone
  unless the answers move. No sudo is needed:
  1. In a new folder in the SSH home, `chmod 700` it. Synology's ACLs ignore
     `umask`.
  2. Unpack python-build-standalone's `x86_64-unknown-linux-gnu-install_only`
     build of the image's Python, checked against the release's `SHA256SUMS`.
  3. Make two venvs, one with each lock (`git show HEAD:Analyzer/requirements.lock`
     for the old one). Install each with `pip install --require-hashes
     --only-binary :all: --no-deps -r <lock>`.
  4. Fetch the models with `fetch_models.py`, which checks their SHA-256s.
  5. Symlink about 80 photos with faces, HEIC and JPEG, from your own folders.
  6. Run `Analyzer/tools/compare_library_sets.py run` in each venv at nice 19,
     then `compare`.
  7. Delete the folder and `~/.cache/pip`. The runs hold face templates.

  On 2026-12-05 this checked numpy 2.5.5, ONNX Runtime 1.32.0, OpenCV 5.1.0
  and pillow-heif 1.9.0. pillow-heif 1.9.0 carries libheif 1.23.7, which fixes
  14 high-rated holes. The image moved to Debian 13 (trixie) the same day;
  this procedure doesn't test the base image, so CI's `analyzer-image` job
  checks that part. The sample was 80 photos with 196 faces:
  - decoded pixels were identical;
  - scene cosine was 0.9999998 or better;
  - face templates were 0.999997 or better;
  - boxes and scores were unchanged;
  - it ran 7% faster (1.67 s → 1.56 s a photo).

## 9. Security checklist (spec §56), for this pipeline

1. **Can an original photo leave?** No. The analyzer has no network, and the
   server sends it paths, not bytes.
2. **Can a video frame leave?** No. Frames are decoded in memory inside the
   analyzer.
3. **Can OCR text leave?** No. Since 2026-12-31 the NAS reads the text in a
   person's own screenshots, to find social media posts. The words go from the
   analyzer to the server over their socket, through the rules in memory, and
   are gone: never stored, logged, or sent to any device. What's kept is the
   app's name, or that it isn't a post. `smoke-screenshots.sh` looks for the
   words afterward in the database, both logs and the API's answers. See §10.
   A person's phone reads its screenshots the same way, and one thing more, for
   someone with People on: the age written in the
   photos the NAS calls a birthday (a "2" candle, "2nd" on the cake, a "TWO"
   banner), with Vision, on the phone. One whole number from 1 to 18, or
   none, is all that reaches the NAS (`media_observations.written`). The
   writing stays in the phone's memory for the read and is never sent, kept
   or logged. See ARCHITECTURE.md, "Every album has a reason".
4. **Can face information leave?** No endpoint returns a face's numbers,
   they're sealed at rest, and they're never logged. The person's own devices
   get pictures of faces cropped from photos they can see (their own, or in a
   shared library or shared album they're in), which those devices could
   already see whole, and the names they gave.
5. **Can GPS leave?** The analyzer never reads location. Nothing changes for
   GPS.
6. **Can embeddings leave?** No endpoint returns one.
7. **Can AI descriptions leave?** None are generated.
8. **Can AI album metadata leave?** As today: only to the person's own
   devices.
9. **Does a third-party SDK receive media?** No. ONNX Runtime, OpenCV, PyAV and
   Pillow run inside the container, offline.
10. **Does an analytics framework receive anything?** ONNX Runtime has one,
    Microsoft's telemetry, and it's switched off before it loads. The
    self-test proves it keeps nothing, and the container has no network
    besides. See §4.
11. **Does inference need the internet?** No. The container has no network.
12. **Does it work with networking disabled?** That's the only way it runs. CI
    runs its self-test with `--network none`.
13. **Are temporary files handled safely?** None are written. The root
    filesystem is read-only, with a small tmpfs.
14. **Can people disable it?** Yes. The People switch forgets everyone and
    keeps no face template for that person; the curation switch stops
    analysis; and there's `analysis remove`. Photos someone adds to a shared
    library can still be recognized for the others in it (§6, rule 7).
15. **Can people delete it?** Yes: "Delete AI data" and
    `RetentionWorker`'s hourly pass after a permanent delete, which runs
    whether or not the analyzer does. The pass takes the NAS's analysis, its
    faces, the names given to them and its readings of screenshots once no
    library the person belongs to still holds the file, and what their phones
    saw once no library they're in still holds it.
16. **Are user overrides preserved?** Shadow mode changes nothing. Later,
    names and edits always win.
17. **Are logs privacy-safe?** Yes: counts, timings and hash prefixes only.
18. **Are model downloads trusted and integrity-checked?** Yes. They're pinned
    to commits from the model authors' or Hugging Face's own repositories, and
    the SHA-256 is checked at build and at every start.
19. **Can one person's AI data leak to another?** No. Rows are keyed by person,
    and nothing compares one person's faces with another's.

## 10. Reading screenshots

**Approved by Mike on 2026-12-31**, and meant for everyone. It replaces his
2026-12-27 decision that only the iPhone reads them. An iPhone reads while its
app is open, and one library in the family holds about 34,500 screenshots. The
NAS goes on around the clock, needs nobody's phone, and picks up new
screenshots by itself.

**What it does:**
- **After the photos.** `AnalysisWorker` turns to screenshots
  (`ScreenshotReading.swift`) only when no photo or video is waiting for
  anyone, ten at a time. A new photo never waits long.
- **Everyone in turn**, each person's newest first. Until 2027-01-02 it was one
  line by date, and a library with 265 stood still for hours at a time behind
  the newer ones in a library of 34,500.
- **People's own libraries only**, since only those have the Social Media
  album. A screenshot is whatever the Screenshots album says it is.
- **Finding the words:** the analyzer opens the original, shrinks its shorter
  side to 512 pixels, the size the iPhones read, and returns each line of text
  and where it is (`Analyzer/analyzer/text.py`).
- **Deciding:** the server puts the lines through `SocialPost`, the same rules
  the iPhone uses, in one module (`Packages/FrameStationAPI`). When they see
  part of a post but not whose, it asks for one larger look, at 768 pixels.
  Still unsure is not a post.
- **What's kept** (`nas_social`): per person and file, the app's name or that
  it isn't a post, the versions of the reader and the rules, and a short code
  if it couldn't be read. A failure is tried three times, six hours apart.
- **The album** takes a screenshot when either the NAS or the iPhone found a
  post in it. "Not Social Media" outranks both. The iPhone isn't asked to read
  what the NAS already has, and otherwise reads as before, so an older server,
  or a person not switched on, loses nothing.

**Privacy.** The words are in memory for the moment it takes to decide. They're
never stored, logged, put in an error or returned by any endpoint. The Curated
Albums settings say the NAS reads screenshots, to the people whose it reads.
Turning Curate Albums off stops it, "Delete AI Data" deletes the readings, and
`RetentionWorker` takes the reading of a file deleted for good.

**Measured on 2026-12-31**, on 400 made-up screens, 200 of them posts:

| | Posts found | Wrong app | Not a post, let in |
|---|---|---|---|
| iPhone's way (Vision, 512-pixel thumbnail) | 193 of 200 | 0 | 0 of 200 |
| NAS's way | 193 of 200 | 0 | 0 of 200 |

- **Speed:** about a quarter of a second a screen on an M3 Pro, two threads.
  The scene and face models run 11 to 12 times slower on the NAS, so expect
  2.5 to 5 seconds for most screenshots there and about 10 for a full page of
  text. That's one to four days for 34,500. Not yet measured on the NAS itself.
- **Memory:** about 0.3 GB more for a moment while a page is read, and 0.5 GB
  for a larger look, given back afterward. Within the container's 2 GB.
- **The database:** with 45,000 photos, 35,000 of them screenshots, finding the
  next ten takes 13 to 28 ms on this Mac, and the album's count 30 to 36 ms
  (it was 25). In turn, over four libraries of 71,000, it's 41 ms with nothing
  read yet and 155 to 190 ms from halfway on, where one line by date takes as
  long.

**Turning it on.** Off until switched on, so one library can be judged first:

1. `analysis screenshots on "<name>"`, for someone whose iPhone has read a few
   hundred already.
2. `analysis status` shows how far it's got.
3. `analysis screenshots compare "<name>"` counts where the two agree. With
   `--dates` it lists when the ones that differ were taken, to look them up in
   the app.
4. `analysis screenshots on everyone`. Anyone enrolled later gets it with
   `analysis enroll`.
