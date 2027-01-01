import FrameStationAPI
import FrameStationKit
import Foundation
import Observation
import SwiftUI

/// The automatic half of the Albums page.
///
/// Everything here is computed by the server from dates and coordinates already
/// in the library — no model, nothing to train, nothing that has to finish
/// overnight before the page works.
@Observable
@MainActor
final class CollectionsStore {
    private(set) var page: CollectionsResponse?
    private(set) var isLoading = false
    /// Whether an answer has ever arrived. Distinct from `page != nil`, which
    /// cannot tell "nothing yet" from "nothing here" — and the page needs that
    /// difference to decide between a spinner and an empty state.
    private(set) var hasLoaded = false

    private weak var session: AppSession?
    /// The library these collections are drawn from, so the Albums page can
    /// tell whether the store it already has is still the right one.
    let spaceID: UUID
    /// When the page was last answered, and for which calendar day.
    private var fetchedAt: Date?
    private var fetchedFor: String?
    /// How far into the library's changes it had got. See `isStale`.
    private var fetchedCursor: Int64?
    /// And how many of this device's own changes it had seen. See
    /// `AppSession.libraryRevision`.
    private var fetchedRevision: Int?
    /// The request out now, so a second caller waits for its answer rather
    /// than sending another. The Albums page asks from two places as it
    /// appears, and both used to go to the NAS: two identical requests per
    /// visit.
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    /// How many requests have gone out, and the latest of them answered, so a
    /// slow answer never replaces a newer one. See `refresh`.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var answered = 0
    /// Holds the covers still while the page is on screen. See `take`.
    @ObservationIgnored private var hold: CoverHold<CollectionsResponse>!
    /// Recently Deleted's count as this device last changed it, and the last
    /// request sent before that: its answer, or an earlier one's, still has
    /// the old count. See `recentlyDeletedChanged`.
    @ObservationIgnored private var deletedCount: (count: Int, asOfRequest: Int)?

    /// Everyone the People page lists, where the page's row has only the
    /// first twenty: asked for behind each answer with a People row, and kept
    /// on disk with the page, so the People page opens with all of them. It
    /// opened with the row's twenty and added everyone else a second or two
    /// later, when its own request came back (reported on the Mac,
    /// 2026-12-01). See `askEveryone`.
    private(set) var everyone: [PersonSummary]?
    /// When the request behind `everyone` went out, so an older answer never
    /// replaces a newer one: this store and the People page both ask.
    @ObservationIgnored private var everyoneAsked: Date?
    @ObservationIgnored private var askingEveryone = false
    /// Fetching the faces new to `everyone`. See `took(everyone:askedAt:)`.
    @ObservationIgnored private var warmingFaces: Task<Void, Never>?

    /// Starts from the page this device saw last, so the trips and occasions
    /// are there the moment the tab is, even with the NAS busy or out of reach.
    /// See `AlbumsSnapshotStore`. `isStale` still says yes, because nothing has
    /// been fetched, so the page is asked for again, usually before anyone
    /// opens it (`RootTabView`, `MacRootView`).
    init(session: AppSession, spaceID: UUID) {
        self.session = session
        self.spaceID = spaceID
        if let saved = AlbumsSnapshotStore.loadCollections(spaceID: spaceID) {
            page = saved
            hasLoaded = true
        }
        everyone = AlbumsSnapshotStore.loadPeople(spaceID: spaceID)
        hold = CoverHold(edits: session.editRevision) { [weak self] answer in
            self?.draw(answer)
        }
    }

    /// Whether it is worth asking again.
    ///
    /// Two reasons it can be. The library may have changed — somebody named an
    /// occasion on another device, or a backup finished — and the answer is
    /// only ever as fresh as the last request. And the *day* may have changed,
    /// which matters more here than anywhere else in the app: half this page is
    /// built from what today is, so a device left on overnight would go on
    /// offering yesterday's "on this day" until somebody touched it. An Apple
    /// TV is exactly that device, and it has no pull-to-refresh to fall back on.
    ///
    /// A change the grid has already seen doesn't wait out the minute. Favorite
    /// a photo, or trash one, and the Favorites count or the trip it belonged to
    /// should say so the moment you arrive here. Nor does one made from this
    /// device that the grid hasn't seen, like a photo restored from Recently
    /// Deleted (`AppSession.libraryRevision`).
    var isStale: Bool {
        guard let fetchedAt, fetchedFor == Self.dayStamp() else { return true }
        if session?.changeCursor(for: spaceID) != fetchedCursor { return true }
        if session?.libraryRevision != fetchedRevision { return true }
        return Date().timeIntervalSince(fetchedAt) > 60
    }

    static func dayStamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// Asks again only when it is worth it, so switching tabs back and forth
    /// doesn't put a run of identical queries on a J4125. With a request
    /// already out, waits for its answer instead.
    func refreshIfStale() async {
        if let inFlight {
            await inFlight.value
            return
        }
        guard isStale else { return }
        await refresh()
    }

    /// Asks again only if the library has moved since the last answer, however
    /// recent that was. For a page that's watching. See `LiveCounts`.
    func refreshIfChanged() async {
        guard inFlight == nil else { return }
        guard fetchedAt == nil || session?.changeCursor(for: spaceID) != fetchedCursor
                || session?.libraryRevision != fetchedRevision else { return }
        await refresh()
    }

    /// Forces a refresh on the next visit.
    func expire() { fetchedAt = nil }

    /// Whether the NAS has answered since launch, rather than the page being
    /// the one saved last time.
    var hasAnswered: Bool { fetchedAt != nil }

    /// Asks the NAS now, whatever else is out. `explicit` for somebody pulling
    /// the page down to refresh it, who is asking to see what's new: the
    /// answer goes straight up, covers and all. See `take`.
    ///
    /// The request isn't called off when its caller is. A tab left while the
    /// page was being asked for used to throw the answer away, and the next
    /// visit asked again.
    func refresh(explicit: Bool = false) async {
        let request = Task { await ask(explicit: explicit) }
        inFlight = request
        await request.value
        if inFlight == request { inFlight = nil }
    }

    private func ask(explicit: Bool) async {
        guard let client = session?.client else { return }
        if page == nil { isLoading = true }
        defer { isLoading = false }
        asked += 1
        let number = asked
        // Read before asking, not after: a change that lands while the request
        // is out may not be in the answer, and must still count as unseen.
        let cursor = session?.changeCursor(for: spaceID)
        let revision = session?.libraryRevision
        let edits = session?.editRevision ?? 0
        // Failure is quiet, but it must not be destructive. Assigning the
        // result straight through meant one failed pull-to-refresh replaced a
        // good page with nil — and the page above, seeing nothing, replaced
        // itself with the "no albums yet" empty state. A blip should cost you
        // the update, never the screen.
        guard let fresh = try? await client.collections(spaceID: spaceID),
              number > answered else { return }
        answered = number
        hasLoaded = true
        // Asked after this device's last change to Recently Deleted, so it
        // has the count; until one is, the count stays as the change left it.
        if let deletedCount, number > deletedCount.asOfRequest { self.deletedCount = nil }
        let spaceID = spaceID
        Task.detached(priority: .utility) {
            AlbumsSnapshotStore.saveCollections(fresh, spaceID: spaceID)
        }
        fetchedAt = Date()
        fetchedFor = Self.dayStamp()
        fetchedCursor = cursor
        fetchedRevision = revision
        take(fresh, edits: edits, explicit: explicit)
        askEveryone(row: fresh.people ?? [], explicit: explicit)
        #if !os(tvOS)
        // This page counts only what was deleted from your own library.
        if spaceID == session?.personalSpace?.id {
            session?.countSharedRecentlyDeleted(explicit: explicit)
        }
        #endif
    }

    // MARK: Everyone

    /// Asks the NAS for everyone on the People page, behind an answer whose
    /// People row is `row`: when nothing is held, when what's held no longer
    /// starts with the row (someone named, or a new face), when the page was
    /// pulled down, or when it's over a minute old. Not on every answer: a
    /// backup landing while the page is up asks for the page again and
    /// again, and this list is the heavier request on a J4125.
    private func askEveryone(row: [PersonSummary], explicit: Bool) {
        guard !row.isEmpty, !askingEveryone else { return }
        if !explicit, let everyoneAsked, Date().timeIntervalSince(everyoneAsked) < 60,
           Self.list(everyone, startsWith: row) {
            return
        }
        guard let client = session?.client else { return }
        askingEveryone = true
        let spaceID = spaceID
        let asked = Date()
        Task {
            defer { askingEveryone = false }
            guard let list = try? await client.people(spaceID: spaceID) else { return }
            took(everyone: list, askedAt: asked)
        }
    }

    /// The NAS's whole list, from this store or from the People page itself,
    /// so the page opens with it next time. Faces new to it are fetched now,
    /// one at a time, so they're there when the page is.
    func took(everyone list: [PersonSummary], askedAt asked: Date) {
        if let everyoneAsked, everyoneAsked > asked { return }
        everyoneAsked = asked
        guard list != everyone else { return }
        let before = everyone
        everyone = list
        let spaceID = spaceID
        Task.detached(priority: .utility) {
            AlbumsSnapshotStore.savePeople(list, spaceID: spaceID)
        }

        // The faces the People page draws first: its cards, and the few on
        // its More People row. Only those whose face is new since the list
        // before, so a list that didn't change fetches nothing.
        let held = Dictionary(
            (before ?? []).map { ($0.id, $0.face) }, uniquingKeysWith: { first, _ in first }
        )
        let cards = list.filter { $0.place != .more && held[$0.id] != $0.face }
        let more = list.filter { $0.place == .more }.prefix(4).filter { held[$0.id] != $0.face }
        guard !cards.isEmpty || !more.isEmpty, let session else { return }
        warmingFaces?.cancel()
        warmingFaces = Task {
            let pixels = FaceCircle.pixels(for: PersonTile.smallestSide, session: session)
            for person in cards where !Task.isCancelled {
                await FaceCircle.fetch(
                    session: session, spaceID: spaceID, source: .person(person), pixels: pixels
                )
            }
            for person in more where !Task.isCancelled {
                await FaceCircle.fetch(session: session, spaceID: spaceID, source: .person(person))
            }
        }
    }

    /// Whether `list` starts with `row`, the Albums page's People row, as the
    /// NAS sent it: the same people in the same order, named and pictured the
    /// same. The row is the list's first twenty, More People left out.
    private static func list(_ list: [PersonSummary]?, startsWith row: [PersonSummary]) -> Bool {
        guard let list else { return false }
        let listed = list.filter { $0.place != .more }
        guard listed.count >= row.count else { return false }
        return zip(row, listed).allSatisfy { shown, held in
            shown.id == held.id && shown.name == held.name && shown.face == held.face
                && shown.maybe == held.maybe
        }
    }

    /// Puts an answer on the page, or holds it until the page is left.
    ///
    /// The page used to draw its saved copy, ask the NAS as you arrived, and
    /// swap the answer in while you were looking: covers changing under you,
    /// the top row turning into a different one. Now, while any screen is
    /// showing these covers (`HoldsCovers`), what's drawn takes the answer's
    /// counts, titles and whatever came or went, and keeps the top row and
    /// every cover still on it as they are. The answer itself waits, and goes
    /// up once nothing is showing it. Its new covers are fetched while it
    /// waits, so they're drawn on the first frame when you come back.
    ///
    /// Straight up instead, when there was nothing to draw yet, when this
    /// device changed something since what's drawn was asked for
    /// (`AppSession.editRevision`: whoever did it is waiting to see it), or
    /// when the page was pulled down to refresh.
    private func take(_ fresh: CollectionsResponse, edits: Int, explicit: Bool) {
        guard let shown = page, !explicit, !hold.editedSince(edits) else {
            hold.drawn(edits: edits)
            draw(fresh)
            return
        }
        draw(fresh.keepingCovers(of: shown))
        // Only what changed, and only the page's own covers: the lists
        // behind See All fetch theirs as they open, as they always have.
        let drawing = Set(shown.pagePictures)
        let pictures = Array(fresh.pagePictures.filter { !drawing.contains($0) }.prefix(40))
        let faces = Self.newFaces(in: fresh, shown: shown)
        let session = session
        let spaceID = spaceID
        hold.wait(for: fresh, edits: edits, isWarm: pictures.isEmpty && faces.isEmpty) {
            if let loader = session?.loader {
                await CoverWarmer.warm(pictures, loader: loader)
            }
            guard let session else { return }
            // The size the row's face cards draw, the NAS's large crop
            // wherever it makes one. See `PersonTile.smallestSide`.
            let pixels = FaceCircle.pixels(for: PersonTile.smallestSide, session: session)
            for person in faces where !Task.isCancelled {
                await FaceCircle.fetch(
                    session: session, spaceID: spaceID, source: .person(person), pixels: pixels
                )
            }
        }
    }

    /// The people on the row whose face is new since what's drawn.
    private static func newFaces(
        in fresh: CollectionsResponse, shown: CollectionsResponse
    ) -> [PersonSummary] {
        let drawn = Dictionary(
            (shown.people ?? []).map { ($0.id, $0.face) }, uniquingKeysWith: { first, _ in first }
        )
        return (fresh.people ?? []).filter { drawn[$0.id] != $0.face }
    }

    /// Only when it's different: assigning an equal page still redraws it.
    private func draw(_ answer: CollectionsResponse) {
        let answer = deletedCount.map { answer.withRecentlyDeleted(count: $0.count) } ?? answer
        if page != answer { page = answer }
    }

    /// Photos this device just put in Recently Deleted, or took out of it
    /// (negative), as the NAS accepted it. The count says so now.
    ///
    /// It used to wait for the whole page to be asked for again: a moment for
    /// the change to settle, then the NAS working out every trip, occasion
    /// and count on it, a few seconds on a J4125. Delete a photo, or empty
    /// Recently Deleted, and the old number sat there that long (reported
    /// on the iPhone, 2026-12-05). The page's next answer is still asked for,
    /// and has the final word.
    func recentlyDeletedChanged(by change: Int) {
        guard let page else { return }
        let count = max(0, (page.recentlyDeleted?.count ?? 0) + change)
        deletedCount = (count, asked)
        draw(page)
    }

    // MARK: On screen

    /// A screen showing these covers came up. See `HoldsCovers`.
    func enterScreen() { hold.enter() }

    /// A screen showing them went. `now` for the window going to the
    /// background, rather than a screen pushed over the page: see `CoverHold`.
    func leaveScreen(now: Bool) { hold.leave(now: now) }
}

extension CollectionsStore: CoverHolder {}

// MARK: - Holding covers still

/// One of the Albums page's two stores, which the page holds still while it's
/// showing them. See `HoldsCovers`.
@MainActor
protocol CoverHolder: AnyObject {
    func enterScreen()
    func leaveScreen(now: Bool)
}

/// Keeps a store's covers where they are while somebody's looking at them,
/// and puts the NAS's latest answer up once nobody is. See
/// `CollectionsStore.take`.
///
/// A count rather than a flag: more than one screen can show the same store
/// at once. An iPad's two windows, a Mac's, the Albums page and a list pushed
/// from it. The answer waits for the last of them to go.
@MainActor
final class CoverHold<Answer> {
    private var holders = 0
    /// The latest answer, untouched, while what's drawn is that answer with
    /// the covers that were already up; and `AppSession.editRevision` as it
    /// was asked for.
    private var pending: (answer: Answer, edits: Int)?
    /// `AppSession.editRevision` as of what's drawn.
    private var drawnEdits: Int
    /// Whether the waiting answer's new covers are in memory, or the wait for
    /// them is over.
    private var isWarm = true
    /// Moves with each answer, so a warm-up still running for an older one
    /// can't put up a newer one early.
    private var generation = 0
    private var warming: Task<Void, Never>?
    private var settling: Task<Void, Never>?
    private let draw: (Answer) -> Void

    /// How long an answer waits for its covers before it goes up anyway.
    private var warmLimit: Duration { .seconds(4) }

    /// How long after the last screen goes before the answer goes up.
    ///
    /// Not for a list pushed over the page: it comes up as the slide starts,
    /// and the page only goes once the slide ends, half a second later
    /// (measured on iOS 27), so the count never drops between them. This is
    /// for coming straight back, from a swipe back let go of halfway or a
    /// glance at another tab, and for a system that reports the two the other
    /// way round.
    private var settleDelay: Duration { .milliseconds(600) }

    init(edits: Int, draw: @escaping (Answer) -> Void) {
        drawnEdits = edits
        self.draw = draw
    }

    /// Whether this device has changed something since what's drawn was
    /// asked for.
    func editedSince(_ edits: Int) -> Bool { edits != drawnEdits }

    /// An answer went up in full, as of `edits`.
    func drawn(edits: Int) {
        drawnEdits = edits
        pending = nil
        generation += 1
        isWarm = true
        warming?.cancel()
        warming = nil
    }

    /// Holds `answer` until nothing is showing the store, running `warm` to
    /// fetch its new covers first. Not on screen, it goes up as soon as they're
    /// in, or after `warmLimit`: somebody may be on the way to the page.
    func wait(
        for answer: Answer, edits: Int, isWarm warmAlready: Bool,
        warm: @escaping @MainActor () async -> Void
    ) {
        pending = (answer, edits)
        generation += 1
        let generation = generation
        warming?.cancel()
        warming = nil
        isWarm = warmAlready
        guard !warmAlready else {
            settle()
            return
        }
        warming = Task { [weak self] in
            await warm()
            self?.warmed(generation)
        }
        let limit = warmLimit
        Task { [weak self] in
            try? await Task.sleep(for: limit)
            self?.warmed(generation)
        }
    }

    private func warmed(_ generation: Int) {
        guard generation == self.generation, !isWarm else { return }
        isWarm = true
        // No new fetches once the wait is over. Those already out finish and
        // land in the cache.
        warming?.cancel()
        warming = nil
        settle()
    }

    func enter() {
        holders += 1
        settling?.cancel()
        settling = nil
    }

    /// `now` when the window is going to the background or out of sight:
    /// up at once, warm or not, so it's never done as the app comes back.
    /// Otherwise a screen was pushed over the page or the tab was left, and
    /// the answer goes up after `settleDelay`, once its covers are in.
    func leave(now: Bool) {
        holders = max(0, holders - 1)
        guard holders == 0 else { return }
        settling?.cancel()
        settling = nil
        if now {
            putUp()
            return
        }
        let delay = settleDelay
        settling = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.settling = nil
            self.settle()
        }
    }

    /// Puts the waiting answer up if nothing's showing it, its covers are in,
    /// and no screen has only just been left.
    private func settle() {
        guard holders == 0, isWarm, settling == nil else { return }
        putUp()
    }

    private func putUp() {
        guard let pending else { return }
        self.pending = nil
        drawnEdits = pending.edits
        draw(pending.answer)
    }
}

/// Holds an Albums store's covers still for as long as this screen is up, in
/// a window that's in front. See `CoverHold`.
///
/// For screens that draw covers from the stores: the Albums page, and the
/// lists pushed from it. Not the Mac's sidebar, which is always there and
/// draws names.
struct HoldsCovers: ViewModifier {
    let stores: [any CoverHolder]
    @Environment(\.scenePhase) private var scenePhase
    @State private var isUp = false
    /// The stores this screen is holding now.
    @State private var holding: [any CoverHolder] = []

    func body(content: Content) -> some View {
        content
            .onAppear {
                isUp = true
                update(isUp: true, phase: scenePhase, now: false)
            }
            .onDisappear {
                isUp = false
                update(isUp: false, phase: scenePhase, now: false)
            }
            .onChange(of: scenePhase) { _, phase in
                update(isUp: isUp, phase: phase, now: true)
            }
            .onChange(of: stores.map { ObjectIdentifier($0) }) {
                update(isUp: isUp, phase: scenePhase, now: false)
            }
    }

    private func update(isUp: Bool, phase: ScenePhase, now: Bool) {
        let wanted = isUp && phase == .active ? stores : []
        for store in holding where !wanted.contains(where: { $0 === store }) {
            store.leaveScreen(now: now)
        }
        for store in wanted where !holding.contains(where: { $0 === store }) {
            store.enterScreen()
        }
        holding = wanted
    }
}

extension View {
    /// See `HoldsCovers`. Nil stores are left out.
    func holdsCovers(_ stores: (any CoverHolder)?...) -> some View {
        modifier(HoldsCovers(stores: stores.compactMap { $0 }))
    }
}

/// A cover the Albums page draws, at the size it's drawn.
///
/// The version is part of it, so a cover the NAS has made again is a
/// different picture to warm, and the old one already in memory doesn't
/// count as the new one being in.
struct CoverPicture: Hashable, Sendable {
    let cover: CoverThumbnail
    let size: Int
    /// Drawn by `CollectionCover`, which takes letterbox bars off and keeps
    /// the result; so the warm-up does that too, off the main thread.
    let trimmed: Bool
}

/// Fetches covers before the page needs them, so they're drawn on its first
/// frame. See `CollectionsStore.take`.
///
/// Four at a time, behind anything on screen: through the loader's prefetch
/// lane, which never takes a slot a visible tile is waiting for.
enum CoverWarmer {
    static func warm(_ pictures: [CoverPicture], loader: ThumbnailLoader) async {
        var queue = pictures[...]
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                guard let picture = queue.popFirst() else { break }
                group.addTask { await fetch(picture, loader: loader) }
            }
            while await group.next() != nil {
                guard !Task.isCancelled, let picture = queue.popFirst() else { continue }
                group.addTask { await fetch(picture, loader: loader) }
            }
        }
    }

    private static func fetch(_ picture: CoverPicture, loader: ThumbnailLoader) async {
        guard !Task.isCancelled else { return }
        let cover = picture.cover
        let held = loader.cachedThumbnail(
            assetID: cover.assetID, size: picture.size, version: cover.version
        )
        let image: PlatformImage?
        if let held {
            image = held
        } else {
            image = await loader.thumbnail(
                assetID: cover.assetID, size: picture.size, version: cover.version,
                isPrefetch: true
            )
        }
        guard let image, picture.trimmed else { return }
        _ = Letterbox.trimmed(image, key: Letterbox.key(cover, size: picture.size))
    }
}

extension CollectionsResponse {
    /// The covers the Albums page draws from this answer, the top of the page
    /// first. See `AlbumsView`.
    ///
    /// The same on every device: every card on the page draws its cover at
    /// 512 through `CollectionCover`, which trims letterboxing. A row holds
    /// up to twelve, as many as the NAS sends for one; a Mac shows fewer and
    /// has the rest ready for a wider window.
    var pagePictures: [CoverPicture] {
        var pictures: [CoverPicture] = []
        func add(_ covers: [CoverThumbnail]?) {
            guard let first = covers?.first else { return }
            pictures.append(CoverPicture(cover: first, size: 512, trimmed: true))
        }
        for card in featured ?? hero.map({ [$0] }) ?? [] { add(card.covers) }
        add(favorites?.covers)
        add(recentlyAdded?.covers)
        for type in mediaTypes where ["video", "screenshot", "social"].contains(type.key) {
            add(type.covers)
        }
        for trip in (wideTrips ?? trips).prefix(12) { add(trip.covers) }
        for day in onceDays(limit: 12) { add(day.covers) }
        for row in shared ?? [] { for card in row.cards.prefix(12) { add(card.covers) } }
        for tradition in (traditions ?? []).prefix(12) { add(tradition.covers) }
        return pictures
    }

    /// This answer as the page draws it while it's held (`CollectionsStore.take`):
    /// its counts, titles and whatever came or went, with `shown`'s top row
    /// exactly as it is and every card still here under the cover it has.
    func keepingCovers(of shown: CollectionsResponse) -> CollectionsResponse {
        // Matched on space, kind and key. The top row isn't in here: it's
        // kept whole. The drawn card itself is kept, so each cover keeps the
        // version it was drawn at: the answer's may be a newer picture of the
        // same photo, which waits with the rest of the answer.
        var drawn: [String: CollectionSummary] = [:]
        let drawnCards = [shown.recentlyAdded, shown.favorites, shown.recentlyDeleted].compactMap { $0 }
            + shown.trips + (shown.wideTrips ?? []) + shown.days + (shown.wideDays ?? [])
            + (shown.allTrips ?? []) + (shown.allOccasions ?? []) + shown.mediaTypes + shown.revisits
            + (shown.shared ?? []).filter { $0.albumID == nil }.flatMap(\.cards)
        for card in drawnCards where drawn[card.id] == nil { drawn[card.id] = card }
        func keep(_ card: CollectionSummary) -> CollectionSummary {
            drawn[card.id].map(card.withCovers(of:)) ?? card
        }

        // The server leaves each card in the top row out of the sections
        // under it. The new sections are built around the new row, so under
        // the old one they'd show a trip from it twice and drop the one moving
        // up into the new row. While the row that's showing isn't the one
        // coming, the sections stay as they're drawn instead, brought up to
        // date and less any card that's gone. While it is, which is most of
        // every day, the sections are the new ones.
        let showing = (shown.featured ?? shown.hero.map { [$0] } ?? []).map(\.id)
        let coming = (featured ?? hero.map { [$0] } ?? []).map(\.id)
        var latest: [String: CollectionSummary] = [:]
        let freshCards = (featured ?? []) + [hero].compactMap { $0 } + trips + (wideTrips ?? [])
            + days + (wideDays ?? []) + (allTrips ?? []) + (allOccasions ?? [])
            + (shared ?? []).filter { $0.albumID == nil }.flatMap(\.cards)
        for card in freshCards where latest[card.id] == nil { latest[card.id] = card }
        func section(_ fresh: [CollectionSummary], shown before: [CollectionSummary]) -> [CollectionSummary] {
            guard showing != coming else { return fresh.map(keep) }
            // As they're drawn, brought up to date, less any that are gone.
            return before.compactMap { latest[$0.id].map(keep) }
        }
        // Library rows follow Trips. Album rows can repeat cards from
        // other sections, even with a different subtitle. Use their own
        // membership and captions, keeping covers for cards already drawn.
        let drawnRows = Dictionary(
            (shown.shared ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let heldRows = shared.map { rows in
            rows.map { row in
                let cards: [CollectionSummary]
                if let albumID = row.albumID {
                    guard let before = drawnRows[row.id], before.albumID == albumID,
                          !before.cards.isEmpty else { return row }
                    let covers = Dictionary(before.cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    cards = row.cards.map { card in
                        covers[card.id].map(card.withCovers(of:)) ?? card
                    }
                } else if let before = drawnRows[row.id] {
                    cards = section(row.cards, shown: before.cards)
                } else {
                    cards = row.cards.map(keep)
                }
                return SharedAlbums(
                    spaceID: row.spaceID, albumID: row.albumID, name: row.name, cards: cards
                )
            }
        }

        let drawnTraditions = Dictionary(
            (shown.traditions ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let faces = Dictionary(
            (shown.people ?? []).map { ($0.id, $0.face) }, uniquingKeysWith: { first, _ in first }
        )

        return CollectionsResponse(
            hero: shown.hero,
            trips: section(trips, shown: shown.trips),
            days: section(days, shown: shown.days),
            revisits: revisits.map(keep),
            mediaTypes: mediaTypes.map(keep),
            recentlyDeleted: recentlyDeleted.map(keep),
            recentlyAdded: recentlyAdded.map(keep),
            favorites: favorites.map(keep),
            allTrips: allTrips?.map(keep),
            allOccasions: allOccasions?.map(keep),
            featured: shown.featured,
            traditions: traditions?.map { tradition in
                drawnTraditions[tradition.id].map(tradition.withCovers(of:)) ?? tradition
            },
            wideTrips: wideTrips.map { section($0, shown: shown.wideTrips ?? []) },
            wideDays: wideDays.map { section($0, shown: shown.wideDays ?? []) },
            people: people?.map { person in
                faces[person.id].map(person.withFace) ?? person
            },
            together: together,
            shared: heldRows
        )
    }
}

extension CollectionSummary {
    /// The same card under the covers `drawn` has, each at the version it
    /// was drawn at.
    func withCovers(of drawn: CollectionSummary) -> CollectionSummary {
        withCovers(drawn.coverAssetIDs, versions: drawn.coverVersions)
    }
}

extension Tradition {
    /// The same tradition under the covers `drawn` has, its own and each
    /// year's still in it, each at the version it was drawn at.
    func withCovers(of drawn: Tradition) -> Tradition {
        let before = Dictionary(
            drawn.years.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let kept = years.map { year in before[year.id].map(year.withCovers(of:)) ?? year }
        guard drawn.coverAssetIDs != coverAssetIDs || drawn.coverVersions != coverVersions
                || kept != years else { return self }
        return Tradition(
            id: id, title: title, subtitle: subtitle, count: count,
            coverAssetIDs: drawn.coverAssetIDs, coverVersions: drawn.coverVersions,
            years: kept, next: next, naming: naming
        )
    }
}

extension PersonSummary {
    /// The same person, with another face standing for them.
    func withFace(_ face: String) -> PersonSummary {
        guard face != self.face else { return self }
        return PersonSummary(
            id: id, name: name, photoCount: photoCount, face: face, questions: questions,
            relation: relation, isMe: isMe, tier: tier, maybe: maybe
        )
    }
}

/// One collection's cover.
///
/// Falls back to a flat fill rather than a spinner: a card that is briefly
/// plain reads as a photograph still arriving, where a spinner in a grid of
/// photographs reads as something being wrong.
///
/// Still, and there the moment it is. The hero used to crossfade through five
/// covers and fade each one in as it landed; on the one card at the top of the
/// page that read as the page still settling, and he asked for the picture to
/// simply show up. The covers after the first are stand-ins, tried in order
/// when the first can't be drawn.
///
/// Each cover is fetched at its version (`CoverThumbnail`), so a cover the NAS
/// has made again is a new picture here too, not the old one from the cache.
///
/// Letterboxed frames are trimmed — see `Letterbox`. A video exported from
/// iMovie, saved from a feed or transferred off a camcorder often carries its
/// black bars inside the picture, and filling a card with it fills the card
/// with bars.
struct CollectionCover: View {
    let covers: [CoverThumbnail]
    let loader: ThumbnailLoader?
    let size: Int

    /// The picture this card fetched, and the covers it fetched it for.
    @State private var loaded: Loaded?

    private struct Loaded {
        let covers: [CoverThumbnail]
        let image: PlatformImage
    }

    init(covers: [CoverThumbnail], loader: ThumbnailLoader?, size: Int = 512) {
        self.covers = covers
        self.loader = loader
        self.size = size
        // Already decoded in memory: drawn on the first frame rather than one
        // after it, so coming back to the page doesn't blink the hero gray.
        _loaded = State(initialValue: Self.held(covers, loader: loader, size: size)
            .map { Loaded(covers: covers, image: $0) })
    }

    /// What to draw: what this card fetched, unless it has been handed other
    /// covers since.
    ///
    /// A card keeps its state while its page is out of sight, and that is
    /// when the page takes the NAS's new answer (`CollectionsStore.take`). Its
    /// task only runs again once it's back, so it came back showing the old
    /// cover for a frame and then the new one. The new one is usually in
    /// memory by then, fetched before the page took it, and is drawn from
    /// there. Failing that, the old one stays until the new one comes, as it
    /// always has.
    private var image: PlatformImage? {
        if let loaded, loaded.covers == covers { return loaded.image }
        guard !covers.isEmpty else { return nil }
        return Self.held(covers, loader: loader, size: size) ?? loaded?.image
    }

    private static func held(
        _ covers: [CoverThumbnail], loader: ThumbnailLoader?, size: Int
    ) -> PlatformImage? {
        covers.first.flatMap { first in
            loader?.cachedThumbnail(assetID: first.assetID, size: size, version: first.version)
                .map { Letterbox.trimmed($0, key: Letterbox.key(first, size: size)) }
        }
    }

    var body: some View {
        // The photograph goes in an `overlay` on a plain fill rather than beside
        // it in a `ZStack`, and this is not a stylistic choice.
        //
        // `scaledToFill` makes an image *larger* than the space it was offered,
        // which is what cropping means. A ZStack then sizes itself to its
        // largest child — the oversized image — so the card grew past its own
        // bounds and everything anchored to its bottom edge, the whole title
        // block, was pushed outside the clip and thrown away. Overlay content
        // is measured against the view it covers and never resizes it.
        // `PhotoCell` carries a comment about the same trap; this is the second
        // time it has cost a layout.
        Rectangle()
            .fill(.quaternary)
            .overlay {
                if let image {
                    Image(platformImage: image).resizable().scaledToFill()
                }
            }
            .clipped()
            .task(id: covers) { await load() }
    }

    private func load() async {
        guard let loader, loaded?.covers != covers else { return }
        let covers = covers
        for cover in covers.prefix(3) {
            guard !Task.isCancelled else { return }
            if let image = await loader.thumbnail(
                assetID: cover.assetID, size: size, version: cover.version
            ) {
                let trimmed = Letterbox.trimmed(image, key: Letterbox.key(cover, size: size))
                // No animation, even one inherited from whatever redrew the
                // page: the picture is either there or it isn't.
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) { loaded = Loaded(covers: covers, image: trimmed) }
                return
            }
        }
    }
}

/// Takes black bands off the edges of a picture.
///
/// Only a matched pair on opposite edges, uniform and very dark: that is what a
/// letterbox or pillarbox is, and it is almost never what a photograph is. A
/// night sky darkens one edge, not two, and it has stars in it.
enum Letterbox {
    /// Keyed like the loader's own memory cache, so a card rebuilt by its parent
    /// doesn't measure the same picture again. `NSCache` is its own lock.
    nonisolated(unsafe) private static let cache = NSCache<NSString, PlatformImage>()

    /// A cover's key here, version and all, as the loader keys the picture
    /// itself. Without the version, a cover the NAS has made again would come
    /// back from here as the old picture, trimmed.
    static func key(_ cover: CoverThumbnail, size: Int) -> String {
        "\(cover.assetID)-\(size)-\(cover.version)"
    }

    static func trimmed(_ image: PlatformImage, key: String) -> PlatformImage {
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let result = trim(image) ?? image
        cache.setObject(result, forKey: key as NSString)
        return result
    }

    private static func trim(_ image: PlatformImage) -> PlatformImage? {
        #if canImport(UIKit)
        guard image.imageOrientation == .up, let cgImage = image.cgImage else { return nil }
        #else
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }
        #endif
        guard let inside = content(of: cgImage),
              let cropped = cgImage.cropping(to: inside) else { return nil }
        #if canImport(UIKit)
        return UIImage(cgImage: cropped, scale: image.scale, orientation: .up)
        #else
        return NSImage(cgImage: cropped, size: .zero)
        #endif
    }

    /// The picture inside any bars, in the image's own pixels, or nil if there
    /// are none worth taking off.
    static func content(of image: CGImage) -> CGRect? {
        // Measured on a copy under two hundred pixels wide. A band worth
        // trimming is dozens of pixels deep on any cover, so this finds it to
        // within a pixel or two of the original while reading a small fraction
        // of the pixels.
        let width = min(image.width, 192)
        let height = max(1, Int((Double(image.height) * Double(width) / Double(image.width)).rounded()))
        guard width >= 16, height >= 16,
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * height)
        let stride = context.bytesPerRow

        func luma(_ x: Int, _ y: Int) -> Int {
            let i = y * stride + x * 4
            return (Int(pixels[i]) * 54 + Int(pixels[i + 1]) * 183 + Int(pixels[i + 2]) * 19) >> 8
        }
        // Dark on average and nowhere bright. JPEG leaves a little noise in a
        // black bar, so not zero; one lit pixel is a star, so not the mean alone.
        func dark(_ values: some Sequence<Int>) -> Bool {
            var total = 0, count = 0
            for value in values {
                if value > 48 { return false }
                total += value
                count += 1
            }
            return count > 0 && total <= 24 * count
        }
        func band(_ count: Int, _ isDark: (Int) -> Bool) -> Int {
            var depth = 0
            while depth < count / 2, isDark(depth) { depth += 1 }
            return depth
        }

        let top = band(height) { y in dark((0..<width).lazy.map { luma($0, y) }) }
        let bottom = band(height) { y in dark((0..<width).lazy.map { luma($0, height - 1 - y) }) }
        let left = band(width) { x in dark((0..<height).lazy.map { luma(x, $0) }) }
        let right = band(width) { x in dark((0..<height).lazy.map { luma(width - 1 - x, $0) }) }

        // A pair, of about the same depth, deep enough to be a band, and with a
        // real picture left between them. A fifth, not a third: a portrait
        // phone video pillarboxed into a landscape frame is under a third of
        // its width, and it is the commonest case there is.
        func pair(_ a: Int, _ b: Int, of length: Int) -> Bool {
            a >= max(2, length / 25) && b >= max(2, length / 25)
                && abs(a - b) <= max(2, length / 25)
                && length - a - b >= length / 5
        }

        var rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let scaleY = Double(image.height) / Double(height)
        let scaleX = Double(image.width) / Double(width)
        // One pixel further in than measured, so no dark seam survives the
        // rounding at the edge of the picture.
        if pair(top, bottom, of: height) {
            let cutTop = Int((Double(top) * scaleY).rounded(.up)) + 1
            let cutBottom = Int((Double(bottom) * scaleY).rounded(.up)) + 1
            rect.origin.y = CGFloat(cutTop)
            rect.size.height -= CGFloat(cutTop + cutBottom)
        }
        if pair(left, right, of: width) {
            let cutLeft = Int((Double(left) * scaleX).rounded(.up)) + 1
            let cutRight = Int((Double(right) * scaleX).rounded(.up)) + 1
            rect.origin.x = CGFloat(cutLeft)
            rect.size.width -= CGFloat(cutLeft + cutRight)
        }
        guard rect.size != CGSize(width: image.width, height: image.height),
              rect.width > 0, rect.height > 0 else { return nil }
        return rect
    }
}

/// One of the cards along the top of the Albums page, under Memories: why it's
/// there, what it is and when, over its cover.
///
/// The server has already decided what each card should be, so this draws
/// what it is given instead of re-litigating the choice on the device. Sized
/// by the page (`CollectionsLayout.memorySize`): square on a phone, wider than
/// tall anywhere with room for it.
struct CollectionHeroCard: View {
    let collection: CollectionSummary
    let loader: ThumbnailLoader?
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Color.clear
            .frame(width: width, height: height)
            .overlay {
                ZStack(alignment: .bottomLeading) {
                    CollectionCover(covers: collection.covers, loader: loader)

                    // All white, as Apple Photos writes its memories (12-15):
                    // the reason, the name, and one short date. The reason was
                    // the app's red, which a bright photo came straight
                    // through; the line under the name ran dates, place and
                    // counts to three lines on a phone. The album says all of
                    // that once it's open.
                    VStack(alignment: .leading, spacing: 3) {
                        if let kicker {
                            Text(kicker)
                                .font(.caption2.weight(.heavy))
                                .tracking(1.4)
                                .padding(.bottom, 2)
                        }
                        Text(collection.title)
                            .font(titleFont)
                            .tracking(-0.4)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                        if let date = collection.shortDate {
                            Text(date)
                                .font(.footnote.weight(.semibold))
                                .tracking(0.6)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .opacity(0.9)
                        }
                    }
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // The shade is measured from the words, not from the card,
                    // so it ends a little above the top line however many
                    // lines the name takes, and the rest of the picture stays
                    // as it was taken. A share of the card's height left the
                    // reason on bare photograph whenever the name ran long.
                    .background {
                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(0.75), location: 0),
                                .init(color: .black.opacity(0.5), location: 0.5),
                                .init(color: .black.opacity(0.18), location: 0.78),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .bottom, endPoint: .top
                        )
                        .padding(.top, -56)
                    }
                    #if os(iOS)
                    // The card doesn't grow with the type, so the type stops
                    // growing before it no longer fits on the card.
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    #endif
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            // A hairline, not a border. Photographs meeting a black ground with
            // no edge look like holes cut in the page rather than prints on it.
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(.white.opacity(0.09), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.5), radius: 18, y: 8)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// Smaller on a narrow card, as a phone's are, so a name still fits on
    /// two lines.
    private var titleFont: Font {
        #if os(tvOS)
        // A television's title is far bigger, and set for a page of its own:
        // two lines of it stood apart like two names.
        .title2.weight(.bold).leading(.tight)
        #else
        width < 300
            ? .title3.weight(.bold)
            : .system(.title, design: .default, weight: .bold)
        #endif
    }

    private var kicker: String? { collection.kickerLine }
}

extension CollectionSummary {
    /// Says what *kind* of thing you are looking at, so a hero that changes
    /// daily never leaves you guessing why this card is the one. The server's
    /// own line wins where it has one — "CHRISTMAS IS COMING UP" says more
    /// than the kind can.
    ///
    /// Here rather than on the card, so Memories' own screen, whose cards are
    /// the size of every other card's, says the same thing on each.
    ///
    /// Nil where the name already says it: a trip's name and dates are plainly
    /// a trip ("OBX Beach Week 2026"), and "A TRIP" over it was one more line
    /// to read (12-15). Nil on a featured photo too: the server's "FEATURED
    /// PHOTO" marks the card for it, and said nothing a photo of a day under
    /// that day's name doesn't (12-15).
    var kickerLine: String? {
        if isFeaturedPhoto { return nil }
        if let kicker { return kicker }
        switch kind {
        case .onThisDay: return "ON THIS DAY"
        case .anniversary: return "THIS WEEK, BACK THEN"
        case .trip: return nil
        // Holidays and the days somebody named, now that busy days alone no
        // longer earn a card.
        case .day: return "A DAY TO REMEMBER"
        case .revisit: return "YOU HAVEN'T BEEN IN A WHILE"
        case .mediaType: return "EVERYTHING OF ONE KIND"
        case .season: return "LOOKING BACK"
        case .recentlyDeleted: return "REMOVED"
        case .recentlyAdded: return "JUST ARRIVED"
        case .favorites: return "YOUR FAVORITES"
        case .person: return "SOMEONE YOU KNOW"
        case .together: return "TOGETHER"
        }
    }
}

/// Everything one section of the Albums page chose its few cards from: every
/// trip, or every holiday and occasion. The page's cards, in its columns.
///
/// Read live from the page's store rather than handed a copy, so naming a day
/// from here renames it here as well as on the page underneath.
struct CollectionListView: View {
    @Bindable var session: AppSession
    let space: SpaceDTO
    let title: String
    let store: CollectionsStore
    /// Which cards of the page's answer this screen lists: a key path for a
    /// section the page names, a closure for a shared library's row.
    let list: (CollectionsResponse) -> [CollectionSummary]?

    @State private var naming: CollectionSummary?

    private var rows: [CollectionSummary] { store.page.flatMap(list) ?? [] }

    var body: some View {
        GeometryReader { proxy in
            let layout = CollectionsLayout(width: proxy.size.width)
            let side = layout.side(.medium)
            ScrollView {
                LazyVGrid(columns: layout.columns(.medium), alignment: .leading, spacing: layout.gap) {
                    ForEach(rows) { row in
                        NavigationLink {
                            CollectionDetailView(session: session, space: space, collection: row)
                        } label: {
                            CollectionTile(
                                title: row.title, detail: row.dateLine, width: side
                            ) {
                                CollectionCover(
                                    covers: row.covers, loader: session.loader, size: 512
                                )
                            }
                        }
                        .contentButton(.card)
                        .nameable(row) { naming = $0 }
                    }
                }
                .padding(.horizontal, layout.margin)
                .padding(.vertical, CollectionsLayout.pagePadding)
                .underScreenTitle(spacing: CollectionsLayout.titleSpacing)
            }
        }
        .screenTitle(title)
        // The floating tab bar is drawn over this — see `FloatingTabBar`.
        .floatingTabBarClearance()
        #if !os(tvOS)
        .sheet(item: $naming) { collection in
            NameOccasionSheet(
                session: session, spaceID: space.id, collection: collection
            ) { changed in
                naming = nil
                if changed { Task { await store.refresh() } }
            }
        }
        #endif
        // Its covers are the page's, and hold still with them.
        .holdsCovers(store)
    }
}

/// The photos inside one collection.
///
/// Flat and date-ordered, like search results: a collection is not a library,
/// and day headers over fourteen photos from one afternoon would be more chrome
/// than content. Ascending here rather than descending — a day reads forward.
struct CollectionDetailView: View {
    @Bindable var session: AppSession
    let space: SpaceDTO
    let collection: CollectionSummary
    /// Drawn above the photos, for a page with more to say than a subtitle:
    /// a person's face, name and questions.
    var header: AnyView? = nil
    /// What a long press on one photo offers, for a page with something to
    /// offer: "Not Emma" on hers.
    var photoActions: ((TimelineItem) -> AnyView)? = nil
    /// Moved by the page above to load again, for a change this device made
    /// that `FollowsOwnChanges` doesn't hear about.
    var revision = 0

    @State private var items: [TimelineItem] = []
    /// Where the next page starts, for a collection that comes a page at a
    /// time: a person's photos. Nil once everything is here.
    @State private var nextOffset: Int?
    /// A reload supersedes both the previous load and any page it was adding.
    @State private var generation = 0
    @State private var isLoading = true
    private enum Failure {
        case unavailable
        case other(String)
    }
    @State private var failure: Failure?
    /// Everything, rather than the highlights. Off whenever a collection
    /// opens: a week away is 400 photos, and the best 30 are the way in.
    @State private var showAll = false
    /// Whether the server could choose highlights for this collection, which
    /// it can only once enough of it has been analyzed. Until then, or from a
    /// server that predates them, there's no toggle and everything shows.
    @State private var highlightsAvailable = false
    @State private var total = 0
    /// The collection `items` belongs to, so switching between highlights and
    /// everything doesn't blank the grid the way switching collections must.
    @State private var loadedKey: String?
    #if os(iOS)
    /// The library's viewer, over the app. See `OverlayViewer`.
    @Environment(\.overlayViewer) private var overlay
    @State private var tiles = GridTiles()
    #endif

    private let spacing: CGFloat = PhotoGridMetrics.spacing
    private static let highlightCount = 30

    private var isSocial: Bool { collection.kind == .mediaType && collection.key == "social" }

    private var actions: ((TimelineItem) -> AnyView)? {
        #if !os(tvOS)
        if isSocial, space.id == session.personalSpace?.id,
           collection.spaceID == nil || collection.spaceID == space.id,
           session.supports(SubmitSocialReadingsRequest.capability) {
            return { item in
                AnyView(Button("Not Social Media", systemImage: "minus.circle") {
                    excluding = item
                })
            }
        }
        #endif
        return photoActions
    }

    #if !os(tvOS)
    @State private var excluding: TimelineItem?
    @State private var exclusionFailed = false

    private func exclude(_ item: TimelineItem) async {
        do {
            guard let client = session.client else { throw URLError(.notConnectedToInternet) }
            let result = try await client.setSocialExclusions(
                spaceID: space.id, SocialExclusionsRequest(assetIDs: [item.assetID], excluded: true)
            )
            guard result.accepted > 0 else { throw URLError(.resourceUnavailable) }
            // The write also schedules a refresh through FollowsOwnChanges.
            // It can beat us back, or the Mac can already be on another row.
            guard loadedKey == cardID else { return }
            let before = items.count
            items.removeAll { $0.assetID == item.assetID }
            let removed = before - items.count
            total = max(0, total - removed)
            if let offset = nextOffset { nextOffset = max(0, offset - removed) }
        } catch {
            if loadedKey == cardID { exclusionFailed = true }
        }
    }
    #endif

    /// Even an older card with no space of its own belongs to just one page.
    private var cardID: String { "\(space.id)/\(collection.id)" }

    private var source: CollectionSource {
        collection.source(libraries: session.spaces, albums: session.albumStore().albums)
    }

    /// The page can get here ahead of the album list. Give it one chance
    /// to catch up before saying the album is gone.
    private func resolveSource() async throws -> SpaceDTO? {
        var result = source
        if result == .missing {
            try await session.albumStore().refreshForLookup()
            result = source
        }
        switch result {
        case .page: return space
        case .known(let library): return library
        case .missing: return nil
        }
    }

    /// Whether the album takes in the family's photos: one on your own page,
    /// or one found in the family's photos. A shared library's own albums are
    /// that library's alone, as the counts on its page are.
    private var withFamily: Bool {
        collection.spaceID != nil || space.kind == .personal
    }

    /// The library one photo is in, which everything the viewer does to it
    /// (delete, favorite, share, add to an album) is done in. An album from
    /// the family's photos holds photos from several libraries. See
    /// `AppSession.library(of:known:)`, which All Photos shares.
    private func space(of item: TimelineItem) -> SpaceDTO {
        session.library(of: item, known: collection.spaceID == nil ? space : nil)
    }

    /// Things that happened, as opposed to filters. Favorites are already a
    /// person's own pick, and a media type is a filter rather than an event.
    private var offersHighlights: Bool {
        switch collection.kind {
        case .onThisDay, .trip, .day, .anniversary, .season, .revisit:
            return collection.count > Self.highlightCount
        default:
            return false
        }
    }

    var body: some View {
        Group {
            if loadedKey != cardID || (isLoading && items.isEmpty) {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).remoteStop()
            } else if case .unavailable = failure {
                ContentUnavailableView(
                    "Album Not Available", systemImage: "photo.on.rectangle",
                    description: Text("It may have been deleted, or you're no longer in it.")
                )
                .emptyPage()
            } else if case .other(let failure) = failure, items.isEmpty {
                ContentUnavailableView(
                    "Can't Open This", systemImage: "wifi.slash", description: Text(failure)
                )
                .emptyPage()
            } else if isSocial && items.isEmpty && nextOffset == nil {
                ContentUnavailableView(
                    "No Social Media", systemImage: "bubble.left.and.bubble.right",
                    description: Text("Posts you save or capture in screenshots will appear here.")
                )
                .emptyPage()
            } else {
                grid
            }
        }
        // A person's page says their name over its photos already.
        .screenTitle(collection.title, onTV: header == nil ? collection.title : "")
        #if !os(tvOS)
        .alert("Not Social Media?", isPresented: Binding(
            get: { excluding != nil }, set: { if !$0 { excluding = nil } }
        ), presenting: excluding) { item in
            Button("Remove from Album", role: .destructive) { Task { await exclude(item) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This item will leave Social Media for good. It will stay in your library.")
        }
        .alert("Couldn’t Remove from Social Media", isPresented: $exclusionFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The item is still in the album. Please try again.")
        }
        #endif
        // The floating tab bar is drawn over this — see `FloatingTabBar`.
        .floatingTabBarClearance()
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        // Keyed to the collection, not a bare `.task`. On iOS every media type
        // is a fresh push, so an unkeyed task ran once per screen and was fine.
        // The Mac sidebar reuses this one view across every media-type row,
        // handing it a new `collection` in place — and a bare `.task` never
        // re-fires on an input change, only on appear. So the grid kept the
        // previous type's photos until you left for Library and came back, which
        // rebuilt the view. Keying the load to the collection restarts it the
        // moment the row changes. The highlights switch is part of the key, so
        // flipping it loads the other set.
        .task(id: "\(cardID)#\(showAll)#\(revision)") { await load() }
        // A photo deleted from the viewer drops out of the trip it was in, and
        // one restored comes back to it. See `FollowsOwnChanges`.
        .modifier(FollowsOwnChanges(session: session) { await load() })
        .id(cardID)
        .onChange(of: cardID) {
            #if !os(tvOS)
            excluding = nil
            exclusionFailed = false
            #endif
            showAll = false
            highlightsAvailable = false
        }
    }

    private var grid: some View {
        GeometryReader { proxy in
            #if os(iOS)
            StagedGridReader(tiles: tiles) {
                ScrollView {
                    stack(width: proxy.size.width)
                        .stagedGridContent(tiles)
                }
                .stagedGridScroller(tiles)
            }
            #else
            ScrollView {
                stack(width: proxy.size.width).underScreenTitle()
            }
            #endif
        }
    }

    private func stack(width: CGFloat) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if let header {
                header
            }
            if let subtitle = collection.subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    #if os(tvOS)
                    // Under the page's title, and clear of the photos.
                    .padding(.horizontal, 14)
                    .padding(.bottom, 30)
                    #else
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    #endif
            }

            if highlightsAvailable {
                Picker("Show", selection: $showAll) {
                    Text("Highlights").tag(false)
                    Text("All \(total)").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }

            PhotoGridSection(
                entries: items.map { GridEntry.item($0) },
                width: width,
                targetHeight: PhotoGridMetrics.targetRowHeight(for: .day),
                spacing: spacing,
                columns: TimelineZoom.day.columns
            ) { entry, size in
                if case .item(let item) = entry {
                    tile(item, size: size)
                        .modifier(PhotoActions(item: item, actions: actions))
                }
            }
            .padding(.horizontal, spacing)

            // The next page, asked for as the end comes into view.
            if nextOffset != nil, !isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .task(id: nextOffset) { await loadMore() }
            }
        }
    }

    /// Opens over the grid the way the library's tiles do. See
    /// `OverlayViewer`.
    @ViewBuilder
    private func tile(_ item: TimelineItem, size: CGSize) -> some View {
        #if os(iOS)
        if let overlay {
            PhotoCell(item: item, loader: session.loader, size: size)
                .stagedTile(item.id, in: tiles, stage: overlay.stage)
                .contentShape(Rectangle())
                .onTapGesture { open(item, on: overlay) }
        } else {
            pushed(item, size: size)
        }
        #else
        pushed(item, size: size)
        #endif
    }

    private func pushed(_ item: TimelineItem, size: CGSize) -> some View {
        NavigationLink {
            AssetDetailView(
                item: item, space: space(of: item), session: session,
                pageItems: items
            )
            .spaces(space(of:))
        } label: {
            PhotoCell(item: item, loader: session.loader, size: size)
        }
        .contentButton(.photo)
    }

    #if os(iOS)
    private func open(_ item: TimelineItem, on overlay: OverlayViewer) {
        overlay.open(
            OpenedPhoto(item: item, dayItems: [], pageItems: items),
            from: tiles, session: session
        ) { [tiles] opened in
            AssetDetailView(
                item: opened.item, space: space(of: opened.item), session: session,
                pageItems: opened.pageItems,
                onFocus: { overlay.follow($0, in: tiles) }
            )
            .spaces(space(of:))
            .staged(on: overlay.stage)
        }
    }
    #endif

    private func load() async {
        guard !Task.isCancelled, let client = session.client else { return }
        generation += 1
        let request = generation
        isLoading = true
        // Drop the outgoing collection's photos before fetching, so switching
        // sidebar rows shows *this* collection loading rather than the last
        // one's grid sitting under the new title for a beat. On first appearance
        // `items` is already empty, so this is a no-op there. Switching between
        // highlights and everything keeps the grid up until the other arrives.
        if loadedKey != cardID {
            loadedKey = cardID
            items = []
            nextOffset = nil
        }
        failure = nil
        defer { if request == generation { isLoading = false } }
        let wantHighlights = offersHighlights && !showAll
        // Coming back to the same collection — a photo taken out of it, say —
        // brings back as many pages as were showing, so the grid doesn't
        // shrink to its first page under someone halfway down it.
        let showing = items.count
        do {
            let resolved = try await resolveSource()
            guard !Task.isCancelled, request == generation else { return }
            guard let source = resolved else { return unavailable() }
            var page = try await client.collectionItems(
                spaceID: source.id, kind: collection.kind, key: collection.key,
                highlights: wantHighlights ? Self.highlightCount : nil, family: withFamily
            )
            guard !Task.isCancelled, request == generation else { return }
            var fetched = page.items
            while fetched.count < showing, let offset = page.nextOffset {
                page = try await client.collectionItems(
                    spaceID: source.id, kind: collection.kind, key: collection.key, offset: offset,
                    family: withFamily
                )
                guard !Task.isCancelled, request == generation else { return }
                fetched += page.items
            }
            items = fetched
            total = page.total
            nextOffset = page.nextOffset
            if wantHighlights { highlightsAvailable = page.items.count < page.total }
        } catch {
            guard !Task.isCancelled, request == generation else { return }
            failed(error)
        }
    }

    private func loadMore() async {
        guard !Task.isCancelled, loadedKey == cardID, !isLoading,
              let client = session.client, let offset = nextOffset else { return }
        let request = generation
        do {
            let resolved = try await resolveSource()
            guard !Task.isCancelled, request == generation else { return }
            guard let source = resolved else { return unavailable() }
            let page = try await client.collectionItems(
                spaceID: source.id, kind: collection.kind, key: collection.key, offset: offset,
                family: withFamily
            )
            guard !Task.isCancelled, request == generation, offset == nextOffset else { return }
            // A photo can move between pages while they're read; never twice.
            let seen = Set(items.map(\.id))
            items += page.items.filter { !seen.contains($0.id) }
            nextOffset = page.nextOffset
        } catch {
            guard !Task.isCancelled, request == generation, offset == nextOffset else { return }
            failed(error)
        }
    }

    private func failed(_ error: Error) {
        if collection.sourceUnavailable(for: error) {
            unavailable()
        } else {
            failure = .other(ConnectionMonitor.mediaMessage(for: error, state: nil))
        }
    }

    private func unavailable() {
        items = []
        nextOffset = nil
        highlightsAvailable = false
        total = 0
        failure = .unavailable
    }
}

/// A page's long-press actions on one photo, where it has any.
private struct PhotoActions: ViewModifier {
    let item: TimelineItem
    let actions: ((TimelineItem) -> AnyView)?

    func body(content: Content) -> some View {
        if let actions {
            content.contextMenu { actions(item) }
        } else {
            content
        }
    }
}

#if !os(tvOS)
/// Giving a day the name it actually had.
///
/// The library can work out that a day was busy, where it happened and how much
/// of it was video. It cannot work out that it was an engagement party — nothing
/// in a photograph's metadata says so, and a model guessing from faces and
/// scenery would land on "Saturday Afternoon" and be confidently beside the
/// point.
///
/// So the app finds the occasion and the person supplies the meaning, once. That
/// is the thing a library you own can do that a guessing one cannot: be right,
/// and stay right every year afterward.
struct NameOccasionSheet: View {
    let session: AppSession
    let spaceID: UUID
    let collection: CollectionSummary
    let onFinished: (Bool) -> Void

    @State private var name: String
    @State private var everyYear: Bool
    @State private var isSaving = false
    @State private var failure: String?

    /// `everyYear` starts the switch where the caller knows it belongs: on,
    /// from Over the Years, where the thing being named is a date that comes
    /// round. Otherwise a named card's switch says what its name is, and for
    /// one without a name it's suggested from the card.
    init(
        session: AppSession, spaceID: UUID, collection: CollectionSummary,
        everyYear: Bool? = nil,
        onFinished: @escaping (Bool) -> Void
    ) {
        self.session = session
        self.spaceID = spaceID
        self.collection = collection
        self.onFinished = onFinished
        // Pre-filled when renaming, so correcting a typo isn't retyping.
        _name = State(initialValue: collection.isNamed ? collection.title : "")
        // Suggested, not assumed. A date that comes round every year is usually
        // a birthday or an anniversary, and that is worth defaulting to — but a
        // party on the same date once is still a party, so it stays a switch.
        _everyYear = State(
            initialValue: everyYear ?? collection.keptName?.everyYear
                ?? (collection.recursAnnually && !collection.isNamed)
        )
    }

    /// The day the card's name is kept on, or for a new name, or from an older
    /// server, the first day of the run.
    private var day: String {
        collection.keptName?.day ?? collection.key.components(separatedBy: "..").first ?? collection.key
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Sarah's engagement", text: $name)
                        .autocorrectionDisabled(false)
                        .submitLabel(.done)
                        .onSubmit(save)
                } header: {
                    Text("What was this?")
                } footer: {
                    if let subtitle = collection.subtitle {
                        Text(subtitle)
                    }
                }

                Section {
                    Toggle("Every year on this date", isOn: $everyYear)
                } footer: {
                    if collection.recursAnnually {
                        Text(
                            "You have photographs on this date most years — so this "
                            + "is probably a birthday or an anniversary."
                        )
                    } else {
                        Text(
                            "On for a birthday or an anniversary. Off for something "
                            + "that happened once."
                        )
                    }
                }

                if collection.isNamed {
                    Section {
                        Button(role: .destructive) {
                            name = ""
                            // The name it has, whatever the switch says now.
                            if let kept = collection.keptName { everyYear = kept.everyYear }
                            save()
                        } label: {
                            Text("Remove Name")
                        }
                    } footer: {
                        if collection.keptName?.everyYear == true {
                            Text(
                                "Comes off this date in every year. Each goes back to whatever "
                                + "the library works out for it."
                            )
                        } else {
                            Text("The day goes back to whatever the library works out for it.")
                        }
                    }
                }

                if let failure {
                    Section {
                        Label(failure, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
            .disabled(isSaving)
            .navigationTitle(collection.isNamed ? "Rename" : "Name This Day")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onFinished(false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private func save() {
        guard let client = session.client else { return }
        isSaving = true
        failure = nil
        Task {
            defer { isSaving = false }
            do {
                try await client.nameOccasion(
                    spaceID: spaceID, day: day, name: name, everyYear: everyYear,
                    showing: collection.keptName
                )
                onFinished(true)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
#endif

extension View {
    /// Adds "Name this day" to a card, without adding anything to the card.
    ///
    /// A context menu rather than a visible button: the page's whole argument is
    /// that it shows few things, and hanging a control off every row to support
    /// an action most people take once would undo that. Long-press is where iOS
    /// keeps secondary actions, and it costs the layout nothing.
    @ViewBuilder
    func nameable(
        _ collection: CollectionSummary,
        onName: @escaping (CollectionSummary) -> Void
    ) -> some View {
        #if os(tvOS)
        self
        #else
        // A day found in a shared library is named there, by the people it
        // belongs to; naming it here would name this library's day.
        if collection.spaceID != nil {
            self
        } else {
            contextMenu {
                Button {
                    onName(collection)
                } label: {
                    Label(
                        collection.isNamed ? "Rename" : "Name This Day",
                        systemImage: collection.isNamed ? "pencil" : "textformat"
                    )
                }
            }
        }
        #endif
    }
}

#if !os(tvOS)
/// What was removed, and the way back: everything still recoverable, from your
/// own library, every shared library and every album shared with people, in one
/// folder.
///
/// The NAS keeps each of those apart. For a day this page did too, with a
/// switch from Personal to Family Shared, and the owner asked why it wasn't one
/// folder, when people will have several shared albums (2027-01-01). A shared
/// one's tile has the two-people badge it has in All Photos, and everything
/// done to an item is done in its own library, by that library's rules. See
/// `RecentlyDeletedFolder`.
///
/// Laid out the way Photos lays out the same room, because it is the one
/// people already know: a count, every item with the days it has left, and
/// Select — which is where Recover All and Delete All live, the two things this
/// page exists for. It used to have no Select at all: tapping a tile quietly
/// toggled it, every unpicked tile was drawn at half opacity, and the only hint
/// was a footnote telling you to select with a button that wasn't there.
///
/// Tapping an item opens it, full size, with Delete and Recover under it, as in
/// Photos; Select starts a selection. A NAS from before deleted items could be
/// opened serves only their thumbnails, so there a tap starts a selection with
/// the item, as it always did.
///
/// Not on a television, which is for watching: it could recover nothing, and
/// showed only what had been thrown away.
struct RecentlyDeletedView: View {
    @Bindable var session: AppSession

    /// What each library last answered. One that can't be reached for a moment
    /// keeps its photos on screen.
    @State private var answers: [UUID: [TimelineItem]] = [:]
    /// All of them together, the last deleted first.
    @State private var items: [TimelineItem] = []
    /// How many times the NAS has been asked, so a slow answer never replaces
    /// a newer one.
    @State private var asks = 0
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var notice: String?
    @State private var isSelecting = false
    /// Each one's own id, not its file's: the same file can be here twice,
    /// deleted from your library and from a shared one.
    @State private var picked: Set<UUID> = []
    @State private var working: Action?
    @State private var confirming: Action?
    /// The item open full size. See `DeletedItemViewer`.
    @State private var opened: TimelineItem?
    /// What went wrong last, shown under the count. Successes say nothing,
    /// as in Photos: the tiles leaving the grid are the answer.
    @State private var failure: String?
    #if os(macOS)
    /// For telling a double-click (open) from a click (select), and where a
    /// Shift-click range starts. See `macClick`.
    @State private var lastClickAt = Date.distantPast
    @State private var lastClickedID: UUID?
    @State private var anchorID: UUID?
    #endif
    #if os(iOS)
    /// The library's viewer, over the app. See `OverlayViewer`.
    @Environment(\.overlayViewer) private var overlay
    @State private var tiles = GridTiles()
    #endif

    private let spacing: CGFloat = PhotoGridMetrics.spacing

    var body: some View {
        content
            .screenTitle("Recently Deleted")
            #if os(iOS)
            // Large, as Photos titles this room, with the count under it.
            .navigationBarTitleDisplayMode(.large)
            .sensoryFeedback(.selection, trigger: picked)
            #endif
            #if os(macOS)
            // Photos on the Mac: no Select mode. A click picks, the toolbar's
            // Recover and Delete act on what's picked — Delete All when nothing
            // is — and the subtitle says how many and when they're from.
            .navigationSubtitle(macSubtitle)
            .toolbar { macToolbar }
            .background { macShortcuts }
            .alert(
                macDeleteTitle,
                isPresented: Binding(
                    get: { confirming != nil },
                    set: { if !$0 { confirming = nil } }
                ),
                presenting: confirming
            ) { action in
                Button("Delete From NAS", role: .destructive) { perform(action) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(sharedNote + "This action can't be undone." + keptNote)
            }
            .sheet(item: $opened) { item in
                viewer(opening: item).frame(minWidth: 760, minHeight: 560)
            }
            #else
            // Photos on the iPhone: Select turns on picking; the floating tab
            // bar steps aside for a pill that says what's picked, and Delete
            // and Recover live in the ••• menu, which asks before anything
            // goes for good. See `FloatingTabBar`.
            .floatingTabBarClearance(when: !isSelecting)
            .floatingTabBarHidden(while: isSelecting)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isSelecting { selectionPill }
            }
            .toolbar { toolbar }
            .fullScreenCover(item: $opened) { item in viewer(opening: item) }
            #endif
            .task {
                // Any album shared with you since this device last looked.
                await session.albumStore().refreshIfStale()
            }
            // Again when you join a shared library or album, or leave one.
            .task(id: Set(libraries.map(\.id))) {
                // Whether a tap can open an item. Asked once per sign-in.
                await session.loadCapabilities()
                await load()
            }
    }

    private var libraries: [SpaceDTO] { session.recentlyDeletedLibraries }

    /// From a shared library or album, rather than your own library.
    private func isShared(_ item: TimelineItem) -> Bool {
        item.spaceID != session.personalSpace?.id
    }

    @ViewBuilder
    private var content: some View {
        if items.isEmpty {
            nothingToShow
        } else {
            #if os(macOS)
            macGrid
            #else
            grid
            #endif
        }
    }

    /// On its way, out of reach, or empty.
    @ViewBuilder
    private var nothingToShow: some View {
        if isLoading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).remoteStop()
        } else if let loadError {
            // Not "Nothing Removed": an unreachable NAS used to land here as an
            // empty bin, which is a false answer to the question on screen.
            ContentUnavailableView {
                Label("Couldn't Load Recently Deleted", systemImage: "exclamationmark.icloud")
            } description: {
                Text(loadError)
            } actions: {
                Button("Try Again") { Task { await load() } }
            }
            .emptyPage(hasButton: true)
        } else {
            ContentUnavailableView {
                Label("No Recently Deleted Items", systemImage: "trash")
            } description: {
                Text(
                    // What anyone in a shared one deleted is here, not only yours.
                    (libraries.count > 1
                        ? "Items deleted from your library, and from shared libraries and albums, stay"
                        : "Items you delete stay")
                    + " here for \(Retention.days) days before they're deleted for good."
                )
            }
            .emptyPage()
        }
    }

    #if os(iOS)
    private var grid: some View {
        GeometryReader { proxy in
            StagedGridReader(tiles: tiles) {
                ScrollView {
                    stack(width: proxy.size.width)
                        .stagedGridContent(tiles)
                }
                .stagedGridScroller(tiles)
                // In a task of its own. `load` says it's loading, the page is drawn
                // again, and that cancels the pull's own task before the NAS is
                // asked, so the pull did nothing.
                .refreshable {
                    await Task {
                        await session.albumStore().refreshIfStale()
                        await load()
                    }.value
                }
            }
        }
    }

    private func stack(width: CGFloat) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            header
            PhotoGridSection(
                entries: items.map { GridEntry.item($0) },
                width: width,
                targetHeight: PhotoGridMetrics.targetRowHeight(for: .day),
                spacing: spacing,
                columns: TimelineZoom.day.columns
            ) { entry, size in
                if case .item(let item) = entry {
                    tile(item, size: size)
                }
            }
            .padding(.horizontal, spacing)
        }
    }

    /// Under the title. On the iPhone nothing but what went wrong, when
    /// something did: he wanted the page clean, just the title and the
    /// photos, so no count. Successes say nothing either — the tiles leaving
    /// the grid are the answer.
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let wrong = failure ?? loadError {
                Text(wrong)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 12)
    }

    /// Photos' tile here: the days left written across the foot of the
    /// picture, and on a picked tile the check in that corner instead.
    private func tile(_ item: TimelineItem, size: CGSize) -> some View {
        let isPicked = picked.contains(item.id)
        return PhotoCell(item: item, loader: session.loader, size: size)
            .overlay {
                if isPicked { Rectangle().fill(.white.opacity(0.15)) }
            }
            .overlay(alignment: .bottom) {
                // A soft fade under the count, as Photos has, so white text
                // reads on a light picture too.
                if !isPicked, item.daysUntilPurge != nil {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.45)],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: min(size.height * 0.35, 48))
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if !isPicked, let days = item.daysUntilPurge {
                    Text(days <= 0 ? "Today" : days == 1 ? "1 day" : "\(days) days")
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 3)
                        .padding(.bottom, 6)
                        .accessibilityLabel(
                            days == 1 ? "Deleted forever in 1 day" : "Deleted forever in \(days) days"
                        )
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if isPicked {
                    SelectionMark(isPicked: true).padding(6)
                } else if isShared(item) {
                    // Here, over the fade, rather than the cell's own under it.
                    PhotoCell.familyMark
                }
            }
            .stagedTile(item.id, in: tiles, stage: overlay?.stage)
            .contentShape(Rectangle())
            .onTapGesture { tap(item) }
            .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
    #endif

    // MARK: - Selecting

    private enum Action: Equatable {
        case recover(all: Bool)
        case delete(all: Bool)
    }

    private var isWorking: Bool { working != nil }

    /// What this person may delete for good: the same rule as removing it,
    /// `SpacePermissions.mayRemove`, which the NAS holds to as well. Putting it
    /// back is anyone's who can add to the library it was in, and nothing is
    /// here from any other.
    private func removable(among items: [TimelineItem]) -> [TimelineItem] {
        let known = Dictionary(libraries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let user = session.user?.id
        return items.filter {
            known[$0.spaceID]?.allowsRemoving(addedBy: $0.uploadedBy, by: user) ?? false
        }
    }

    private func mayDelete(_ item: TimelineItem) -> Bool {
        !removable(among: [item]).isEmpty
    }

    /// What an action is about: what is picked, or everything.
    private var targetItems: [TimelineItem] { picked.isEmpty ? items : pickedItems }
    private var targetCount: Int { picked.isEmpty ? items.count : picked.count }

    /// As much of it as this person may delete.
    private var deletable: [TimelineItem] { removable(among: targetItems) }

    /// `whole`, unless some of it has to stay: then how much goes, counted as
    /// the library's own Delete counts it.
    private func deleteLabel(_ whole: String) -> String {
        deletable.count == targetCount ? whole
            : "Delete \(deletable.count.formatted()) of \(countText(targetItems, total: targetCount))"
    }

    /// Said before anything happens, when some of it will stay.
    private var keptNote: String {
        switch targetCount - deletable.count {
        case ...0: ""
        case 1: "\n\nOne other was added by someone else, so it stays."
        case let kept: "\n\n\(kept.formatted()) others were added by other people, so they stay."
        }
    }

    /// Said before anything is deleted for good, when other people lose it too.
    private var sharedNote: String {
        let going = deletable
        let shared = going.filter(isShared)
        guard !shared.isEmpty else { return "" }
        let place = places(of: shared)
        if shared.count == going.count {
            return "\(going.count == 1 ? "It'll" : "They'll") be gone for everyone in \(place). "
        }
        return "The \(shared.count == 1 ? "one" : shared.count.formatted()) from \(place) "
            + "will be gone for everyone there. "
    }

    /// Where these were deleted from, by name, or how many places past three.
    private func places(of items: [TimelineItem]) -> String {
        let ids = Set(items.map(\.spaceID))
        let names = libraries.filter { ids.contains($0.id) }.map(\.name)
        return names.count > 3
            ? "\(names.count) shared libraries and albums"
            : names.formatted(.list(type: .and))
    }

    private func tap(_ item: TimelineItem) {
        guard !isWorking else { return }
        if !isSelecting, session.supports(ServerCapability.deletedPreview) {
            #if os(iOS)
            // Over the grid, as the library opens a photo. See `OverlayViewer`.
            if let overlay {
                overlay.open(
                    OpenedPhoto(item: item, dayItems: [], pageItems: items),
                    from: tiles, session: session
                ) { opened in
                    viewer(opening: opened.item).staged(on: overlay.stage)
                }
                return
            }
            #endif
            opened = item
            return
        }
        notice = nil
        isSelecting = true
        if picked.contains(item.id) {
            picked.remove(item.id)
        } else {
            picked.insert(item.id)
        }
    }

    private func viewer(opening item: TimelineItem) -> DeletedItemViewer {
        DeletedItemViewer(
            session: session, items: items, opening: item,
            sharedIn: { isShared($0) ? session.library(of: $0).name : nil },
            mayDelete: mayDelete,
            onRecover: { try await act(.recover(all: false), on: $0) },
            onDelete: { try await act(.delete(all: false), on: $0) },
            onDone: { opened = nil }
        )
    }

    /// One item recovered or deleted from the viewer. Said on this page too,
    /// for when the viewer closes.
    private func act(_ action: Action, on item: TimelineItem) async throws {
        guard let client = session.client else { return }
        for batch in RecentlyDeletedFolder.batches([item]) {
            _ = try await send(action, batch, to: client)
        }
        switch action {
        case .recover: notice = "1 item recovered."
        case .delete: notice = "1 item deleted permanently."
        }
        await load()
    }

    /// Asks the library these were in to put them back, or to delete them for
    /// good. How many it did.
    private func send(
        _ action: Action, _ batch: RecentlyDeletedFolder.Batch, to client: FrameStationClient
    ) async throws -> Int {
        let files = batch.items.map(\.assetID)
        switch action {
        case .delete:
            return try await client.purge(spaceID: batch.spaceID, assetIDs: files).updated
        case .recover:
            let result = try await client.restore(spaceID: batch.spaceID, assetIDs: files)
            // Back in the album as well as in its space. Deleted from the
            // album's grid it never left the album, and this changes nothing;
            // taken out with Remove from Album, it did.
            if let album = session.albumStore().albums.first(where: {
                $0.isSharedWithPeople && $0.spaceID == batch.spaceID
            }) {
                _ = try? await client.addToAlbum(
                    album.id, AlbumAssetsRequest(spaceAssetIDs: batch.items.map(\.id))
                )
            }
            return result.updated
        }
    }

    private func endSelection() {
        isSelecting = false
        picked.removeAll()
    }

    #if os(iOS)
    /// Select, and while selecting the ••• menu and ×, as in Photos. The menu
    /// holds Delete and Recover — Delete All and Recover All with nothing
    /// picked — and the question before a permanent delete pops out of it.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if isSelecting {
            ToolbarItem(placement: .primaryAction) {
                actionsMenu
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    endSelection()
                } label: {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel("Done Selecting")
                .disabled(isWorking)
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                Button("Select") {
                    failure = nil
                    isSelecting = true
                }
                .disabled(items.isEmpty)
            }
        }
    }

    private var actionsMenu: some View {
        Menu {
            if picked.isEmpty {
                if !deletable.isEmpty {
                    Button(role: .destructive) {
                        confirming = .delete(all: true)
                    } label: {
                        Label(deleteLabel("Delete All"), systemImage: "trash")
                    }
                }
                Button {
                    confirming = .recover(all: true)
                } label: {
                    Label("Recover All", systemImage: "arrow.up.bin")
                }
            } else {
                if !deletable.isEmpty {
                    Button(role: .destructive) {
                        confirming = .delete(all: false)
                    } label: {
                        Label(deleteLabel("Delete"), systemImage: "trash")
                    }
                }
                // Putting back what you picked doesn't ask: deleting it
                // again undoes it.
                Button {
                    perform(.recover(all: false))
                } label: {
                    Label("Recover", systemImage: "arrow.up.bin")
                }
            }
        } label: {
            if isWorking {
                ProgressView()
            } else {
                Image(systemName: "ellipsis")
            }
        }
        .accessibilityLabel("Actions")
        .disabled(isWorking || items.isEmpty)
        // Attached to the menu so it points from there, the way Photos'
        // "These photos will be permanently deleted" does.
        .confirmationDialog(
            "",
            isPresented: Binding(
                get: { confirming != nil },
                set: { if !$0 { confirming = nil } }
            ),
            titleVisibility: .hidden,
            presenting: confirming
        ) { action in
            switch action {
            case .delete:
                Button("Delete From NAS", role: .destructive) { perform(action) }
            case .recover:
                Button("Recover \(countText(targetItems, total: targetCount))") { perform(action) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(confirmationMessage(action))
        }
    }

    /// "Select Items", then "2 Photos Selected" — where the tab bar was.
    private var selectionPill: some View {
        Group {
            if isWorking {
                ProgressView()
            } else {
                Text(
                    picked.isEmpty
                        ? "Select Items"
                        : countText(pickedItems, total: picked.count) + " Selected"
                )
                .monospacedDigit()
                .contentTransition(.numericText())
            }
        }
        .font(.headline)
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .glassBackground(in: Capsule(), interactive: false, fallback: .regularMaterial)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }

    private func confirmationMessage(_ action: Action) -> String {
        switch action {
        case .delete:
            let n = deletable.count
            let noun = kindNoun(deletable, plural: n != 1).lowercased()
            // Counted when it isn't all of them: "these" would be the lot.
            let what = n != targetCount ? "\(n.formatted()) \(noun)"
                : n == 1 ? "This \(noun)" : "These \(noun)"
            return "\(what) will be permanently deleted. \(sharedNote)This action can't be undone." + keptNote
        case .recover:
            let n = targetCount
            let noun = kindNoun(targetItems, plural: n != 1).lowercased()
            if n == 1 { return "This \(noun) goes back to \(places(of: targetItems))." }
            return Set(targetItems.map(\.spaceID)).count == 1
                ? "These \(noun) go back to \(places(of: targetItems))."
                : "These \(noun) each go back to the library or album they were deleted from."
        }
    }
    #endif

    private var pickedItems: [TimelineItem] {
        items.filter { picked.contains($0.id) }
    }

    /// "29 Photos", "3 Videos", "5 Items" — Photos names the kind when
    /// they're all one kind.
    private func countText(_ subset: [TimelineItem], total: Int) -> String {
        "\(total.formatted()) \(kindNoun(subset, plural: total != 1))"
    }

    private func kindNoun(_ subset: [TimelineItem], plural: Bool) -> String {
        let noun: String
        if !subset.isEmpty, subset.allSatisfy({ $0.mediaType == .video }) {
            noun = "Video"
        } else if !subset.isEmpty, subset.allSatisfy({ $0.mediaType != .video }) {
            noun = "Photo"
        } else {
            noun = "Item"
        }
        return plural ? noun + "s" : noun
    }

    /// What an action takes: of what's picked, or of everything here.
    private func taken(by action: Action) -> [TimelineItem] {
        switch action {
        case .recover: targetItems
        case .delete: deletable
        }
    }

    private func perform(_ action: Action) {
        guard let client = session.client, !isWorking else { return }
        let all = picked.isEmpty
        let first = taken(by: action)
        guard !first.isEmpty else { return }
        working = action
        failure = nil
        // The libraries that were asked about, whichever you're in by the end.
        let asked = Set(first.map(\.spaceID))
        Task {
            var going = first
            var total = 0
            do {
                while !going.isEmpty {
                    var done = 0
                    for batch in RecentlyDeletedFolder.batches(going) {
                        done += try await send(action, batch, to: client)
                    }
                    total += done
                    // "All" means all, not the first page: a library answers
                    // with at most 500, and a fuller bin has more behind them.
                    guard all, done > 0 else { break }
                    await load()
                    going = taken(by: action).filter { asked.contains($0.spaceID) }
                }
                switch action {
                case .recover:
                    notice = total == 1 ? "1 item recovered." : "\(total) items recovered."
                case .delete:
                    notice = total == 1
                        ? "1 item deleted permanently." : "\(total) items deleted permanently."
                }
            } catch {
                notice = "That didn't finish: \(error.localizedDescription)"
                failure = notice
            }
            working = nil
            endSelection()
            await load()
        }
    }

    #if os(macOS)
    // MARK: - Mac

    /// Square tiles with the days left written under each, and the count and
    /// what it means at the foot of the window — Photos' own layout for this
    /// room on the Mac.
    private var macGrid: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    LazyVGrid(
                        columns: [
                            GridItem(
                                .adaptive(minimum: 160, maximum: 240),
                                spacing: 2, alignment: .top
                            )
                        ],
                        spacing: 2
                    ) {
                        ForEach(items) { item in macTile(item) }
                    }
                    .padding(.horizontal, 2)
                    Spacer(minLength: 24)
                    macFooter
                }
                .frame(minHeight: proxy.size.height)
                // A click between tiles clears the selection, as in Photos.
                // The tiles' own clicks win over this one.
                .contentShape(Rectangle())
                .onTapGesture { picked.removeAll() }
            }
        }
    }

    /// Picked the way the library grid shows it: the check at the corner and
    /// the accent border.
    private func macTile(_ item: TimelineItem) -> some View {
        let isPicked = picked.contains(item.id)
        return VStack(spacing: 6) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    GeometryReader { proxy in
                        PhotoCell(
                            item: item, loader: session.loader, size: proxy.size,
                            familyBadge: isShared(item)
                        )
                    }
                }
                .clipped()
                .overlay(alignment: .topLeading) {
                    if isPicked { SelectionMark(isPicked: true).padding(5) }
                }
                .overlay {
                    if isPicked {
                        RoundedRectangle(cornerRadius: 3)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                    }
                }
            Text(macDaysLeft(item))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.bottom, 12)
        .contentShape(Rectangle())
        .onTapGesture { macClick(item) }
        .contextMenu { macMenu(for: item) }
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }

    private func macDaysLeft(_ item: TimelineItem) -> String {
        guard let days = item.daysUntilPurge else { return "" }
        switch days {
        case ...0: return "Deleting today"
        case 1: return "1 day left"
        default: return "\(days) days left"
        }
    }

    /// The count, what the captions mean, and anything that went wrong.
    private var macFooter: some View {
        VStack(spacing: 4) {
            Text(countText(items, total: items.count))
                .font(.headline)
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(
                "Each item shows the days left before it's deleted. After that, "
                + "it's removed from your NAS for good."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            if let wrong = failure ?? loadError {
                Text(wrong)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 480)
        .padding(.horizontal, 16)
        .padding(.bottom, 20)
    }

    /// A click picks, ⌘ adds or removes, ⇧ picks the run from the last click,
    /// and a second click soon after opens — the library grid's rules.
    private func macClick(_ item: TimelineItem) {
        guard !isWorking else { return }
        let now = Date()
        let isSecondClick = lastClickedID == item.id
            && now.timeIntervalSince(lastClickAt) <= NSEvent.doubleClickInterval
        lastClickAt = now
        lastClickedID = item.id

        if isSecondClick {
            lastClickedID = nil
            if session.supports(ServerCapability.deletedPreview) { opened = item }
            return
        }
        failure = nil
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if picked.contains(item.id) {
                picked.remove(item.id)
            } else {
                picked.insert(item.id)
            }
            anchorID = item.id
        } else if flags.contains(.shift),
                  let anchorID,
                  let from = items.firstIndex(where: { $0.id == anchorID }),
                  let to = items.firstIndex(where: { $0.id == item.id }) {
            picked.formUnion(items[min(from, to)...max(from, to)].map(\.id))
        } else {
            picked = [item.id]
            anchorID = item.id
        }
    }

    /// Right-click on a picked tile acts on everything picked; on any other
    /// tile, on that one alone — the Finder's rule. The selection is set when
    /// an item is chosen, never while the menu is drawn.
    @ViewBuilder
    private func macMenu(for item: TimelineItem) -> some View {
        let targets: Set<UUID> = picked.contains(item.id) ? picked : [item.id]
        let chosen = items.filter { targets.contains($0.id) }
        let going = removable(among: chosen)
        Button {
            picked = targets
            perform(.recover(all: false))
        } label: {
            Label("Recover", systemImage: "arrow.uturn.backward")
        }
        if !going.isEmpty {
            Button(role: .destructive) {
                picked = targets
                confirming = .delete(all: false)
            } label: {
                Label(
                    going.count == chosen.count
                        ? "Delete \(countText(chosen, total: chosen.count))…"
                        : "Delete \(going.count.formatted()) of \(countText(chosen, total: chosen.count))…",
                    systemImage: "trash"
                )
            }
        }
        if session.supports(ServerCapability.deletedPreview) {
            Divider()
            Button("Open") { opened = item }
        }
    }

    @ToolbarContentBuilder
    private var macToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button("Recover") { perform(.recover(all: false)) }
                .disabled(picked.isEmpty || isWorking)
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                confirming = .delete(all: picked.isEmpty)
            } label: {
                if working != nil {
                    ProgressView().controlSize(.small)
                } else {
                    Text(deleteLabel(
                        picked.isEmpty
                            ? "Delete All"
                            : "Delete \(countText(pickedItems, total: picked.count))"
                    ))
                }
            }
            .disabled(deletable.isEmpty || isWorking)
            .help(!items.isEmpty && deletable.isEmpty ? SpacePermissions.purgeRefusal : "")
        }
    }

    /// Keys with no button of their own: ⌘A, Delete (with or without ⌘) and
    /// Escape to let go of the selection.
    private var macShortcuts: some View {
        ZStack {
            Button("Select All") { picked = Set(items.map(\.id)) }
                .keyboardShortcut("a", modifiers: .command)
            Button("Delete", action: macDeletePicked)
                .keyboardShortcut(.delete, modifiers: [])
            Button("Delete", action: macDeletePicked)
                .keyboardShortcut(.delete, modifiers: .command)
            Button("Deselect") { picked.removeAll() }
                .keyboardShortcut(.cancelAction)
        }
        .disabled(isWorking || items.isEmpty)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private func macDeletePicked() {
        guard !picked.isEmpty else { return }
        // A key has nothing on screen to dim, so it says why instead.
        if deletable.isEmpty {
            failure = SpacePermissions.purgeRefusal
        } else {
            confirming = .delete(all: false)
        }
    }

    /// "29 Photos · September 2026", or "5 Photos Selected · …".
    private var macSubtitle: String {
        guard !items.isEmpty else { return "" }
        let count = picked.isEmpty
            ? countText(items, total: items.count)
            : countText(pickedItems, total: picked.count) + " Selected"
        let range = macDateRange
        return range.isEmpty ? count : "\(count) · \(range)"
    }

    /// When the items were taken: "September 2026", "June – September 2026",
    /// "June 2025 – September 2026".
    private var macDateRange: String {
        let dates = items.map(\.capturedAt)
        guard let first = dates.min(), let last = dates.max() else { return "" }
        let calendar = Calendar.current
        let monthYear = Date.FormatStyle().month(.wide).year()
        let sameYear = calendar.isDate(first, equalTo: last, toGranularity: .year)
        if sameYear, calendar.isDate(first, equalTo: last, toGranularity: .month) {
            return first.formatted(monthYear)
        }
        let start = sameYear
            ? first.formatted(Date.FormatStyle().month(.wide))
            : first.formatted(monthYear)
        return "\(start) – \(last.formatted(monthYear))"
    }

    /// "Are you sure you want to delete 29 photos permanently?"
    private var macDeleteTitle: String {
        let subset = deletable
        let n = subset.count
        let noun = kindNoun(subset, plural: n != 1).lowercased()
        let what = n == 1 && targetCount == 1 ? "this \(noun)" : "\(n.formatted()) \(noun)"
        return "Are you sure you want to delete \(what) permanently?"
    }
    #endif

    private func load() async {
        guard session.client != nil else {
            isLoading = false
            return
        }
        asks += 1
        let number = asks
        let libraries = self.libraries
        isLoading = true
        let results = await session.recentlyDeleted(in: libraries)
        // Another request is out, or this page is gone: its answer, not this.
        guard number == asks, !Task.isCancelled else { return }
        isLoading = false

        var failed: [(library: SpaceDTO, error: any Error)] = []
        // A library you've left isn't among these, and its photos go with it.
        var fresh: [UUID: [TimelineItem]] = [:]
        for library in libraries {
            switch results[library.id] {
            case .success(let found):
                fresh[library.id] = found
            case .failure(let error):
                // Keeps what is on screen: a blip shouldn't empty a page of
                // things someone is in the middle of deciding about.
                fresh[library.id] = answers[library.id]
                failed.append((library, error))
            case nil:
                break
            }
        }
        answers = fresh
        let before = Set(items.map(\.id))
        items = RecentlyDeletedFolder.merged(libraries.compactMap { fresh[$0.id] })
        // A question on screen about everything here was about what was here
        // then. Not about more, like an album that has only now answered.
        if picked.isEmpty, !before.isSuperset(of: items.map(\.id)) { confirming = nil }
        session.counted(recentlyDeleted: fresh)

        // Said when something may be missing from the page: a library that has
        // never answered, or, with nothing to show, any that didn't.
        let missing = items.isEmpty ? failed : failed.filter { fresh[$0.library.id] == nil }
        if missing.count == libraries.count {
            loadError = missing.first?.error.localizedDescription
        } else if missing.isEmpty {
            loadError = nil
        } else {
            let names = missing.map(\.library.name).formatted(.list(type: .and))
            loadError = "Couldn't load what was deleted from \(names)."
        }

        // Anything recovered or purged from another device is no longer here
        // to pick.
        picked.formIntersection(items.map(\.id))
        if items.isEmpty { isSelecting = false }
    }
}
#endif

/// Everything of one shape. Behind one door, not twelve: the Albums page's
/// cards, in its columns.
struct MediaTypesView: View {
    @Bindable var session: AppSession
    let space: SpaceDTO
    /// What the Albums page had when this was opened, until the store has
    /// newer. Read from the store after that, so a video deleted from Videos
    /// isn't still counted here on the way back.
    let types: [CollectionSummary]

    private var store: CollectionsStore { session.collectionsStore(for: space.id) }

    var body: some View {
        GeometryReader { proxy in
            let layout = CollectionsLayout(width: proxy.size.width)
            let side = layout.side(.medium)
            ScrollView {
                LazyVGrid(columns: layout.columns(.medium), alignment: .leading, spacing: layout.gap) {
                    ForEach(store.page?.mediaTypes ?? types) { type in
                        NavigationLink {
                            CollectionDetailView(session: session, space: space, collection: type)
                        } label: {
                            CollectionTile(title: type.title, detail: itemsLine(type.count), width: side) {
                                CollectionCover(
                                    covers: type.covers, loader: session.loader, size: 512
                                )
                            }
                        }
                        .contentButton(.card)
                    }
                }
                .padding(.horizontal, layout.margin)
                .padding(.vertical, CollectionsLayout.pagePadding)
                .underScreenTitle(spacing: CollectionsLayout.titleSpacing)
            }
        }
        .screenTitle("Media Types")
        // The floating tab bar is drawn over this — see `FloatingTabBar`.
        .floatingTabBarClearance()
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { Task { await store.refreshIfStale() } }
        .modifier(LiveCounts(session: session) { await store.refreshIfChanged() })
        // Its covers are the page's, and hold still with them.
        .holdsCovers(store)
    }
}
