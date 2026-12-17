import FrameStationAPI
import FrameStationKit
// `backupContainer` is a `ModelContainer`, declared as a property below.
import SwiftData
import SwiftUI

/// The app's three places — your photos, your albums, everything else — and a
/// search button in the corner.
///
/// Shaped after Photos, deliberately and in detail, because this app is meant
/// to read as a continuation of it rather than as a rival to it. Someone who
/// knows where things are in Photos should not have to learn where they are
/// here.
///
/// Shared albums had a tab of their own and no longer do. It was empty for
/// anyone who shares nothing, and for everyone else it was a second place to
/// look for a named set of photographs — which is what an album is. They sit on
/// the Albums page now, below the ones you made yourself.
struct RootTabView: View {
    @Bindable var session: AppSession

    #if os(iOS)
    /// One engine for the whole app.
    ///
    /// Built here rather than per-tab: two instances over the same queue would
    /// each claim work and each schedule background runs, so a photo could be
    /// uploaded twice and the tabs would disagree about progress.
    @Environment(\.backupContainer) private var modelContainer
    @State private var engine: BackupEngine?
    @State private var backupSettings = BackupSettings.load()
    /// Built alongside the engine and shared with it: the engine is what
    /// discovers an outage, and the grid is what has to say so.
    @State private var connection: ConnectionMonitor?
    /// Looks at the library's thumbnails while the app is open, for curated
    /// albums. Built with the engine, on the same connection monitor, so it
    /// holds back on cellular for the same reasons backup does.
    @State private var curation: CurationRunner?
    /// What just landed in a shared album, for checking.
    ///
    /// Held here because sharing happens in the grid you are *leaving* — usually
    /// the Photos tab — and the review belongs to the grid you arrive at. A tab
    /// cannot hand state to a screen inside another tab; their parent can.
    ///
    /// An object, not an optional, so that it is the same object whichever
    /// copy of this view a navigation destination was built from — see
    /// `ShareReviews`.
    @State private var reviews = ShareReviews()
    /// The viewer albums, collections and Recently Deleted open photos in.
    /// See `OverlayViewer`.
    @State private var overlayViewer = OverlayViewer()
    #endif
    #if !os(macOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    /// Which tab is on screen. Bound so following a share can move you.
    @State private var tab = Tabs.photos
    /// Counts taps on the Photos tab while it is already showing; each one
    /// sends the library grid back to the newest. See `TimelineView.newestRequests`.
    @State private var newestRequests = 0

    /// What the Albums tab has pushed on top of itself.
    ///
    /// Owned here rather than inside `AlbumsView` for the same reason the
    /// review is: a share that starts in the Photos tab has to be able to open
    /// the shared album it landed in, and that album is now a screen *inside*
    /// another tab rather than a tab of its own. Only the parent can both
    /// switch tabs and push.
    ///
    /// Shared albums, and the one section of the page whose cards open them
    /// (`AlbumsRoute.sharedAlbums`), which has to be in here to stay under
    /// what it opens.
    @State private var albumsPath: [AlbumsRoute] = []

    #if os(iOS)
    /// The library the search sheet is searching, and whether it is up at all.
    /// Search is the circle beside the bar rather than a tab in it — see
    /// `FloatingTabBar`.
    ///
    /// The sheet's item rather than a flag beside a value. A value read only
    /// inside `sheet(isPresented:)` is captured from before it was set, so the
    /// first search from a shared album searched the personal library.
    @State private var searchSpace: SpaceDTO?
    /// Backup setup, offered after sign-in the way a fresh install offers it.
    /// See `BackupAccount`.
    @State private var showBackupSetup = false
    #endif

    private enum Tabs: Hashable { case photos, albums, more, search }

    var body: some View {
        #if os(macOS)
        // A Mac gets a sidebar, not a tab bar — see MacSidebar.swift.
        MacRootView(session: session)
        #else
        tabs
        #endif
    }

    #if !os(macOS)
    private var tabs: some View {
        tabContainer
        // The Albums page's data, fetched while the library is what's on
        // screen, so the first visit to Albums finds it ready rather than
        // assembling itself in front of you. Two seconds in, so it doesn't
        // compete with the grid's own first load on the NAS. See
        // `AppSession.albumStore`.
        //
        // And each time the app comes back, from here rather than from the
        // Albums page: opened in the morning on Photos, today's page comes in
        // while you're there. The page holds what it has while you're on it
        // (`CollectionsStore.take`), so whatever isn't in before you get
        // there waits until you leave. The stores' own staleness rules keep
        // this to one request each, and none within a minute of the last.
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if let personal = session.personalSpace {
                await session.collectionsStore(for: personal.id).refreshIfStale()
            }
            await session.albumStore().refreshIfStale()
        }
        #if os(iOS)
        // Ours takes the system bar's place — the system's own is hidden per
        // tab, in `tabContainer`. See `FloatingTabBar` for why it is drawn by
        // hand rather than declared.
        //
        // An overlay rather than an inset, so nothing about the bar's own
        // presence resizes a scroll view: photographs pass under the glass as
        // you scroll, which is the whole point of it floating. What stops them
        // coming to *rest* under it is a constant margin on each screen — see
        // `floatingTabBarClearance`.
        .overlay(alignment: .bottom) {
            // Out of the way while a grid is selecting or a photo is open,
            // because each puts its own bar in exactly this place and two of
            // them there is one too many. See `GridChrome` and
            // `TabBarStepsAside`.
            FloatingTabBar(
                items: [
                    .init(tab: Tabs.photos, title: "Photos", symbol: "photo.on.rectangle"),
                    .init(tab: Tabs.albums, title: "Albums", symbol: "rectangle.stack"),
                    .init(tab: Tabs.more, title: "More", symbol: "ellipsis"),
                ],
                selection: $tab,
                onSearch: { searchSpace = spaceOnScreen },
                onReselect: { tab in
                    if tab == Tabs.photos { newestRequests += 1 }
                },
                // Folds on the library once you're into it, so Personal | All
                // is in reach, and never on a NAS that has said it doesn't
                // serve All: an older one keeps the bar as it was. Not yet
                // knowing counts as serving it, as it does for the grid
                // (`LibraryScope.effective`): the NAS answers a moment after
                // launch, and waiting would leave a quick first scroll with
                // the whole bar, only to fold it a beat later.
                // See `FloatingTabBar.foldable`.
                foldable: tab == .photos && session.personalSpace != nil
                    && !session.lacks(ServerCapability.allLibraries)
            )
            .modifier(TabBarStepsAside())
        }
        // Whichever tab you go to, the bar is open there; coming back to
        // Photos finds it as the library's place says: open on the newest,
        // folded above them. See `GridChrome.tabBarOpen`.
        .onChange(of: tab) { _, _ in GridChrome.shared.foldTabBar() }
        // The library's viewer for albums, collections and Recently Deleted:
        // over the tab view, so over their navigation bars too. See
        // `OverlayViewer`.
        .overlay { OverlayViewerLayer(viewer: overlayViewer) }
        .environment(\.overlayViewer, overlayViewer)
        // Whether the NAS can be reached, over every tab. See `ConnectionPill`.
        // Raised while a toast has the same spot, rather than drawn through it.
        .overlay(alignment: .bottom) {
            if let connection {
                ConnectionPill(monitor: connection)
                    .padding(
                        .bottom,
                        FloatingTabBarMetrics.contentInset + (session.toast == nil ? 0 : 52)
                    )
                    .animation(.spring(duration: 0.35), value: session.toast == nil)
            }
        }
        // Over every tab, for what finished as its screen closed. See
        // `AppSession.toast`.
        .modifier(GridToast(message: $session.toast))
        // A tapped notification's library, opened the way following a share
        // opens one: the tab first, the library a turn later. See
        // `followShare` for why not both at once.
        .onChange(of: session.pendingLibrary, initial: true) { _, pending in
            guard let pending else { return }
            session.pendingLibrary = nil
            if pending.reviewingReports { session.pendingReportReview = pending.spaceID }
            let route = SharedAlbumRoute(spaceID: pending.spaceID)
            tab = .albums
            DispatchQueue.main.async { albumsPath = [.shared(route)] }
        }
        .sheet(item: $searchSpace) { space in
            NavigationStack {
                search(in: space)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { searchSpace = nil }
                        }
                    }
            }
            #if os(iOS)
            // A result opens the viewer in here, whose glass would otherwise
            // come out solid. See `PopupContrast`.
            .standardContrast()
            #endif
        }
        // The same screen as More → Photo Backup → Settings, not a lighter
        // version of it: everything a first backup needs to decide — photo
        // access, on or off, all photos or only new ones, Wi-Fi and power — is
        // already there, and a second copy would drift from the first.
        // Dismissing it by any route counts as having been offered; backup stays
        // off unless it was switched on.
        .sheet(isPresented: $showBackupSetup, onDismiss: { BackupAccount.setupOffered = true }) {
            if let engine {
                // Its own stack here, where it is the whole sheet. Pushed from
                // the Backup page it uses that page's, rather than nesting one.
                NavigationStack {
                    BackupSettingsView(
                        session: session, engine: engine, settings: $backupSettings
                    )
                }
            }
        }
        .environment(\.connectionMonitor, connection)
        // Leaving the app is when the NAS most needs the truth about this
        // device's backlog, and the one moment a run cannot report it itself: a
        // run that is interrupted by being backgrounded never reaches its own
        // end. Without this, somebody who adds five hundred photographs and then
        // switches apps leaves the server believing there is nothing to wake
        // them for. See `BackupEngine.reportBackupState`.
        //
        // And coming back is when a backup left unfinished should carry on.
        // See `BackupEngine.resume`.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                engine?.reportBackupState(force: true)
                // So a run going when the app is put away gets to finish what's
                // in flight. See `BackupEngine.appWentToBackground`.
                engine?.appWentToBackground()
                // Curation only ever runs in the open app. See `CurationRunner`.
                curation?.stop()
            case .active:
                Task { await engine?.resume() }
                curation?.start()
            default:
                break
            }
        }
        .task { [session] in
            guard engine == nil, let container = modelContainer else { return }
            // The runtime's engine, which a background wake-up may have built
            // before this screen existed. It adopts the ledger, seeds the local
            // originals and books background windows as it builds one. See
            // `BackupRuntime`.
            let runtime = BackupRuntime.shared
            let created = runtime.engine(session: session, settings: backupSettings)
            guard let monitor = runtime.connection else { return }
            let runner = CurationRunner(
                session: session, connection: monitor,
                isBackingUp: { [weak created] in created?.isRunning ?? false }
            )
            // A reconnect restarts backup in the runtime. Curation runs only
            // while the app is open, so the screen adds it.
            runtime.onReconnect = { [weak runner] in runner?.start() }
            connection = monitor
            engine = created
            curation = runner
            // Signing out has to stop this engine, and the session is what
            // knows about the sign-out. See `BackupEngine.retire`.
            session.willSignOut = { [weak runner] in
                BackupRuntime.shared.discard()
                runner?.stop()
            }
            // Offered once per sign-in, the way a fresh install offers it —
            // and not to someone who already has backup running.
            //
            // After the notification question, never on top of it. On a first
            // launch both arrive together, and the alert landed over the sheet.
            // Its own task so waiting for that answer holds up nothing below.
            if !BackupAccount.setupOffered, !backupSettings.enabled {
                Task {
                    await PushRegistrar.shared.askOnce()
                    showBackupSetup = true
                }
            }
            // The launch's own `.active` can arrive before this engine exists,
            // so the first pick-up is asked for here as well. Not waited for:
            // it runs for as long as the queue does.
            Task { await created.resume() }
            runner.start()
            // Finish anything a share left outstanding when the app was last
            // taken away. Automatic backup has always resumed itself; this is
            // the manual path getting the same treatment — see `ManualUpload`.
            if let client = session.client {
                await session.pendingUploads.attach(container: container, client: client)
            }
        }
        #endif
    }

    /// The screens, and who draws the bar over them.
    ///
    /// On iOS the system's own bar is hidden and `FloatingTabBar` takes its
    /// place — the reasoning is there, not here. This still uses `TabView`
    /// because it is what switches the screens and keeps each one's navigation
    /// stack alive; only the chrome is ours.
    ///
    /// A television keeps the system bar and the fourth tab. There is no corner
    /// to float a button in, and the focus engine should own the bar rather
    /// than compete with something hand-drawn.
    @ViewBuilder
    private var tabContainer: some View {
        if #available(iOS 18.0, tvOS 18.0, *) {
            TabView(selection: $tab) {
                Tab("Photos", systemImage: "photo.on.rectangle", value: Tabs.photos) {
                    systemBarHidden { NavigationStack { photosTab } }
                }
                Tab("Albums", systemImage: "rectangle.stack", value: Tabs.albums) {
                    systemBarHidden { albumsTab }
                }
                Tab("More", systemImage: "ellipsis", value: Tabs.more) {
                    systemBarHidden { NavigationStack { moreTab } }
                }
                #if os(tvOS)
                // A television keeps the system's fourth tab: there is no
                // corner to put a floating button in, and the focus engine
                // should own the bar.
                Tab("Search", systemImage: "magnifyingglass", value: Tabs.search) {
                    NavigationStack { search(in: nil) }
                }
                #endif
            }
        } else {
            TabView(selection: $tab) {
                systemBarHidden { NavigationStack { photosTab } }
                    .tabItem { Label("Photos", systemImage: "photo.on.rectangle") }
                    .tag(Tabs.photos)

                systemBarHidden { albumsTab }
                    .tabItem { Label("Albums", systemImage: "rectangle.stack") }
                    .tag(Tabs.albums)

                systemBarHidden { NavigationStack { moreTab } }
                    .tabItem { Label("More", systemImage: "ellipsis") }
                    .tag(Tabs.more)

                #if os(tvOS)
                NavigationStack { search(in: nil) }
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }
                    .tag(Tabs.search)
                #endif
            }
        }
    }

    /// Takes the system's bar out from under ours.
    ///
    /// Set on a tab's *content* and not on the `TabView`, which is where it was
    /// first and where it did nothing: tab-bar visibility travels upwards from
    /// the content of a tab to the bar that owns it, so a modifier sitting
    /// outside the container is above the thing meant to read it. A screenshot
    /// is what caught it — the system's bar drawn centered behind ours, the same
    /// three labels twice, a few points apart.
    ///
    /// Hiding it also takes away the room it reserved, which every screen under
    /// our bar now has to ask for itself — `floatingTabBarClearance`. It cannot
    /// be done here for the same reason the hiding *has* to be: what a tab sets
    /// does not reach the screens a navigation stack shows inside it.
    ///
    /// A television keeps its bar, so this is nothing there.
    @ViewBuilder
    private func systemBarHidden(
        @ViewBuilder _ content: () -> some View
    ) -> some View {
        #if os(iOS)
        content().toolbar(.hidden, for: .tabBar)
        #else
        content()
        #endif
    }

    @ViewBuilder
    private var photosTab: some View {
        if let personal = session.personalSpace {
            photosTimeline(personal)
        } else {
            ProgressView()
        }
    }

    /// Albums, with the shared ones on the same page.
    ///
    /// The stack lives out here holding a path, because a share that finishes
    /// in the Photos tab has to be able to open the shared album it landed in —
    /// see `followShare`.
    private var albumsTab: some View {
        NavigationStack(path: $albumsPath) {
            AlbumsView(session: session)
                .navigationDestination(for: AlbumsRoute.self) { route in
                    switch route {
                    case .shared(let route):
                        sharedAlbum(route)
                    case .sharedAlbums:
                        SharedAlbumsView(session: session, store: session.albumStore())
                    }
                }
        }
    }

    /// Search, scoped to one library — the personal one unless told otherwise.
    ///
    /// Searching every library at once is a server question rather than a
    /// navigation one — `/search` is per-space — so the button searches the
    /// library you are looking at. See `spaceOnScreen`.
    @ViewBuilder
    private func search(in space: SpaceDTO?) -> some View {
        if let space = space ?? session.personalSpace {
            SearchView(session: session, space: space)
        } else {
            ProgressView()
        }
    }

    #if os(iOS)
    /// The library on screen, which is the one the search button searches.
    ///
    /// A shared library or shared album open in the Albums tab searches
    /// itself; everywhere else — the Photos tab, the Albums page, More — is the
    /// personal library. Shared albums used to carry a magnifier of their own
    /// in their top bar, because this button only ever searched the personal
    /// library; one button in one place, searching whatever you are looking
    /// at, is simpler, and it is where Photos keeps it.
    private var spaceOnScreen: SpaceDTO? {
        if tab == .albums, case .shared(let route)? = albumsPath.last,
           let shared = route.target(in: session).searchSpace {
            return shared
        }
        return session.personalSpace
    }
    #endif

    @ViewBuilder
    private var moreTab: some View {
        #if os(iOS)
        MoreView(
            session: session, engine: engine, settings: $backupSettings, curation: curation
        )
        #else
        MoreView(session: session)
        #endif
    }

    /// One shared library or one album shared with people, opened from the
    /// Albums page or a notification: a library's timeline either way. See
    /// `SharedAlbumTarget`.
    ///
    /// Resolved from the session rather than carried in the route, so renaming
    /// it from inside updates the title you are looking at.
    @ViewBuilder
    private func sharedAlbum(_ route: SharedAlbumRoute) -> some View {
        switch route.target(in: session) {
        case .library(let space):
            #if os(iOS)
            TimelineView(
                session: session, space: space,
                engine: engine, backupSettings: $backupSettings,
                isPushed: true,
                onShared: followShare,
                reviews: reviews,
                onRemoveOriginals: removeOriginals
            )
            #else
            TimelineView(session: session, space: space, isPushed: true)
            #endif
        case .peopleAlbum(let album, let space):
            // Its own space is never a library, so nothing is shared *into*
            // it from a selection: no review to follow, nothing to clear.
            #if os(iOS)
            TimelineView(
                session: session, space: space,
                engine: engine, backupSettings: $backupSettings,
                isPushed: true, albumID: album.id,
                onShared: followShare
            )
            #else
            TimelineView(session: session, space: space, isPushed: true, albumID: album.id)
            #endif
        case .album(let album):
            // Shared with nobody now: somebody's own album again.
            AlbumDetailView(session: session, album: album, store: session.albumStore())
        case .unavailable:
            // Left rather than left behind: someone else can remove you from a
            // shared album while you are looking at the list it was on.
            ContentUnavailableView {
                Label("Album unavailable", systemImage: "person.2.slash")
            } description: {
                Text("This isn't shared with you anymore.")
            }
        }
    }

    @ViewBuilder
    private func photosTimeline(_ space: SpaceDTO) -> some View {
        #if os(iOS)
        TimelineView(
            session: session, space: space,
            engine: engine, backupSettings: $backupSettings,
            onShared: followShare,
            newestRequests: newestRequests
        )
        #else
        TimelineView(session: session, space: space)
        #endif
    }

    #if os(iOS)
    /// Goes where the photos went.
    ///
    /// The same three steps wherever the share started: remember what landed and
    /// where it came from, show the Albums tab, then open the shared album the
    /// photos landed in.
    ///
    /// In that order, and in two separate updates. Switching the tab and
    /// pushing the album in one update used to be the order here, so that the
    /// album was already showing when the tab came up. On iOS 27 SwiftUI builds
    /// the album and then throws its grid away in the same pass. What stays on
    /// screen is the empty shell of its navigation bar: a large title, an empty
    /// capsule where the + was, and no photographs. That blank page is what
    /// sharing "did nothing" meant. Waiting for the switch to land costs a
    /// glimpse of the Albums page before the album slides over it, and shows
    /// which page the album lives on.
    ///
    /// The destination used to be a tab; it is a screen inside Albums now, so
    /// "point at it" means setting the path rather than an id. Assigning the
    /// whole path rather than appending matters: following two shares in a row
    /// should land you in the second album, not stack one on the other with a
    /// back chevron into a review you have already finished.
    private func followShare(_ review: MoveReview) {
        reviews.begin(review)
        // Both steps every time, without asking which tab is showing. A
        // closure built in an earlier pass can read this view's state as it
        // was then (see `ShareReviews`), and a branch taken on a stale tab
        // could push the album into a tab nobody is looking at. Writing both
        // is right from any tab.
        let route = SharedAlbumRoute(spaceID: review.destinationID)
        tab = .albums
        DispatchQueue.main.async { albumsPath = [.shared(route)] }
    }

    /// Clears the originals from the album they were shared out of.
    ///
    /// Offered rather than assumed, and offered *after* the copies are visibly
    /// sitting in the destination — that is the only point at which agreeing to
    /// it is an informed decision rather than a guess about whether the share
    /// worked.
    ///
    /// Failures are collected rather than fatal: nineteen of twenty removed is
    /// a better outcome than nothing removed, and the one that didn't is still
    /// in the library where it started.
    private func removeOriginals() {
        guard let review = reviews.current, let source = review.source,
              let client = session.client else { return }
        review.isRemoving = true
        review.removeError = nil
        Task {
            var failed = 0
            for assetID in source.assetIDs {
                do {
                    try await client.removeAsset(spaceID: source.space.id, assetID: assetID)
                } catch {
                    failed += 1
                }
            }
            review.isRemoving = false
            if failed == 0 {
                review.removedOriginals = true
            } else {
                review.removeError = failed == source.assetIDs.count
                    ? "Couldn't remove the originals."
                    : "\(failed) of \(source.assetIDs.count) couldn't be removed."
                review.removedOriginals = failed < source.assetIDs.count
            }
        }
    }
    #endif
    #endif
}


/// Settings and everything that isn't a photo.
struct MoreView: View {
    @Bindable var session: AppSession
    #if os(iOS)
    let engine: BackupEngine?
    @Binding var settings: BackupSettings
    let curation: CurationRunner?
    @State private var showBackup = false
    #endif
    @State private var showDeleteAccount = false

    var body: some View {
        container
        .navigationTitle("More")
        // The floating tab bar is drawn over this — see `FloatingTabBar`.
        .floatingTabBarClearance()
        // Blocked People and Delete Account wait on the NAS saying it can do
        // them. Asked again here in case launch couldn't reach it.
        .task { await session.loadCapabilities() }
        .sheet(isPresented: $showDeleteAccount) {
            DeleteAccountSheet(session: session) { showDeleteAccount = false }
        }
        #if os(iOS)
        .sheet(isPresented: $showBackup) {
            if let engine {
                BackupHubView(
                    session: session, engine: engine, settings: $settings
                ) { showBackup = false }
            } else {
                // Never present an empty sheet: if the queue hasn't opened yet,
                // say so rather than showing a blank card.
                ProgressView("Opening backup…")
            }
        }
        #endif
    }

    /// Kept as a `List` — this view is the phone's and the TV's now.
    ///
    /// It briefly grew a grouped-`Form` branch for the Mac, when the Mac still
    /// had a More tab to put it in. macOS settings moved behind ⌘, in
    /// `MacSettingsView`, so that branch became a macOS layout nothing on macOS
    /// could reach.
    @ViewBuilder
    private var container: some View {
        List { sections }
    }

    @ViewBuilder
    private var sections: some View {
        Section {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 42))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.displayName).font(.headline)
                    if let host = session.serverHost {
                        Text(host).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 6)
        }
        Section {
            #if os(iOS)
            Button {
                showBackup = true
            } label: {
                Label(backupStatus, systemImage: backupIcon)
            }
            .tint(.primary)
            #endif
            NavigationLink {
                // Pushed, so it needs the bar's room; the same screen opened as
                // a sheet from the grid does not — hence the flag rather than a
                // modifier on the screen itself.
                SpacesView(session: session)
            } label: {
                Label("Manage Shared Libraries", systemImage: "person.2.badge.gearshape")
            }
            #if os(iOS)
            NavigationLink {
                CurationSettingsView(session: session, runner: curation)
            } label: {
                Label("Curated Albums", systemImage: "sparkles.rectangle.stack")
            }
            #endif
            if session.supports(ServerCapability.reportAndBlock) {
                NavigationLink {
                    BlockedPeopleView(session: session)
                } label: {
                    Label("Blocked People", systemImage: "hand.raised")
                }
            }
        }

        Section {
            AutoPlayToggle()
            // Under its own switch, as Playback Quality's line sits under its
            // picker. As the section's footer it came last, below the quality
            // line, and read as though it described that.
            Text(
                "When a video ends, continue to the next video from the "
                + "same day. Turn this off to play only the video you opened."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            VideoQualityPicker()
        } header: {
            Text("Playback")
        }

        // A tool for chasing a stall, not a setting, so only the build run
        // from Xcode has it. TestFlight and the App Store get Release builds,
        // which never show it. The log behind it runs in every build — see
        // `Diagnostics`.
        //
        // iOS only: the point of exporting is to read a log from a phone that
        // was on cellular, where the console cannot reach. A Mac can just be
        // looked at.
        #if os(iOS) && DEBUG
        Section {
            DiagnosticsExportButton()
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Development builds only. Not in TestFlight or App Store builds.")
        }
        #endif

        Section("Offline") {
            NavigationLink {
                CacheManagementView(session: session)
            } label: {
                Label("Cache Management", systemImage: "internaldrive")
            }
        }

        Section {
            AppearancePicker()
        } footer: {
            Text("Dark keeps the interface out of the way of your photos.")
        }

        Section {
            Button(role: .destructive) {
                session.signOut()
            } label: {
                Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
            }
            if session.supports(ServerCapability.accountDeletion) {
                Button(role: .destructive) {
                    showDeleteAccount = true
                } label: {
                    Label("Delete Account…", systemImage: "person.crop.circle.badge.xmark")
                }
            }
        } footer: {
            Text("FrameStation \(Bundle.appVersion)")
        }
    }

    #if os(iOS)
    /// Mirrors the wording on Synology's own row, because "Photo Backup
    /// Complete" tells you the thing you actually want to know at a glance.
    private var backupStatus: String {
        guard settings.enabled else { return "Photo Backup Off" }
        guard let engine else { return "Photo Backup" }
        if engine.progress.pending > 0 {
            return "Backing Up — \(engine.progress.pending) left"
        }
        return engine.progress.done > 0 ? "Photo Backup Complete" : "Photo Backup"
    }

    private var backupIcon: String {
        guard settings.enabled else { return "icloud.slash" }
        return (engine?.progress.pending ?? 0) > 0
            ? "icloud.and.arrow.up" : "checkmark.icloud"
    }
    #endif
}

extension Bundle {
    static var appVersion: String {
        let version = main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? version : "\(version) (\(build))"
    }
}
