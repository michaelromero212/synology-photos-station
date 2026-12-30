import FrameStationAPI
import FrameStationKit
import ImageIO
import Observation
import SwiftUI

/// State for one open photo.
///
/// This is an `@Observable` class rather than a pile of `@State` on the view for
/// a specific reason: the Information panel is presented in a `.sheet`, and
/// state read *inside* a sheet's content closure is not reliably tracked — the
/// closure can keep showing the values it saw at presentation time. That cost
/// real debugging time: the request succeeded, the JSON decoded, and the panel
/// still span forever. An observed object, read by a child view with its own
/// body, propagates correctly.
@Observable
@MainActor
final class AssetDetailModel {
    var image: PlatformImage?
    var placeholder: PlatformImage?
    var detail: AssetDetail?
    var detailError: String?
    var imageError: String?
    var isFavorite: Bool
    /// Names of shared spaces this photo has been added to in this session, so
    /// the action can confirm rather than silently succeeding.
    var addedTo: [String] = []
    var addError: String?
    /// A short confirmation for the edits that change nothing on screen —
    /// rating and tagging both happen entirely inside the Information panel,
    /// so without this they look like they did nothing.
    var notice: String?
    /// Loaded once per photo. In a pager the same model is handed back every
    /// time a page scrolls into view, and without this every swipe past a photo
    /// refetches its preview and its detail.
    private var hasLoaded = false
    /// The same, for the full-size preview, which is fetched on its own
    /// schedule — see `loadPreview`.
    private var hasLoadedPreview = false
    private var isLoadingPreview = false
    /// Who the NAS found in it, for someone with People: in their own
    /// library, or in a shared library or shared album they're in (a NAS from
    /// before the family's photos says only for their own). Nil otherwise,
    /// and then no People section.
    var photoPeople: PhotoPeopleResponse?
    private var hasLoadedPeople = false

    let item: TimelineItem
    private let spaceID: UUID

    init(item: TimelineItem, spaceID: UUID) {
        self.item = item
        self.spaceID = spaceID
        self.isFavorite = item.isFavorite
    }

    func load(loader: ThumbnailLoader?, client: FrameStationClient?) async {
        guard !hasLoaded else { return }
        hasLoaded = true

        if let bytes = item.thumbHashBytes {
            placeholder = ThumbnailLoader.placeholder(from: bytes)
        }
        guard let loader, let client else {
            detailError = "Not connected."
            return
        }

        // The cached 512 first, so something real is on screen while the server
        // renders the 2048 preview.
        if let cached = await loader.thumbnail(
            assetID: item.assetID, size: 512, version: item.thumbnailVersion
        ), image == nil {
            image = cached
        }

        await loadDetail(client)
    }

    /// The full-size picture, over the 512 `load` put up.
    ///
    /// Separate from `load` because it is the heavy part — half a megabyte or
    /// so — and the page decides when it may have it: at once at home, but
    /// away from it a neighbor waits while a clip on screen is still filling
    /// its buffer. See `AssetPage.wantsPreview`.
    func loadPreview(loader: ThumbnailLoader?) async {
        guard let loader, !hasLoadedPreview, !isLoadingPreview else { return }
        isLoadingPreview = true
        defer { isLoadingPreview = false }
        if let preview = await loader.preview(
            assetID: item.assetID, version: item.thumbnailVersion
        ) {
            hasLoadedPreview = true
            withAnimation(.easeOut(duration: 0.2)) { image = preview }
        } else if !Task.isCancelled {
            // A real failure rather than being told to wait: settled, so it
            // isn't asked for again every time the connection frees up.
            hasLoadedPreview = true
            if image == nil { imageError = "Couldn't load this photo." }
        }
    }

    /// The original, for a photo zoomed past what the 2048 preview holds: the
    /// detail Photos shows when you look closely. Fetched only then, and let go
    /// of once the photo is no longer the one on screen. See
    /// `MacZoomableImage`.
    var fullImage: PlatformImage?
    private var isLoadingFull = false
    /// Decoded no larger than this on its longer side: a twelve-megapixel
    /// photo whole, and a forty-eight-megapixel one at a quarter of its
    /// pixels, rather than nearly 200 MB of bitmap for one look.
    nonisolated static let fullResolutionPixels = 4096

    func loadFullResolution(client: FrameStationClient?) async {
        guard item.mediaType == .photo, fullImage == nil, !isLoadingFull, let client else { return }
        isLoadingFull = true
        defer { isLoadingFull = false }
        let pixels = max(Self.fullResolutionPixels, SharpPhoto.screenLongEdge)
        guard let decoded = await SharpPhoto.load(
            assetID: item.assetID, byteSize: detail?.byteSize,
            client: client, maxPixels: pixels
        ), !Task.isCancelled else { return }
        fullImage = decoded
    }

    func dropFullResolution() {
        fullImage = nil
    }

    /// Forgets the pictures, to be fetched again if the photo comes back.
    func releaseImages() {
        guard !isLoadingPreview, !isLoadingSharp else { return }
        image = nil
        sharpImage = nil
        fullImage = nil
        hasLoaded = false
        hasLoadedPreview = false
    }

    /// The original sized to this screen, with its own color and its HDR —
    /// what the photo really looks like, over the preview. Held for only the
    /// few pages around the one on screen; see `SharpImageBudget`.
    var sharpImage: PlatformImage?
    private var isLoadingSharp = false

    func loadSharp(client: FrameStationClient?) async {
        guard item.mediaType == .photo, sharpImage == nil, !isLoadingSharp,
              SharpPhoto.isAllowed, let client else { return }
        isLoadingSharp = true
        defer { isLoadingSharp = false }
        guard let decoded = await SharpPhoto.load(
            assetID: item.assetID, byteSize: detail?.byteSize,
            client: client, maxPixels: SharpPhoto.screenLongEdge
        ), !Task.isCancelled else { return }
        SharpImageBudget.shared.admit(self, image: decoded) { [weak self] in self?.sharpImage = nil }
        // No animation: same picture, same place, so it should simply look
        // better — as Photos does when the original lands.
        sharpImage = decoded
    }

    /// The best picture this model has, best first.
    var bestImage: PlatformImage? {
        fullImage ?? sharpImage ?? image
    }

    /// Fetched when the Information panel opens rather than with the photo, so
    /// swiping through a day costs nothing extra. Quiet on failure on purpose,
    /// unlike `loadDetail`: a photo nobody's been found in, or a NAS without
    /// People, simply has no People section.
    func loadPeople(_ client: FrameStationClient) async {
        guard !hasLoadedPeople else { return }
        hasLoadedPeople = true
        photoPeople = (try? await client.photoPeople(spaceID: spaceID, assetID: item.assetID)) ?? nil
    }

    /// Never swallow the error here. An earlier version caught and ignored it,
    /// so a failure was indistinguishable from still loading.
    func loadDetail(_ client: FrameStationClient) async {
        do {
            detail = try await client.detail(spaceID: spaceID, assetID: item.assetID)
            detailError = nil
        } catch {
            detailError = error.localizedDescription
        }
    }

    /// Links the existing blob into another space. Costs no storage — the file
    /// is content-addressed and already on the NAS, so this is one row.
    func addTo(_ space: SpaceDTO, client: FrameStationClient?) async {
        guard let client else { return }
        do {
            _ = try await client.linkAsset(spaceID: space.id, assetID: item.assetID)
            if !addedTo.contains(space.name) { addedTo.append(space.name) }
            addError = nil
        } catch {
            addError = error.localizedDescription
        }
    }

    func editTags(add: [String], remove: [String], client: FrameStationClient?) async -> Int {
        guard let client else { return 0 }
        do {
            _ = try await client.editTags(
                spaceID: spaceID, assetID: item.assetID, add: add, remove: remove
            )
            await loadDetail(client)
            return 1
        } catch {
            return 0
        }
    }

    /// Shows a confirmation and retires it, so the viewer doesn't keep a
    /// message about something that happened a minute ago.
    func flash(_ message: String) async {
        notice = message
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        if notice == message { notice = nil }
    }

    func toggleFavorite(_ client: FrameStationClient?) async {
        guard let client else { return }
        let target = !isFavorite
        isFavorite = target
        do {
            try await client.setFavorite(spaceID: spaceID, assetID: item.assetID, target)
        } catch {
            isFavorite = !target
        }
    }
}

/// One model per photo, for as long as the viewer is open.
///
/// Deliberately *not* `@Observable`: the viewer reads this on every body pass to
/// find the current page's model, and an observable cache would make each new
/// page invalidate the whole viewer — chrome, pager and all — mid-swipe. The
/// models it hands out are observable, which is where the tracking belongs.
@MainActor
final class ViewerModelCache {
    private var byID: [UUID: AssetDetailModel] = [:]

    func model(for item: TimelineItem, spaceID: UUID) -> AssetDetailModel {
        if let existing = byID[item.id] { return existing }
        let created = AssetDetailModel(item: item, spaceID: spaceID)
        byID[item.id] = created
        return created
    }

    /// Lets go of the pictures of every photo more than four away. People page
    /// through an album for as long as they like, and each picture is several
    /// megabytes of memory it never gave back.
    func releaseImages(farFrom id: UUID, in pages: [TimelineItem]) {
        guard let index = pages.firstIndex(where: { $0.id == id }) else { return }
        let near = Set(pages[max(0, index - 4)...min(pages.count - 1, index + 4)].map(\.id))
        for (id, model) in byID where !near.contains(id) { model.releaseImages() }
    }
}

/// Full-screen viewer, opened from the grid.
///
/// Shows the 2048 px preview rather than the original — the server renders it on
/// first request and caches it, so a 24 MP HEIC never crosses the network just
/// to be looked at.
struct AssetDetailView: View {
    let item: TimelineItem
    /// The library the viewer opened in. See `space`.
    let openedSpace: SpaceDTO
    @Bindable var session: AppSession
    /// The library each photo is in, for a grid that runs across several: an
    /// album holds photos from your own library and a shared one side by side.
    /// Nil where everything is in `openedSpace`.
    var spaceOf: ((TimelineItem) -> SpaceDTO)?

    /// The other photos from the same day, for the slideshows and for knowing
    /// what "all videos from that day" means.
    var dayItems: [TimelineItem] = []
    /// Everything the grid has loaded, in timeline order — what you swipe
    /// through. It runs past the end of a day on purpose: a photo shouldn't
    /// feel like the last one in the library just because midnight happened.
    var pageItems: [TimelineItem] = []
    /// The days after a clip's own, through the next one with a video in it,
    /// for a grid that hasn't loaded them all. See `joinNextDays`. Nil where
    /// `pageItems` is everything there is.
    private var followingDays: ((TimelineItem) async -> [TimelineItem])?
    /// Every photo of the days a run of clips has been through or is about to
    /// go into, with no day missing between them.
    @State private var joinedIDs: Set<UUID> = []
    /// `pageItems` with those days filled in. Empty until there are some.
    @State private var joinedPages: [TimelineItem] = []
    /// The wait for the next day at the end of the last clip of this one.
    @State private var rollOn: Task<Void, Never>?
    /// Set by "Get Info" in the grid, which means "open this showing its
    /// details" rather than "open this".
    var showsInfoInitially = false
    /// The item on screen when the viewer closes, so the grid can follow.
    ///
    /// Auto-play walks a day's clips without the grid knowing, and swiping
    /// carries on past the day it opened from. Coming back to wherever the
    /// tap happened means hunting for where you actually got to.
    var onClose: (UUID) -> Void = { _ in }
    /// The photo on screen, as you settle on it and as you leave — so the grid
    /// underneath can follow while it's out of sight, and be where you are when
    /// the viewer closes. See `TimelineView.followFocus`.
    var onFocus: (TimelineItem) -> Void = { _ in }
    #if os(iOS)
    /// Set when the viewer is a layer over the grid rather than a pushed
    /// screen: it then draws no black of its own, follows a drag down, and
    /// closes by flying the photo back to its tile. See `ViewerStage`.
    var stage: ViewerStage?
    #endif

    @State private var cache = ViewerModelCache()
    /// Outlives any one page, which is the point: a video prepared as a
    /// neighbour must still be prepared when you arrive at it.
    @State private var preloader = VideoPreloader()
    #if os(iOS) || os(macOS)
    /// One clip dissolving into the next, for auto-play and the Next and
    /// Previous Video buttons. See `VideoHandoff`.
    @State private var handoff = VideoHandoff()
    #endif
    @State private var showInfo = false
    #if !os(tvOS)
    /// Add to Shared Album, while it's open, for the photo on screen. The
    /// grid's sheet: pick, Add, watch it go. These menus shared on the tap
    /// with nothing on screen, and offered only whole libraries.
    @State private var addRequest: AddToAlbumRequest?
    #endif
    #if os(iOS)
    /// Which page is on screen, keyed by placement id.
    ///
    /// Owned by an observable so the hosted pages can watch it themselves. They
    /// are built once and kept, so they cannot learn they've become current
    /// from a rebuilt root view.
    @State private var focus: PagerFocus
    private var currentID: UUID { focus.currentID }
    /// Which way the phone is being held, for a viewer that has to turn itself.
    private var tilt: MediaTilt { .shared }
    /// Whether this viewer turns its own picture when the phone goes sideways.
    ///
    /// Only where nothing else will: on iPhone, pushed inside the app's own
    /// window, which is locked portrait — search still opens it that way. Over
    /// a grid it is in `ViewerWindow`, which the system turns; on iPad the
    /// app's window turns. Turned by hand there as well, the picture went
    /// round twice.
    private var turnsByHand: Bool {
        stage == nil && UIDevice.current.userInterfaceIdiom == .phone
    }
    @State private var showChrome = true
    /// True while the open photo is zoomed past its resting size. The chrome
    /// gets out of the way when it is.
    @State private var isZoomed = false
    @State private var confirmDelete = false
    /// This photo's original, while the share sheet is up. See
    /// `PendingOriginals`.
    @State private var sharing: PendingOriginals?
    @State private var showSlideshow = false
    @State private var showTagEditor = false
    @State private var showDateEditor = false
    /// Set when the photo was re-dated from Info, so the viewer leaves once
    /// Info has finished closing rather than in the middle of it.
    @State private var leaveAfterInfo = false
    @State private var isWorking = false
    @Environment(\.dismiss) private var dismiss
    /// This viewer's place among the open ones — what moves the floating tab
    /// bar out of the way of the buttons along the bottom. See `GridChrome`.
    @State private var tabBarToken = UUID()
    /// The pending report to the grid of which photo is on screen — see
    /// `reportFocusSoon`.
    @State private var focusReport: Task<Void, Never>?
    /// The last photo the grid was told about, so leaving doesn't tell it again.
    @State private var reportedFocus: UUID?
    #else
    /// What the viewer is showing. A `let` on the outside, but the
    /// next/previous video controls have to be able to move it — there is no
    /// pager on these platforms to do that for them.
    @State private var displayedItem: TimelineItem
    #if os(tvOS)
    /// What left and right on the remote go through, asked for on each press,
    /// for a grid that is still loading. Nil where `pageItems` is everything.
    private var livePages: (() -> [TimelineItem])?
    /// Whether the buttons are up over a photo. They go on their own, so the
    /// photo has the whole screen; Down brings them back.
    @State private var tvBarShown = true
    @FocusState private var tvFocus: TVFocus?
    private enum TVFocus: Hashable { case photo, bar }
    #endif
    #if os(macOS)
    /// Which page is on screen, for the pages to read — the same object the
    /// phone's pager keeps, so a clip on a Mac starts, stops and hands over to
    /// its neighbour by the same rules. Each page used to be handed a focus
    /// naming itself, so every page the pager built thought it was the
    /// one being watched, and opened a player of its own.
    @State private var macFocus: PagerFocus
    /// Whether the photo on screen is zoomed in. While it is, two fingers pan
    /// the photo rather than turn the page. See `MacZoomableImage`.
    @State private var macZoomed = false
    /// Where the page on screen draws its picture, in `pagerSpace`. See
    /// `MacPictureFrame`.
    @State private var macPictureFrame = MacPictureFrame()
    /// The zoom keys' way to the photo on screen.
    @State private var macZoom = MacPhotoZoom()
    /// Whether the clip's controls are up. They come up as the pointer moves
    /// and go a moment after it stops, while the clip plays — as Photos does
    /// on a Mac. Paused, they stay. See `pokeControls`.
    @State private var macControlsShown = true
    @State private var macControlsHide: Task<Void, Never>?
    #endif
    #endif

    init(
        item: TimelineItem,
        space: SpaceDTO,
        session: AppSession,
        dayItems: [TimelineItem] = [],
        pageItems: [TimelineItem] = [],
        showsInfoInitially: Bool = false,
        onClose: @escaping (UUID) -> Void = { _ in },
        onFocus: @escaping (TimelineItem) -> Void = { _ in }
    ) {
        self.item = item
        self.openedSpace = space
        self.session = session
        self.dayItems = dayItems
        self.pageItems = pageItems
        self.showsInfoInitially = showsInfoInitially
        self.onClose = onClose
        self.onFocus = onFocus
        #if os(iOS)
        self._focus = State(initialValue: PagerFocus(currentID: item.id))
        // The grid is already showing the photo that was tapped.
        self._reportedFocus = State(initialValue: item.id)
        #else
        self._displayedItem = State(initialValue: item)
        #if os(macOS)
        // Set here rather than in `onAppear`: a scroll position assigned after
        // the first layout scrolls there visibly, so opening a photograph from
        // the middle of a day would flick past the ones before it.
        self._macFocus = State(initialValue: PagerFocus(currentID: item.id))
        #endif
        #endif
    }

    /// The library of the photo on screen: what deleting, sharing and the rest
    /// act in.
    private var space: SpaceDTO {
        #if os(iOS)
        space(of: currentItem)
        #else
        space(of: displayedItem)
        #endif
    }

    private func space(of item: TimelineItem) -> SpaceDTO {
        spaceOf?(item) ?? openedSpace
    }

    /// This viewer over a grid whose photos are in more than one library. See
    /// `spaceOf`.
    func spaces(_ spaceOf: @escaping (TimelineItem) -> SpaceDTO) -> Self {
        var copy = self
        copy.spaceOf = spaceOf
        return copy
    }

    /// This viewer over a grid that loads its days as they're needed, so clips
    /// can play on past the ones it has. See `followingDays`.
    func continuing(_ days: @escaping (TimelineItem) async -> [TimelineItem]) -> Self {
        var copy = self
        copy.followingDays = days
        return copy
    }

    // MARK: - From one clip to the next

    /// The next video, or the one before, skipping the photos between.
    ///
    /// Into the next day as well, so a trip plays through. A grid holds only
    /// the days somebody has looked at, and the day after this one in its list
    /// can be from months later, so there it goes no further than the days
    /// `joinNextDays` has made sure of. A list with everything in it goes on as
    /// long as that is forward in time: in one that runs newest first, the day
    /// after this one in the list is yesterday.
    private func video(
        from item: TimelineItem, in pages: [TimelineItem], forward: Bool
    ) -> TimelineItem? {
        guard let position = pages.firstIndex(where: { $0.id == item.id }) else { return nil }
        let found = forward
            ? pages[(position + 1)...].first { $0.mediaType == .video }
            : pages[..<position].last { $0.mediaType == .video }
        guard let found else { return nil }
        if isSameDay(found, item) { return found }
        if followingDays != nil {
            return joinedIDs.contains(item.id) && joinedIDs.contains(found.id) ? found : nil
        }
        return (forward ? found.capturedAt > item.capturedAt : found.capturedAt < item.capturedAt)
            ? found : nil
    }

    /// The grid's own section when it handed one over, which zoomed out is a
    /// month or a year. Otherwise the date, in UTC: `capturedAt` is the clock
    /// where the photo was taken, stored as though it were UTC.
    private func isSameDay(_ a: TimelineItem, _ b: TimelineItem) -> Bool {
        if dayItems.contains(where: { $0.id == a.id }), dayItems.contains(where: { $0.id == b.id }) {
            return true
        }
        return Self.utc.isDate(a.capturedAt, inSameDayAs: b.capturedAt)
    }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    /// Fetches the days up to the next video, when the clip on screen is the
    /// last of its own, and puts them in the pages where they belong.
    private func joinNextDays() async {
        #if os(iOS)
        let item = currentItem, all = pages
        #elseif os(macOS)
        let item = displayedItem, all = macPages
        #else
        let item = displayedItem, all = tvPages
        #endif
        guard let followingDays, PlaybackSettings.autoPlayNextVideo, item.mediaType == .video,
              video(from: item, in: all, forward: true) == nil else { return }
        let run = await followingDays(item)
        guard !Task.isCancelled, run.contains(where: { $0.id == item.id }) else { return }
        let ids = Set(run.map(\.id))
        // Carries on from the days before it, so Previous Video still works
        // from here. Anywhere else in the library, it starts again.
        joinedIDs = joinedIDs.contains(item.id) ? joinedIDs.union(ids) : ids
        guard let start = all.firstIndex(where: { ids.contains($0.id) }) else { return }
        var filled = all.filter { !ids.contains($0.id) }
        filled.insert(contentsOf: run, at: start)
        joinedPages = filled
    }

    #if os(iOS)
    /// This viewer as a layer over the grid rather than a pushed screen. See
    /// `stage`.
    func staged(on stage: ViewerStage) -> Self {
        var copy = self
        copy.stage = stage
        return copy
    }
    #endif

    // MARK: - Body

    #if os(iOS)
    var body: some View {
        ZStack {
            // Over the grid, the black is the stage's, so a drag can fade it.
            (stage == nil ? Color.black : Color.clear).ignoresSafeArea()
            pager
        }
        .navigationBarBackButtonHidden(true)
        // The whole bar goes, not just its background. The back chevron and the
        // date come back as floating controls over the photo, which is what
        // lets the media run edge to edge underneath them.
        .toolbar(.hidden, for: .navigationBar)
        // The tab bar steps aside while a photo is open — see `GridChrome` and
        // the `onAppear` below. It once stayed, when it was the system's bar:
        // that bar took its height out of the safe area, so the viewer's
        // controls rode above it on their own. The bar drawn now is a floating
        // overlay that takes nothing from the safe area — deliberately, so
        // photographs pass beneath it in the grid — and here that put it
        // squarely over Share, Favorite, Info and Delete, which could no longer
        // be pressed.
        //
        // Hiding it used to have a cost worth remembering: restored on pop, the
        // system bar animated back *after* the grid had returned, and every
        // trip into a photograph ended with the app visibly reassembling itself.
        // So the back button hands the bar back as the viewer starts to leave,
        // not once it has gone — see `leave()` — and it returns with the grid.
        // Every piece of chrome in one layer, so it travels with the picture
        // when the viewer turns (see the `videoTilt` below). Chrome left upright
        // against a rotated picture read as broken — back button, transport and
        // scrubber all lying on their side.
        //
        // The transport lives here at the viewer level rather than inside the
        // pager page. The pager keeps each page's controller, so controls built
        // into a page froze on the clip they were built for and disappeared the
        // moment auto-play advanced to the next. Here they read the *current*
        // clip's player, so they follow every advance. The player still owns the
        // double-tap skip zones.
        //
        // Strictly a *lookup*: the page on screen is what claims the model, and
        // asking for it with `model(for:)` here mutated the cache on every body
        // pass — viewer and pager evicting each other's players in a loop, which
        // froze the app on opening any video.
        .overlay {
            if showChrome && !isZoomed {
                // The clip coming in, from the moment it starts to: the one
                // it follows has ended, and its transport would sit on a
                // replay button over a picture that is playing.
                let playback = currentItem.mediaType == .video
                    ? handoff.incoming ?? preloader.existing(currentItem.assetID)
                    : nil
                ZStack {
                    VStack(spacing: 0) {
                        topChrome
                        Spacer(minLength: 0)
                        bottomChrome
                    }
                    // Only the bar while its track is held, as in Photos.
                    .modifier(ChromeYieldsToScrubber(model: playback))
                    if let playback {
                        VideoControls(model: playback)
                            .modifier(TransportYieldsToPhotos(focus: focus))
                            .transition(.opacity)
                    }
                }
                // Out of the way for a drag down, as in Photos: only the photo
                // moves.
                .modifier(StageHidesChrome(stage: stage))
            }
        }
        .overlay { toastLayer }
        // Where the viewer has to turn itself — see `turnsByHand` — the whole
        // of it turns, not the picture inside it.
        //
        // Rotating only the player layer and the chrome left the pager itself
        // unrotated, so a page transition — and the swipe that drives it — still
        // ran along the portrait axis while you were looking at a picture turned
        // ninety degrees. Applied out here, after the chrome and the toasts, the
        // rotation takes the composed viewer with it and the transition matches
        // what the viewer sees.
        //
        // For photos as well as clips. That is the Apple Photos behavior and
        // the only coherent one available: the pager carries stills and clips
        // in the same stack, and gating on media type would snap the whole
        // view upright mid-swipe on reaching a photo.
        .videoTilt(turnsByHand)
        .animation(.easeInOut(duration: 0.22), value: showChrome)
        .animation(.easeInOut(duration: 0.22), value: isZoomed)
        .statusBarHidden(!showChrome)
        // Watching the tilt costs an accelerometer subscription, so it runs
        // while a viewer that needs it is open and stops with it. See
        // `MediaTilt`.
        .onAppear {
            if turnsByHand { tilt.start() }
            GridChrome.shared.viewerOpened(tabBarToken)
            preloader.watching(currentItem.mediaType == .video ? currentItem.assetID : nil)
        }
        .onDisappear {
            if turnsByHand { tilt.stop() }
            handoff.cancel()
            rollOn?.cancel()
            // The slideshow covers the viewer rather than closing it, and it
            // comes back when the slideshow ends: nothing below is true yet.
            guard !showSlideshow else { return }
            // Covers every way out that `leave()` doesn't see: the swipe back,
            // dragging the photo down. Those are gestures that can be
            // abandoned halfway, so the bar waits until one has actually
            // finished.
            GridChrome.shared.viewerClosed(tabBarToken)
            onClose(currentItem.assetID)
        }
        .fullScreenCover(isPresented: $showSlideshow) {
            SlideshowView(
                session: session,
                items: dayItems.isEmpty ? [currentItem] : dayItems,
                startingAt: currentItem
            ) { showSlideshow = false }
        }
        .sheet(item: $sharing) { pending in
            ShareSheet(pending: pending, loader: session.loader) { message in
                // Saving back to this iPhone, said out loud — the share sheet
                // closes without a word. See `ShareSheet`.
                let model = currentModel
                Task { await model.flash(message.text) }
            }
        }
        .sheet(isPresented: $showInfo, onDismiss: {
            // Re-dated from Info: the photo belongs to another day now, so
            // back to the grid, as after Edit Date & Time in the menu.
            if leaveAfterInfo {
                leaveAfterInfo = false
                leave()
            }
        }) {
            InformationSheet(model: currentModel, session: session, onRedated: {
                leaveAfterInfo = true
                showInfo = false
            }) { showInfo = false }
        }
        .sheet(item: $addRequest) { _ in
            addToSharedAlbum(currentItem, model: currentModel)
        }
        .sheet(isPresented: $showDateEditor) {
            DateTimeEditorSheet(
                items: [currentItem],
                wallClock: session.supports(ServerCapability.wallClockDates)
            ) { plan in
                try? await session.client?.setCaptureTimes(spaceID: space.id, items: plan)
            } onFinished: { done in
                showDateEditor = false
                // Popped rather than left open: the photo has moved to another
                // day, so the pager it was opened from no longer contains it
                // where it sits. Better to land back on a correct grid than to
                // keep swiping through a list that has quietly gone stale.
                if done != nil { leave() }
            }
            .task { await session.loadCapabilities() }
        }
        .sheet(isPresented: $showTagEditor) {
            TagEditorSheet(
                session: session, space: space, title: subject,
                current: currentModel.detail?.tags ?? []
            ) { add, remove in
                await currentModel.editTags(add: add, remove: remove, client: session.client)
            } onFinished: { done in
                showTagEditor = false
                if let done { Task { [model = currentModel] in await model.flash(done) } }
            }
        }
        .confirmationDialog(
            "Remove this \(currentItem.mediaType == .video ? "video" : "photo") from \(space.name)?",
            isPresented: $confirmDelete, titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                Task { [asset = currentItem] in
                    let removed = (try? await session.client?.removeAsset(
                        spaceID: space.id, assetID: asset.assetID
                    )) != nil
                    // Gone, it fades rather than flying home to a tile the
                    // grid is about to take away.
                    // Still there, because the NAS said no, it flies back.
                    leave(flyingBack: !removed)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            // And, for a photo the family has too or one in a shared library,
            // where it stays and who else loses it. See
            // `AppSession.removalNotes`.
            Text(
                (["It stays on this iPhone. On your NAS it goes to Recently Deleted for \(Retention.days) days, and backup won't add it again."]
                    + session.removalNotes(for: [currentItem]) { space(of: $0) })
                    .joined(separator: "\n\n")
            )
        }
    }
    #else
    /// The neighbouring video. See `video(from:in:forward:)`.
    private func adjacentVideo(forward: Bool) -> TimelineItem? {
        #if os(tvOS)
        var pages = tvPages
        // A list that runs newest first: that day's clips, in the order they
        // were filmed.
        if livePages == nil, let first = pages.first, let last = pages.last,
           first.capturedAt > last.capturedAt {
            pages = pages.filter { isSameDay($0, displayedItem) }
                .sorted { $0.capturedAt < $1.capturedAt }
        }
        #else
        let pages = macPages
        #endif
        return video(from: displayedItem, in: pages, forward: forward)
    }

    private func goToAdjacentVideo(forward: Bool) {
        guard let target = adjacentVideo(forward: forward) else { return }
        handOver(to: target)
    }

    /// Goes to another clip the way a player does: on a Mac the new one cuts
    /// in over the old, already playing, and the pager moves underneath. See
    /// `VideoHandoff`. A television's player is AVKit's, which draws itself,
    /// so there the clip is simply changed.
    private func handOver(to next: TimelineItem) {
        #if os(macOS)
        let model = preloader.model(for: next.assetID)
        let client = session.client
        let quality = PlaybackSettings.currentQuality
        handoff.begin(to: next.id, model: model) {
            await model.prepare(assetID: next.assetID, client: client, quality: quality)
        } land: {
            displayedItem = next
        }
        #else
        displayedItem = next
        #endif
    }

    /// Autoplay's hop to the next clip — the non-iOS twin of the iOS
    /// `advanceToNextVideo`. Same setting and same reach (via
    /// `adjacentVideo`), so the feature behaves identically on a Mac or a TV;
    /// only *how* the view moves differs — `displayedItem` here, the pager's
    /// focus there. Guarded on the finished clip still being the one on screen,
    /// so a video that ends after you've already moved on doesn't drag the
    /// viewer somewhere you didn't ask to go. With no more clips to come, it
    /// leaves the last one where it finished.
    private func advanceToNextVideo(after finished: TimelineItem) {
        guard PlaybackSettings.autoPlayNextVideo, finished.id == displayedItem.id else { return }
        if let next = adjacentVideo(forward: true) {
            handOver(to: next)
            return
        }
        // Usually done while the clip played. See `joinNextDays`.
        rollOn?.cancel()
        rollOn = Task {
            await joinNextDays()
            guard !Task.isCancelled, finished.id == displayedItem.id,
                  let next = adjacentVideo(forward: true) else { return }
            handOver(to: next)
        }
    }

    var body: some View {
        // One `#if` around the whole thing, content and modifiers together. Two
        // — one choosing the content, another adding the modifiers — breaks the
        // chain: the compiler closes the expression at the first `#endif` and
        // reads `.toolbar` as a new statement.
        #if os(macOS)
        macPager
        // Actions in the toolbar, and Information as an inspector.
        //
        // Both were a floating bar across the bottom of the picture with a
        // sheet behind the info button — a phone's arrangement, because a phone
        // has no window chrome to put anything in. A Mac does, and Photos uses
        // it: the verbs live along the top, and Get Info slides a panel in from
        // the right that the same button closes again. A sheet took the whole
        // window over to show a caption and a map.
        .toolbar { detailToolbar }
        .inspector(isPresented: $showInfo) {
            InformationSheet(
                model: cache.model(for: displayedItem, spaceID: space.id),
                session: session,
                isInspector: true
            ) { showInfo = false }
            // Keyed to the open photo so a swipe with the panel left open
            // rebuilds it for the new item. Without this the inspector kept
            // showing the photo it opened on while you scrolled past others —
            // the content closure held its first model rather than following
            // `displayedItem`.
            .id(displayedItem.id)
            .inspectorColumnWidth(min: 280, ideal: 320, max: 440)
        }
        .onAppear { if showsInfoInitially { showInfo = true } }
        .sheet(item: $addRequest) { _ in
            addToSharedAlbum(
                displayedItem, model: cache.model(for: displayedItem, spaceID: space.id)
            )
        }
        #else
        // tvOS keeps the bar across the bottom. There is no toolbar to move
        // these into and no pointer to open an inspector with — a remote walks
        // a row of buttons, which is exactly what this is.
        ZStack {
            Color.black.ignoresSafeArea()
            page(showing: displayedItem)
            if displayedItem.mediaType != .video { photoRemote }
        }
        // A video's verbs live in the player's transport bar, so nothing here
        // takes the remote's focus from it.
        .overlay(alignment: .bottom) {
            if displayedItem.mediaType != .video, tvBarShown {
                actionBar.transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.25), value: tvBarShown)
        .task(id: BarHide(item: displayedItem.id, focus: tvFocus, shown: tvBarShown, info: showInfo)) {
            // Only while the photo has the remote. On the buttons, or in the album
            // menu, it went away from under somebody still choosing.
            guard tvBarShown, tvFocus == .photo, !showInfo else { return }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            tvBarShown = false
        }
        .task(id: displayedItem.id) { await settle(on: displayedItem) }
        // The next clip gets ready while this one plays. See `warmNextVideo`.
        .task(id: NextVideoWarmth(
            current: displayedItem.id, linkIsBusy: preloader.isLinkBusy
        )) {
            await warmNextVideo()
        }
        // Gone for good, and not just under a sheet, which leaves it in place.
        .onDisappear {
            preloader.playOnly(nil)
            VideoPlaybackModel.giveBackSound()
        }
        // The photo has the screen to itself, tabs and all.
        .toolbar(.hidden, for: .tabBar, .navigationBar)
        .environment(\.tvTransportActions, displayedItem.mediaType == .video ? transportActions : nil)
        .sheet(isPresented: $showInfo) {
            InformationSheet(
                model: cache.model(for: displayedItem, spaceID: space.id),
                session: session
            ) { showInfo = false }
        }
        #endif
    }

    #if os(tvOS)
    /// This viewer over a grid that is still loading. See `livePages`.
    func paging(
        _ pages: @escaping () -> [TimelineItem], onFocus: @escaping (TimelineItem) -> Void
    ) -> Self {
        var copy = self
        copy.livePages = pages
        copy.onFocus = onFocus
        return copy
    }

    private struct BarHide: Equatable {
        let item: UUID
        let focus: TVFocus?
        let shown: Bool
        let info: Bool
    }

    private func page(showing item: TimelineItem) -> some View {
        AssetPage(
            model: cache.model(for: item, spaceID: space.id),
            session: session,
            focus: PagerFocus(currentID: item.id),
            preloader: preloader,
            showsChrome: true,
            onSingleTap: {},
            onFinished: { advanceToNextVideo(after: item) },
            isZoomed: .constant(false)
        )
        // A page loads its picture once, as it appears, so each photo is a
        // page of its own. Clips share one: AVKit's player is handed the
        // next clip, rather than built again and losing the remote.
        .id(item.mediaType == .video ? "video" : item.id.uuidString)
        // Edge to edge, as the clips are.
        .ignoresSafeArea()
    }

    /// Takes the remote while a photo is up: left and right turn the page,
    /// Down goes to the buttons, a click shows or hides them.
    private var photoRemote: some View {
        Color.clear
            .contentShape(Rectangle())
            .focusable()
            .focused($tvFocus, equals: .photo)
            .onMoveCommand { direction in
                switch direction {
                case .left: step(by: -1)
                case .right: step(by: 1)
                case .down:
                    tvBarShown = true
                    // Once they're on screen to be landed on.
                    Task { tvFocus = .bar }
                default: break
                }
            }
            .onTapGesture { tvBarShown.toggle() }
            .ignoresSafeArea()
            .accessibilityLabel(displayedItem.mediaType == .video ? "Video" : "Photo")
    }

    private var tvPages: [TimelineItem] {
        for candidate in [livePages?() ?? [], pageItems, dayItems]
        where candidate.contains(where: { $0.id == displayedItem.id }) {
            return candidate
        }
        return [displayedItem]
    }

    private func neighbor(by offset: Int) -> TimelineItem? {
        let pages = tvPages
        guard let index = pages.firstIndex(where: { $0.id == displayedItem.id }),
              pages.indices.contains(index + offset) else { return nil }
        return pages[index + offset]
    }

    private func step(by offset: Int) {
        guard let next = neighbor(by: offset) else { return }
        displayedItem = next
    }

    /// The photo or clip on screen is the one being looked at now: its details,
    /// then the pictures either side so the next press finds one ready, and
    /// the ones well behind let go.
    private func settle(on item: TimelineItem) async {
        // Whatever was just left stops, as on the other devices.
        preloader.playOnly(item.mediaType == .video ? item.assetID : nil)
        onFocus(item)
        if item.mediaType != .video, tvFocus == nil { tvFocus = .photo }
        await cache.model(for: item, spaceID: space(of: item).id)
            .load(loader: session.loader, client: session.client)
        let pages = tvPages
        guard !Task.isCancelled, pages.contains(where: { $0.id == item.id }) else { return }
        cache.releaseImages(farFrom: item.id, in: pages)
        await joinNextDays()
        for offset in [1, -1] {
            guard !Task.isCancelled, let next = neighbor(by: offset), next.mediaType != .video
            else { continue }
            let model = cache.model(for: next, spaceID: space(of: next).id)
            await model.load(loader: session.loader, client: session.client)
            await model.loadPreview(loader: session.loader)
        }
    }

    /// What `warmNextVideo` runs again for: another clip on screen, or the
    /// connection coming free.
    private struct NextVideoWarmth: Equatable {
        let current: UUID
        let linkIsBusy: Bool
    }

    /// Gets the next clip buffering while this one plays, as the phone and the
    /// Mac do. Without it each clip auto-play moved on to began with a request
    /// for its link and an empty buffer, and the television sat black for both.
    ///
    /// Away from home, only once the clip on screen has what it needs, and only
    /// with auto-play on: it is a few seconds of video nobody may watch.
    private func warmNextVideo() async {
        guard displayedItem.mediaType == .video, !preloader.isLinkBusy else { return }
        if NetworkLocality.shared.carriesOriginals != true {
            guard PlaybackSettings.autoPlayNextVideo else { return }
        }
        // A beat for the clip on screen to be claimed first, and for its claim
        // on the connection, which cancels this. See `AssetPage.waitForTurn`.
        try? await Task.sleep(for: .milliseconds(300))
        await joinNextDays()
        guard !Task.isCancelled, !preloader.isLinkBusy,
              let next = adjacentVideo(forward: true) else { return }
        preloader.warm(
            assetID: next.assetID, client: session.client,
            quality: PlaybackSettings.currentQuality
        )
    }

    /// "Saturday, October 31, 2026 at 3:12 PM", by the clock where it was
    /// taken. In UTC for the reason `macStamp` is.
    private static let tvStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEEE, MMMM d, yyyy 'at' h:mm a"
        return formatter
    }()
    #endif

    #if os(macOS)

    /// Turns the photo on screen. The NAS regenerates the thumbnail and drops
    /// the cached preview, so the grid catches up over delta sync and the open
    /// view re-renders the right way up.
    ///
    /// A second copy of the iOS one, which lives inside `#if os(iOS)` along
    /// with the whole pager — widening that block to reach one function would
    /// drag the swipe machinery onto a platform that cannot swipe.
    private func rotateDisplayed(_ rotation: MediaRotation) {
        Task { [asset = displayedItem] in
            _ = try? await session.client?.rotate(
                spaceID: space.id, assetIDs: [asset.assetID], rotation
            )
        }
    }

    /// The capture stamp as the file recorded it, split into a day line and a
    /// time line for the toolbar.
    ///
    /// Formatted in UTC on purpose: `capturedAt` is the local wall clock stored
    /// as a UTC instant (the timeline's `local_captured_at AT TIME ZONE 'UTC'`),
    /// so reading it back in UTC recovers the time the photo says it was taken —
    /// matching the Information panel rather than shifting by the viewer's zone.
    private static func macStamp(_ date: Date) -> (day: String, time: String) {
        (macDayFormatter.string(from: date), macTimeFormatter.string(from: date))
    }

    private static let macDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeZone = TimeZone(identifier: "UTC")
        // Spelled out, weekday and all: the title area of a window has the
        // room, and "Saturday, October 31, 2026" reads at a glance where
        // "Oct 31, 2026" had to be deciphered.
        formatter.dateFormat = "EEEE, MMMM d, yyyy"
        return formatter
    }()

    private static let macTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "h:mm a"
        return formatter
    }()

    /// The capture date and time in the title area, white on the viewer's
    /// black bar: the day bright, the time a little softer beneath it.
    private var macStampItem: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            let stamp = Self.macStamp(displayedItem.capturedAt)
            VStack(spacing: 0) {
                // Larger than a toolbar's usual caption pair: this is the one
                // thing in the title area, and it's there to be read.
                Text(stamp.day)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                Text(stamp.time)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.8))
            }
            // Never cut short: the spelled-out date is long.
            .fixedSize()
            .help("Taken \(stamp.day) at \(stamp.time)")
        }
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        let model = cache.model(for: displayedItem, spaceID: space.id)

        // Capture date and time, centered — the one thing the Mac viewer had no
        // room for before. The phone shows it in the bottom chrome; a window
        // shows it in the title area, which is what `.principal` is. Follows the
        // swipe because it reads `displayedItem`, and reads the item's own
        // stamp rather than waiting on the detail fetch.
        // Straight on the bar, as Photos has it: no glass capsule around it.
        if #available(macOS 26.0, *) {
            macStampItem.sharedBackgroundVisibility(.hidden)
        } else {
            macStampItem
        }

        // Only while watching a video — on a photo they would have nothing to
        // say. A Mac has no swipe, so what a phone does with a flick needs a
        // button.
        if displayedItem.mediaType == .video {
            ToolbarItem(placement: .navigation) {
                Button {
                    goToAdjacentVideo(forward: false)
                } label: {
                    Label("Previous Video", systemImage: "backward.end")
                }
                .disabled(adjacentVideo(forward: false) == nil)
                .help("Previous video from this day")
                .keyboardShortcut(.leftArrow, modifiers: .command)
            }
            ToolbarItem(placement: .navigation) {
                Button {
                    goToAdjacentVideo(forward: true)
                } label: {
                    Label("Next Video", systemImage: "forward.end")
                }
                .disabled(adjacentVideo(forward: true) == nil)
                .help("Next video from this day")
                .keyboardShortcut(.rightArrow, modifiers: .command)
            }
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                rotateDisplayed(.left)
            } label: {
                Label("Rotate Left", systemImage: "rotate.left")
            }
            .help("Rotate left")
            .disabled(displayedItem.mediaType == .video)
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                rotateDisplayed(.right)
            } label: {
                Label("Rotate Right", systemImage: "rotate.right")
            }
            .help("Rotate right")
            .disabled(displayedItem.mediaType == .video)
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                Task { await model.toggleFavorite(session.client) }
            } label: {
                Label(
                    model.isFavorite ? "Unfavorite" : "Favorite",
                    systemImage: model.isFavorite ? "heart.fill" : "heart"
                )
            }
            .help(model.isFavorite ? "Remove from favorites" : "Add to favorites")
        }

        // The action neither reference app has: put this photo in a shared
        // album. The grid's Add to Shared Album sheet, so it lists everything
        // the sidebar does under Shared Albums and shows the add happening.
        if session.hasSharedAlbums {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    addRequest = AddToAlbumRequest(sharedOnly: true)
                } label: {
                    Label("Add to Shared Album", systemImage: model.addedTo.isEmpty
                          ? "rectangle.stack.badge.plus"
                          : "rectangle.stack.badge.person.crop.fill")
                }
                .help("Add to a shared album")
            }
        }

        // Last, and a toggle: it is the only one of these that leaves something
        // on screen, so it reads as a state rather than an action.
        ToolbarItem(placement: .primaryAction) {
            Button {
                showInfo.toggle()
            } label: {
                Label("Information", systemImage: "info.circle")
            }
            .help("Show information")
            .keyboardShortcut("i", modifiers: .command)
        }
    }
    #endif
    #endif

    // MARK: - Paging

    #if os(iOS)
    /// What you can swipe between. Falls back through the day to this one photo
    /// so the viewer still opens when it's handed nothing.
    private var pages: [TimelineItem] {
        for candidate in [joinedPages, pageItems, dayItems]
        where candidate.contains(where: { $0.id == item.id }) {
            return candidate
        }
        return [item]
    }

    private var currentItem: TimelineItem {
        pages.first { $0.id == currentID } ?? item
    }

    /// Continues to the next video once one finishes, into the next day too.
    ///
    /// Videos only: skipping the photos in between is the whole point, and it
    /// is what the old "Play All Videos" mode did — just reached by watching
    /// rather than by choosing it from a menu first.
    ///
    /// Guarded on the finished page still being the one on screen. A clip that
    /// ends a moment after you have already swiped away must not drag the
    /// viewer somewhere you didn't ask to go.
    private func advanceToNextVideo(after finished: TimelineItem) {
        guard PlaybackSettings.autoPlayNextVideo, finished.id == currentID else { return }
        // Not a slide: a clean cut from this one's last frame to the next clip,
        // already playing. See `handOver`.
        if let next = nextVideoID(after: finished.id) {
            handOver(to: next)
            return
        }
        // Usually done while the clip played. See `joinNextDays`.
        rollOn?.cancel()
        rollOn = Task {
            await joinNextDays()
            guard !Task.isCancelled, finished.id == currentID else { return }
            if let next = nextVideoID(after: finished.id) {
                handOver(to: next)
                return
            }
            // No more clips: close, rather than sit on a frozen last frame
            // waiting to be dismissed. `onClose` then walks the grid to this
            // day, so the run ends where you would go next.
            //
            // Only reached with auto-play on, which is the guard above. With it
            // off a clip was opened deliberately and one ending is not a reason
            // to take the viewer away.
            leave()
        }
    }

    /// Goes to another clip the way a player does, rather than the way a
    /// person swipes: a clean cut from the old clip to the new one, already playing,
    /// and the pager cuts to its page underneath once it covers the screen.
    /// See `VideoHandoff` and `PagerFocus.cut`.
    private func handOver(to id: UUID) {
        guard let next = pages.first(where: { $0.id == id }) else { return }
        // Claimed here, in answer to a clip ending or a button, never in the
        // body: claiming reorders the preloader's cache. See `AssetPage.clip`.
        let model = preloader.model(for: next.assetID)
        let client = session.client
        let quality = PlaybackSettings.currentQuality
        handoff.begin(to: id, model: model) {
            await model.prepare(assetID: next.assetID, client: client, quality: quality)
        } land: {
            focus.cut(to: id)
        }
    }

    private func nextVideoID(after id: UUID) -> UUID? {
        videoID(from: id, forward: true)
    }

    /// The neighbouring video, skipping the photos between.
    ///
    /// Skipping them is the point: the horizontal swipe already walks every
    /// item in order, video to photo to video, and that stays exactly as it
    /// was. This is the other thing people want from a day with four clips in
    /// it — the next *clip*, without scrolling past the thirty stills.
    private func videoID(from id: UUID, forward: Bool) -> UUID? {
        let all = pages
        guard let item = all.first(where: { $0.id == id }) else { return nil }
        return video(from: item, in: all, forward: forward)?.id
    }

    /// Whether there is another clip ahead, so the skip control can stay hidden
    /// on the last one rather than doing nothing when pressed.
    private var hasNextVideo: Bool { nextVideoID(after: currentID) != nil }

    /// What `warmNextVideo` runs again for: another clip on screen, or the
    /// connection coming free.
    private struct NextVideoWarmth: Equatable {
        let current: UUID
        let linkIsBusy: Bool
    }

    /// Gets the next clip buffering while this one plays.
    ///
    /// The pages either side warm themselves. Auto-play jumps past any
    /// photographs in between, to a page the pager hasn't built, so that clip
    /// is asked for here — and the one after this can then cut in the moment
    /// this ends, rather than after a request. See `VideoHandoff`.
    ///
    /// Away from home, only once the clip on screen has what it needs, as the
    /// neighbors do, and only with auto-play on: it is a few seconds of video
    /// that nobody may watch.
    private func warmNextVideo() async {
        await joinNextDays()
        guard !Task.isCancelled, currentItem.mediaType == .video, !preloader.isLinkBusy,
              let next = nextVideoID(after: currentID),
              let item = pages.first(where: { $0.id == next })
        else { return }
        if NetworkLocality.shared.carriesOriginals != true {
            guard PlaybackSettings.autoPlayNextVideo else { return }
            // The beat a neighbor waits, for the clip on screen to claim the
            // connection first. See `AssetPage.waitForTurn`.
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, !preloader.isLinkBusy else { return }
        }
        preloader.warm(
            assetID: item.assetID, client: session.client,
            quality: PlaybackSettings.currentQuality
        )
    }

    private func goToAdjacentVideo(forward: Bool) {
        guard currentItem.mediaType == .video else { return }
        guard let target = videoID(from: currentID, forward: forward) else { return }
        // The skip buttons are the same hop auto-play makes, pressed by hand,
        // so they go the same way — a player's next-track control, not a swipe.
        handOver(to: target)
    }

    private var currentModel: AssetDetailModel {
        cache.model(for: currentItem, spaceID: space.id)
    }

    /// `TabView`'s page style rather than a paging `ScrollView`.
    ///
    /// Two reasons, both about the zoom. It lands on the opened photo on the
    /// first layout pass instead of scrolling to it afterward, and its pan
    /// gesture is a `UIScrollView`'s — so when a photo is zoomed in, UIKit
    /// hands the drag to the photo and only takes it back at the edge of the
    /// content, which is exactly the hand-off Photos has.
    private var pager: some View {
        PagerView(
            items: pages, focus: focus,
            transparent: stage != nil,
            dismissDrag: stage.map { stage in
                PagerView.DismissDrag(
                    canBegin: { !isZoomed },
                    onChange: { stage.dragChanged($0) },
                    onEnd: { translation, velocity in
                        if stage.dragEnded(translation, velocity: velocity) {
                            leave(velocity: velocity)
                        }
                    }
                )
            }
        ) { entry in
            AssetPage(
                model: cache.model(for: entry, spaceID: space(of: entry).id),
                session: session,
                focus: focus,
                preloader: preloader,
                showsChrome: showChrome,
                onSingleTap: { showChrome.toggle() },
                onFinished: { advanceToNextVideo(after: entry) },
                isZoomed: $isZoomed,
                transparent: stage != nil,
                stage: stage
            )
        }
        .ignoresSafeArea()
        // The next clip, cutting in over this one as it ends. Inside the drag
        // below, so that a clip dragged down mid-switch goes as one picture.
        .overlay { VideoHandoffLayer(handoff: handoff).ignoresSafeArea() }
        // Where a drag down has taken the photo. Nothing moves otherwise.
        .modifier(StageFollowsDrag(stage: stage))
        // A swipe started while one clip was giving way to the next: the
        // person has taken over, and the pager is theirs.
        .onChange(of: focus.heading?.id) { _, heading in
            if heading != nil { handoff.cancel() }
        }
        // The next clip gets ready while this one plays. See
        // `warmNextVideo`.
        .task(id: NextVideoWarmth(current: currentID, linkIsBusy: preloader.isLinkBusy)) {
            await warmNextVideo()
        }
        // A photo left zoomed shouldn't hold the pager hostage once you've
        // swiped away from it.
        .onChange(of: currentID) { _, _ in
            isZoomed = false
            // Arrived somewhere other than the clip that was coming in.
            if handoff.incomingID != currentID { handoff.cancel() }
            // Whatever you just left stops. Nil on a photo, so swiping from a
            // clip to a still silences it too.
            preloader.playOnly(
                currentItem.mediaType == .video ? currentItem.assetID : nil
            )
            reportFocusSoon()
        }
        // No vertical gesture here on purpose. This briefly had swipe-up for
        // the next clip and swipe-down for the previous, which is the Reels
        // convention, not Photos': there, up opens the info panel and down
        // dismisses the viewer. Claiming those would cost two gestures people
        // already know to buy one this app invented. Skipping to the next clip
        // is a button in the chrome instead.
    }
    #endif

    #if os(macOS)
    /// What a swipe walks through: everything the grid had loaded, falling back
    /// through the day to this one photograph. The same rule the phone's pager
    /// uses, so a swipe covers the same run on both.
    private var macPages: [TimelineItem] {
        for candidate in [joinedPages, pageItems, dayItems]
        where candidate.contains(where: { $0.id == item.id }) {
            return candidate
        }
        return [item]
    }

    /// Two fingers, left or right: one page per swipe, as in Photos. See
    /// `MacPageStrip`.
    ///
    /// The black gap between two photographs mid-swipe, and only mid-swipe.
    /// It lies between pages, past the window's edge at rest, so a photograph
    /// runs edge to edge as in Photos.
    static let pageGap: CGFloat = 24

    /// Narrower than any window the viewer really opens in, and wider than
    /// the square SwiftUI lays a pushed view out in first. See `macPager`.
    static let pagerMinimumWidth: CGFloat = 160

    /// The pager's own coordinate space, which the page on screen reports its
    /// picture's frame in.
    static let pagerSpace = "MacPager"

    private var macPager: some View {
        // Apple's viewer: the photograph fills the whole main area, and a small
        // gap parts two pictures as you swipe.
        GeometryReader { outer in
        // Nothing until the pager has its real size: pushing the viewer lays
        // it out once at a hundred points square first.
        if outer.size.width > Self.pagerMinimumWidth {
            // The whole window wide, under the sidebar too, and never resized
            // by it: each page keeps its picture beside the sidebar with
            // padding of its own, which follows the sidebar as it slides. As
            // wide as the space beside the sidebar, the pages changed width
            // on every frame of the sidebar's animation.
            let insets = outer.safeAreaInsets
            let size = CGSize(
                width: outer.size.width + insets.leading + insets.trailing,
                height: outer.size.height
            )
            MacPageStrip(
                items: macPages,
                currentID: displayedItem.id,
                pageSize: size,
                gap: Self.pageGap,
                swipeInsets: EdgeInsets(
                    top: 0, leading: insets.leading, bottom: 0, trailing: insets.trailing
                ),
                // A zoomed photo keeps the swipe: it pans, and the page stays
                // put until the photo is back to fit, as in Photos.
                isLocked: macZoomed,
                onTurn: { displayedItem = $0 }
            ) { page in
                AssetPage(
                    model: cache.model(for: page, spaceID: space(of: page).id),
                    session: session,
                    focus: macFocus,
                    preloader: preloader,
                    showsChrome: true,
                    onSingleTap: {},
                    // `page`, not `displayedItem`: a neighbour built beside
                    // the page on screen can finish off-screen, and
                    // `advanceToNextVideo` ignores it because its id isn't
                    // the one on screen.
                    onFinished: { advanceToNextVideo(after: page) },
                    isZoomed: $macZoomed,
                    macZoom: macZoom
                )
                // Where the page on screen draws its picture, for the next
                // clip to appear over exactly. See `macPictureFrame`.
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .named(Self.pagerSpace))
                } action: { frame in
                    if page.id == displayedItem.id { macPictureFrame.rect = frame }
                }
                // Beside the sidebar, inside the page.
                .padding(.leading, insets.leading)
                .padding(.trailing, insets.trailing)
            }
            .offset(x: -insets.leading)
        }
        }
        .background(Color.black.ignoresSafeArea())
        .onChange(of: displayedItem.id) { _, new in
            macFocus.currentID = new
            // Arrived somewhere other than the clip that was coming in: a
            // swipe, or an arrow key, while one clip was giving way to the
            // next.
            if handoff.incomingID != new { handoff.cancel() }
            // For the grid, which shows this photo when the viewer closes —
            // not the one it opened on, which a swipe may have left far
            // behind. See `MacTimelineChrome`.
            onFocus(displayedItem)
            // ⌘→ from a zoomed photo: the one you left drops back to fit, and
            // the pager mustn't stay locked on its account.
            macZoomed = false
            // Whatever you just left stops, as it does on the phone. Nil on a
            // photo, so moving from a clip to a still silences it too.
            preloader.playOnly(
                displayedItem.mediaType == .video ? displayedItem.assetID : nil
            )
            warmNeighbours(around: new)
            warmNextVideo()
        }
        // Warm the pictures on either side of the one opened, so the very first
        // swipe is smooth rather than the only rough one.
        .onAppear {
            preloader.watching(displayedItem.mediaType == .video ? displayedItem.assetID : nil)
            warmNeighbours(around: displayedItem.id)
            warmNextVideo()
            pokeControls()
        }
        .onDisappear {
            handoff.cancel()
            rollOn?.cancel()
        }
        // The next clip, cutting in over this one as it ends, in the very
        // rectangle the page on screen draws its picture in — which is where
        // the next clip's page will draw it once the pager moves. Worked out
        // from the window instead, it missed twice: centered on the space
        // beside the sidebar, a tall clip faded in sixteen points right of
        // where its page put it and slid over as the page took over; padded
        // like a page, it counted the sidebar twice.
        .overlay(alignment: .topLeading) {
            MacHandoffOverlay(handoff: handoff, picture: macPictureFrame)
        }
        .coordinateSpace(name: Self.pagerSpace)
        // The phone's transport, at the viewer rather than on a page for the
        // phone's reason: it reads whichever clip is current, so it follows
        // every advance — Next Video, auto-play, a swipe.
        .overlay { macVideoControls }
        .background { macZoomKeys }
        .onContinuousHover { _ in pokeControls() }
    }

    /// Photos' zoom keys: ⌘+ (and ⌘=, the same key without Shift), ⌘− and ⌘0
    /// to fit. They reach whichever photo is on screen; on a clip they do
    /// nothing.
    private var macZoomKeys: some View {
        Group {
            Button("Zoom In") { macZoom.zoomIn() }
                .keyboardShortcut("+", modifiers: .command)
            Button("Zoom In") { macZoom.zoomIn() }
                .keyboardShortcut("=", modifiers: .command)
            Button("Zoom Out") { macZoom.zoomOut() }
                .keyboardShortcut("-", modifiers: .command)
            Button("Zoom to Fit") { macZoom.fit() }
                .keyboardShortcut("0", modifiers: .command)
        }
        .hidden()
    }

    @ViewBuilder
    private var macVideoControls: some View {
        // The clip coming in, while one is: the one it follows has ended.
        if displayedItem.mediaType == .video,
           let playback = handoff.incoming ?? preloader.existing(displayedItem.assetID) {
            let showing = macControlsShown || !playback.isPlaying
            VideoControls(model: playback)
                .opacity(showing ? 1 : 0)
                .allowsHitTesting(showing)
                .animation(.easeInOut(duration: 0.2), value: showing)
                .background {
                    // Space, K, J, L, the arrows, comma, period and M, as in
                    // every Mac player. Only here, so only while a clip is on
                    // screen; it reads no clicks.
                    VideoKeys(model: playback, onKey: pokeControls)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                }
        }
    }

    /// Brings the controls up, and puts them away again shortly after.
    private func pokeControls() {
        if !macControlsShown { macControlsShown = true }
        macControlsHide?.cancel()
        macControlsHide = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            macControlsShown = false
        }
    }

    /// Gets the next clip buffering while this one plays.
    ///
    /// The pages either side warm themselves, as on the phone. Next Video and
    /// auto-play jump past any photographs in between, to a page the scroll
    /// view hasn't built — so that one is asked for here, and arriving at it
    /// starts from a buffer rather than from a request.
    private func warmNextVideo() {
        guard displayedItem.mediaType == .video else { return }
        guard let next = adjacentVideo(forward: true) else {
            rollOn?.cancel()
            rollOn = Task {
                await joinNextDays()
                if !Task.isCancelled, adjacentVideo(forward: true) != nil { warmNextVideo() }
            }
            return
        }
        preloader.warm(
            assetID: next.assetID, client: session.client,
            quality: PlaybackSettings.currentQuality
        )
    }

    /// Decodes the photographs on either side of the one shown before a swipe
    /// reaches them.
    ///
    /// The jank was image arrival, not the scroll: `LazyHStack` builds the next
    /// page only as it slides in, so its `.task` fetched the 2048 px preview
    /// mid-swipe and the picture popped from ThumbHash blur to sharp in the
    /// middle of the transition. Loading the neighbours' models now — the same
    /// models the pages will use, since `ViewerModelCache` hands back one per
    /// item — means the image is already decoded and set when the page appears,
    /// so it slides in whole.
    ///
    /// `load()` guards itself with `hasLoaded`, so warming a neighbour twice (or
    /// warming one that is already the current page) costs nothing. A window of
    /// two each way keeps a run of quick swipes ahead of the fingers.
    private func warmNeighbours(around id: UUID) {
        guard let index = macPages.firstIndex(where: { $0.id == id }) else { return }
        for offset in [-2, -1, 1, 2] {
            let neighbour = index + offset
            guard macPages.indices.contains(neighbour) else { continue }
            let model = cache.model(for: macPages[neighbour], spaceID: space(of: macPages[neighbour]).id)
            Task {
                await model.load(loader: session.loader, client: session.client)
                await model.loadPreview(loader: session.loader)
            }
        }
    }
    #endif

    #if !os(tvOS)
    /// The grid's Add to Shared Album, for one photo. Where it went is kept on
    /// the photo's model, as the old menus kept it: the toolbar's mark on a
    /// Mac, "Added to …" along the bottom on the phone.
    private func addToSharedAlbum(_ item: TimelineItem, model: AssetDetailModel) -> some View {
        AddToAlbumSheet(
            session: session, items: [item], source: space(of: item),
            offersLibraries: true, sharedOnly: true
        ) { outcome in
            addRequest = nil
            guard let outcome else { return }
            for place in outcome.places where !model.addedTo.contains(place) {
                model.addedTo.append(place)
            }
            model.addError = nil
        }
    }
    #endif

    private var subject: String {
        #if os(iOS)
        return currentItem.mediaType == .video ? "This Video" : "This Photo"
        #else
        return item.mediaType == .video ? "This Video" : "This Photo"
        #endif
    }

    // MARK: - Chrome

    #if os(iOS)
    /// One line, whatever last happened: a failure first, then the edits that
    /// leave no trace on screen, then the shared-space confirmation.
    private var toast: String? {
        let model = currentModel
        if let error = model.addError { return error }
        if let notice = model.notice { return notice }
        if !model.addedTo.isEmpty { return "Added to \(model.addedTo.joined(separator: ", "))" }
        return nil
    }

    @ViewBuilder
    private var toastLayer: some View {
        if let toast {
            VStack {
                Spacer()
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(currentModel.addError == nil ? .white : .orange)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glassCapsule(tint: .viewerGlassTint, interactive: false)
                    .padding(.bottom, 150)
            }
            .viewerChromeScheme()
            .transition(.opacity)
            .allowsHitTesting(false)
        }
    }

    /// Closes the viewer, handing the tab bar back as it goes.
    ///
    /// Returned at the start of the way out rather than at the end, which is
    /// when `onDisappear` would: there, the bar slid back in after the grid had
    /// already settled, and every trip into a photograph ended with the app
    /// reassembling itself. Started together, the bar comes back with the grid.
    ///
    /// `velocity` is a drag's, as it was let go, for the photo to leave with.
    /// - Parameter flyingBack: false for a photo that's leaving the grid as
    ///   the viewer closes. Fade out when its tile is going away.
    private func leave(velocity: CGSize = .zero, flyingBack: Bool = true) {
        GridChrome.shared.viewerClosed(tabBarToken)
        focusReport?.cancel()
        handoff.cancel()
        rollOn?.cancel()
        // Over the grid: the photo flies back into its tile, which the stage
        // asks the grid to bring on screen first. See `ViewerStage.close`.
        if let stage {
            reportedFocus = currentItem.id
            onFocus(currentItem)
            stage.close(
                current: currentItem,
                image: flyingBack ? currentModel.image ?? currentModel.placeholder : nil,
                velocity: velocity
            )
            return
        }
        dismiss()
    }

    /// Tells the grid which photo is on screen, once a swipe has settled.
    ///
    /// The grid underneath follows along while it can't be seen, so closing
    /// the viewer zooms straight into the tile of the photo you ended on — not
    /// back to the one you first tapped, with the grid then jumping to catch
    /// up once the viewer had gone, which is what it used to do.
    ///
    /// A moment after settling rather than on every page: moving the grid lays
    /// out a screen of tiles, and doing it between two quick swipes would be
    /// work the swipe can feel.
    private func reportFocusSoon() {
        focusReport?.cancel()
        focusReport = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            cache.releaseImages(farFrom: currentItem.id, in: pages)
            guard reportedFocus != currentItem.id else { return }
            reportedFocus = currentItem.id
            onFocus(currentItem)
        }
    }

    /// Back on its own, and the actions grouped — the split in screenshot one.
    ///
    /// Separate pieces rather than one bar across the top: a full-width bar
    /// covers the top of the photo, and the whole point of hiding the
    /// navigation bar was to stop doing that.
    private var topChrome: some View {
        HStack(alignment: .top) {
            ViewerButton(symbol: "chevron.left", label: "Back") { leave() }

            Spacer()

            // One capsule, two glyphs — the grouping on the right of
            // screenshot one. The glyphs carry no glass of their own.
            HStack(spacing: 0) {
                Button {
                    showSlideshow = true
                } label: {
                    ViewerGlyph(symbol: "play.rectangle", glass: false)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play slideshow")

                // Only while watching a clip that has another after it. A
                // button rather than a gesture: Photos spends up on the info
                // panel and down on dismissing, and neither is worth trading
                // for a skip. One tap, in the chrome that is already open.
                if currentItem.mediaType == .video, hasNextVideo {
                    Button {
                        goToAdjacentVideo(forward: true)
                    } label: {
                        ViewerGlyph(symbol: "forward.end", glass: false)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Next video from this day")
                }

                Menu {
                    moreMenuItems
                } label: {
                    ViewerGlyph(symbol: "ellipsis", glass: false)
                }
                .accessibilityLabel("More")
            }
            .glassCapsule(tint: .viewerGlassTint)
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .viewerChromeScheme()
        .transition(.opacity)
    }

    /// The date, then four round buttons across the width — screenshot one.
    private var bottomChrome: some View {
        VStack(alignment: .leading, spacing: 16) {
            // A video puts its playback bar on this line instead — play, the
            // track and mute need the width, and the date stacked on top of
            // them was exactly the collision it looked like.
            //
            // The row is reserved either way. Dropping it for videos let the
            // four buttons slide down thirty-odd points, so swiping from a
            // photo to a clip jolted the whole bar.
            Group {
                if currentItem.mediaType != .video {
                    Text(
                        currentItem.capturedAt,
                        format: .dateTime.month(.abbreviated).day().year()
                    )
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    // On the same dark glass as the buttons under it. A shadow
                    // was all this had, and over a bright photo that left white
                    // type on white.
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .glassCapsule(tint: .viewerGlassTint, interactive: false)
                }
            }
            // The pill's height, reserved for photos and videos alike.
            .frame(height: 26, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)

            GlassGroup(spacing: 20) {
                HStack(spacing: 0) {
                    ViewerButton(symbol: "square.and.arrow.up", label: "Share", action: share)
                        .frame(maxWidth: .infinity)
                    ViewerButton(
                        symbol: currentModel.isFavorite ? "heart.fill" : "heart",
                        label: "Favorite",
                        // The brand red, not the system one. `.red` is
                        // #FF453A — oranger and more saturated than the
                        // #F7605C the icon and every other accent use, and
                        // the two sitting a tab bar apart read as a mistake.
                        tint: currentModel.isFavorite ? .accentColor : .white
                    ) {
                        Task { [model = currentModel] in
                            await model.toggleFavorite(session.client)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    ViewerButton(symbol: "info.circle", label: "Information") {
                        showInfo = true
                    }
                    .frame(maxWidth: .infinity)
                    // Always four, on every phone. Remove used to be left out
                    // of a photo somebody else added to a shared library, so
                    // family members saw three buttons spread across the
                    // width and the owner four, for the same photo. Who may
                    // remove it hasn't changed (`SpacePermissions.mayRemove`,
                    // which the NAS enforces too): for anyone else the button
                    // is dimmed, and pressing it says who can.
                    let mayRemove = space.allowsRemoving(
                        addedBy: currentItem.uploadedBy, by: session.user?.id
                    )
                    // The glyph is what dims: opacity on the button does
                    // nothing inside the glass group, which draws the glass.
                    ViewerButton(
                        symbol: "trash", label: "Remove",
                        tint: mayRemove ? .white : .white.opacity(0.4)
                    ) {
                        if mayRemove {
                            confirmDelete = true
                        } else {
                            let model = currentModel
                            Task { await model.flash(SpacePermissions.removalRefusal) }
                        }
                    }
                    .accessibilityHint(mayRemove ? "" : SpacePermissions.removalRefusal)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
        .viewerChromeScheme()
        .disabled(isWorking)
        .transition(.opacity)
    }

    @ViewBuilder
    private var moreMenuItems: some View {
        Button {
            showSlideshow = true
        } label: {
            Label("Slideshow", systemImage: "play.rectangle")
        }

        Divider()
        Button {
            showTagEditor = true
        } label: {
            Label("Edit Tags", systemImage: "tag")
        }
        Divider()
        Button {
            showDateEditor = true
        } label: {
            Label("Edit Date & Time", systemImage: "calendar")
        }
        // Photos only. Rotating a video would mean re-encoding it, which is a
        // different and far more expensive thing than correcting a tag.
        if currentItem.mediaType != .video {
            Button {
                rotate(.left)
            } label: {
                Label("Rotate Left", systemImage: "rotate.left")
            }
            Button {
                rotate(.right)
            } label: {
                Label("Rotate Right", systemImage: "rotate.right")
            }
        }

        if session.hasSharedAlbums {
            Divider()
            Button {
                addRequest = AddToAlbumRequest(sharedOnly: true)
            } label: {
                Label("Add to Shared Album", systemImage: "person.2.badge.plus")
            }
        }
    }

    /// Turns this photo. The thumbnails are regenerated on the NAS, so the grid
    /// catches up over delta sync; the open preview is dropped server-side and
    /// re-renders the right way up on the next view.
    private func rotate(_ rotation: MediaRotation) {
        Task { [asset = currentItem, model = currentModel] in
            guard let result = try? await session.client?.rotate(
                spaceID: space.id, assetIDs: [asset.assetID], rotation
            ), result.updated > 0 else {
                await model.flash("Couldn't rotate this photo.")
                return
            }
            await model.flash("Rotated — the thumbnail will catch up shortly.")
        }
    }

    /// The share sheet, up at once, with the original coming down behind it.
    ///
    /// This used to fetch the original first and open the sheet after, with
    /// nothing on screen in between, and a download that failed ended there
    /// without a word. Away from home or for a video that wait was long enough
    /// that Share looked broken. See `PendingOriginals`.
    private func share() {
        // Once: a second press while the sheet is still coming up would
        // start the downloads over and present it again.
        guard sharing == nil, let client = session.client else { return }
        sharing = PendingOriginals([currentItem], client: client)
    }
    #endif

    #if os(tvOS)
    /// The action bar's verbs for a video, as the transport bar's menu items.
    private var transportActions: TVTransportActions {
        let model = cache.model(for: displayedItem, spaceID: space.id)
        return TVTransportActions(
            isFavorite: model.isFavorite,
            toggleFavorite: { Task { await model.toggleFavorite(session.client) } },
            showInfo: { showInfo = true },
            // Whatever is either side, photo or clip: the player keeps left and
            // right for skipping, so this is the way on through the album.
            previous: neighbor(by: -1) == nil ? nil : { step(by: -1) },
            next: neighbor(by: 1) == nil ? nil : { step(by: 1) },
            spaces: session.sharedSpaces.filter { $0.id != space.id }.map { target in
                .init(name: target.name) {
                    Task { await model.addTo(target, client: session.client) }
                }
            },
            isAddedToSpace: !model.addedTo.isEmpty
        )
    }
    #endif

    #if !os(iOS)
    /// White, but on a television whatever the button itself asks for: dark on
    /// the white one that has the focus.
    private static var barButton: AnyShapeStyle {
        #if os(tvOS)
        AnyShapeStyle(.primary)
        #else
        AnyShapeStyle(.white)
        #endif
    }

    private var actionBar: some View {
        let model = cache.model(for: displayedItem, spaceID: space.id)
        return HStack(spacing: 34) {
            // No swipe on a Mac or an Apple TV, so the thing an iPhone does
            // with a flick needs a button here. Only while watching a video —
            // on a photo they would have nothing to say.
            if displayedItem.mediaType == .video {
                Button {
                    goToAdjacentVideo(forward: false)
                } label: {
                    Image(systemName: "backward.end")
                }
                .disabled(adjacentVideo(forward: false) == nil)
                .help("Previous video from this day")
                #if os(macOS)
                .keyboardShortcut(.leftArrow, modifiers: .command)
                #endif

                Button {
                    goToAdjacentVideo(forward: true)
                } label: {
                    Image(systemName: "forward.end")
                }
                .disabled(adjacentVideo(forward: true) == nil)
                .help("Next video from this day")
                #if os(macOS)
                .keyboardShortcut(.rightArrow, modifiers: .command)
                #endif
            }

            #if os(tvOS)
            Text(Self.tvStamp.string(from: displayedItem.capturedAt))
                .font(.headline)
                .monospacedDigit()
                .foregroundStyle(.white)
            Spacer()
            #endif

            Button {
                Task { await model.toggleFavorite(session.client) }
            } label: {
                Image(systemName: model.isFavorite ? "heart.fill" : "heart")
                    .foregroundStyle(
                        model.isFavorite ? AnyShapeStyle(Color.accentColor) : Self.barButton
                    )
                    #if os(tvOS)
                    .tvBarCircle()
                    #endif
            }
            .accessibilityLabel(model.isFavorite ? "Unfavorite" : "Favorite")
            #if os(tvOS)
            .focused($tvFocus, equals: .bar)
            #endif

            Button { showInfo = true } label: {
                #if os(tvOS)
                // The button is the circle.
                Image(systemName: "info").fontWeight(.semibold).tvBarCircle()
                #else
                Image(systemName: "info.circle")
                #endif
            }
            .accessibilityLabel("Info")

            // The action neither reference app has: put this photo in a shared
            // space. A row, not a copy — the bytes are already on the NAS.
            if !session.sharedSpaces.isEmpty {
                Menu {
                    ForEach(session.sharedSpaces.filter { $0.id != space.id }) { target in
                        Button {
                            Task { await model.addTo(target, client: session.client) }
                        } label: {
                            Label(target.name, systemImage: "person.2")
                        }
                    }
                } label: {
                    Image(systemName: model.addedTo.isEmpty
                          ? "rectangle.stack.badge.plus"
                          : "rectangle.stack.badge.person.crop.fill")
                        #if os(tvOS)
                        .tvBarCircle()
                        #endif
                }
                #if os(tvOS)
                .menuStyle(.button)
                #endif
                .accessibilityLabel("Add to Shared Space")
            }
        }
        #if os(tvOS)
        .font(.system(size: 34, weight: .medium))
        .contentButton(.glassCircle)
        .environment(\.colorScheme, .dark)
        #else
        .font(.title3)
        .foregroundStyle(.white)
        #endif
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        #if os(tvOS)
        .background {
            LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                .padding(.top, -60)
                .ignoresSafeArea()
        }
        .focusSection()
        #else
        .background(.black.opacity(0.55))
        #endif
    }
    #endif
}

// MARK: - One page

#if os(tvOS)
extension View {
    /// Every button under a photo the same size and round, whatever its symbol.
    fileprivate func tvBarCircle() -> some View {
        frame(width: 84, height: 84).contentShape(Circle())
    }
}
#endif

/// The media for one photo, and nothing else.
///
/// Split out of the viewer so the chrome doesn't redraw when a page's preview
/// lands, and so a page that isn't on screen can tell — a video three swipes
/// away must not be playing.
private struct AssetPage: View {
    /// Read here so a warmed neighbour is fetched in the same representation the
    /// page will actually play — see the `warm` call below.
    @Environment(\.connectionMonitor) private var connection
    let model: AssetDetailModel
    let session: AppSession
    /// Read rather than passed in: this page is hosted in a view controller
    /// that outlives any one render, so a flag baked in at build time would
    /// still say "not current" long after the pager arrived here.
    let focus: PagerFocus
    let preloader: VideoPreloader
    let showsChrome: Bool
    let onSingleTap: () -> Void
    var onFinished: () -> Void = {}
    @Binding var isZoomed: Bool
    /// Over the grid, the page draws no black: a drag down moves the photo
    /// alone, over black the stage fades. See `ViewerStage`.
    var transparent = false
    #if os(iOS)
    /// The stage this viewer is on, when it is on one. Read, not copied, for
    /// the reason `focus` is.
    var stage: ViewerStage?
    #endif
    #if os(macOS)
    /// The viewer's zoom keys, which reach whichever page is on screen. Nil
    /// where a photo is only shown, not looked into.
    var macZoom: MacPhotoZoom?
    #endif

    private var isCurrent: Bool { focus.currentID == model.item.id }

    var body: some View {
        ZStack {
            transparent ? Color.clear : Color.black

            if model.item.mediaType == .video {
                video
            } else if let shown = model.bestImage ?? model.placeholder {
                // One branch, deliberately. The blurred ThumbHash and the sharp
                // preview used to be two, which meant SwiftUI tore the zoomable
                // scroll view down and built a new one the moment the preview
                // landed — a visible pop rather than a resolve, and it threw
                // away a zoom if you were already pinching.
                //
                // Now the same view is handed a better image (the representable
                // swaps it in place, keeping the zoom) and the blur animates
                // away, so the photo sharpens where it stands.
                // The blur rides in an overlay rather than on the zoomable view
                // itself. A `.blur` left attached keeps an offscreen render pass
                // alive for the whole session — including every frame of a pinch
                // — for the sake of the first quarter second.
                zoomable(shown)
                    .overlay {
                        if model.image == nil, let placeholder = model.placeholder {
                            Image(platformImage: placeholder)
                                .resizable()
                                .scaledToFit()
                                .blur(radius: 14, opaque: true)
                                .ignoresSafeArea()
                                .allowsHitTesting(false)
                                .transition(.opacity)
                        }
                    }
                    .animation(.easeOut(duration: 0.28), value: model.image == nil)
            } else if model.imageError == nil {
                ProgressView().tint(.white)
            }

            if let imageError = model.imageError {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(imageError).font(.caption).foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .task { await model.load(loader: session.loader, client: session.client) }
        .task(id: wantsPreview) {
            guard wantsPreview else { return }
            // A neighbor away from home gives the page on screen a moment to
            // claim the connection first — see `waitForTurn`.
            if !isCurrent, await !waitForTurn() { return }
            await model.loadPreview(loader: session.loader)
        }
        // Then the original, sized to this screen — once the detail says how
        // big it is, so a RAW past the limit is never fetched. Same gate as the
        // preview: away from home a neighbor still yields to a clip buffering.
        .task(id: SharpTrigger(wants: wantsPreview, hasDetail: model.detail != nil)) {
            guard wantsPreview, model.detail != nil else { return }
            if !isCurrent, await !waitForTurn() { return }
            await model.loadSharp(client: session.client)
        }
    }

    private struct SharpTrigger: Equatable {
        let wants: Bool
        let hasDetail: Bool
    }

    /// Whether this page may fetch its full-size picture now.
    ///
    /// At home, always, as on a Mac or a television. Away from home a video's
    /// page never does — its poster is up for the moment before the first frame
    /// and the 512 carries that — and a photo either side waits while a clip on
    /// screen is still filling its buffer. A photo on screen always may.
    private var wantsPreview: Bool {
        #if os(iOS)
        if NetworkLocality.shared.carriesOriginals == true { return true }
        if model.item.mediaType == .video { return false }
        return isCurrent || !preloader.isLinkBusy
        #else
        return true
        #endif
    }

    /// For a neighbor, away from home: whether the connection is still free a
    /// beat from now.
    ///
    /// The pager builds a page and its neighbors together, so without the beat a
    /// neighbor could look, find the connection free, and start loading in the
    /// instant before the clip on screen claims it. A claim arriving in the
    /// meantime flips `isLinkBusy`, which cancels the task waiting here. At home
    /// there is nothing to wait for.
    private func waitForTurn() async -> Bool {
        #if os(iOS)
        guard NetworkLocality.shared.carriesOriginals != true else { return true }
        try? await Task.sleep(nanoseconds: 300_000_000)
        return !Task.isCancelled && !preloader.isLinkBusy
        #else
        return true
        #endif
    }

    @ViewBuilder
    private var video: some View {
        #if os(iOS) || os(macOS)
        // Only the page you're looking at gets a *layer*. A neighbour still
        // prepares — see the `task` below — but rendering three video layers to
        // have two of them offscreen costs GPU for nothing.
        if isCurrent {
            clip
                // Keyed on the model being there, so a clip let go of while it
                // is on screen is claimed straight back rather than left on its
                // poster.
                .task(id: preloader.existing(model.item.assetID) == nil) { claimClip() }
        } else if let poster = model.image ?? model.placeholder {
            // Built ahead by the pager and not being watched. Show the poster,
            // but get the bytes moving: this is the page you are one swipe —
            // or one finished clip — away from.
            //
            // Away from home, only once the clip on screen has what it needs:
            // keyed on `isLinkBusy`, so this runs again the moment the
            // connection frees and is canceled the moment it is claimed.
            Image(platformImage: poster).resizable().scaledToFit()
                .task(id: preloader.isLinkBusy) {
                    guard !preloader.isLinkBusy, await waitForTurn() else { return }
                    preloader.warm(
                        assetID: model.item.assetID, client: session.client,
                        // Same representation the page itself will ask for, or
                        // arriving at a warmed neighbour would throw the buffer
                        // away and refetch the other one.
                        quality: PlaybackSettings.currentQuality
                    )
                }
        }
        #else
        clip
            .task(id: preloader.existing(model.item.assetID) == nil) { claimClip() }
        #endif
    }

    /// The clip, once its model is claimed, and its poster until then.
    ///
    /// Looked up, never claimed. Claiming reorders the preloader's cache and
    /// can let another clip go, and done here, in the body, it redrew this
    /// page without end: each pass's claim was a change the page itself was
    /// watching, so it asked for another pass. At home, where a clip's page
    /// also loads its full-size picture, that froze the viewer on opening
    /// any video — the picture up, no controls, no swiping. The claim is
    /// `claimClip`'s, run from a task.
    @ViewBuilder
    private var clip: some View {
        if let playback = preloader.existing(model.item.assetID) {
            #if os(iOS)
            // The tap goes *in* rather than being wrapped around the outside:
            // the player owns the double-tap skip zones, and a chrome toggle
            // attached out here would win the race and fire on the first tap of
            // every skip.
            VideoPlayerView(
                assetID: model.item.assetID,
                client: session.client,
                poster: model.image ?? model.placeholder,
                showsControls: showsChrome,
                onSingleTap: onSingleTap,
                onFinished: onFinished,
                isActive: true,
                // Until the clip has finished growing out of its tile. See
                // `holdsPlayback`.
                holdsPlayback: stage.map { !$0.showsViewer } ?? false,
                model: playback
            )
            .ignoresSafeArea()
            #else
            VideoPlayerView(
                assetID: model.item.assetID,
                client: session.client,
                poster: model.image ?? model.placeholder,
                onFinished: onFinished,
                model: playback
            )
            #endif
        } else if let poster = model.image ?? model.placeholder {
            // For the moment before the claim lands. The player draws this
            // same poster until its first frame, so the hand-over doesn't show.
            Image(platformImage: poster).resizable().scaledToFit()
        }
    }

    /// Claims this page's clip from the preloader — as the page becomes the
    /// one on screen, and again if its model was let go of while it was.
    private func claimClip() {
        _ = preloader.model(for: model.item.assetID)
    }

    @ViewBuilder
    private func zoomable(_ platformImage: PlatformImage) -> some View {
        #if os(iOS)
        ZoomableImage(
            image: platformImage,
            isCurrent: isCurrent,
            onZoomChange: { zoomed in
                guard isCurrent else { return }
                withAnimation(.easeInOut(duration: 0.2)) { isZoomed = zoomed }
                // Zoomed in, the detail Photos shows when you look closely:
                // the original at up to 4096 px, in place.
                if zoomed { Task { await model.loadFullResolution(client: session.client) } }
            },
            onSingleTap: onSingleTap
        )
        .ignoresSafeArea()
        // A photo you've moved on from lets the zoom-sized original go.
        .onChange(of: isCurrent) { _, current in
            if !current { model.dropFullResolution() }
        }
        #elseif os(macOS)
        if let macZoom {
            // Pinch, double-click, ⌘+ and ⌘−, as in Photos. Zoomed past what
            // the preview holds, the original takes its place where it stands.
            MacZoomableImage(
                image: model.fullImage ?? platformImage,
                isCurrent: isCurrent,
                zoom: macZoom,
                onZoomChange: { zoomed in
                    guard isCurrent else { return }
                    isZoomed = zoomed
                },
                onWantsDetail: {
                    Task { await model.loadFullResolution(client: session.client) }
                }
            )
            // A photo you've moved on from goes back to its preview: the
            // original is tens of megabytes of bitmap, held for one look.
            .onChange(of: isCurrent) { _, current in
                if !current { model.dropFullResolution() }
            }
        } else {
            Image(nsImage: platformImage).resizable().scaledToFit()
                .allowedDynamicRange(.high)
        }
        #else
        Image(uiImage: platformImage).resizable().scaledToFit()
            .allowedDynamicRange(.high)
        #endif
    }
}

// MARK: - Chrome pieces

extension View {
    /// Pins viewer chrome to the dark appearance.
    ///
    /// Glass and materials both sample what's behind them, and over a black
    /// canvas the light variants wash out to near-white. Scoped to the chrome
    /// rather than the whole viewer on purpose: a sheet inherits the presenting
    /// view's environment, so setting this at the root dragged the Information
    /// panel, the tag editor and the rating sheet into dark mode along with it —
    /// on a phone set to light, in a viewer they'd only just opened.
    func viewerChromeScheme() -> some View {
        environment(\.colorScheme, .dark)
    }
}

#if os(iOS)
/// A clip's transport, gone the moment a swipe heads for a photo.
///
/// The transport floats over the whole viewer rather than riding on the clip's
/// page (see the overlay in `body`), so the photo slid in underneath it and it
/// stayed until the swipe had settled — a beat after the photo arrived, and
/// sometimes a second. Swiping on to another clip keeps it, as before; a swipe
/// that springs back brings it back.
///
/// A modifier of its own so a swipe starting redraws this and nothing else.
private struct TransportYieldsToPhotos: ViewModifier {
    let focus: PagerFocus

    func body(content: Content) -> some View {
        let leaving = focus.heading.map { $0.mediaType != .video } ?? false
        content
            .opacity(leaving ? 0 : 1)
            .allowsHitTesting(!leaving)
            .animation(.easeOut(duration: 0.15), value: leaving)
    }
}
#endif

/// One round glass button, the shape the viewer's controls take.
private struct ViewerButton: View {
    let symbol: String
    let label: String
    var tint: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ViewerGlyph(symbol: symbol, tint: tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// The glyph inside a viewer control, sized so the tap target clears 44pt.
///
/// Separate from the button because a `Menu` needs the glyph without a `Button`
/// wrapped round it, and because of `glass`. The top-right pair sit inside one
/// shared capsule, and glass over glass is not a subtler version of glass — it
/// double-refracts, and the circles show as raised lozenges inside the capsule
/// instead of reading as two icons in one control.
private struct ViewerGlyph: View {
    let symbol: String
    var tint: Color = .white
    /// False when an ancestor already provides the glass.
    var glass: Bool = true

    var body: some View {
        let glyph = Image(systemName: symbol)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 46, height: 46)
            .contentShape(Circle())

        if glass {
            // Dark whatever is behind it — see `Color.viewerGlassTint`.
            glyph.glassCircle(tint: .viewerGlassTint)
        } else {
            glyph
        }
    }
}

/// Its own `View` on purpose — a body that observes the model, rather than a
/// closure inside `.sheet` that may not.
private struct InformationSheet: View {
    let model: AssetDetailModel
    let session: AppSession
    /// Rendered as a Mac inspector rather than a sheet: no navigation stack, no
    /// Done button, no stated size. The toolbar's info button is what opens and
    /// closes it, so a second dismissal inside the panel would be a control that
    /// competes with the one the user just pressed.
    var isInspector = false
    /// Called once the photo has been re-dated from the panel. The iPhone and
    /// iPad viewer leaves for the grid, as after Edit Date & Time in its menu;
    /// nil stays on the photo with the panel showing its new date.
    var onRedated: (() -> Void)? = nil
    let onDone: () -> Void

    @State private var showCreditEditor = false
    @State private var showLocationEditor = false
    @State private var showDateEditor = false

    /// Anyone who may add to the library may re-date what's in it, as the
    /// server has it (`MediaEditController.editCaptureTime`): not a viewer.
    private func mayEditDate(_ detail: AssetDetail) -> Bool {
        guard let space = session.spaces.first(where: { $0.id == detail.spaceID }) else { return false }
        return space.role != .viewer
    }

    /// An album shared with people has its own contributor list. The NAS
    /// requires a contributor to change a photo's location.
    private func mayEditLocation(_ detail: AssetDetail) -> Bool {
        if session.spaces.contains(where: { $0.id == detail.spaceID }) { return true }
        return session.library(id: detail.spaceID).role != .viewer
    }

    /// In a shared space, for its owner or for whoever the photo counts as
    /// added by. See `SpacePermissions.mayChangeCredit`.
    private func mayEditCredit(_ detail: AssetDetail) -> Bool {
        guard detail.isSharedSpace,
              let space = session.spaces.first(where: { $0.id == detail.spaceID })
        else { return false }
        return SpacePermissions.mayChangeCredit(
            kind: space.kind, role: space.role,
            addedBy: detail.uploadedBy.id, user: session.user?.id
        )
    }

    var body: some View {
        if isInspector {
            content
        } else {
            sheetBody
        }
    }

    private var sheetBody: some View {
        NavigationStack {
            content
                .sheetTitle("Information")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                #if !os(tvOS)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: onDone)
                    }
                }
                #endif
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 560)
        #elseif os(tvOS)
        // Wide enough for a camera and a lens to each keep to a line.
        .frame(width: 1040, height: 860)
        #endif
    }

    @ViewBuilder
    private var content: some View {
        if let detail = model.detail {
            #if !os(tvOS)
            // Only where a correction can actually be applied: a shared space,
            // where more than one person's photos are mixed together and the
            // name on one can be wrong. And only for someone who may change it,
            // since the credit also decides who may remove the photo.
            InformationPanel(
                detail: detail,
                onEditCredit: mayEditCredit(detail) ? { showCreditEditor = true } : nil,
                onEditLocation: mayEditLocation(detail) ? { showLocationEditor = true } : nil,
                onEditDate: mayEditDate(detail) ? { showDateEditor = true } : nil,
                peopleSection: model.photoPeople.flatMap { found in
                    found.faces.isEmpty ? nil : AnyView(
                        PhotoPeopleSection(
                            session: session, spaceID: detail.spaceID, assetID: detail.assetID,
                            faces: found.faces
                        ) { model.photoPeople = $0 }
                    )
                }
            )
            .task {
                if let client = session.client { await model.loadPeople(client) }
            }
            .sheet(isPresented: $showLocationEditor) {
                LocationEditorSheet(
                    session: session,
                    spaceID: detail.spaceID,
                    assetID: detail.assetID,
                    current: detail.latitude.flatMap { lat in
                        detail.longitude.map { (latitude: lat, longitude: $0) }
                    },
                    currentName: detail.placeName
                ) { changed in
                    showLocationEditor = false
                    // Re-read: the server decides the place name, and the panel
                    // should show the words search will actually match.
                    if changed, let client = session.client {
                        Task { await model.loadDetail(client) }
                    }
                }
            }
            .sheet(isPresented: $showDateEditor) {
                DateTimeEditorSheet(
                    items: [model.item],
                    // The clock Info shows, which an edit that left the viewer
                    // open has already moved on from the timeline item's.
                    current: detail.capturedTZOffset.flatMap { offset in
                        detail.capturedAt?.addingTimeInterval(TimeInterval(offset))
                    },
                    wallClock: session.supports(ServerCapability.wallClockDates)
                ) { plan in
                    try? await session.client?.setCaptureTimes(spaceID: detail.spaceID, items: plan)
                } onFinished: { done in
                    showDateEditor = false
                    guard done != nil else { return }
                    // Re-read, so the panel shows the date the server now has,
                    // then let the host decide whether the viewer stays.
                    if let client = session.client {
                        Task { await model.loadDetail(client) }
                    }
                    onRedated?()
                }
                .task { await session.loadCapabilities() }
            }
            .sheet(isPresented: $showCreditEditor) {
                CreditEditorSheet(
                    session: session,
                    spaceID: detail.spaceID,
                    assetIDs: [detail.assetID],
                    currentName: detail.uploadedBy.displayName
                ) { changed in
                    showCreditEditor = false
                    // Re-read rather than patch locally: the server decides what
                    // the effective credit is, and guessing here is how the panel
                    // and the grid end up disagreeing.
                    if changed, let client = session.client {
                        Task { await model.loadDetail(client) }
                    }
                }
            }
            #else
            InformationPanel(detail: detail)
            #endif
        } else if let error = model.detailError {
            ContentUnavailableView {
                Label("Couldn't load details", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") {
                    Task {
                        if let client = session.client { await model.loadDetail(client) }
                    }
                }
            }
        } else {
            ProgressView("Loading details…").remoteStop()
        }
    }
}

#if os(macOS)
/// Where the page on screen draws its picture, kept where nothing watches it.
///
/// It changes on every frame of a swipe, as the page slides. Held in the
/// viewer's state, each change redrew the viewer, and every redraw asked the
/// pager again where the swipe should end — measuring "where it began" from
/// wherever the page had got to by then. So a swipe turned a page, then
/// another from part way through, then another: one swipe ran on through the
/// library by itself (build 33), and a nudge left the page 28 points off.
/// Written here, read only by `MacHandoffOverlay` as the next clip comes in.
final class MacPictureFrame {
    var rect: CGRect = .zero
}

/// The next clip cutting in, framed where the page on screen draws its picture.
/// A view of its own so that a fade starting redraws this and not the pager.
private struct MacHandoffOverlay: View {
    let handoff: VideoHandoff
    let picture: MacPictureFrame

    var body: some View {
        if handoff.incoming != nil {
            let rect = picture.rect
            VideoHandoffLayer(handoff: handoff)
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
        }
    }
}

#endif
