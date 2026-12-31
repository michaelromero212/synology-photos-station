# Curated albums: investigation and plan

**Status:** in progress. The investigation below was done before any code was
written. Implementation started 2026-10-05, after the answers recorded in §8.

| Commit | What shipped |
|---|---|
| `dd31905` | Phase 1. The Albums page drops cards it can't read instead of failing. |
| `78616ea` | The NAS side of phases 2–3. `media_observations`, the curation endpoints and settings, `CurationVocabulary`, and in `CollectionsController`: event days, trip kinds and holiday evidence. |
| `55eb718` | The phone side of phase 2. The `FrameStationAnalysis` target, `CurationRunner`, the Curated Albums settings, and "Detected on your device" in the Information panel. |
| `1b2ab83` | Over the Years on the iPhone's and Mac's Albums pages: holidays across their years, days named for every year, the same event the same week yearly, and dates that stand out from the weeks around them ("Birthday on April 5"). Holidays & Occasions asks to name only those dates. See ARCHITECTURE.md, "Over the Years". |

**Built differently from the sketch in §6.2:**
- Observations are keyed by (person, file) alone. A newer analysis version
  replaces the row rather than sitting beside it.
- No album rows are stored yet. Detected events reuse the existing day and
  trip cards, which keeps every older app able to open them.
- Saved albums with per-photo edits are the next phase (phase 4).
- Since 2026-11-10 the phone reads the age written in a birthday
  photo, a "2" candle or "Happy 2nd Birthday". Only for someone with People
  on, only in the photos the NAS calls a birthday, and only a whole number
  from 1 to 18 reaches the NAS, never the writing. See ARCHITECTURE.md,
  "Every album has a reason".
- Since 2026-12-27 it also reads your own screenshots for Social Media (§6.5).
  This needs Curate Albums on and works with People off. Since 2026-12-31 the
  NAS can read them as well, in the background ([NAS-ANALYSIS.md](NAS-ANALYSIS.md)
  §10).

The current design is in ARCHITECTURE.md, "Curated albums". Faces, videos
and the NAS's own analyzer, in shadow mode since 2026-11-05, are in
[NAS-ANALYSIS.md](NAS-ANALYSIS.md).

The product spec is [CURATED-ALBUMS-SPEC.md](CURATED-ALBUMS-SPEC.md), cited
here as "spec §N". This document answers its first task (spec §61) against the
actual codebase, recommends an architecture, and lays out the phases. Every
claim about the platform SDKs was checked against the installed Xcode 27.0
SDKs, not recalled.

---

## 1. The short version

- **The NAS already curates, deterministically, for every device.** Trips,
  Holidays & Occasions, On This Day, seasons and revisits are computed on the
  server from dates and coordinates. Each is keyed by `kind:key`, where the key
  is derived from the data, and iPhone, iPad, Mac and Apple TV all render the
  same `/collections` response. Curated albums should extend that system rather
  than sit beside it.
- **Recommended architecture: devices observe, the NAS decides.** iPhone, iPad
  and Mac run Apple's Vision framework on images they can already see. They send
  small observations (labels, scores, counts) to the family's own NAS. One
  resolver on the NAS turns those observations, plus dates, places and the
  person's own edits, into canonical curated albums. Apple TV only reads. This is
  spec Option D, in this project's shape. It makes "no duplicate albums" and
  "deterministic generation" (spec §16–18) true by construction, because only
  one thing ever writes an album.
- **No new sync system.** Canonical state travels on the existing `change_log`,
  delta sync and push nudges. CloudKit (Option C) is not recommended. Family
  members have separate Apple IDs, it would create a second source of truth, and
  it would put AI-derived data in a cloud.
- **Vision only, for v1.** That means scene classification, aesthetics (which
  also flags screenshots and documents) and people and animal counts. There is
  no Core ML model, no Foundation Models, no OCR, no faces and no stored
  embeddings in v1.
- **Two hazards to design around from the first day.**
  - **Old builds can break the page.** An app that receives a collection kind it
    doesn't know fails to decode the *entire* Albums page. Lenient decoding has
    to ship to every family device first.
  - **There's a cloud model in the SDK.** The iOS 27 SDK includes
    `PrivateCloudComputeLanguageModel`, which runs on Apple's servers. It must
    never be used.

---

## 2. What exists today (spec §61, "Existing Architecture")

| Question | Answer | Where |
|---|---|---|
| Architecture | Vapor + Postgres 16 in Docker on the NAS (DS920+, Celeron J4125, 8 GB). SwiftUI apps share two packages: `FrameStationAPI` holds the wire types, compiled into both server and apps, and `FrameStationKit` holds the client, stores and thumbnail loader. SQL is hand-written; there's no ORM. | ARCHITECTURE.md §2 |
| Platforms | iOS and iPadOS are full clients. macOS does everything but Photos backup. tvOS is view-only. | ARCHITECTURE.md §1, `project.yml` |
| Deployment targets | iOS 17.0, macOS 14.0, tvOS 17.0, built with Xcode 27.0 against the 27 SDKs. | `project.yml` |
| NAS access | HTTPS only, through DSM's reverse proxy on a Let's Encrypt certificate; there's no plain-HTTP path on the LAN or remotely. Requests carry a bearer device token. The NAS makes `thumb-256` and `thumb-512` eagerly and `preview-2048` lazily, and serves them through the API. Uploads are chunked over a background `URLSession`. | ARCHITECTURE.md §10, `Derivatives.swift` |
| Media identity | `assets.id` (UUID) is the file. `space_assets.id` is that file's placement in one library. `assets.sha256` is computed for every file and indexed, but it isn't unique, because a shared copy is its own row. **Asset ids don't survive an index `rebuild`; SHA-256 does.** | ARCHITECTURE.md §3a and §5, migration 0014 |
| Albums | Private to one person (`albums.owner_user_id`). An album's contents are placements (`album_assets.space_asset_id`), and membership is re-checked on every read. Computed collections aren't stored at all: `GET /v1/spaces/{id}/collections` builds them on each request. The only override today is naming an occasion (`occasion_names`: per person, per library, per date, once or every year). | migrations 0010, 0011, 0017; `CollectionsController.swift` |
| Persistence | Server: Postgres. Device: SwiftData for the backup and manual-upload queues, plus timeline snapshots and an LRU image cache in Application Support. | `BackupQueue.swift`, ARCHITECTURE.md M10 |
| Sync | A per-library `change_log` with an advisory-locked sequence, `GET …/changes?since=`, APNs nudges, and offline snapshots. | ARCHITECTURE.md §5 and §6 |
| Authentication | DSM credentials are exchanged on the server for a device token, stored hashed in `devices.token_hash`. The Keychain holds only the token. Invite codes are the fallback. | ARCHITECTURE.md §2 |
| Multi-user | Yes: 3–4 people, one personal library each, plus shared libraries with roles. Holding an id is never enough to read the thing it names. Every read re-derives access from `space_members`, and non-members get a 404. | ARCHITECTURE.md §4 |

**Scale to plan for.** ARCHITECTURE.md sizes the library at about 100,000 photos
and 3,000 videos. About 67,000 files are still waiting in Synology Photos; that
migration is deferred.

**The Albums page today.** One page on iPhone, iPad, Mac and Apple TV, in
Photos' Collections order: Memories (the row the page opens on), Pinned
(Recently Deleted, Favorites, Recently Added, Videos, Screenshots, Places),
People, the person's own Albums, Shared Albums, Trips, Holidays & Occasions,
Over the Years, Media Types and Utilities. Each section folds away (except on
Apple TV), and its title opens the rest where there's more.

---

## 3. Where the spec meets existing decisions

None of these blocks the work. They're places where the plan has to make a
choice on purpose.

1. **"The person supplies the meaning."** Migration 0017 records the current
   philosophy. The app finds the occasion and the person names it, because a
   model "would guess … and be confidently beside the point." The spec reverses
   half of that. A proposed middle path:
   - the model *proposes* ("Birthday?");
   - a confident proposal becomes the title;
   - a person's name always wins.

   `occasion_names` is already the override store for titles.
2. **Holidays come from the date alone.** `Holidays.swift` holds a fixed US list
   plus computed dates (Easter, Mother's Day, Thanksgiving and so on), and the
   bar is low: "a quiet Christmas with six photographs is still Christmas."
   Spec §6.2 and §30 ask for visual evidence and an off switch. This needs a
   decision (Q3).
3. **`CollectionKind` is a closed set.** `CollectionSummary.kind` is a
   non-optional enum. A server sending a kind an older app doesn't know fails the
   *whole* Albums page, not just one shelf; the type's own comment says so. New
   kinds can only ship after every family device runs a build that skips
   unknown kinds.
4. **Asset ids don't survive `rebuild`.** Observations keyed only by asset id
   would be lost in a rebuild, as albums are today (ARCHITECTURE.md §3a). Keying
   them by the file's SHA-256 lets a rebuild re-attach them.
5. **The deferred list.** ARCHITECTURE.md §12 defers semantic search and faces,
   with this note: "on-device Vision is cheap, CLIP embeddings on the NAS … add
   an ML runtime." This plan keeps the NAS free of an ML runtime.
6. **Overrides are per person.** Occasion names are per person even in a shared
   library ("neither should be able to rename it for the other"). Curated albums
   in shared libraries should follow the same rule unless decided otherwise (Q7).
7. **Hiding and removing are new.** No computed collection can be hidden, have
   a photo removed, or be suppressed today; the only edit is naming. Spec §2,
   §15 and §47 need all three, so curated albums need stored state where today's
   collections have none.

---

## 4. AI feasibility (spec §61, "AI Feasibility")

### Vision (tier 1)

Vision is in all three SDKs. Its Swift API needs **iOS 18, macOS 15 or
tvOS 18**, one release above the app's current minimums.

| Request | Minimum OS | Use here |
|---|---|---|
| `ClassifyImageRequest` | iOS 18 | Scene and object labels with confidences, from a fixed taxonomy of over a thousand labels (beach, cake, fireworks, stage and so on). The main semantic signal. |
| `CalculateImageAestheticsScoresRequest` | iOS 18 | `overallScore` for covers and "Best of". `isUtility` to drop screenshots, receipts and documents. |
| `DetectHumanRectanglesRequest`, `DetectFaceRectanglesRequest` | iOS 18 | A people *count* only, such as "9 people". No identity. |
| `RecognizeAnimalsRequest` | iOS 18 | Pets. |
| `GenerateImageFeaturePrintRequest` | iOS 18 | Visual similarity, for near-duplicates and splitting a day into sub-events. This is v2: a feature print is an embedding (spec §35). |
| `DetectLensSmudgeRequest` | iOS 26 | A quality signal for covers. |
| `RecognizeTextRequest`, `RecognizeDocumentsRequest` | iOS 18 / iOS 26 | OCR. **Not in v1**: it carries the spec §37 risks, and 512 px thumbnails read poorly anyway. Since 2026-11-10, `RecognizeTextRequest` reads one thing: the age written in a birthday photo, from its full-screen copy (a lone "2" candle isn't read at 512 px). Only the number leaves the phone. |

The older `VN…` API reaches back to iOS 13 for classification, but aesthetics
needs iOS 18 either way. The simplest path is to run the analyzer only on iOS 18
and macOS 15 or later. Older devices still *display* curated albums (Q6).

### Core ML (tier 2)

Not needed for v1. A custom model, such as a CLIP-style image and text encoder
converted to Core ML and shipped inside the app bundle, is the route to
natural-language search and to categories the built-in classifier lacks. Defer
it until Phase 0 measurements show a real gap.

### Foundation Models (tier 3)

- **Where it runs.** `SystemLanguageModel` needs iOS 26 or macOS 26 and is
  **unavailable on tvOS**. It also needs an Apple Intelligence–eligible device
  with the feature turned on.
- **New in iOS 27.** The SDK adds image attachments
  (`Transcript.ImageAttachment`) and a `capabilities` check that can include
  `.vision`, so on some devices the on-device model may be able to look at a
  photo.
- **Not for v1.** Availability differs across the family's devices, its output
  isn't guaranteed identical across devices or OS versions (spec §18), and the
  classifier covers the MVP.
- **A plausible later use.** A "second opinion" on a few representative photos
  of a candidate event, recorded as one more observation, on eligible devices
  only.

### Never: `PrivateCloudComputeLanguageModel`

This is new in the iOS 27 SDK and runs on Apple's servers. That is remote
inference, which spec §3 and §52 rule out. A CI check should fail the build if
the symbol ever appears.

### What's achievable

- **Without training:** scenes and objects, people and animal counts, quality
  and screenshot/document filtering, holiday evidence (a tree, fireworks, a
  costume, a cake), trips (already done with coordinates), and events built from
  time, place and labels.
- **Needs a custom model or more:** fine distinctions (a wedding versus a formal
  party, a graduation versus another ceremony), natural-language search, and
  anything identity-based, which is out of scope (spec §36).

---

## 5. Cross-device architecture (spec §12 and §61)

| | A: NAS canonical | B: device AI + shared layer | C: iCloud / CloudKit | D: hybrid |
|---|---|---|---|---|
| Fits what exists | Yes. Everything people create already lives on the NAS. | Depends on the layer. | No. It would be a second source of truth. | Yes, if the shared layer is the NAS. |
| Family / multi-user | Built in: libraries, roles, 404 isolation. | Has to be rebuilt. | Separate Apple IDs; shared libraries would need CloudKit sharing. | Built in. |
| Where inference runs | The NAS can't run Vision (Linux, a J4125, no ML runtime). | Devices. | Devices. | Devices. |
| Duplicate albums | Can't happen if only the server writes. | Needs merge rules. | Needs merge rules. | Can't happen: devices only submit observations. |
| Third parties | None. | Depends. | Apple's cloud holds AI-derived data. | None. |
| Apple TV | Reads. | Reads. | Reads. | Reads. |

**Recommendation: D, as "devices observe, the NAS decides."**

```text
 iPhone / iPad                    Mac (optional)             Apple TV
 its own Photos copy,             thumb-512                  reads only
 or thumb-512                     over the LAN                   │
      │ Vision, on device              │ Vision                  │
      ▼                                ▼                         │
 observations ──────────► NAS, over TLS with the device token ◄──┘
                                       │
                          media_observations (per person)
                                       │
                          resolver: one writer, deterministic
                          dates + places + labels + the person's edits
                                       │
                          curated albums ──► change_log ──► every device
```

Why this fits the project:

- **The resolver mostly exists already.** It's `CollectionsController`'s runs,
  trips and occasions.
- **One writer means no conflicts.** Devices never create albums, so there's
  nothing to merge between them.
- **Delivery already works.** `change_log` and push nudges already deliver
  changes to every device.
- **The rules carry over.** The isolation rules apply unchanged.
- **Devices stay simple.** All a device keeps locally is a work queue and a
  cache.

---

## 6. Proposed design

### 6.1 Identity (spec §10, §16–19)

- **Media.**
  - **What the API uses:** `space_assets.id`, which is what the caller is
    allowed to see.
  - **How the server stores it:** observations are stored against the file's
    SHA-256. The server derives the hash from the asset row and never accepts
    one from the client. A rebuild re-attaches observations, and identical bytes
    are analyzed once.
  - **What clients can't do:** look observations up by hash, because that would
    be an existence oracle (ARCHITECTURE.md §4).
- **Curated album.**
  - **Key:** a deterministic key from the resolver (library + kind + date range,
    such as `event:2026-07-18..2026-07-24`). That's the same shape today's
    `kind:key` collections use.
  - **Stable id:** the album is saved with a UUID the first time it's shown or
    edited.
  - **Resolver changes:** when a later resolver version produces a different key
    for the same event, it maps to the existing album by member overlap, with a
    deterministic tie-break.
- **Versions** (spec §19): each observation records `model_version` (the Vision
  request revisions) and `analysis_version` (our pipeline). Each album records
  `generation_version` (the resolver).

### 6.2 New server data

A sketch; names are to be settled.

- **`media_observations`**
  - Columns: `user_id`, `sha256`, `analysis_version`, `model_version`,
    `labels jsonb` (the top N label/confidence pairs), `aesthetic`,
    `is_utility`, `people_count`, `animal_count`, `device_id`, `observed_at`.
  - One row per (person, file, analysis version). A second device's identical
    observation is ignored.
  - Scoped per person, so "my AI data" is exactly mine to delete (spec §25, §35).
- **`curated_albums`**
  - Columns: `id`, `user_id`, `space_id`, `key`, `kind`, `title`, `start_date`,
    `end_date`, `cover_space_asset_id`, `generation_version`, `confidence`,
    `state` (suggested | shown | hidden | deleted).
  - `deleted` keeps the row, so the resolver never recreates it (spec §47).
- **`curated_album_members`**
  - Columns: `album_id`, `space_asset_id`, `source` (ai | user), `confidence`,
    `removed_at`.
  - The resolver rewrites only `ai` rows that aren't removed. A person's removal
    (`removed_at`) and additions (`source = user`) are never touched again
    (spec §15, §46).
- **Settings:** curation on or off, holidays on or off, per person, held on the
  server so every device follows (spec §2).
- **Sync:** a new `change_log` entity, `curated_album`, and new **optional**
  fields on `CollectionsResponse`. Those are additive, so older apps are safe
  once Phase 1 has shipped.

### 6.3 Resolver (server)

A worker in the style of `DerivationWorker` and `RetentionWorker`.

- **When it runs:** it wakes on new observations or edits, debounced, and runs
  per library.
- **Deterministic:** sorted inputs, fixed thresholds, no randomness. Covers
  use a fixed seeded order (`coverSeed`), so a cover changes only when its
  album's photos do.
- **Pipeline:**
  1. Start from the existing day runs and trips.
  2. Split days by time gaps.
  3. Score each candidate for each category: label evidence × fit of time and
     place.
  4. Turn the score into a confidence.
  5. Apply thresholds: high is shown, medium is suggested, low is dropped
     (spec §8).
  6. Apply the person's edits and deletions.
  7. Write the albums and append to `change_log`.
- **Titles come from templates** (spec §29), in this order: the person's name for
  it, then category + place, then category + date, then season. No model writes
  titles.
- **Holidays need evidence** (Q3): a date plus decorations, a tree or fireworks,
  never the date alone (spec §30).

### 6.4 Devices (spec §21–23, §32–34, §44, §50)

- **iPhone and iPad**
  - **The phone's own photos:** analyze its own copy through Photos with a
    512 px request, so nothing is downloaded. The backup engine already reads
    every asset and computes its SHA-256.
  - **Items that live only on the NAS** (shared libraries, migrated files):
    analyze `thumb-512`, and only when conditions allow. That means charging, on
    Wi-Fi, not in Low Power Mode and thermal state nominal, or inside a
    `BGProcessingTask` with `requiresExternalPower`.
  - **Priority** follows spec §50: what's being viewed, then new items, then the
    rest.
- **Mac:** an optional bulk analyzer for the backlog, reading `thumb-512` over
  the LAN. It's never required. The 256 and 512 px thumbnails together are
  about 7 GB for 103k files (ARCHITECTURE.md §3), so a full pass means
  downloading a few gigabytes once.
- **Apple TV:** reads canonical state only. Foundation Models isn't available
  there anyway.
- **The queue:** SwiftData, beside the backup queue, using spec §32's states.
- **Offline:** observations wait in the queue while offline and upload once the
  NAS answers. Album edits stay online-only in v1, like every other edit in the
  app today. That's a documented limitation against spec §44.

### 6.5 Privacy rules (spec §34–40)

- **Pixels:** the phone's own Photos copy, or NAS thumbnails and previews
  the person can already see. They're decoded in memory and never written out, and no
  originals are downloaded for analysis.
- **What leaves a device:** observations only, sent to the family's NAS over
  the existing TLS connection with the device token. Nothing goes to any third
  party, and there are no analytics SDKs in the app.
- **Not stored in v1:** OCR text, face data, embeddings, model-written
  descriptions, and location beyond what `assets` already holds. OCR text is
  still never stored or sent. Since 2026-11-10 a birthday photo's
  observation can hold one whole number from 1 to 18, the age written in it
  (`media_observations.written`).
- **Social Media (approved by Mike on 2026-12-27):** the iPhone reads
  your own screenshots, taking turns with the photo scan since 2026-12-30:
  a batch of photos, then a batch of screenshots, newest first. The phone reader
  (step 2) tries the 512-pixel thumbnail first and asks for the full-screen
  preview only when unsure. If still unsure it reports “not social”. Only
  a platform name or “not social” goes to your NAS for each id. The text
  is never sent, stored or logged.
- **The NAS reads them too (approved by Mike on 2026-12-31):** in the
  analyzer, which has no network, by the same rules, for the family's own
  libraries. It keeps the same single answer and never the text.
- **Logging:** ids, versions, durations and counts. Never labels, titles, places
  or filenames. The in-app diagnostics log is exported as Markdown and shared,
  so anything written to it leaves the house.
- **Module boundary** (spec §38): the analyzer lives in its own target with no
  dependency on the networking client, and a separate uploader moves the
  observations. CI checks for networking imports in that target and for
  `PrivateCloudComputeLanguageModel` anywhere.
- **Delete** (spec §35): removes the person's observations, curated albums and
  edits to them. It never touches media or the person's own albums.
- **Disable** (spec §2): the server-side setting turns curation off on every
  device together.

### 6.6 Conflict policy (spec §45)

- **Observations:** the first one stored for (person, file, analysis version)
  wins. Duplicates from other devices are ignored, and a newer analysis version
  replaces an older one.
- **Edits:** last write wins per (person, album, photo), using the server's
  clock. That's the same policy albums and favorites follow today, and it's safe
  because edits are online-only, so the server orders them.
- **Precedence:** a person's edit always beats the resolver. Only "Reset AI
  curation" clears the edits.

---

## 7. Phases (spec §57, adapted)

Cross-device sync isn't a phase of its own here. It comes with the server-side
design.

| Phase | Deliverable | Done when |
|---|---|---|
| **0. Decide and measure** | Answers to §8. Vision timings, memory use and label quality on 512 px images, measured on your iPhone and Mac with a throwaway harness. | The numbers are recorded here, and the v1 category list and starting thresholds are set. |
| **1. Make the page skew-proof** | Apps skip unknown collection kinds instead of failing, and the AI settings plumbing exists (switched off). | It's on every family device *before* any server sends a new kind. |
| **2. Local analysis** | Analyzer target, queue, gating, backup-time analysis, observation upload, server table and endpoints, delete and disable. No albums yet. | The dev library has observations, analysis works with networking off, and nothing but observations leaves the device. |
| **3. Event detection** | Resolver candidates with confidence, behind a per-person flag. | Candidates reviewed against your library, with low-confidence ones absent. |
| **4. Canonical state** | Saved albums, edits, deletions, reset, and version mapping. | Spec §54 scenarios A–G pass. |
| **5. UI** | The Albums page section, album actions, and Settings. | The same page on iPhone, iPad, Mac and Apple TV (spec §55). |
| **6. Video** | 3–5 representative frames per video at backup time, and the poster frame for videos that live only on the NAS. | Videos join their events. |
| **7. Memories** | Year, season, holiday and "best of" views built from canonical state. | — |

**Tests.** The resolver is tested on the server with synthetic observations,
which are JSON, not photos. Determinism, edits winning, version mixing and
isolation can all be proven without a single image. The analyzer needs real
images, and those stay out of the repo and out of CI (spec §53, Q8).

---

## 8. Open questions (yours to answer)

**Answered 2026-10-05:**
- **Q1:** personal libraries only.
- **Q2:** one system.
- **Q3:** date plus visual evidence, with an off switch.
- **Q8:** you judge detection quality on your own photos on your phone; no
  simulator testing of the AI for now.

**Defaults taken until you say otherwise:**
- **Q4:** on by default per person, with a switch.
- **Q5:** iPhone and iPad analyze; a Mac backlog analyzer comes later.
- **Q6:** the minimum OS stays the same; analysis needs iOS 18.
- **Q9:** analysis runs on whatever is in the library, independent of the
  migration.
- **Q10:** no Foundation Models in v1.

1. **Scope of v1.** Personal libraries only (recommended), or shared libraries
   too?
2. **One system or two.** Should the resolver take over Trips and Holidays &
   Occasions and add the new kinds (recommended: one page, and every card can be
   edited and hidden)? Or should a separate "Curated Memories" section sit
   beside them?
3. **Holidays.** Keep today's date-only holiday cards, or require visual
   evidence? And should there be an off switch, and is it on or off by default?
4. **Default.** On for every family member, or opt-in per person?
5. **Who analyzes.** iPhones at backup time only, or a Mac for the backlog as
   well? Is there a Mac that's usually on?
6. **OS floor.** What do the family's devices run? Raise the targets to iOS 18,
   macOS 15 and tvOS 18, or keep them and skip analysis on older devices?
7. **Edits in shared libraries.** If one person removes a photo from a curated
   album in a shared library, does it disappear for everyone or only for them?
8. **Test photos.** Will you hand-pick a set of your own photos for manual
   tuning, kept out of the repo and CI, with openly licensed images used for
   anything automated?
9. **Migration order.** Before or after the roughly 67,000-file Synology
   migration?
10. **Foundation Models.** Agree to leave it out of v1?

---

## 9. Security checklist (spec §56), for this design

| # | Question | Answer for this design | How it gets verified |
|---|---|---|---|
| 1 | Can an original leave? | No. Analysis reads the phone's own Photos copy or NAS thumbnails, and sends only observations to the NAS, which already holds the original. | Network capture during analysis shows only NAS traffic. |
| 2 | A video frame? | No. Frames are sampled in memory. | Same capture, and a code review of the frame path. |
| 3 | OCR text? | For birthday photos with People on, the phone sends an age from 1 to 18 or none. On 2026-12-27 Mike approved reading your own screenshots for social media posts. The phone reader sends only a platform name or “not social”. Text is never sent, stored or logged. Since 2026-12-31 the NAS reads them too, in memory, and keeps no more than that. | `testWrittenNumbersTravelAsNumbersOnly` and `testSocialReadingsTravelAsIDsAndPlatformsOnly` pin both wire formats. `smoke-screenshots.sh` searches the database, logs and answers for the words. |
| 4 | Face information? | Counts only: no landmarks, embeddings or identity. | Schema review. |
| 5 | GPS? | Observations carry none. Titles use the coarse `place_name` that already exists. | Schema review. |
| 6 | Embeddings? | None are stored in v1. | Schema review. |
| 7 | AI descriptions? | None are generated. Labels come from a fixed vocabulary and go only to the NAS. | Schema review. |
| 8 | AI album metadata? | Stays on the NAS, readable only through the API by the person it belongs to. | Isolation tests, as for albums. |
| 9 | Third-party SDK gets media? | No third-party SDKs; Apple frameworks only. | A dependency audit in review. |
| 10 | Analytics? | None in the app. | Same audit. |
| 11 | Inference needs internet? | No. Vision runs on the device with models that ship in the OS. | Airplane-mode test. |
| 12 | Works offline? | Yes. Observations queue until the NAS answers. | Airplane-mode test, then reconnect. |
| 13 | Temporary files? | None in normal use. Any needed for video frames go in the app's temp directory and are deleted. | Code review. |
| 14 | Disable AI? | A server-side setting per person, followed by every device. | Settings test across two devices. |
| 15 | Delete AI data? | One action removes observations, curated albums and edits to them. Never media or the person's own albums. A photo deleted for good takes its observations with it within the hour, once no library the person is in still holds the file. Recently Deleted still holds it, so a restore needs no new analysis. | Server test: counts before and after. `smoke-retention.sh`: gone after a permanent delete, kept while another of the person's libraries holds the file. |
| 16 | Edits preserved? | Stored as rows the resolver reads on every run. Only Reset clears them. | Spec scenarios C, D and F. |
| 17 | Logs privacy-safe? | Ids, versions, durations and counts only. | Read a diagnostics export in review. |
| 18 | Model downloads trusted? | The app downloads none. Vision's models are part of the OS. | — |
| 19 | One person's AI data reaching another? | Observations are per person. Albums are scoped to (person, library) and re-checked on read; non-members get 404. | Isolation tests. |
| 20 | Consistent state? | One writer (the resolver), deterministic keys, and every device reads the same response. | Spec scenarios A, B and E. |

---

## 10. Risks

- **NAS load.** The resolver runs on a J4125 against up to about 100k
  observations. Saved results should make the Albums page *cheaper* than it is
  today, since collections are rebuilt on every request now, but the worker
  itself needs measuring.
- **The label vocabulary.** It may not separate the spec's finer categories,
  such as a wedding from a party. Phase 0 decides which categories v1 offers.
- **Old app builds.** The closed `CollectionKind` must be handled by Phase 1
  before anything else ships.
- **Battery and heat.** A phone working through a large backlog could run warm
  or drain fast. Gate the work, and measure it on a real device.
- **`rebuild` loses edits,** the same way it loses albums. That's the documented
  boundary of the files-are-canonical decision.

---

## 11. First steps next week

1. Answer §8. Most answers are a word or two.
2. **Phase 0.** Run Vision over a few hundred hand-picked images on the iPhone
   and the Mac. Record the time per image, memory use and the labels that come
   back, and add the results to §4.
3. **Phase 1.** Ship lenient `CollectionKind` decoding on its own. It changes
   nothing anyone can see, and it has to reach every device first.

---

## 12. The family's photos in your albums (planned December 16, 2026)

**The problem, in his words:** when the family goes on vacation and everyone
adds photos and videos to Family Shared, "the curated albums will only consist
of the media that I took during the vacation and not the media that my whole
family took." Since v1 (Q1, "personal libraries only"), the Albums page, every
query behind it, the phone's analysis and the NAS's faces have read the
caller's personal library and nothing else.

**What Apple does.** An iCloud Shared Photo Library feeds every member's
Memories, Featured Photos and widget, with no difference between a trip you
were on and one you weren't. Face names stay with whoever gave them. Shared
Albums (the older feature) stay out. We go further on one point: knowing
which albums were yours.

### 12.1 His decisions (December 16, 2026)

- **Scan the family's photos for faces, for everyone who can see them,** even
  when the person who shared them has People off ("Yes, scan them"). Per
  viewer, as Apple's devices do. People off now covers your own library; what
  you share can still be recognized by the others in it, and the People
  setting says so.
- **A "From Family Shared" row, right after Trips** ("Yes, add that row"),
  named for the library, for albums you weren't at. Not just trips: "it could
  be a celebration, or a wedding, or sporting event." Everyday outings stay out
  ("Leave them out").
- **"Yes, start"** to the rest: your albums are found from your photos, or
  from your face in the family's; each is filled from every library and shared
  album you're in; a family trip is judged from its photographer's home; faces
  in shared photos only add to people you named; each shared file is analyzed
  once for the household; the NAS, not the phone, reads the family's photos.
- **A trip you were all on stays everyone's own album** ("Each keeps their
  own"). Your card keeps your name for it and your covers and takes in the
  family's photos; each of them has their own card of the same trip, filled
  the same way. It never becomes one shared album, and a name one person gives
  it doesn't rename anyone else's. Its days are still the ones your photos are
  on.

**December 26, 2026.** Each album shared with people gets its own section.
Only its members see it. Trips and events you were at appear there as well
as under Trips or Holidays & Occasions. If nothing turns up, one card opens
the whole album. Albums made inside a shared library don't get sections.
When you leave an album, its section goes away.

**December 26, 2026.** Christmas and New Year's can each include a quiet
Eve or Day. Your album keeps its name and opens both days. Family Shared
adds its photos to that album without a second card for the same day.

**December 26, 2026.** When the NAS sees clear signs of a holiday your
devices missed in your photos, your own album can include that day.
Copies in a shared album no longer give you a second holiday card.

**December 26, 2026.** The main Over the Years cards look through your
photos from every day in each year for a picture that shows the occasion.
Christmas can show a tree even if it missed the day's top five. New Year's
favors fireworks over a party. A birthday card that names someone looks
for them with the cake. Your devices and the NAS can each spot a sign,
unless you've turned NAS analysis off. Years without a match keep their
usual covers and follow years with one. The individual year cards, yearly
trips and other rows keep their usual covers.

**December 30, 2026.** Birthdays, graduations and weddings are named for
whoever they were for whenever the photos make that plain: alone behind the
candles, in the cap and gown, the couple together. That includes your own
birthday. When it isn't plain, the album keeps its general name. Your
devices and the NAS each say what a photo shows, so either can find the
cake. The covers of those albums show the moment. No new rows. This is for
your own photos: albums made from Family Shared keep their general names.
Rules: `NAS-ANALYSIS.md`, "Whose day it was".

**December 31, 2026.** The page looks after itself: see §13. Every album of
your own, the year cards and yearly trips included, now picks its cover the
same way. That replaces December 26's "keep their usual covers" for those
two. The main Over the Years cards are as they were.

### 12.2 Design

**A. The NAS reads the family's photos.** `AnalysisWorker` takes files from
every library a person belongs to (personal, shared libraries, shared albums),
for each person enrolled with curation on, their own library first. A file
another member already has analyzed at the current analyzer version is copied,
not read again: its scene, and its faces resealed under the new person's key
binding. The analyzer is deterministic, so a copy is the same answer. Only
where the copy lacks face templates the person needs (the other member has
People off) is the file read again. `RetentionWorker` keeps the analysis while
any library the person belongs to holds the file.

**B. Faces in shared photos only add to people you named.** A face from a file
that isn't in your own library can join a person you named, and can be asked
about ("Is this Emma?"), but never waits to start a new person or joins an
unnamed one, so strangers in the family's photos never fill your People page.

**C. Your albums, filled.** Your own library still supplies your personal trips
and occasions. Then each takes in the photos from your other libraries (the
shared libraries and shared albums you're in) that are near its own: on the
same day, within 50 km of the trip's photos away from home, or within a
kilometer of an occasion's photos (and, for an event, within 90 minutes of its
stretch). A photo with no location joins nothing. The same file shows once,
your own copy first (a shared copy keeps the file's SHA-256). Nothing is
copied. Counts and the album's contents include them; covers and highlights
still come from your own photos. Leaving a library takes its photos out.

**D. Albums found in the family's photos.** For each shared library, the page
also finds its trips and occasions, as the person's own page would, with three
differences:
- each photo is judged away or not from its photographer's home (where most of
  their own library is), not the library's, so someone living in another state
  doesn't turn ordinary weekends into trips;
- only albums worth having about someone else's life: trips, weddings,
  graduations, birthday parties, games and meets, concerts, parades, and a
  holiday that looks like itself (evidence required, never the date alone);
  never an everyday outing such as a pool day, bowling or a hike;
- what's in the photos is the NAS's reading, for the viewer.

Each such album is then one of three things:
- **you have an album there already** (its days overlap one of your trips, or
  your occasion that day): it's left out, and yours is filled with its photos;
- **you were there** (a photo of yours on the same day near its photos, or
  your "This is me" face in them): it joins your Trips or Holidays & Occasions,
  filled with your photos, and any occasion of yours inside its days goes with
  it;
- **you weren't**: it goes in "From Family Shared".

The server caches what it finds for each viewer and library. It checks for
changes on each visit and works out results for up to four libraries at a
time when they aren't cached.

**E. People pages see the family's photos too.** A person's page, count and
questions read every library you're in, so your kids show up in the photos
their grandparents took. Their circles still come from your own photos.

**F. A section for each album shared with people.** After the shared library
rows, each album gets a row titled "From" followed by its current name. The
server looks for trips and events in the album's photos. If you already have
a card for one, the row can show that same card. It opens where it was found,
whether in your library, the album or another library. The title opens the
full list of cards. When the only card opens the whole album, the title has
no link. The app checks the album list for the current name and removes the
row as soon as the list shows you left or the album was deleted or unshared.

### 12.3 Compatibility and safety

- **Older apps see nothing new.** The page, album and People requests carry
  `family=1` from new apps. Without it the NAS answers exactly as before: an
  older app's viewer acts on the library it opened, and a photo from another
  library in its grid would be acted on in the wrong one.
- **New fields are optional:** `CollectionSummary.spaceID` (where a card's
  photos were found, when that isn't the library asked about),
  `CollectionsResponse.shared` (the "From" rows) and `SharedAlbums.albumID`
  (present only for an album shared with people).
- **Only the Albums page asks for album rows.** It sends `albumRows=1` along
  with `family=1`. Older servers ignore it. Without it, the shared rows still
  cover only shared libraries. Album contents and People requests stay the same.
- **Membership is checked on every request,** as everywhere else: a library you
  left adds nothing, and a placement deleted there leaves at once.
- **Face data stays per person.** Templates are sealed per person and file, a
  copy is opened and resealed in memory, nothing biometric is logged, and
  faces are compared only within one person's own set, which now includes the
  files they can see in shared libraries. NAS-ANALYSIS.md §6 says so.

### 12.4 Status

| Part | State |
|---|---|
| Plan | This section. |
| A. NAS reads shared files, once per file | Built. `AnalysisWorker` reads every library a person is in, copies another member's analysis of the same bytes (templates resealed in memory), and `RetentionWorker` keeps it while any of their libraries holds the file. smoke-analysis 66/0, smoke-retention 66/0. |
| B. Shared faces only join named people | Built. `PeopleClusterer`: a face from a file outside your own library joins only someone you named or marked "This is me", and never waits to start a person. smoke-people 133/0. |
| C. Your albums filled | Built. With `family=1`, each trip and occasion takes in the photos from your other libraries taken the same day and nearby (within 50 km of a trip's away photos; within 1 km of an occasion's, and within 90 minutes on an event day). Each file shows once, your copy first; nothing is copied. |
| D. Albums found in the family's photos, and the row | Built. The "From Family Shared" row, right after Trips, built on each visit and never saved: albums in a shared library you weren't at, judged from each photographer's home, everyday outings left out. The server caches per viewer and library, invalidated by the change log and NAS observations. |
| E. People pages across libraries | Built. With `family=1`, a person's count and page cover every library they're in, each file once. Naming, "Who's in this photo" and face pictures work in any library they belong to, on their own people and faces only. Without `family=1`, People is unchanged. |
| F. Sections for albums shared with people | Built. Each member sees the album's trips and events or a single card that opens the album. |
| Speed | Measured December 26, 2026, on a Mac with a release build and a 70,000-photo test library. With 0, 1, 3 or 10 shared albums, an ordinary visit took the same time on the new page as on the old one. When every library had changed since the last visit, the new page took 0.02, 0.01, 0.08 and 0.15 seconds longer, respectively. The NAS may take about six times as long. That's an estimate. We didn't measure it there. |
| App: the row, mixed-library albums, People wording | Built. iOS, macOS and tvOS build; kit tests pass. Asks for the family's photos (`family=1`) on your own page and on cards found in the family's photos, not on a shared library's own albums. The album sections were tried in the iPhone simulator on December 26, 2026: each kind of card and the full list open, and a section goes when you leave the album, delete it or are removed from it. |
| Tests: `smoke-family-curation.sh` (port 8114), analysis, people | Built. smoke-family-curation 237 checks (items and highlights in opened albums, fill, occasions, the From row, album sections, away photos only, split by place, you were there, leaving, People, older apps, a shared library's own page); smoke-analysis, smoke-people, smoke-retention, smoke-curation, kept-albums, traditions, items, m1a and m2 all pass. |

---

## 13. Hands off (December 31, 2026)

**The ask, in his words:** "I want this to be mostly hands off, the albums
page AI adapts on its own as the end user updates the people page and
understands who's who and make adjustments, learns trends, etc"; "not
something the end user has to baby consistantly"; and "this feature would be
for all end users using the app not just me!"

So nothing here adds a question, a form or a setting. The one thing it goes by
is what people already do: name faces in People, and sometimes say who someone
is to them. Nothing is tuned to one family. Bars come from public photos or
from the rules already here, and each library is checked against itself.

### 13.1 His decisions

- **Stages 1 and 2 first:** see everything, and know who's who. Stages 3 and 4
  followed the same afternoon ("Lets start on this"): trends (§14) and the
  owner's own words (§15). A stronger scene model isn't built.
- **An age no longer needs a relationship** where the cakes of several years
  agree on it.
- **What's learned may be saved,** as ids and counts. Names stay in People.
- **Relationships are still never guessed,** and there's still no list of
  everyone and no new row.
- **Covers are part of it.**

### 13.2 See everything

- **The NAS fills in.** A day a phone hasn't looked at (less than half of it)
  takes the NAS's reading, so ten-year-old photos and a grandparent's old
  phone's get their albums. Where a phone has looked, its word stands.
  Holidays still go by the date until a phone has looked. A birthday, a
  graduation or a wedding on a day only the NAS has read takes its moment: the
  candles, the cap and gown.
- **An album found that way stays.** If a phone looks later and finds nothing,
  the album holds (`curated_albums.by_nas`). If it finds something else, that's
  what it becomes.
- **New occasions, read by the NAS alone,** since Apple's labels have no word
  for them: recital, first day of school, baby shower, new baby, baptism, First
  Communion, quinceañera, prom, science fair, pumpkin patch, egg hunt, county
  fair, cookout, picnic. And "Halloween fun" for costumes on the days around
  it. Prom, the first day of school, a pumpkin patch, an egg hunt and
  Halloween have a season, and the first three's differs south of the equator.
  A cookout or a picnic names a day only when nothing else does.
- **A name typed on a trip is the trip's.** It was saved and never shown. A
  name for a date every year isn't a trip's.

### 13.3 Know who's who

- **Birthdays and ages from several years** (`Births`, in `WhosWho.swift`). A
  number on the cake that goes up by one each year is an age. For a child of
  the family it takes two years that agree, or one and the day they first
  appeared. For anyone else it takes three, or two with the number in two
  photos each. Then every year's party has its age, with or without a number
  that year. Never for the owner, or for a partner, parent or anyone else
  they've said is grown.
- **Which wins.** A number in two photos of that day's cake still wins (decided
  2026-11-10), with one exception: when the cakes of two other years agree on
  another age, that number was somebody else's candle.
- **Who it was with.** Three people or more, as the family would say it: "with
  the Cousins", "with the Daltons", "with the Kids". Only from relationships
  the owner set, or a last name most of them share that isn't the owner's own.
  One or two people are named as before.
- **A new baby's album** is "Welcoming Emma" once the owner has named the child
  first photographed that day.
- **The same age.** Faces are also matched to how each person looked around
  that time: `NAS-ANALYSIS.md`, "Ages".
- **Names hold.** Whose event an album is stays put when a few more matched
  faces make it a close call (`curated_albums.whose`). It changes when the
  photos say it was someone else's, or the owner says that isn't them.

### 13.4 Covers

`CardCovers.swift`. A cover shows what the album is about (the cake, the
field, the tree), then somebody close, then anybody the owner named, sharp and
inside the card's square, then a photo the phone rated well. A trip picks from
all its days, not only the last. "Close" is a partner, child, parent, sibling,
grandparent or grandchild by the owner's word, or whoever is in the photos of
at least five days and a fifth as many as whoever is in the most. A tie keeps
the cover there now. A card that names someone still shows them. Featured
photos and the family's cards keep theirs.

### 13.5 It checks itself

`SelfCheck.swift`. Once a day, for each person the NAS analyzes:

- **Events.** Of the days both have looked at, how often did a phone see
  nothing of what the NAS calls a soccer game? Half the time, and the NAS needs
  twice as much to call one there. Three quarters, and it's left out. An
  occasion no phone can read is judged by how often it turns up: a recital a
  month isn't one, and pumpkin patches all year are something else.
- **Faces.** See `NAS-ANALYSIS.md`, "Ages".

It only ever takes away, and a later night can bring it back. It's kept in
`users.self_checks` as counts. `analysis self-check "<name>"` shows it.

### 13.6 Where it stands

A NAS update and nothing else: older and newer apps show the same cards with
better names. Migration 0050. Tests: `Scripts/smoke-hands-off.sh` and
`Scripts/smoke-people-ages.sh`, both on made-up photos and faces. How well the
occasions are read was measured on 8,190 public photos labeled by people. None
of it has been measured on children's real faces: that's what the check on each
library is for.

---

## 14. Trends (December 31, 2026)

What only shows across weeks and years. Worked out as the page is drawn, never
saved, and never a question.

- **A season is one album** (`Seasons.swift`). Games of one sport, plainly the
  same person's, no more than four weeks apart, are "Jack's Soccer Season
  2025". It takes three games over at least two weeks, two of them plainly
  theirs. A game where nobody could be made out joins only if no one else the
  owner named plays that sport around then. Three years of a sport are a card
  in Over the Years.
  - It opens on the games and nothing between them. Its key says which days
    (`2025-09-06..2025-11-01~0,7,14,56`), which every app hands back as it is.
  - A name typed on it is the season's. The apps save a name on an album's
    first day, so one typed before there were seasons is still that game's:
    `schema_migrations` says when migration 0051 arrived.
  - A game the owner named keeps its own album.
- **Whose house it was** (`WhosePlace.swift`): "Thanksgiving at Grandma's
  2023", "Cookout at Grandma's". A house is somebody's when it's visited over
  and over, they're there at least half the time, they're seldom photographed
  anywhere else but at the owner's, and people stay for hours. A park, a
  restaurant or a beach house rented every July isn't anybody's. The words come
  from the name in People. No address or point on a map is saved or sent.
- **The first time** (`Firsts.swift`): "Emma's First Christmas", "Emma's First
  Beach Day". Only for a child whose birth the photos show or whose cakes say
  when. Never by turning up alone: a child who joined the family at six had a
  first Christmas somewhere else.
- **The same people every year** (`GetTogethers.swift`): "With the Cousins ·
  Every August", whether it was a week at the lake or an afternoon in the yard.
  Three years at least, by who was there. A yearly trip says who it's with.
- **What stopped, stops.** Once two of its dates have passed without it, a
  yearly event no longer says "Every March" or waits at the front of the row.
  It keeps its card and its years.
- **What the owner loves** (`Fondness.swift`). Albums with their favorites, and
  with the people closest to them, come up more often at the top of the page.
  Up to twice as often, never always.

## 15. Your own words (December 31, 2026)

`OwnWords.swift`. A name somebody types says what no photo can, so nobody
should have to type it again.

- **On days like the ones they named.** "Swim Meet" on two days at the pool is
  what the other days like them there are called. The days have to look alike,
  and have more than looks to go by:
  - they're at one place that isn't an everyday one, more than a quarter of
    the library's days being everyday; or
  - the name has somebody from People in it, it's typed on three days, and
    they're in the photos. Then it can be anywhere.

  Three typed weekend days are a weekend thing, and three Tuesdays a Tuesday
  thing. The year goes on the end if theirs has it.
- **Never from looks alone.** "Taco Night" at home looks like every other
  supper. Measured on made-up libraries of real photos, half of what looks
  alone named at home was only something like it.
- **Trips.** "Beach Week" on two trips to one place is the others there, for
  about as long and at about that time of year, and the card of them all.
- **Every year.** The same words in three years are a card in Over the Years.
- **Albums they make.** One made of a day's photos (five at least, four in five
  of them that day's, and two in five of what the day has) names that day's
  card. Not one called "For Grandma", or of one person, or on a holiday.
- **What it leaves alone.** Birthdays, weddings and other names of one time.
  Holidays. A season. Anything the owner typed, always. A name it gives isn't
  marked as theirs, so the card still offers to be named.
- **Putting it right.** A name typed over one wins at once, and days more like
  that one are left alone. Taking names back off takes what came from them off
  the page at once.
- **It asks itself first.** Each named day is hidden in turn: would the others
  have called it the same? Unless half would, the name isn't used.

How days look needs every photo's scene, so it's worked out in the background
by the nightly check (§13.5): within the hour after a name or an album changes,
and once a day. It's kept in `learned_names` (migration 0051) as a day and the
owner's words. "Delete AI data" and turning People off both clear it.
`analysis self-check "<name>"` lists what it would name.

**How well it does.** On six made-up libraries of 1,400 days, their photos
8,190 real ones labeled by people: of 211 days it named, 202 were what the name
said, 7 were something like it and 2 were nothing like it. It found four in ten
of the days there were to find, and left the rest alone. It hasn't been
measured on a family's real library.

**Where it stands.** §14 and §15 are a NAS update and nothing else, with one
migration, 0051. Tests: `Scripts/smoke-trends.sh` and
`Scripts/smoke-own-words.sh`, both also with every photo in a shared library.
