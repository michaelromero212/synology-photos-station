# All Photos: every library in one grid

Status: built and shipped 2026-12-17 for the NAS, iPhone/iPad and Mac, and
2026-12-29 for the Apple TV.

## 1. What he decided (2026-12-17)

- **Personal | All replaces Years / Months / All Photos.** "I haven't really
  used the Years / Months so I dont really see the point in keeping them."
- **Zooming stays, in a View Options menu, as Photos does it.** He first said
  a floating pill, then corrected it with screenshots of iOS 26 Photos: "they
  do have the zoom in and zoom out its just hidden in a drop down menu
  clicking on the icon next to the select button". So `ZoomMenu`: one button
  (`line.3.horizontal.decrease`) beside Add on the iPhone/iPad grid's top
  bar, and first among the Mac toolbar's buttons, holding Zoom In / Zoom Out
  (a step that has run out is dimmed). The iPhone had no zoom control at all
  from 8216b7d (2026-09-09) until this. The TV keeps its `ZoomBar`. The
  three zoom levels are kept; only their names leave the screen.
- **All means every library you're in:** your own, Family Shared (every
  shared library), and every shared album, now and in the future. "This app is
  only going to shared with my immediate family."
- **People is unchanged.** Faces in the family's photos join people you named
  (he saw James named in Martin's photo on build 75 and said "Lets proceed").
  Names stay per person; someone only in family photos gets no circle until
  you name them.
- **The iPhone bar works like Photos in iOS 26** (his screenshots): on the
  Photos tab the bar shrinks to one Photos button with Personal | All beside
  it and search on the right; tapping the button opens Photos / Albums / More;
  scrolling shrinks it again, with a short animation between the two.
  Refined after build 76 (12-17, his screenshots): the whole bar shows at the
  bottom of the grid, on the newest photos, where it opens; it folds as you
  swipe up into the library and stays folded above the bottom; back at the
  bottom it opens again; selecting shows the selection bar instead.

## 2. Rules the build keeps

1. **Same file once.** A file in more than one library shows once. The copy
   shown is chosen in the order `FamilyAlbums.libraries(of:)` gives: your own
   library, then shared libraries, then shared albums; ties go to the oldest
   placement, then the lowest id.
2. **Every action follows the photo's own library.** Delete, rotate, re-date,
   tags, favorites, add to album and the viewer all use the library the shown
   copy lives in, with that library's rules (a viewer-role member can't remove;
   removing a family photo removes it for everyone, and says so first).
3. **Deleting your copy of a file the family also has removes only your copy.**
   The confirmation says where it stays ("It stays in Rivera Family"), and the
   family's copy takes its place in All.
4. **Family photos carry a small badge in All** (two people, a corner of the
   tile), like Apple's Shared Library indicator. Your own photos have none,
   including ones the family also has. No setting to turn it off.
5. **Old apps see no change.** The NAS answers new routes only; existing
   routes answer byte for byte as before.
6. **A new app on an older NAS hides the switch** (capability
   `all-libraries`) and shows Personal, as today.
7. **Fast as today's grid.** Measured in a release build at 70,000 own photos
   plus 30,000 family photos with overlap: the All manifest within twice the
   personal manifest's time, a day's page within 10 ms on the Mac.
8. **Nothing on the NAS changes for a view.** No files, folders or File
   Station copies move; the switch only changes what's shown.
9. **The switch is remembered on each device.** It defaults to Personal.

## 3. The NAS

Status: built 2026-12-17 in `LibraryTimelineController.swift`, not yet
deployed; `Scripts/smoke-all-photos.sh` covers it, and ARCHITECTURE.md §6
"All Photos" has the details. Two calls made while building: "oldest
placement" is `space_assets.uploaded_at`, and two copies in the same library
show once in All.

New routes, behind the device token, with the caller's libraries from
`FamilyAlbums.libraries(of:)` (membership is the access check):

- `GET /v1/library/timeline?zoom=` → `TimelineManifest`. `spaceID` is the
  personal library's id; `cursor` is the newest `change_log.seq` across the
  caller's libraries (the sequence is global, so one cursor serves them all).
- `GET /v1/library/timeline/:bucket?zoom=` → `TimelineBucketPage`, with areas
  as the per-library page gives them.
- `GET /v1/library/changes?since=&limit=` → `SpaceChanges` across the
  libraries, translated so the client never sees a duplicate: for each changed
  placement, a `delete` unless it is now the shown copy of its file, then an
  `insert` of the file's shown copy if there is one.
- Every query keeps `TimelineController.visible` and
  `deleted_at IS NULL`, and picks the shown copy with an anti-join or
  `DISTINCT ON (sha256)`, whichever measures faster.
- `TimelineItem` gains an optional `otherLibraries: [UUID]?`: the other
  libraries holding the same file, set only by these routes. It drives rule 3
  and rule 4.
- `ServerCapability.allLibraries = "all-libraries"`.

## 4. The apps

- **Kit:** `TimelineStore` takes a source (one library, or all of them);
  endpoints for the three routes; the snapshot of All is kept apart from the
  personal library's.
- **Switch state:** `LibraryScope` (`.personal`, `.all`), kept in
  `@AppStorage("libraryScope")`, read by the grid and the bars.
- **Grid:** the personal grid (iPhone Photos tab, iPad, Mac's Personal Space)
  shows All when the switch says so. Switching keeps the day at the top, as a
  zoom change does. A shared library or shared album opened on its own shows
  only itself, with no switch.
- **Selection:** `GridSelection`'s actions take each item's library instead of
  one `space`, grouped by library.
- **Viewer:** built with `.spaces(...)` so each photo opens with its own
  library, as curated albums already do (`CollectionDetailView.space(of:)`).
- **Title:** "Personal Space" or "All Photos".
- **Unchanged in All:** the + button adds to your library; the bell; your
  phone's pending uploads still show; search searches your library.
  Recently Deleted is one folder, whichever you're showing: your own library's,
  and every shared library's and shared album's (2027-01-01; it was per library
  before).
- **Mac:** the toolbar's center control becomes Personal | All (personal grid
  only); Zoom In / Zoom Out are in the View Options menu on every grid's
  toolbar (`ZoomMenu`), as on the iPhone's top bar.
- **iPhone and iPad:** `FloatingTabBar` gets a shrunk state on the Photos tab
  only: the Photos button, Personal | All, search. Open on the newest photos
  (within 24 pt of the bottom); your own scroll or scrub more than 48 pt
  above them folds it (`ScrollProgress.noteNewest` → `GridChrome`); tapping
  the Photos button opens Photos / Albums / More until the next scroll or tab
  change. It stays a floating overlay: the
  grid's insets never change with it (see `ScrollProgress`). Reduce Motion
  cross-fades instead of morphing.
- **TV** (2026-12-29, "an easy way to add a way to switch between personal and
  all media much like we can on other devices"): Personal | All is in the row
  under the newest photos, beside the zoom (`TVGridEnd`), one press down from
  where the grid opens. It changes on a click, not as the remote passes over
  it. The bell and Recent Activity left the TV the same day, at his word. With
  no photos of your own the switch is on the "No photos yet" page, since there
  is no row to put it in.

## 5. Tests

- `Scripts/smoke-all-photos.sh` (own port and DB): dedupe, shown-copy order,
  counts that match pages, change translation (a family copy appearing when
  yours is deleted), Live Photo motion and stacked files left out, non-members
  refused, old routes unchanged, timings at scale.
- Kit tests for the source, endpoints and snapshot key.
- iOS, macOS and tvOS builds; the shrinking bar checked in the simulator.
