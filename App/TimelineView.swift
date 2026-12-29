#if os(macOS)
import AppKit
#endif
import FrameStationAPI
import FrameStationKit
import SwiftUI

/// The library grid.
///
/// Sections come straight from the manifest, so the scroll view knows how many
/// sections exist and how many cells each holds before any bucket is fetched.
/// Bucket contents load when a section scrolls into view.
///
/// Note for scale: this is a sectioned `LazyVGrid`, which behaves well because
/// only visible buckets are ever materialised. ARCHITECTURE.md §9a still calls
/// for a `UICollectionView` before this meets a 100k library — one flat lazy
/// grid at that size stutters, and prefetching needs real control.
// Shared with macOS since the Mac grid stopped using NavigationLink: a hold
// has to mean "select" there, so navigation is driven from state on both.
#if !os(tvOS)
/// A tapped photo together with the context the viewer needs.
///
/// The three used to be separate `@State` properties, with the destination
/// closure reading two of them off the view while only the third drove
/// presentation. That closure is captured, so it could run a render behind the
/// state it was reading: the viewer opened knowing about one photo, with no day
/// and no page list. Swiping did nothing, the slideshow played a single frame,
/// and nothing anywhere said why.
///
/// Traveling as one value makes that impossible — the destination receives
/// the context as its argument rather than looking it up.
struct OpenedPhoto: Identifiable, Hashable {
    let item: TimelineItem
    let dayItems: [TimelineItem]
    let pageItems: [TimelineItem]
    /// Opens with the Information inspector already showing. "Get Info" in the
    /// grid's menu means exactly that, and asking someone to open the photo and
    /// then press a second button would be two steps for one intention.
    var showsInfo = false

    var id: UUID { item.id }
}
#endif

#if os(iOS)
/// Whether the grid under the open viewer has already been moved to follow it.
///
/// A reference, and not an observable one: nothing draws from it, and setting
/// it as the viewer is swiped through must not redraw the grid behind.
@MainActor
final class ViewerFollow {
    /// Set once the grid has followed the viewer this time round, so closing
    /// it doesn't move the grid a second time. See `TimelineView.followFocus`.
    var movedGrid = false
}
#endif

struct TimelineView: View {
    @Bindable var session: AppSession
    let space: SpaceDTO
    #if os(iOS)
    /// Owned by RootTabView so every tab reads the same backup state.
    let engine: BackupEngine?
    @Binding var backupSettings: BackupSettings
    #endif
    /// A control for changing which space is shown, put in the title's place.
    ///
    /// Supplied by the host rather than built here, because the grid has no
    /// business knowing what else it could be showing — the Shared tab knows
    /// which spaces exist, and the personal tab has nothing to switch between.
    ///
    /// It lives here rather than being wrapped around this view from outside so
    /// that it can be withdrawn during a selection: the title belongs to the
    /// count then, and a space switcher would both fight it for the slot and
    /// offer to navigate away mid-selection.
    var spaceSwitcher: AnyView?
    /// Whether this grid was pushed onto a stack and needs a way back.
    ///
    /// The grid hides the navigation bar while browsing — the whole top-edge
    /// treatment depends on the library running under the clock rather than
    /// stopping below a bar — which also hides the back chevron the system
    /// would have drawn. That cost nothing while every grid was a tab. A shared
    /// album is a pushed screen now, so without this it is a room with the door
    /// painted over: reachable, and escapable only by someone who already knows
    /// the edge-swipe is there.
    var isPushed = false
    /// The album shared with people whose own space this grid is showing.
    ///
    /// Such an album keeps its photos in a space of its own (see
    /// `AlbumDTO.ownSpace`), so its grid is a library's grid — days, months,
    /// years, the scrubber — the same as the shared library beside it on the
    /// Albums page. Two things differ: Edit is the album's settings, and Add
    /// puts photos in the album, which shares them into that space. Sent to
    /// the space directly, they'd be in its grid and not in the album.
    var albumID: UUID? = nil
    /// Told where a selection went, so the host can follow it there.
    ///
    /// The grid can share photos but cannot navigate to the result — it only
    /// knows the space it is showing. The host owns which space is on screen,
    /// so it is the thing that can land you in the destination.
    ///
    /// Handed the whole review, which knows the destination, what arrived and
    /// where it came from: the originals stay put now, and offering to remove
    /// them later means knowing which they were.
    #if os(iOS)
    var onShared: ((MoveReview) -> Void)?
    /// Where a share hands its review to the album it landed in.
    ///
    /// Passed in rather than owned here because the sharing happens in the space
    /// being left, and this is the space being arrived at — two different
    /// instances of this view. An object rather than the review itself, for the
    /// reason `ShareReviews` gives.
    var reviews: ShareReviews?
    /// Clears the originals out of the space they were shared from. Held by the
    /// host because the source is a different space from this one.
    var onRemoveOriginals: (() -> Void)?
    /// Goes up by one each time the Photos tab is tapped while already
    /// showing; each change glides the grid back to the newest and brings the
    /// bar back with it. A counter rather than a flag, so every tap is a change.
    var newestRequests = 0
    #endif

    #if os(iOS)
    /// Items that have just landed in this space, offered for checking. Nil in
    /// every grid but the one they landed in.
    private var review: MoveReview? { reviews?.review(for: space.id) }
    #endif

    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    /// Pops this grid when it was pushed. Unused when it is a tab's root.
    ///
    /// The phone's only: nothing on a Mac calls it, and reading it there tied
    /// the library to the navigation stack's dismiss action, which the stack
    /// hands out afresh while a photo is open on top of it. Each new one
    /// re-rendered the library, which rebuilt the viewer and its toolbar,
    /// which made the stack hand out another — measured on a Mac at a hundred
    /// times a second inside one layout pass, a window that never came back.
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    /// Whether there is room for a labeled rail rather than a bare scrubber.
    ///
    /// Size class rather than idiom: an iPad in a narrow split view is a phone
    /// as far as available width is concerned, and a rail that eats sixty
    /// points of a third-width column would be taking them from the grid.
    private var wantsRail: Bool {
        #if os(macOS)
        return true
        #elseif os(iOS)
        return sizeClass == .regular
        #else
        return false
        #endif
    }

    /// Whether this is your library's own grid: the Photos tab, the Mac's
    /// Personal Space. Only it can show All Photos. A shared library or a
    /// shared album opened on its own shows itself and nothing else, and has
    /// no switch.
    private var isLibraryHome: Bool {
        space.kind == .personal && albumID == nil && !isPushed
    }

    /// What this grid shows: your library, or every library you're in. See
    /// `LibraryScope.effective`. A television shows your library, as before.
    private var scope: LibraryScope {
        #if os(tvOS)
        return .personal
        #else
        guard isLibraryHome else { return .personal }
        return LibraryScope.effective(chosenScope, session: session)
        #endif
    }

    /// Whether Personal | All is offered: your library's grid, on a NAS that
    /// has said it serves All.
    private var offersScopeSwitch: Bool {
        isLibraryHome && session.supports(ServerCapability.allLibraries)
    }

    /// Where the grid's timeline comes from. The task that loads it is keyed
    /// on this, so flipping the switch is a change of timeline.
    private var source: TimelineSource {
        scope == .all ? .allLibraries(personal: space.id) : .library(space.id)
    }

    /// The grid's name: the library's own ("Personal Space", "Romero Family"),
    /// or All Photos.
    private var gridTitle: String {
        scope == .all ? "All Photos" : space.name
    }

    /// Which tiles carry the family's badge: in All Photos, every photo not
    /// in your own library. Your own carry none, even ones the family has
    /// too. Read once where a grid is built, not by each tile.
    private var familyBadges: FamilyBadges {
        scope == .all ? FamilyBadges(own: space.id) : .none
    }

    /// The library a photo here is in, which everything done to it is done
    /// in: `space`, except in All Photos, where the family's photos are in
    /// their own. See `AppSession.library(of:known:)`.
    private func library(of item: TimelineItem) -> SpaceDTO {
        item.spaceID == space.id ? space : session.library(of: item, known: space)
    }
    @State private var store: TimelineStore?
    #if !os(tvOS)
    /// Personal or All, as this device was last left. Read through `scope`,
    /// which knows when All can't be had. See `LibraryScope`.
    @AppStorage(LibraryScope.storageKey) private var chosenScope: LibraryScope = .personal
    #endif
    /// What the date editor is about to act on. Held here rather than read off
    /// the selection because macOS has no multi-select — there it's whichever
    /// one photo was right-clicked — and one sheet serving both is better than
    /// two that drift.
    @State private var editingItems: [TimelineItem] = []
    @State private var showDateEditor = false
    /// Follows the zoom — see TimelineZoom.columns.
    private var columns: Int { (store?.zoom ?? .day).columns }
    @State private var activity: ActivityStore?
    #if os(tvOS)
    /// The remote is on the newest photo: where a shared library or album
    /// starts, which has no tab bar for it to be on first.
    @FocusState private var tvOnNewest: Bool
    @State private var tvHasStarted = false
    /// Which day the remote is on. See `TVTimelineRail`.
    @State private var tvPosition = TVTimelinePosition()
    /// The day whose first photo takes the remote as it leaves the rail.
    @State private var tvTarget: String?
    @FocusState private var tvOnTarget: Bool
    @State private var tvReturn: Task<Void, Never>?
    #endif
    @State private var showActivity = false
    #if os(macOS)
    /// Files on their way up from this Mac. No automatic backup and no Focused
    /// Backup here — a Mac is not suspended out from under a transfer, and it
    /// has no photo library of its own to sweep.
    private var macUploads: MacUploads { session.macUploads }
    @State private var showFileImporter = false
    @State private var isDropTargeted = false
    @State private var showUploadQueue = false
    /// When and where the last click landed, so a second one on the same tile
    /// can be read as a double-click without a gesture that delays the first.
    @State private var lastClickAt = Date.distantPast
    @State private var lastClickedID: UUID?
    #endif
    #if os(iOS)
    @State private var showBackup = false
    /// Dismissing the "not enabled" card lasts for the session, not forever:
    /// the next launch asks once more, because an un-backed-up library is
    /// worth one reminder a day.
    @State private var showFocusedBackup = false
    @State private var showPicker = false
    /// "Saved to Photos", once a share has put the originals on this iPhone,
    /// or why it couldn't.
    @State private var savedToast: ToastMessage?
    #if os(iOS)
    /// The pending pull-the-grid, so a stream of landings coalesces into one.
    @State private var landingRefresh: Task<Void, Never>?
    #endif
    /// Owned by RootTabView, read here because this is where a broken
    /// connection has to be visible.
    @Environment(\.connectionMonitor) private var connection
    #endif

    // Selecting photos, and everything that acts on a selection. Not iOS-only:
    // a Mac has more room for a contact sheet than anything else does, and
    // "select these forty and re-date them" is the case it is best at.
    #if !os(tvOS)
    /// A shared library's settings, or a shared album's, from Edit.
    @State private var showLibrarySettings = false
    /// Back out of a shared library or album once it is no longer yours to
    /// look at. See `DismissHandle` for why the Mac can't read `\.dismiss`
    /// here.
    @State private var leave = DismissHandle()
    /// Add to Album, or Add to Shared Album, while it's open.
    @State private var addRequest: AddToAlbumRequest?
    @State private var showTagEditor = false
    @State private var albumResult: String?
    @State private var selection = GridSelection()
    #if os(iOS)
    /// The selection's originals, while the share sheet is up. See
    /// `PendingOriginals`.
    @State private var sharing: PendingOriginals?
    #else
    @State private var shareFiles: [DownloadedOriginal] = []
    @State private var showShare = false
    #endif
    @State private var confirmDelete = false
    #endif

    private let spacing: CGFloat = PhotoGridMetrics.spacing
    /// Held, not read. The grid hands this to the fast scroller and to the
    /// reporter and never touches `.fraction` itself — see `ScrollProgress`.
    @State private var scrollProgress = ScrollProgress()
    #if os(iOS)
    /// How the grid is moved — see `TimelineGridController`.
    @State private var gridController = TimelineGridController()
    /// Whether the grid has followed the open viewer. See `followFocus`.
    @State private var viewerFollow = ViewerFollow()
    /// The photo viewer, as a layer over this grid. See `ViewerStage`.
    @State private var viewerStage = ViewerStage()
    /// The height of whatever bar has taken the bottom of the screen, so the
    /// grid can keep its newest row above it. See `collectionGrid`.
    @State private var bottomBarHeight: CGFloat = 0
    #endif
    /// A one-shot request to scroll a section to the top. Zoom re-anchoring and
    /// moved-item review set it; an `.onChange` inside the `ScrollViewReader`
    /// performs the jump with `scrollTo` and clears it.
    ///
    /// Deliberately *not* a `.scrollPosition(id:)` binding. That binding is
    /// two-way: SwiftUI rewrote it on every content-size change, and each
    /// rewrite re-scrolled the view, which re-realized rows in the lazy grid,
    /// which changed the content size again — a feedback loop that never
    /// settled and flung the grid past its end (confirmed on device).
    /// Imperative `scrollTo`, the way the scrubber already jumps, does not loop.
    @State private var pendingJump: String?
    #if os(iOS)
    /// The status bar and Dynamic Island's height, from the window itself.
    ///
    /// Asked of UIKit rather than of a `GeometryReader`, after the SwiftUI route
    /// gave three different wrong answers in a row. A reader placed below the
    /// `ignoresSafeArea` reports zero, because the inset has just been consumed
    /// and zero is the honest answer to the wrong question. One placed above it
    /// as a background measures its own region rather than the screen's —
    /// 20pt, when measured. And the value was never a property of a view to
    /// begin with: it describes the window, so the window is what is asked.
    ///
    /// Cached rather than read raw, which is the part that took a device log to
    /// learn: `keyWindow` is nil on the first layout pass on real hardware, and
    /// a zero here silently halved the top margin and moved the whole library
    /// 62pt a tenth of a second after launch. See `WindowMetrics`.
    private var windowTopInset: CGFloat { WindowMetrics.topInset }
    /// Where the grid's content begins: below the clock and the floating bar's
    /// fade. See `collectionGrid`.
    private var gridTopInset: CGFloat { windowTopInset + TopEdgeFade.barHeight }
    /// Where it ends: clear of the tab bar, or of whichever bar is standing in
    /// for it in its slot. See `collectionGrid`.
    private var gridBottomInset: CGFloat {
        WindowMetrics.bottomInset + max(FloatingTabBarMetrics.contentInset, bottomBarHeight)
    }
    #endif
    #if os(macOS)
    /// The photo a double-click opened, the day it came from — the slideshows
    /// need to know what "that day" contained — and everything currently
    /// loaded, which is what the viewer steps through. iPhone and iPad open
    /// photos over the grid instead; see `viewerStage`.
    @State private var openItem: OpenedPhoto?
    /// How the scrubber and a zoom move the Mac grid. See `MacTimelineGrid`.
    @State private var macGridController = MacGridController()
    #endif
    #if os(iOS)
    /// Which photograph the viewer was opened on, so closing it can tell
    /// whether you went anywhere — see `followViewer`.
    @State private var openedWith: UUID?
    #endif

    var body: some View {
        #if os(iOS)
        // Cheap and only fires when SwiftUI rebuilds this view's identity, which
        // is precisely the event being hunted.
        let _ = LayoutWatch.shared.noteBodyBuild()
        #endif
        return VStack(spacing: 0) {
            // Only when there's no grid to carry it. The banner rides at the
            // top of the scroll content instead, so it scrolls away with the
            // photos — pinning it here and hiding it on scroll instead was
            // worse than it sounds: it resized the scroll container mid-gesture
            // and the grid snapped back to the top.
            //
            // The original reason it sat outside still holds, though, which is
            // why it stays here in every other state: the answer to "is my
            // phone backed up?" must not depend on the library having photos in
            // it yet, and an empty library has nothing to scroll.
            #if os(iOS)
            if let engine, !showsGrid {
                backupBanner(engine)
            }
            #endif

            Group {
                if let store {
                    content(store)
                } else {
                    ProgressView().remoteStop()
                }
            }
            .frame(maxHeight: .infinity)
        }
        // The browsing controls, floated over the top of the grid so they can
        // slide away on scroll (see `floatingTopBar`). An overlay, not an inset,
        // so it never resizes the scroll view. iOS only — macOS keeps its window
        // toolbar, tvOS its own chrome.
        #if os(iOS)
        // Under the bar, and outliving it: the grid runs to the top of the
        // display now, so something has to hold the clock and the glyphs up
        // over whatever photograph is passing beneath them — including once the
        // controls have slid away and there is nothing there but library.
        //
        // Both are pushed down by the inset the root gave away. They are inside
        // that `ignoresSafeArea`, so without this they align to the top of the
        // *display* and the controls land on top of the clock — which is the
        // trade for letting the grid have the whole screen: what wants the
        // status bar respected now has to say so.
        .overlay(alignment: .top) { TopEdgeFade(topInset: windowTopInset) }
        .overlay(alignment: .top) { floatingTopBar.padding(.top, windowTopInset) }
        // Where the controls were, once they have slid away: the date of the
        // day passing under the top edge, the way Photos keeps its date up.
        // Its own view, so a day turning over redraws one label and not the
        // timeline.
        .overlay(alignment: .topLeading) {
            TopDayLabel(progress: scrollProgress, shown: barHidden && !selection.isActive)
                // Beside the way back on a pushed grid, which stays put.
                .padding(.leading, isPushed ? Self.pinnedBackWidth : 0)
                .padding(.top, windowTopInset)
        }
        // A shared library's or album's way back, on its own so it stays when
        // the rest of the bar slides away. See `barHidden`.
        .overlay(alignment: .topLeading) {
            if isPushed && !selection.isActive {
                pinnedBack.padding(.top, windowTopInset)
            }
        }
        // Nothing floats at the bottom any more. The connection banner did,
        // over the grid alone; it is `ConnectionPill` now, over every tab.
        #endif
        // The count takes the title while selecting. It used to sit in the
        // leading slot beside the space name, which left two pieces of text
        // competing for one bar and both of them truncated — "8…" next to
        // "Family Sh…" tells you neither how many nor where.
        .screenTitle(selectionTitle, onTV: isPushed ? selectionTitle : nil)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        // While you are choosing photographs, the selection bar is the only bar
        // that matters — see `floatingTabBarHidden`. Inside the iOS guard
        // because `selection` does not exist on a television: there is no
        // selecting there, and no floating bar to get out of its way.
        //
        // The same for a share's review, which takes the same slot. It used to
        // sit under the tab bar with only its two ends showing, "0 i" on one
        // side and "ne" on the other.
        .floatingTabBarHidden(while: selection.isActive || review != nil)
        // Leaving the album is finishing with the review. Kept, the same
        // count came back every time the album was opened again, long after
        // anyone was checking.
        .onDisappear {
            if review != nil { reviews?.end() }
        }
        .onChange(of: newestRequests) {
            gridController.scrollToNewest()
            scrollProgress.showTopBar()
        }
        #endif
        #if !os(tvOS)
        .toolbar { toolbar }
        #endif
        #if os(macOS)
        .modifier(macChrome)
        #endif
        #if os(iOS)
        // The system bar is for *selecting* now — it carries the count and the
        // way out. While browsing it stays hidden and `floatingTopBar` carries
        // the controls instead, as an overlay that can slide away on scroll for
        // more grid. Crucially this toggles on selection, a discrete action,
        // never on scroll: a scroll-driven bar toggle resized the scroll view's
        // safe area and fed the storm this session already fought. The overlay
        // moves without insetting anything, which is what keeps it safe.
        .toolbar(selection.isActive ? .automatic : .hidden, for: .navigationBar)
        // Only while selecting, and the "only" is load-bearing.
        //
        // Selecting, the bar above returns to carry the count and the X, and
        // the system puts its back chevron in the same corner: two round
        // buttons side by side, one canceling the selection and one silently
        // throwing it away along with the screen. Photos hides the back button
        // the moment you start selecting, and it is right — you finish with the
        // selection, then you leave.
        //
        // Browsing, this must stay false even though the bar is hidden and its
        // chevron with it, because hiding the back button also disables the
        // swipe-from-the-edge that pops the screen. Hiding it unconditionally
        // was tried and measured: the swipe stopped working. That is survivable
        // for as long as `floatingTopBar` is on screen carrying its own
        // chevron — and that bar slides away on scroll, so someone a few
        // screens down a long shared album would have had no way out at all
        // until they scrolled back up. The gesture is the floor under the
        // button, and it has to stay.
        //
        // A no-op on a grid that is a tab's root, which has nothing to go back
        // to in the first place.
        .navigationBarBackButtonHidden(selection.isActive)
        // The bottom bar stands down on the same signal as the top one, so
        // scrolling into the library leaves nothing but photos — the whole
        // point of letting them run under the glass in the first place is that
        // there is then something worth uncovering.
        //
        // Selecting hides it too, and for a different reason: selection reuses
        // the tab bar's slot rather than stacking a second bar above it, since
        // the actions apply to what you picked and the places you could
        // navigate to are not the question being asked. Which is also why this
        // one hides during selection where the navigation bar does not — that
        // bar is carrying the count and the way out.
        .toolbar(tabBarVisibility, for: .tabBar)
        #endif
        // Outside the iOS block: correcting a date is one of the few edits
        // macOS can do too, and it is the same sheet either way. Not tvOS —
        // nobody is fixing a timestamp with a remote.
        #if !os(tvOS)
        .sheet(isPresented: $showDateEditor) {
            DateTimeEditorSheet(
                items: editingItems,
                wallClock: session.supports(ServerCapability.wallClockDates)
            ) { plan in
                // Each photo's own library: All Photos can hold the family's.
                await GridSelection.setCaptureTimes(
                    plan, of: editingItems, libraryOf: library(of:), client: session.client
                )
            } onFinished: { done in
                showDateEditor = false
                editingItems = []
                guard let done else { return }
                #if os(iOS)
                albumResult = done
                selection.clear()
                #endif
                // Re-dated photos belong to other days now, so their buckets
                // are wrong until the manifest is refetched. The one edit where
                // waiting for the next poll would leave a visibly wrong grid.
                Task { await store?.refresh() }
            }
            .task { await session.loadCapabilities() }
        }
        #endif
        #if !os(tvOS)
        #if os(iOS)
        .sheet(item: $sharing, onDismiss: { selection.clear() }) { pending in
            ShareSheet(pending: pending, loader: session.loader) { savedToast = $0 }
        }
        #else
        .sheet(isPresented: $showShare, onDismiss: { selection.clear() }) {
            ShareSheet(items: shareFiles.map(\.url))
        }
        #endif
        #if os(iOS)
        // Saving back to this iPhone, said out loud. See `ShareSheet`.
        .modifier(GridToast(message: $savedToast))
        #endif
        .confirmationDialog(
            removalTitle,
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            if removableCount > 0 {
                Button("Remove", role: .destructive) {
                    Task {
                        _ = await selection.remove(
                            libraryOf: library(of:), client: session.client,
                            user: session.user?.id
                        )
                        await store?.refresh()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(removalMessage)
        }
        #endif
        #if os(iOS)
        // No confirmation when the sheet closes. The photos appearing in the
        // grid behind it *is* the confirmation, and an alert on top of that
        // makes you dismiss a dialog to look at the thing it is describing.
        .sheet(isPresented: $showPicker) {
            if let albumID, let personal = session.personalSpace {
                // An album's photos land in your own library first, then join
                // the album, which shares them into its space — the way
                // adding to an album has always worked. See `addToAlbum`.
                LibraryPickerView(session: session, space: personal) { _ in
                    showPicker = false
                } onCancel: {
                    showPicker = false
                } onLanded: { placements in
                    Task { await addToAlbum(albumID, placements) }
                }
            } else {
                LibraryPickerView(session: session, space: space) { _ in
                    showPicker = false
                    Task { await store?.refresh() }
                } onCancel: {
                    showPicker = false
                }
            }
        }
        .sheet(isPresented: $showBackup) {
            if let engine {
                BackupHubView(
                    session: session, engine: engine, settings: $backupSettings
                ) { showBackup = false }
            }
        }
        // "Set Up Now" is a promise to set backup up, so it opens the settings
        // rather than a hub the settings are one more tap inside.
        .fullScreenCover(isPresented: $showFocusedBackup) {
            if let engine {
                FocusedBackupView(engine: engine) { showFocusedBackup = false }
            }
        }
        #endif
        #if !os(tvOS)
        .modifier(AddToAlbumPresentation(
            session: session, selection: selection,
            source: space,
            // Shared on from each photo's own library when the grid holds
            // more than one. See `AddToAlbumSheet.sourceOf`.
            sourceOf: scope == .all ? { library(of: $0) } : nil,
            offersLibraries: true,
            request: $addRequest, result: $albumResult,
            onDone: albumAddFinished
        ))
        .modifier(MetadataPresentation(
            session: session, space: space, selection: selection,
            libraryOf: { library(of: $0) },
            showTags: $showTagEditor,
            result: $albumResult
        ))
        .modifier(SharedSettingsPresentation(
            session: session, space: space, albumID: albumID,
            isPresented: $showLibrarySettings,
            leave: leave, reload: { await store?.refresh() }
        ))
        #endif
        .sheet(isPresented: $showActivity) {
            if let activity {
                ActivityInboxView(session: session, store: activity) { item in
                    showActivity = false
                    // Jump to where it happened: the library, or the album.
                    Task { await session.openShared(item.spaceID) }
                } onDone: {
                    showActivity = false
                }
            }
        }
        .task {
            let store = activity ?? ActivityStore(session: session)
            activity = store
            await store.refresh()
        }
        #if os(iOS)
        // A finished backup should show up without the user having to think
        // about it; the cloud badges survive until they pull to refresh.
        .onChange(of: engine?.completedRuns) { _, _ in
            Task { await store?.refresh() }
        }
        // As each item lands, not just when the whole run does.
        //
        // A pending tile retires the moment its upload commits — `queued` is
        // rebuilt from pending and uploading rows only — but the server row
        // behind it arrives on the next delta. Refreshing at the end of the
        // *run* meant that for a backup of a few thousand photos, every one
        // that finished left a hole in the grid until either the run ended or
        // the fifteen-second poll came round. Photographs disappearing on the
        // way to being safe is the worst possible moment to look unreliable.
        //
        // Debounced rather than per item: a thousand finished uploads must not
        // become a thousand delta requests. See `scheduleLandingRefresh`.
        .onChange(of: engine?.progress.done) { _, _ in scheduleLandingRefresh() }
        .onChange(of: session.pendingUploads.completedItems) { _, _ in
            scheduleLandingRefresh()
        }
        // And the same for a batch shared straight from the library: the local
        // tiles retire as each one lands, so without this there is a gap where
        // the photo has left the pending queue and the server row hasn't been
        // read yet — a tile that disappears and comes back.
        .onChange(of: session.pendingUploads.completedBatches) { _, _ in
            Task { await store?.refresh() }
        }
        .onChange(of: uploadingDay) { previous, current in
            followUpload(from: previous, to: current)
        }
        #endif
        #if os(macOS)
        // The same courtesy for a Mac upload, which had none.
        //
        // iOS announces its own arrivals twice over — a finished backup run and
        // a finished share batch each nudge the grid — and the Mac relied on
        // the fifteen-second poll instead. So a photo you had just dragged in
        // sat invisible until the next tick, and leaving the page and coming
        // back looked like the only way to see it. Something this app did
        // itself should never wait to be discovered.
        .onChange(of: macUploads.completed) { _, _ in
            Task { await store?.refresh() }
        }
        // An album's photos turn up once they've joined it, a step after
        // they've uploaded. See `MacUploads.joinedAlbum`.
        .onChange(of: macUploads.joinedAlbum) { _, _ in
            Task {
                await store?.refresh()
                await session.albumStore().refresh()
            }
        }
        #endif
        // Keyed on where the timeline comes from rather than on the space
        // alone, so flipping Personal | All is a change of timeline. See
        // `openTimeline`.
        .task(id: source) {
            await openTimeline(source)
        }
        // Coming back to the app should not mean coming back to a stale
        // library. Photos this device didn't upload — from a phone, from
        // another person in a shared space — arrive with no local event to
        // announce them, and with pull-to-refresh gone this is the refresh that
        // catches them: every return to the foreground, and a cold reopen.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            // What arrived while the app was away is old news too.
            store?.beginCatchUp()
            Task { await store?.refresh() }
            #if os(iOS)
            // Returning to the app is the acknowledgment pull-to-refresh used
            // to be — the "just uploaded" cloud badges are no longer news, so
            // they retire.
            engine?.clearUploadBadges()
            #endif
        }
        // And while you're actually looking at it, keep it current.
        //
        // Cheap on purpose: `/changes` answers an unchanged library with an
        // empty list, so a tick costs a few hundred bytes and no image traffic.
        // Keyed on the scene phase as well as the space so the loop is torn
        // down when the app leaves the foreground rather than polling a NAS
        // from someone's pocket.
        .task(id: PollKey(space: space.id, isActive: scenePhase == .active)) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                // Read each time round rather than captured once: the whole
                // point is that the cadence changes as the grid does.
                try? await Task.sleep(nanoseconds: pollInterval)
                guard !Task.isCancelled else { return }
                await store?.refresh()
            }
        }
        // And what this device changes, without waiting for the poll: a photo
        // deleted from the viewer used to stay in the grid behind it for up to
        // fifteen seconds. See `FollowsOwnChanges`.
        .modifier(FollowsOwnChanges(session: session) { await store?.refresh() })
        #if os(iOS)
        // Outermost, and that is the entire trick.
        //
        // `ignoresSafeArea` declines the safe area as it stands at the point it
        // is applied — it does not stop a *later* modifier from insetting the
        // result. Everything above re-establishes the top: the navigation
        // title, the toolbars, the destinations. Applied down on the scroll
        // view, or even directly on the stack, it was overruled by forty
        // modifiers' worth of chrome and did nothing at all while reading as
        // correct. Measured both times: container 737 of a 874pt screen, and a
        // safe area of zero where the grid asked for it.
        //
        // `readTopSafeArea` goes above it, because below it the answer is
        // always zero.
        .ignoresSafeArea(.container, edges: .top)
        // The photo viewer, over everything the grid draws — its bars
        // included — so that the grid stays on screen underneath while a photo
        // is open. See `ViewerStage`.
        .overlay {
            ViewerStageView(stage: viewerStage) { opened in stagedViewer(for: opened) }
        }
        #endif
    }

    /// Puts the timeline `source` names on screen and brings it up to date.
    ///
    /// Runs as the grid appears, and again whenever what it shows changes:
    /// another library handed to the same screen, or Personal | All.
    private func openTimeline(_ source: TimelineSource) async {
        let outgoing = store
        // Personal | All on the same grid, as opposed to the grid opening or
        // being handed another library, which start where they always have.
        let switching = outgoing.map {
            $0.source != source && $0.source.spaceID == source.spaceID
        } ?? false
        let newStore = session.timelineStore(
            for: source, zoom: switching ? outgoing?.zoom ?? .day : .day
        )
        #if os(iOS)
        // Says how much library survived. This task runs on every
        // appearance, so in a tab bar it runs on every tab switch, and it
        // used to hand back a brand new store each time — the whole grid
        // discarded and refetched, caught here eight times in three
        // minutes. Stores are kept per space now, so a healthy line reports
        // items already in hand; a zero after the first visit means
        // something is dropping them again.
        LayoutWatch.shared.note(
            "timeline task for space \(space.id.uuidString.prefix(8)) — "
                + "\(newStore.map(loadedCount) ?? 0) items already in hand"
        )
        #endif
        // Whether All can be offered, if a launch that couldn't reach the NAS
        // never found out. Asks nothing once it's known.
        if isLibraryHome { Task { await session.loadCapabilities() } }
        #if os(iOS)
        // Your library's grid is the one the tab bar folds over, so its place
        // decides the bar: open on the newest, folded above them. See
        // `GridChrome.tabBarOpen`.
        scrollProgress.foldsTabBar = isLibraryHome
        #endif
        if switching, let outgoing, let newStore {
            await switchTimeline(from: outgoing, to: newStore)
            return
        }
        store = newStore
        // Loaded once, then kept current. This task also runs every time
        // the grid comes back into view — from a photo, from another tab —
        // and each time it fetched the library's whole outline from the NAS
        // again and rebuilt the grid from it, which on the way back from a
        // photo landed in the middle of the zoom out. What changed while it
        // was out of view is all a return needs, and that is usually
        // nothing: an unchanged library answers with an empty list.
        // (`refresh` loads a library that isn't yet, and then replays what
        // changed since a snapshot it put on screen.)
        //
        // And what it brings is old news, drawn in place rather than slid
        // in: a photo someone added to a shared space yesterday is simply
        // there when you open it. See `TimelineStore.isCaughtUp`.
        newStore?.beginCatchUp()
        await newStore?.refresh()
    }

    /// Personal to All, or back, keeping your place.
    ///
    /// The day at the top stays at the top, as it does through a change of
    /// zoom (`apply`), and a grid resting on the newest stays on the newest.
    /// Both grids do most of that themselves: handed new days in place, each
    /// holds whatever was at the top of the screen (`TimelineCollection`'s
    /// update, `MacTimelineGrid`'s relayout). Only a day the other timeline
    /// doesn't have — one with nothing but the family's photos in it — needs
    /// a jump, to the next day it does have.
    ///
    /// The grid being left stays up until the one coming has something to
    /// show: last time's days at once if this device kept them, otherwise the
    /// NAS's answer. Swapped for a spinner instead, the grid would be built
    /// again from nothing, open on the newest, and the place would be lost.
    ///
    /// The zoom comes along too. It's how close you're standing, not which
    /// photos are in front of you.
    private func switchTimeline(from outgoing: TimelineStore, to incoming: TimelineStore) async {
        // Read before anything moves, as `apply` reads it.
        let anchor = outgoing.buckets.bucket(atFraction: scrollProgress.fraction)?.key
        let atNewest = scrollProgress.fraction >= 0.995
        if incoming.zoom != outgoing.zoom {
            await incoming.setZoom(outgoing.zoom)
            guard !Task.isCancelled else { return }
        }
        if !incoming.showSaved() {
            await incoming.refresh()
            // Flipped back while it was being asked for: the other task has
            // the screen now.
            guard !Task.isCancelled else { return }
        }
        // Not caught up as it goes on screen, so neither grid takes the other
        // timeline's photos for changes to slide in and out: the swap is drawn
        // in place. The refresh below ends the catch-up.
        incoming.beginCatchUp()
        store = incoming
        if !atNewest, let anchor, !incoming.buckets.contains(where: { $0.key == anchor }),
           let next = Self.day(after: anchor, in: incoming.buckets) {
            pendingJump = next
        }
        await incoming.refresh()
    }

    /// The first day after `key` among `buckets`, or the newest when none
    /// comes after it. Keys sort the way their dates do.
    static func day(after key: String, in buckets: [TimelineBucket]) -> String? {
        buckets.first(where: { $0.key > key })?.key ?? buckets.last?.key
    }

    /// Restarts the poll when either the space or the foreground state changes.
    private struct PollKey: Equatable {
        let space: UUID
        let isActive: Bool
    }

    /// How long to wait before asking the NAS what changed.
    ///
    /// Two speeds, because there are two situations and one interval cannot
    /// serve both. Normally nothing is expected, a tick is a courtesy, and
    /// fifteen seconds is fast enough that a photo taken in the next room turns
    /// up while you're still looking at the grid.
    ///
    /// But a grid holding an undelivered photo is *waiting for a specific
    /// answer*, and it is nearly always the person who just uploaded it who is
    /// staring at the gray square. Fifteen seconds of that reads as a broken
    /// upload — which is exactly the complaint, and why "it appears if I leave
    /// the tab and come back" was the workaround. So while anything is
    /// undelivered this polls at two seconds and stops the moment the last one
    /// lands.
    ///
    /// The fast rate costs nothing worth counting: `/changes` answers an
    /// unchanged library with an empty list, and the burst only lasts as long as
    /// the derivation queue does.
    private var pollInterval: UInt64 {
        store?.hasPendingDerivations == true ? 2_000_000_000 : 15_000_000_000
    }

    @ViewBuilder
    private func content(_ store: TimelineStore) -> some View {
        switch store.state {
        case .idle, .loading:
            ProgressView("Loading library…")

        case .failed(let reason):
            ContentUnavailableView("Couldn't load", systemImage: "exclamationmark.triangle", description: Text(reason))

        // Queued-but-not-yet-uploaded photos still count as content: on a fresh
        // library the whole camera roll is pending, and "No photos yet" while
        // the backup is visibly running is just wrong.
        case .loaded where store.buckets.isEmpty && !hasQueuedItems:
            ContentUnavailableView(
                "No photos yet",
                systemImage: "square.on.square",
                description: Text(space.kind == .shared
                    ? "Photos added to \(space.name) will appear here."
                    : "Photos backed up to \(space.name) will appear here.")
            )

        case .loaded:
            // iPhone and iPad share one grid — see
            // `PhotoGridMetrics.usesJustifiedRows`.
            #if os(iOS)
            collectionGrid(store)
            #elseif os(macOS)
            Group {
                if #available(macOS 15.0, *) {
                    macGrid(store)
                } else {
                    grid(store)
                }
            }
            // Zoom In / Zoom Out are in the toolbar's View Options menu
            // (`zoomMenu`), where Photos keeps them.
            #else
            tvGrid(store)
            #endif
        }
    }


    /// One tile.
    ///
    /// Selection and navigation are different enough that they'd read as two
    /// cells, but the branch lives inside the builder rather than across a
    /// `#if` — braces have to balance within each conditional block.
    ///
    /// Drag to select is the collection view's own on iPhone and iPad — see
    /// `TimelineCollection.Coordinator.handleSweep`.
    ///
    /// `badges` is `familyBadges`, read where the grid is built and handed
    /// down as a value.
    @ViewBuilder
    private func gridCell(
        _ item: TimelineItem, size: CGSize, dayItems: [TimelineItem] = [],
        badges: FamilyBadges = .none
    ) -> some View {
        #if os(macOS)
        // One branch, always. There used to be two — a selecting cell and a
        // browsing cell — and on a Mac that was the bug: the first click turned
        // selection on, the cell swapped to the other branch, and double-click
        // and right-click both vanished with it. You could select and then do
        // nothing but select more.
        //
        // A Mac tile answers all three gestures at once and always has.
        PhotoCell(
            item: item, loader: session.loader, size: size,
            familyBadge: badges.marks(item)
        )
            .overlay(alignment: .topLeading) {
                if selection.contains(item) {
                    SelectionMark(isPicked: true).padding(5)
                }
            }
            .overlay {
                if selection.contains(item) {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                }
            }
            .contentShape(Rectangle())
            // One gesture, and the second click recognized by timing.
            //
            // Any double-tap recognizer — competing *or* simultaneous — makes
            // a single click wait to see whether a second one is coming, so
            // the highlight always arrived a visible beat after the press.
            // Measured: the ring was absent immediately after the click and
            // present two seconds later.
            //
            // AppKit does not work that way and neither does the Finder: the
            // first click selects at once, and a second one soon after means
            // open. Deciding from the interval is that behavior exactly, and
            // it leaves one gesture on the tile, which fires immediately.
            .onTapGesture { macClick(item, dayItems: dayItems) }
            // Built when the menu opens, not with the tile. Called directly,
            // every tile built its whole menu — counts, filters, the shared
            // libraries — as it scrolled into view, which measured as a sixth
            // of the main thread in a fast scroll.
            .contextMenu { Deferred { macCellMenu(for: item) } }
        #elseif !os(tvOS)
        if selection.isActive {
            // Identical on every platform: once you're selecting, a click and a
            // tap mean the same thing.
            PhotoCell(
                item: item, loader: session.loader, size: size,
                familyBadge: badges.marks(item)
            )
                .overlay(alignment: .topLeading) {
                    SelectionMark(isPicked: selection.contains(item)).padding(5)
                }
                .overlay {
                    if selection.contains(item) {
                        Rectangle().fill(.black.opacity(0.25))
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { selection.toggle(item) }
        } else {
            #if os(iOS)
            // Not a NavigationLink: the link consumes the press and pushes the
            // photo, so a long press could never start selection. Tap opens the
            // photo over the grid, long press selects.
            PhotoCell(
                item: item, loader: session.loader, size: size,
                familyBadge: badges.marks(item)
            )
                .overlay(alignment: .bottomTrailing) {
                    if engine?.recentlyUploaded.contains(item.assetID) == true {
                        UploadStateBadge(state: .uploaded).padding(5)
                    }
                }
                // The one being checked, once the grid has scrolled to its day.
                // A ring rather than a dimming of everything else: the point is
                // to find this photo among its neighbours, not to hide them.
                .overlay {
                    if review?.current == item.assetID {
                        RoundedRectangle(cornerRadius: 3)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.2), value: review?.index)
                // Out of the grid while its photo is open, so the photo has an
                // empty place to fly back into. See `ViewerStage.liftedID`.
                .modifier(LiftedFromGrid(stage: viewerStage, id: item.id))
                .contentShape(Rectangle())
                .onTapGesture {
                    // A new viewer hasn't moved the grid yet. See `followFocus`.
                    viewerFollow.movedGrid = false
                    // Snapshotted at the tap rather than recomputed in the
                    // viewer: the pager's contents must not shuffle underneath
                    // a swipe because a bucket finished loading behind it.
                    openInStage(OpenedPhoto(
                        item: item, dayItems: dayItems, pageItems: loadedItemsInOrder()
                    ))
                }
                // Matches Photos: no mode to find first, and the photo you
                // pressed is already picked.
                .onLongPressGesture {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    selection.begin(with: item)
                }
            #endif
        }
        #else
        NavigationLink {
            AssetDetailView(
                    item: item, space: space, session: session,
                    dayItems: dayItems
                )
                // Left and right on the remote go through the whole grid,
                // fetching the days ahead as they get near. Asked for each
                // time rather than handed over here: this is built with every
                // tile, and the list is every photo loaded.
                .paging(tvPagedItems) { item in loadDays(around: item) }
                .continuing(daysThroughNextVideo(after:))
        } label: {
            PhotoCell(item: item, loader: session.loader, size: size)
                .background { TVReportsDay(position: tvPosition) }
        }
        .contentButton(.photo)
        #endif
    }

    #if os(macOS)
    /// Everything the Mac window adds around the grid: where a photo opens,
    /// the file picker, the drop target and its border.
    ///
    /// Lifted out of `body` because the type-checker gave up on it inline —
    /// "unable to type-check this expression in reasonable time". A view
    /// builder is one enormous generic expression, and each `#if` branch adds
    /// to the same one.
    private var macChrome: some ViewModifier {
        MacTimelineChrome(
            openItem: $openItem,
            showFileImporter: $showFileImporter,
            isDropTargeted: $isDropTargeted,
            space: space,
            albumID: albumID,
            session: session,
            uploads: macUploads,
            libraryOf: { library(of: $0) },
            followingDays: { await daysThroughNextVideo(after: $0) },
            onReturn: { macReturn(to: $0) }
        )
    }

    /// Back from the viewer: the grid shows the photo you were looking at —
    /// the one you opened, or wherever a swipe took you — the way Photos does.
    ///
    /// The grid stays put behind the viewer, and resizing the window while a
    /// photo is open reflows it there. At half the width a day is twice as
    /// tall, so the photo you'd opened could come back thousands of points
    /// below the window, and the grid looked as if it had stopped anywhere.
    private func macReturn(to item: TimelineItem) {
        guard let store,
              let key = store.items.first(where: { _, items in
                  items.contains { $0.id == item.id }
              })?.key
        else { return }
        macGridController.reveal(item: item.id, inDay: key)
    }

    /// What right-click offers, over whatever is actually picked.
    ///
    /// The rule that makes this behave: right-clicking a photo that is *not*
    /// in the selection acts on that photo alone and replaces the selection
    /// with it — the way the Finder does. Right-clicking one that is already
    /// picked acts on the whole set. Without that, a menu raised over an
    /// unpicked tile would silently act on forty photos somewhere else.
    ///
    /// Delete says how many it will take, because "Delete" over a selection you
    /// cannot see all of is the one item here you cannot undo by repeating it.
    /// What a click on a tile does: the first selects at once, a second soon
    /// after opens, and ⌘ adds to the selection. Shared by every Mac grid; the
    /// library's own finds the tile from the click's position rather than
    /// giving each tile a gesture — see `MacTimelineGrid`.
    private func macClick(_ item: TimelineItem, dayItems: [TimelineItem]) {
        let now = Date()
        let isSecondClick = lastClickedID == item.id
            && now.timeIntervalSince(lastClickAt) <= NSEvent.doubleClickInterval
        lastClickAt = now
        lastClickedID = item.id

        if isSecondClick {
            // Undo the selection the first click made — opening is what
            // the pair meant, not "select then open".
            lastClickedID = nil
            selection.clear()
            openItem = OpenedPhoto(
                item: item, dayItems: dayItems, pageItems: loadedItemsInOrder()
            )
        } else if NSEvent.modifierFlags.contains(.command) {
            // ⌘-click adds to what is picked; a plain click replaces it.
            selection.isActive = true
            selection.toggle(item)
        } else {
            selection.clear()
            selection.begin(with: item)
        }
    }

    /// A library tile on the Mac: the picture and its selection, and nothing
    /// that listens. Clicks and the menu belong to the grid as a whole.
    private func macGridTile(
        _ entry: GridEntry, size: CGSize, badges: FamilyBadges
    ) -> some View {
        Group {
            switch entry {
            case .item(let item):
                PhotoCell(
                    item: item, loader: session.loader, size: size,
                    familyBadge: badges.marks(item)
                )
                    .overlay(alignment: .topLeading) {
                        if selection.contains(item) {
                            SelectionMark(isPicked: true).padding(5)
                        }
                    }
                    .overlay {
                        if selection.contains(item) {
                            RoundedRectangle(cornerRadius: 3)
                                .strokeBorder(Color.accentColor, lineWidth: 3)
                        }
                    }
            case .placeholder:
                Rectangle().fill(.quaternary)
                    .frame(width: size.width, height: size.height)
            }
        }
    }

    @ViewBuilder
    private func macCellMenu(for item: TimelineItem) -> some View {
        let targets: [TimelineItem] = selection.contains(item) ? selection.picked : [item]
        let n = targets.count
        let noun = n == 1 ? "Photo" : "Photos"

        Button {
            focus(item)
            openItem = OpenedPhoto(
                item: item, dayItems: dayItems(containing: item),
                pageItems: loadedItemsInOrder(), showsInfo: true
            )
        } label: {
            Label("Get Info", systemImage: "info.circle")
        }

        Divider()

        Button {
            focus(item)
            Task {
                shareFiles = await selection.downloadOriginals(
                    from: space, client: session.client
                )
                if !shareFiles.isEmpty { showShare = true }
            }
        } label: {
            Label("Share…", systemImage: "square.and.arrow.up")
        }

        Divider()

        // Videos carry rotation in the container rather than in EXIF, so the
        // server declines them — offering the verb anyway would be a menu item
        // that reports failure every time.
        if targets.allSatisfy({ $0.mediaType != .video }) {
            Button {
                focus(item)
                for target in targets { rotateOne(target, .left) }
            } label: {
                Label("Rotate Counterclockwise", systemImage: "rotate.left")
            }
            Button {
                focus(item)
                for target in targets { rotateOne(target, .right) }
            } label: {
                Label("Rotate Clockwise", systemImage: "rotate.right")
            }
            Divider()
        }

        Button {
            focus(item)
            addRequest = AddToAlbumRequest()
        } label: {
            Label("Add to Album…", systemImage: "rectangle.stack.badge.plus")
        }

        // The sheet with only its Shared Albums in it, the same list the
        // sidebar has under that heading, rather than a submenu that shared on
        // the click with nothing on screen to say it had: the same pick, Add,
        // and watch it go as Add to Album.
        if session.hasSharedAlbums {
            Button {
                focus(item)
                addRequest = AddToAlbumRequest(sharedOnly: true)
            } label: {
                Label("Add to Shared Album…", systemImage: "person.2")
            }
        }

        Button {
            focus(item)
            editingItems = targets
            showDateEditor = true
        } label: {
            Label("Edit Date & Time…", systemImage: "calendar")
        }

        Divider()

        // Counted, like Photos. "Delete" over a selection you cannot see all of
        // is the one item here that repeating will not undo. Counting only
        // what this person may remove: in a shared album, what somebody else
        // added stays (see `SpacePermissions.mayRemove`), and with nothing to
        // remove there is no Delete at all.
        let removable = targets.filter {
            library(of: $0).allowsRemoving(addedBy: $0.uploadedBy, by: session.user?.id)
        }.count
        if removable > 0 {
            Button(role: .destructive) {
                focus(item)
                confirmDelete = true
            } label: {
                Label(
                    removable == n ? "Delete \(n) \(noun)"
                        : "Delete \(removable) of \(n) \(noun)",
                    systemImage: "trash"
                )
            }
        }
    }

    /// The day a photo belongs to, for the viewer's next/previous walk.
    ///
    /// Found by searching what is loaded rather than by recomputing the bucket
    /// key: the store's key derivation is private, and duplicating it here
    /// would be a second implementation of the one rule that decides which day
    /// a photo belongs to.
    private func dayItems(containing item: TimelineItem) -> [TimelineItem] {
        guard let store else { return [item] }
        for (_, bucket) in store.items where bucket.contains(where: { $0.id == item.id }) {
            return bucket
        }
        return [item]
    }

    /// Points the selection at what the menu is about to act on.
    ///
    /// A right-click on an unpicked photo means "this one", so the selection
    /// becomes exactly that — otherwise every action below would read a set the
    /// user was not looking at.
    private func focus(_ item: TimelineItem) {
        guard !selection.contains(item) else { return }
        selection.clear()
        selection.begin(with: item)
    }

    /// Turns one photo. The regenerated thumbnail arrives over delta sync.
    private func rotateOne(_ item: TimelineItem, _ rotation: MediaRotation) {
        Task {
            _ = try? await session.client?.rotate(
                spaceID: library(of: item).id, assetIDs: [item.assetID], rotation
            )
        }
    }
    #endif

    #if !os(tvOS)
    // MARK: - Removing

    /// What of the selection this person may remove, each from the library
    /// it's in. In a shared one that is what they added, or everything if
    /// they made it; see `SpacePermissions.mayRemove`.
    private var removableTargets: [TimelineItem] {
        selection.removable(by: session.user?.id, libraryOf: library(of:))
    }

    private var removableCount: Int { removableTargets.count }

    private var removalTitle: String {
        let targets = removableTargets
        let from = removalPlace(targets)
        switch targets.count {
        case 0:
            return selection.count == 1 ? "Someone else added this" : "Someone else added these"
        case 1:
            return selection.count == 1
                ? "Remove this photo\(from)?"
                : "Remove 1 photo\(from)?"
        default:
            return "Remove \(targets.count) photos\(from)?"
        }
    }

    /// " from Romero Family": the library everything removed is in, which
    /// outside All Photos is always this grid's. Nothing when All Photos has
    /// picked from more than one; the message says which.
    private func removalPlace(_ targets: [TimelineItem]) -> String {
        guard let first = targets.first,
              targets.allSatisfy({ $0.spaceID == first.spaceID })
        else { return "" }
        let name = library(of: first).name
        return name.isEmpty ? "" : " from \(name)"
    }

    /// What removing does, and what of the selection it leaves alone.
    ///
    /// It is not a deletion from the phone, and it is not permanent on the NAS
    /// either: it can be undone from Recently Deleted until the window closes.
    /// In a shared album, photos somebody else added stay, and this says so
    /// before anything happens rather than after.
    private var removalMessage: String {
        let targets = removableTargets
        let count = targets.count
        guard count > 0 else { return SpacePermissions.removalRefusal }
        #if os(iOS)
        var text = count == 1
            ? "It stays on this iPhone. On your NAS it goes to Recently Deleted for \(Retention.days) days, and backup won't add it again."
            : "They stay on this iPhone. On your NAS they go to Recently Deleted for \(Retention.days) days, and backup won't add them again."
        #else
        var text = "They go to Recently Deleted on your NAS for \(Retention.days) days. "
            + "Nothing is removed from anyone's phone."
        #endif
        for note in session.removalNotes(for: targets, libraryOf: library(of:)) {
            text += "\n\n" + note
        }
        let kept = selection.count - count
        if kept == 1 {
            text += "\n\nOne other was added by someone else, so it stays. Only they or the shared library's owner can remove it."
        } else if kept > 1 {
            text += "\n\n\(kept) others were added by other people, so they stay. Only whoever added them or the shared library's owner can remove them."
        }
        return text
    }
    #endif

    #if !os(tvOS)
    /// Turns the selection and reports what took.
    ///
    /// No confirmation step: a rotation is one tap to undo in the opposite
    /// direction, and asking someone to confirm every quarter turn is how
    /// straightening a dozen photos becomes a chore.
    private func rotate(_ rotation: MediaRotation) {
        Task {
            let result = await selection.rotate(
                rotation, libraryOf: library(of:), client: session.client
            )
            guard let result else { return }
            albumResult = "\(result.updated) item\(result.updated == 1 ? "" : "s") rotated"
            selection.clear()
        }
    }
    #endif

    /// Where the thumb is pointing, and the load it will eventually ask for.
    @State private var scrubTarget: String?
    @State private var scrubLoad: Task<Void, Never>?

    /// Names a day's rows, as distinct from its heading.
    ///
    /// Two ids per day rather than one: the heading is what a jump lands on when
    /// it should show a date, and the rows are what a scrub is measured against
    /// when it should land between two of them. See `moveGrid`.
    private static func rowsID(_ day: String) -> String { "rows:\(day)" }

    /// Moves the grid to a point inside a day, or to a day's heading.
    ///
    /// Which of the two runs is the difference between a drag that glides and
    /// one that lurches, and how the first works is worth setting out, because
    /// two more obvious routes to it are dead ends.
    ///
    /// `scrollTo` can only reach a view that has an id, and the only ids in this
    /// grid were the day headings — so a drag could only ever land on one, and
    /// on a holiday of three hundred photographs that is eight screens of travel
    /// in a single step. Tagging every *row* with an id was the first answer and
    /// does not work: those anchors register only once their cells are realized,
    /// and a scrub from this year to 2019 is by definition a jump into content
    /// nothing has ever built, so `scrollTo` finds nothing and the grid does not
    /// move at all. Two probe jumps, to row 0 and to row 2 of the same day,
    /// landed on pixel-identical screens.
    ///
    /// Aiming at the whole stack with a fractional anchor was the second answer
    /// and is subtler. `scrollTo(_:anchor:)` aligns the same relative point in
    /// the target view and in the viewport, so anchoring the entire library at
    /// `t` should come to rest at `t` of the way through it. It does not,
    /// because a lazy stack does not know how tall it is: it has built a handful
    /// of days and guesses the other few hundred from them, so the same fraction
    /// lands somewhere different depending on where you have already been.
    /// Measured on a 582-photograph library — asking for a tenth of the way down
    /// arrived at 0.27, and repeating a sweep gave a different answer each pass.
    ///
    /// What works is anchoring on **one day's rows**. A day's height is known
    /// exactly the moment that day is built, `scrollTo` builds what it is sent
    /// to, and the arithmetic then depends on nothing but that one day — no
    /// estimate of the library as a whole enters into it. `LibrarySpan.target`
    /// picks the day and the anchor; this puts the grid there.
    ///
    /// The heading is the fallback, and it is what the whole grid still does
    /// under the justified layout on iPad: those rows are sized from aspect
    /// ratios nobody knows until the photographs load, so there is no honest
    /// height to anchor against and a day is the best that can be done.
    private func moveGrid(to target: LibrarySpan.Target?, day: String, scroller: ScrollViewProxy) {
        if let rows = target?.rows, let unit = target?.unit {
            scroller.scrollTo(
                Self.rowsID(rows),
                anchor: UnitPoint(x: 0, y: CGFloat(unit.clamped(to: 0...1)))
            )
        } else {
            scroller.scrollTo(day, anchor: .top)
        }
    }

    /// Follows the thumb without fetching everything it passes over.
    ///
    /// This used to ask the NAS for every day the thumb crossed. Dragging from
    /// this year to 2019 is a few hundred days, so it was a few hundred queries
    /// and a few hundred bursts of random read on a box with spinning disks —
    /// for days nobody was going to look at, arriving after the drag had already
    /// gone past them. The scrubber exists to *skip* that work; it was creating
    /// it instead.
    ///
    /// Debounced rather than deferred to the release, because holding the thumb
    /// still over a month is a request to see that month — a quarter of a second
    /// of stillness is the difference between passing through and arriving.
    ///
    /// Only the *explicit* load is dropped. Each day's own `.task` still runs
    /// when its section is realized, and that one is tied to the section's
    /// lifetime, so a day the drag sweeps past has its request canceled when it
    /// leaves the screen a frame later. The difference is between work that can
    /// be called off and work that cannot.
    private func scrub(
        to bucket: TimelineBucket, target: LibrarySpan.Target?,
        in store: TimelineStore, scroller: ScrollViewProxy
    ) {
        // Where the thumb is if the library has been measured, the day's
        // heading if it has not — see `moveGrid`. The heading is what this
        // always did, and what made the drag lurch from one day to the next.
        moveGrid(to: target, day: bucket.key, scroller: scroller)
        scrubTarget = bucket.key
        scrubLoad?.cancel()
        scrubLoad = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await store.loadBucket(bucket.key)
        }
    }

    /// The one day that is definitely wanted: the one under the thumb when it
    /// was let go. Asked for immediately rather than waiting out the debounce.
    private func scrubEnded(in store: TimelineStore) {
        scrollProgress.isScrubbing = false
        scrubLoad?.cancel()
        guard let key = scrubTarget else { return }
        scrubTarget = nil
        Task { await store.loadBucket(key) }
    }

    /// What has to change before the library needs re-measuring. Days arriving
    /// is the common one; the other two are a density change and a window that
    /// resized under an iPad.
    private struct LibraryShapeKey: Equatable {
        let buckets: Int
        /// Photographs, not just days.
        ///
        /// Days alone is not enough and the gap is the ordinary case, not an
        /// exotic one: backing up this afternoon's forty photographs adds them
        /// to a day that already exists, so the day *count* never moves. The
        /// span would keep yesterday's heights — today measured short, every
        /// day below it misplaced by the difference — and the thumb would drift
        /// away from the grid a little more with every day's uploads, which is
        /// the one way a photo library is guaranteed to change.
        ///
        /// Summed rather than taken from the manifest's own total so that a
        /// photograph *moving* between days counts too: both days change size,
        /// and neither the day count nor the grand total notices. The walk is
        /// over a few thousand integers at worst and runs when this view's body
        /// does, which is rarely by design — see `ScrollProgress`.
        let items: Int
        let zoom: TimelineZoom
        let width: CGFloat
    }

    /// The library's height, day by day, worked out from the manifest.
    ///
    /// Exact on a square grid and needs nothing loaded: a day of `n` photographs
    /// is `ceil(n / columns)` rows of `side`, under a heading that measures about
    /// thirty-four points. The manifest carries every day's count before a single
    /// bucket is fetched, so the whole library can be measured the moment it
    /// arrives.
    ///
    /// Only where the grid is square. The justified layout sizes its rows from
    /// aspect ratios it does not know until the photographs load, so there is
    /// nothing honest to compute and the scrubber keeps the scroll view's own
    /// arithmetic there.
    private func librarySpan(_ store: TimelineStore, width: CGFloat) -> LibrarySpan? {
        guard !PhotoGridMetrics.usesJustifiedRows, width > 0 else { return nil }
        let side = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        // Asked for once and walked once. The order the days come back in is
        // part of the answer — `LibrarySpan` turns a point in the library back
        // into a day by scanning it — so taking it from a second call would be
        // a second list that could disagree with the first.
        let days = sections(store)
        var start: [String: Double] = [:]
        var height: [String: Double] = [:]
        var running: Double = 0
        for bucket in days {
            let rows = Int((Double(bucket.count) / Double(columns)).rounded(.up))
            let grid = Double(rows) * Double(side)
                + Double(max(rows - 1, 0)) * Double(spacing)
            let whole = Double(headerHeight) + grid
            start[bucket.key] = running
            height[bucket.key] = whole
            running += whole
        }
        return LibrarySpan(
            total: running, start: start, height: height,
            order: days.map(\.key),
            header: Double(headerHeight)
        )
    }

    /// A day heading's line box, before the eight points above and below it.
    ///
    /// Scaled rather than fixed at the eighteen points that `.subheadline` comes
    /// to by default, because `headerHeight` is *imposed* on the heading and a
    /// fixed number would crop the date at accessibility text sizes. Growing
    /// both together keeps the heading legible and the arithmetic true.
    @ScaledMetric(relativeTo: .subheadline) private var headerLine: CGFloat = 18

    /// What a day's heading costs, top padding to bottom padding.
    ///
    /// Given to the heading as a frame *and* used to measure the library, which
    /// is the point of it being one number. The scrubber's whole model of where
    /// the days are is a running total of heading plus rows, so a heading that
    /// measures four points more than this on screen is four points of error per
    /// day — nothing on the first day and fifteen hundred points by the four
    /// hundredth, which is where the thumb would start naming a month the grid
    /// does not go to. Declaring it makes the two agree by construction rather
    /// than by luck.
    private var headerHeight: CGFloat {
        #if os(tvOS)
        // Its type is twice the size, and read from across the room: at the
        // phone's height a date touched the photos over and under it.
        return 84
        #else
        return headerLine + 16
        #endif
    }

    /// A place line's line box, inside a day spent in more than one area.
    /// Scaled for the same reason as `headerLine`.
    @ScaledMetric(relativeTo: .footnote) private var areaLine: CGFloat = 16

    /// What a place line costs, top padding to bottom. Declared for the same
    /// reason as `headerHeight`: the layout measures the library with it.
    private var areaHeaderHeight: CGFloat { areaLine + 12 }

    /// One area of a day spent in more than one: where its tiles start among
    /// the day's, how many, which of the day's areas it is, and its name.
    struct DayArea: Equatable {
        let area: Int
        let name: String?
        let start: Int
        var count: Int
    }

    /// A day's tiles divided into the areas it was spent in, in order. One
    /// unnamed run for a day with one area or none.
    ///
    /// Read off the tiles rather than the manifest's counts, so the runs add up
    /// to exactly what the day draws. A photograph knows its area. A
    /// placeholder takes the one the manifest's counts put it in. A photo
    /// still on this phone takes the area of the tile before it.
    static func areaRuns(for bucket: TimelineBucket, entries: [GridEntry]) -> [DayArea] {
        guard let areas = bucket.areas, areas.count > 1 else {
            return [DayArea(area: 0, name: nil, start: 0, count: entries.count)]
        }
        var placeholderArea: [Int] = []
        for (index, area) in areas.enumerated() {
            placeholderArea.append(contentsOf: repeatElement(index, count: max(area.count, 0)))
        }
        var runs: [DayArea] = []
        var current = 0
        for (offset, entry) in entries.enumerated() {
            switch entry {
            case .item(let item):
                current = item.area ?? current
            case .placeholder(let index):
                current = placeholderArea.indices.contains(index)
                    ? placeholderArea[index] : (placeholderArea.last ?? 0)
            #if os(iOS)
            case .pending:
                break
            #endif
            }
            if let last = runs.last, last.area == current {
                runs[runs.count - 1].count += 1
            } else {
                let name = areas.indices.contains(current) ? areas[current].name : nil
                runs.append(DayArea(area: current, name: name, start: offset, count: 1))
            }
        }
        return runs.isEmpty ? [DayArea(area: 0, name: nil, start: 0, count: 0)] : runs
    }

    /// Asks the loader to warm a day's thumbnails.
    ///
    /// Capped rather than the whole bucket: a day with six hundred photos would
    /// otherwise queue six hundred fetches on the strength of one section
    /// scrolling into view, which is the unbounded behavior this is meant to
    /// replace. A couple of screens' worth is what "about to be seen" means.
    private func prefetchThumbnails(for key: String, in store: TimelineStore) async {
        guard let loader = session.loader, let items = store.items[key] else { return }
        await loader.prefetch(
            items.prefix(60).map { ($0.assetID, $0.thumbnailVersion) },
            size: PhotoGridMetrics.thumbnailPixels
        )
    }

    /// Everything one section draws, in order.
    ///
    /// Pending, real and placeholder tiles all end up in one list so the
    /// justified layout can size them together — a row that stopped at the last
    /// uploaded photo and started again underneath would show the seam.
    /// One day's tiles, in the order the photographs were taken.
    ///
    /// Not-yet-uploaded photos used to lead their day, on the reasoning that
    /// they were what the user was waiting on and shouldn't be buried. The cost
    /// was worse than the problem: a photo taken at nine in the morning sat at
    /// the head of its day until it finished uploading and then **jumped** down
    /// to where it belonged. Adding a batch meant watching the grid shuffle
    /// itself for as long as the upload ran, which reads as the app not knowing
    /// where things go.
    ///
    /// They are placed by capture time now — the same ordering the store uses,
    /// from the date PHAsset already gave us — so a tile appears where it will
    /// stay, and finishing the upload swaps the picture underneath it without
    /// moving anything.
    private func entries(for bucket: TimelineBucket, items: [TimelineItem]) -> [GridEntry] {
        #if os(iOS)
        // Empty reads as not loaded here, as it always has; only the iPhone
        // grid tells the two apart. See `entries(for:items:queued:)`.
        return entries(
            for: bucket, items: items.isEmpty ? nil : items, queued: queuedByDay[bucket.key] ?? []
        )
        #else
        return items.isEmpty
            ? (0..<max(bucket.count, 0)).map { GridEntry.placeholder($0) }
            : items.map(GridEntry.item)
        #endif
    }

    #if os(iOS)
    /// The same, with this day's queued tiles already in hand.
    ///
    /// `queuedByDay` walks every queued upload to group them, which during a
    /// backup of a few thousand photographs is a few thousand iterations — and
    /// the grid asks for one day's entries at a time. The collection-view grid
    /// groups once per render and hands each day its own slice.
    ///
    /// `items` is nil for a day that hasn't loaded, which is drawn as
    /// placeholders. A day that has loaded and holds nothing draws nothing
    /// but its uploads — see `collectionGrid`.
    private func entries(
        for bucket: TimelineBucket, items: [TimelineItem]?, queued: [QueuedTile]
    ) -> [GridEntry] {
        // In the order they were taken, on `(date, id)` so it is stable from
        // one redraw to the next — not the order the queues hold them in, which
        // for photographs that have just landed is the order they *finished*.
        let tiles = stillQueued(queued, among: items ?? []).sorted {
            ($0.wallClock, $0.localIdentifier) < ($1.wallClock, $1.localIdentifier)
        }
        guard let items, !items.isEmpty else {
            // Placeholders keep the section the right height so the scrollbar
            // doesn't jump when the bucket lands. Nothing to interleave with
            // yet, so the pending tiles lead.
            let pending = tiles.map {
                GridEntry.pending(localIdentifier: $0.localIdentifier, state: $0.state)
            }
            guard items == nil else { return pending }
            return pending + (0..<placeholders(for: bucket, beside: tiles))
                .map { GridEntry.placeholder($0) }
        }

        guard !tiles.isEmpty else { return items.map(GridEntry.item) }

        // Merged into the day's photographs, not sorted in with them.
        //
        // The photographs keep exactly the order the store gave them, and each
        // upload goes in ahead of the first one taken after it. Sorting the two
        // together on `(date, id)` ordered photographs that share a second — a
        // burst, a video and its still — by id, which isn't the store's order,
        // so two of them swapped places the moment an upload appeared in their
        // day and swapped back when it left.
        var merged: [GridEntry] = []
        merged.reserveCapacity(items.count + tiles.count)
        var next = tiles.startIndex
        for item in items {
            while next < tiles.endIndex, tiles[next].wallClock < item.preciseCapturedAt {
                merged.append(
                    .pending(localIdentifier: tiles[next].localIdentifier, state: tiles[next].state)
                )
                next += 1
            }
            merged.append(.item(item))
        }
        for tile in tiles[next...] {
            merged.append(.pending(localIdentifier: tile.localIdentifier, state: tile.state))
        }
        return merged
    }

    /// How many tiles a day draws, without building them.
    ///
    /// The collection-view grid needs every day's count to lay the library out,
    /// and building every day's entries just to count them would be a few
    /// thousand arrays per render. Must agree with `entries(for:items:queued:)`
    /// exactly — a day that draws one tile more than it was measured for runs
    /// into the next day's heading.
    private func entryCount(
        for bucket: TimelineBucket, items: [TimelineItem]?, queued: [QueuedTile]
    ) -> Int {
        let queued = stillQueued(queued, among: items ?? [])
        return queued.count
            + (items.map(\.count) ?? placeholders(for: bucket, beside: queued))
    }

    /// The local tiles a day still needs: those whose photograph isn't among
    /// the day's items yet.
    ///
    /// The server hands each item back with the identity this phone uploaded it
    /// under (`sourceLocalID`), so a tile and the server's copy of the same
    /// photograph can be recognized as one. Before, nothing matched them: an
    /// upload's tile and its server copy could both be up at once, and four
    /// photographs showed as five or six until the uploads settled. Now the
    /// copy arriving is what takes the tile away — in the same place, so the
    /// photograph appears to finish rather than to move.
    private func stillQueued(_ queued: [QueuedTile], among items: [TimelineItem]) -> [QueuedTile] {
        guard !queued.isEmpty, !items.isEmpty else { return queued }
        let arrived = Set(items.compactMap(\.sourceLocalID))
        guard !arrived.isEmpty else { return queued }
        return queued.filter { !arrived.contains($0.localIdentifier) }
    }

    /// Placeholders for a day whose items haven't loaded, less the photographs
    /// already standing in as just-landed tiles — the day's count includes
    /// those once the NAS has them, and drawing both was a gray square beside
    /// every photo that had just arrived.
    private func placeholders(for bucket: TimelineBucket, beside queued: [QueuedTile]) -> Int {
        let landed = queued.filter { $0.state == .uploaded }.count
        return max(bucket.count - landed, 0)
    }
    #endif

    /// Draws one entry at the size the layout worked out for it.
    @ViewBuilder
    private func cell(
        _ entry: GridEntry, size: CGSize, dayItems: [TimelineItem],
        badges: FamilyBadges = .none
    ) -> some View {
        switch entry {
        case .item(let item):
            gridCell(item, size: size, dayItems: dayItems, badges: badges)
        case .placeholder:
            Rectangle().fill(.quaternary)
                .frame(width: size.width, height: size.height)
                .remoteStop()
        #if os(iOS)
        case .pending(let localIdentifier, let state):
            PendingTile(localIdentifier: localIdentifier, state: state, size: size)
        #endif
        }
    }

    #if !os(tvOS)
    /// Zoom In / Zoom Out, behind one button at the top of the grid.
    private func zoomMenu<Content: View>(
        _ store: TimelineStore, @ViewBuilder label: @escaping () -> Content
    ) -> some View {
        ZoomMenu(zoom: store.zoom, onChange: { apply($0) }, label: label)
    }
    #endif

    #if os(iOS)
    /// Opens a photo over the grid, growing it out of its tile.
    ///
    /// The tile's own thumbnail is what flies, taken from the loader's memory
    /// where the tile has just drawn it; its blurred stand-in when the picture
    /// hasn't arrived. With neither, the viewer fades in instead.
    private func openInStage(_ opened: OpenedPhoto) {
        openedWith = opened.item.assetID
        let item = opened.item
        let image = session.loader?.cachedThumbnail(
            assetID: item.assetID, size: PhotoGridMetrics.thumbnailPixels,
            version: item.thumbnailVersion
        ) ?? session.loader?.cachedPlaceholder(assetID: item.assetID)
        viewerStage.tileFrame = { item in tileFrame(for: item) }
        // The bar over the grid comes back while the photo is still on its way
        // home, under the black as it fades — not once it has landed, which
        // was the grid putting itself back together after you'd arrived. See
        // `followViewer`.
        viewerStage.willClose = { scrollProgress.showTopBar() }
        viewerStage.present(opened, from: tileFrame(for: item), image: image)
    }

    /// The viewer in the stage over the grid.
    private func stagedViewer(for opened: OpenedPhoto) -> some View {
        AssetDetailView(
            item: opened.item, space: library(of: opened.item), session: session,
            dayItems: opened.dayItems, pageItems: opened.pageItems,
            onClose: followViewer, onFocus: followFocus
        )
        // Each photo in its own library as the viewer pages through, which in
        // All Photos isn't always this grid's.
        .spaces(library(of:))
        .continuing(daysThroughNextVideo(after:))
        .staged(on: viewerStage)
    }

    /// Where a photo's tile is on screen, in window coordinates — scrolling
    /// the grid to it first if it isn't showing. Nil when the grid has no
    /// tile for it: a day it doesn't hold.
    private func tileFrame(for item: TimelineItem) -> CGRect? {
        guard let position = gridPosition(of: item) else { return nil }
        return gridController.frameOnScreen(item: position.index, inDay: position.key)
    }

    /// Which day, and which tile of it, a photo is in the grid.
    private func gridPosition(of item: TimelineItem) -> (key: String, index: Int)? {
        gridPosition { $0.id == item.id }
    }

    private func gridPosition(
        where matches: (TimelineItem) -> Bool
    ) -> (key: String, index: Int)? {
        guard let store,
              let day = store.items.first(where: { _, items in items.contains(where: matches) }),
              let bucket = Self.mergedBuckets(store, queued: queuedByDay)
                  .first(where: { $0.key == day.key }),
              let index = entries(for: bucket, items: day.value).firstIndex(where: {
                  if case .item(let entry) = $0 { return matches(entry) }
                  return false
              })
        else { return nil }
        return (day.key, index)
    }

    /// Brings the photo a share's review is pointing at on screen, in the
    /// middle, and leaves the grid alone when it's already showing.
    ///
    /// This went to the top of the photo's day instead, on every step. In a
    /// day of more photos than fit on screen the one ringed was below the
    /// bottom edge, and stepping between two photos of the same day moved the
    /// grid each time anyway: it went all over the place without ever showing
    /// the photo it was pointing at.
    private func revealReviewed(_ assetID: UUID, in store: TimelineStore) async {
        guard let key = await bucketKey(for: assetID, in: store) else { return }
        if let position = gridPosition(where: { $0.assetID == assetID }),
           gridController.reveal(item: position.index, inDay: position.key) {
            return
        }
        // Its day only just arrived and isn't in the grid yet: to the day
        // first, then to the photo once the day has been laid out.
        pendingJump = key
        try? await Task.sleep(for: .milliseconds(150))
        guard review?.current == assetID,
              let position = gridPosition(where: { $0.assetID == assetID })
        else { return }
        gridController.reveal(item: position.index, inDay: position.key)
    }

    /// Keeps the grid under the viewer on the photo the viewer is showing.
    ///
    /// Moved while it can't be seen, the grid is already where you are when
    /// the viewer closes, and the photo zooms straight back into its own tile —
    /// which is how Photos does it. Before, the zoom went back to the tile you
    /// first tapped, and the grid jumped to where you'd got to only after the
    /// viewer had gone.
    private func followFocus(_ item: TimelineItem) {
        guard let position = gridPosition(of: item),
              gridController.reveal(item: position.index, inDay: position.key)
        else { return }
        viewerFollow.movedGrid = true
        // The empty place in the grid moves with the viewer, so the photo on
        // screen is the one whose tile is waiting for it.
        viewerStage.lift(item.id)
    }

    /// Walks the grid to the day of whatever the viewer finished on.
    ///
    /// Auto-play works through a day's clips and swiping carries on past the day
    /// it opened from, neither of which the grid sees — so returning left you
    /// wherever the tap happened, hunting for where you actually got to. The
    /// day goes to the top, which in a grid running oldest to newest puts the
    /// *next* day directly below it: the one you reach for after finishing this
    /// day's videos.
    ///
    /// A method rather than a closure at the call site. That view builder is
    /// already at the type-checker's limit and an inline closure tipped it into
    /// "unable to type-check this expression in reasonable time".
    private func followViewer(to assetID: UUID) {
        guard let store else { return }
        // Closing the viewer is a return to this screen, and a screen you have
        // just come back to shows its controls — whatever the scroll direction
        // was when you left it. Without this the bar stays wherever the last
        // gesture before the tap put it, which on the way into the library is
        // hidden: you come back from a photo to a grid with no way out of it
        // but scrolling.
        scrollProgress.showTopBar()

        let opened = openedWith
        openedWith = nil

        // Already there: the grid followed the viewer while it was open, so the
        // photo zoomed back into a tile already on screen. Moving it again now
        // was the jump after the viewer had gone. See `followFocus`.
        if viewerFollow.movedGrid {
            viewerFollow.movedGrid = false
            return
        }

        // Only follow the viewer somewhere it actually went.
        //
        // This used to scroll on every close, and the common case is the one it
        // got wrong: tap a photograph in the day you are already looking at,
        // come straight back, and the grid was already showing exactly what you
        // wanted — then a beat later, once the bucket lookup returned, it
        // yanked that day's header to the top of the screen. That late,
        // uninvited jump is the flinch on the way out of a photo.
        //
        // Following is for when the viewer carried you into a *different* day
        // by swiping, which is the case it was written for and the only one that
        // needs the grid to move at all.
        // Not knowing where you came from is a reason to stay put, not a reason
        // to jump: leaving the grid where the user left it is the answer that is
        // never wrong, and moving it is only right with evidence that the viewer
        // carried them somewhere.
        guard let opened, assetID != opened else { return }
        Task {
            guard let key = await bucketKey(for: assetID, in: store),
                  await bucketKey(for: opened, in: store) != key
            else { return }
            pendingJump = key
        }
    }

    /// Which day a given asset sits in, loading buckets until it turns up.
    ///
    /// Buckets are fetched as they scroll into view, so a freshly moved item is
    /// usually in one nobody has looked at yet. Searching loaded buckets first
    /// keeps the common case free; the walk is bounded by the manifest, which is
    /// small even for a large library.
    private func bucketKey(for assetID: UUID, in store: TimelineStore) async -> String? {
        if let key = store.items.first(where: { _, items in
            items.contains { $0.assetID == assetID }
        })?.key {
            return key
        }
        for bucket in store.buckets where store.items[bucket.key] == nil {
            await store.loadBucket(bucket.key)
            if store.items[bucket.key]?.contains(where: { $0.assetID == assetID }) == true {
                return bucket.key
            }
        }
        return nil
    }

    #endif

    #if !os(tvOS)
    /// After Add to Album, once its sheet has gone.
    ///
    /// A share into a shared library refreshes this space even though nothing
    /// left it: the copies are new rows the server has just announced, and
    /// re-reading is honest where guessing which rows changed is not. On the
    /// phone the share is then walked through where it landed (`MoveReview`):
    /// the first library, when more than one was picked.
    private func albumAddFinished(_ outcome: AlbumAddOutcome) {
        guard let first = outcome.shares.first else { return }
        Task { await store?.refresh() }
        #if os(iOS)
        let result = first.result
        onShared?(MoveReview(
            assetIDs: result.assetIDs + (result.alreadySharedAssetIDs ?? []),
            destinationID: first.destination.id,
            destinationName: first.destination.name,
            newCount: result.shared,
            alreadyCount: first.alreadyCount,
            source: MoveReview.Source(space: first.source ?? space, assetIDs: result.sourceAssetIDs)
        ))
        #endif
    }
    #endif

    /// Takes one step along the zoom ladder, if there is one to take.
    ///
    /// Shared by the View Options menu, the TV's pill and the pinch, so they
    /// can't drift into disagreeing about what a step does.
    ///
    /// Keeps your place across a density change.
    ///
    /// The day at the top right now — read from the scrubber fraction — is the
    /// anchor. It has to be read *before* the swap: the moment the new manifest
    /// lands it describes a bucket that no longer exists, and it is translated
    /// *after*, because the keys it translates into don't exist until then.
    ///
    /// Without this, zooming out to find 2012 and back in to look at it landed
    /// you in 2026, which made the whole control useless for the one thing
    /// people zoom out to do.

    private func apply(_ newZoom: TimelineZoom?) {
        guard let newZoom, let store else { return }
        // Which day is at the top right now, read from the scrubber fraction
        // rather than a scroll binding — that is enough to return to it after
        // the density changes.
        let anchor = store.buckets.bucket(atFraction: scrollProgress.fraction)?.key
        Task {
            await store.setZoom(newZoom)
            #if os(tvOS)
            // The button is under the newest day, and so is the remote. A jump
            // would take the screen away from both.
            return
            #else
            guard let anchor, let target = store.buckets.counterpart(of: anchor) else { return }
            // After the grid has settled, not before: the manifest swap needs a
            // beat to lay the new sections out, or `scrollTo` finds no target.
            try? await Task.sleep(nanoseconds: 100_000_000)
            pendingJump = target
            #endif
        }
    }

    #if os(iOS)
    /// Queued local items grouped by the same day key the server buckets use.
    ///
    /// Two sources, both showing photos that exist on the phone and not yet on
    /// the NAS: the backup queue, and anything shared straight from the library.
    ///
    /// Scoped to this space, which it wasn't. The backup queue targets the
    /// personal space, so before this every shared space's grid drew the phone's
    /// entire backlog of pending uploads as though they were on their way *there*
    /// — tiles for photos that were never going to appear.
    #if os(iOS)
    /// Pulls the grid shortly after uploads stop landing.
    ///
    /// The window it closes is the one between a pending tile retiring and its
    /// server row arriving. Doing it per item would put one delta request on
    /// the NAS per photograph — precisely the wrong thing during the backup
    /// this exists to smooth — so each landing pushes the refresh out rather
    /// than adding one, and a burst of two hundred arrivals costs a single
    /// request shortly after the last of them.
    ///
    /// Six hundred milliseconds: long enough that a steady stream of uploads
    /// coalesces, short enough that a single share feels immediate.
    private func scheduleLandingRefresh() {
        landingRefresh?.cancel()
        landingRefresh = Task { [store] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            await store?.refresh()
        }
    }
    #endif

    /// Carries `capturedAt` through rather than only using it to pick the day:
    /// `entries(for:items:)` needs it to put the tile in the right place
    /// *within* that day.
    private var queuedByDay: [String: [QueuedTile]] {
        var grouped: [String: [QueuedTile]] = [:]
        let zoom = store?.zoom ?? .day

        // One tile per photograph, whichever queue it is in. Adding photos with
        // + while backup is on can queue the same ones in both, and they used
        // to show twice until the uploads settled.
        var listed = Set<String>()
        func add(_ localIdentifier: String, _ state: UploadState, _ capturedAt: Date) {
            guard listed.insert(localIdentifier).inserted else { return }
            grouped[Self.dayKey(capturedAt, zoom: zoom), default: []].append(
                QueuedTile(localIdentifier: localIdentifier, state: state, capturedAt: capturedAt)
            )
        }

        if let engine, backupSettings.enabled,
           backupSettings.targetSpace(in: session.spaces)?.id == space.id {
            for entry in engine.queued {
                add(entry.localIdentifier, entry.state, entry.capturedAt)
            }
        }
        for entry in session.pendingUploads.items(in: space.id) {
            add(entry.localIdentifier, entry.state, entry.capturedAt)
        }
        // And the ones that have just arrived, until the grid has the server's
        // copy to put in their place — see `stillQueued`.
        for entry in session.pendingUploads.landed(in: space.id) {
            add(entry.localIdentifier, .uploaded, entry.capturedAt)
        }
        return grouped
    }

    /// A photo on its way up, and where it belongs while it travels.
    private struct QueuedTile {
        let localIdentifier: String
        let state: UploadState
        /// The instant it was taken, as the phone's library records it.
        let capturedAt: Date

        /// When it was taken by the clock on the wall, written as if that were
        /// UTC — the form the server gives every item's `capturedAt` in, so
        /// that a day is the same day wherever it is looked at from.
        ///
        /// What a tile is placed among the day's photographs by. Compared by
        /// its instant instead, a tile sat hours away from where it belonged —
        /// four in New York, where the instant reads four hours later than the
        /// wall clock — and jumped into place when its upload finished.
        var wallClock: Date {
            capturedAt.addingTimeInterval(
                TimeInterval(TimeZone.current.secondsFromGMT(for: capturedAt))
            )
        }
    }

    /// The day holding whatever is on the wire right now, or nil when nothing is.
    ///
    /// Read from the tiles this grid is already drawing rather than from the
    /// engine, which means it is right for a shared album as well as for the
    /// library: `queuedByDay` is scoped to this space, so an upload bound
    /// somewhere else never moves this screen.
    private var uploadingDay: String? {
        let zoom = store?.zoom ?? .day
        for (_, tiles) in queuedByDay {
            if let sending = tiles.first(where: { $0.state == .uploading }) {
                return Self.dayKey(sending.capturedAt, zoom: zoom)
            }
        }
        return nil
    }

    /// Goes to meet the photographs as they arrive.
    ///
    /// The grid opens on the newest day, and an upload very often isn't there —
    /// a backlog being backed up, or a folder of last summer being added — so
    /// without this the tiles appear correctly and invisibly, somewhere up the
    /// library, and you would have to go looking for the thing you just started.
    ///
    /// Once per run, and only on the way *up*: `previous == nil` is the moment
    /// the first item goes on the wire. Following each item instead would drag
    /// the grid along behind a backup, one jump per photograph, which is the
    /// opposite of helpful.
    ///
    /// And never while you are doing something else with the screen. A jump is
    /// worth it when you are watching the grid and not when you are choosing
    /// photos in it or looking at one full-screen — moving the floor under
    /// either of those is how a nicety becomes a bug report.
    private func followUpload(from previous: String?, to current: String?) {
        guard previous == nil, let current else { return }
        // The stage, not navigation state: a photo opens over the grid rather
        // than being pushed, so there is no `openItem` to find it by.
        guard !selection.isActive, !viewerStage.isPresented else { return }
        pendingJump = current
    }

    /// The photo's own wall clock, matching how the server buckets it.
    ///
    /// Kept formatters, for the reason `displayDate` keeps its own — and more
    /// so here: this runs once per *queued upload* each time the grid groups
    /// them, so during a backup of three thousand photographs it was three
    /// thousand formatters built and thrown away per render.
    static func dayKey(_ date: Date, zoom: TimelineZoom) -> String {
        switch zoom {
        case .year: return yearKeyFormatter.string(from: date)
        case .month: return monthKeyFormatter.string(from: date)
        case .day: return dayKeyFormatter.string(from: date)
        }
    }

    private static func keyFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // Follows the phone's zone as it changes, the way a formatter made per
        // call did — kept, a formatter would otherwise stay in whatever zone
        // the app launched in, and a trip abroad would file new photos a day off.
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = format
        return formatter
    }

    private static let yearKeyFormatter = keyFormatter("yyyy")
    private static let monthKeyFormatter = keyFormatter("yyyy-MM")
    private static let dayKeyFormatter = keyFormatter("yyyy-MM-dd")
    #endif

    /// Whether the grid itself is on screen, as opposed to a spinner, an error,
    /// or the empty state.
    ///
    /// Two places have to agree about this — the banner rides inside the grid
    /// and above everything else — so the condition lives here rather than
    /// being spelled out twice and drifting.
    private var showsGrid: Bool {
        guard let store, store.state == .loaded else { return false }
        return !store.buckets.isEmpty || hasQueuedItems
    }

    /// How many items the grid is actually holding, across every loaded day.
    /// Cheap — a sum of counts, not a flatten — and only read by `LayoutWatch`.
    private func loadedCount(_ store: TimelineStore) -> Int {
        store.items.values.reduce(0) { $0 + $1.count }
    }

    private var hasQueuedItems: Bool {
        #if os(iOS)
        return !queuedByDay.isEmpty
        #else
        return false
        #endif
    }

    #if !os(tvOS)
    /// Every item the grid has actually loaded, in the order they're drawn.
    ///
    /// Not the whole library — buckets load as they scroll into view, and that
    /// is the honest scope for a swipe: everything you could have reached by
    /// scrolling is in here, and a bucket nobody has looked at yet isn't worth
    /// blocking a tap on.
    private func loadedItemsInOrder() -> [TimelineItem] {
        guard let store else { return [] }
        return sections(store).flatMap { store.items[$0.key] ?? [] }
    }
    #endif

    /// A clip's day and the ones after it, through the next with a video,
    /// loading any the grid hasn't. Every day between is there, so the viewer
    /// never skips one. Empty when there's no video in the next two weeks of
    /// days with photos, or a day couldn't be fetched.
    private func daysThroughNextVideo(after item: TimelineItem) async -> [TimelineItem] {
        guard let store else { return [] }
        let days = store.buckets.map(\.key)
        guard let start = days.firstIndex(where: { key in
            store.items[key]?.contains { $0.id == item.id } == true
        }) else { return [] }
        var run = store.items[days[start]] ?? []
        if let position = run.firstIndex(where: { $0.id == item.id }),
           run[(position + 1)...].contains(where: { $0.mediaType == .video }) {
            return run
        }
        for day in days[(start + 1)...].prefix(14) {
            // More than one try, since a day the grid is already fetching
            // returns at once with nothing.
            for _ in 0..<20 where store.items[day] == nil {
                await store.loadBucket(day)
                guard !Task.isCancelled else { return [] }
                if store.items[day] == nil { try? await Task.sleep(for: .milliseconds(100)) }
            }
            guard let items = store.items[day] else { return [] }
            run += items
            if items.contains(where: { $0.mediaType == .video }) { return run }
        }
        return []
    }

    /// The sections to draw. Only iOS has a local backup queue to merge in.
    private func sections(_ store: TimelineStore) -> [TimelineBucket] {
        #if os(iOS)
        return Self.mergedBuckets(store, queued: queuedByDay)
        #else
        return store.buckets
        #endif
    }

    #if os(tvOS)
    /// What's loaded, in the order it's drawn, for the viewer to page through.
    private func tvPagedItems() -> [TimelineItem] {
        guard let store else { return [] }
        return sections(store).flatMap { store.items[$0.key] ?? [] }
    }

    /// Fetches the days a remote could reach next, before it gets there.
    ///
    /// The remote can only stop on a photo, and it goes up the library as fast
    /// as somebody swipes. Among days still on their way it had nothing to hold
    /// and was put back at the end of the grid. A day that has arrived is also
    /// the right height already, so the photos below it stay where they are.
    /// Nearest first, and those already here cost nothing.
    private func loadDaysAhead(of key: String, in store: TimelineStore) async {
        let days = store.buckets.map(\.key)
        guard let index = days.firstIndex(of: key) else { return }
        for distance in 1...8 {
            for near in [index - distance, index + distance] where days.indices.contains(near) {
                guard !Task.isCancelled else { return }
                await store.loadBucket(days[near])
            }
        }
    }

    /// Fetches the days either side of the photo the viewer is on.
    private func loadDays(around item: TimelineItem) {
        guard let store else { return }
        let days = sections(store).map(\.key)
        guard let index = days.firstIndex(where: { key in
            store.items[key]?.contains { $0.id == item.id } == true
        }) else { return }
        for near in [index - 1, index + 1] where days.indices.contains(near) {
            Task { await store.loadBucket(days[near]) }
        }
    }

    /// How many photos, and the grid's two buttons, under the newest day,
    /// where the grid opens: one press down from the last photo.
    ///
    /// They were a pill floating over the bottom of the photos and a bell in
    /// the corner, and the remote had to cross the whole grid to reach the one.
    /// A shared library or album says its name here too, since the top of the
    /// page is its oldest day.
    private func tvEndRow(_ store: TimelineStore) -> some View {
        HStack(alignment: .center, spacing: 24) {
            // The row has its own margin already.
            TVScreenTitle().padding(.leading, -14)
            Text("\(store.total.formatted(.number)) \(store.total == 1 ? "Item" : "Items")")
                .font(.headline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Spacer()
            ZoomBar(zoom: store.zoom) { apply($0) }
            if space.kind == .personal, albumID == nil {
                let unread = activity?.unreadCount ?? 0
                Button {
                    showActivity = true
                } label: {
                    Image(systemName: unread > 0 ? "bell.badge.fill" : "bell")
                }
                .accessibilityLabel(
                    unread > 0 ? "Recent activity, \(unread) new" : "Recent activity"
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 20)
        .focusSection()
    }
    #endif

    #if os(iOS)
    /// Server buckets plus any day that so far exists only on this phone.
    ///
    /// A photo taken this morning has no bucket yet — without this it would be
    /// invisible until its upload finished, which is the opposite of what a
    /// backup indicator is for.
    /// Generic in the value because it only ever reads the keys — the days that
    /// exist on the phone. What is queued *in* each day is the caller's business.
    static func mergedBuckets<Queued>(
        _ store: TimelineStore,
        queued: [String: Queued]
    ) -> [TimelineBucket] {
        var buckets = store.buckets
        let known = Set(buckets.map(\.key))
        let extra = queued.keys.filter { !known.contains($0) }
        guard !extra.isEmpty else { return buckets }
        buckets.append(contentsOf: extra.map { TimelineBucket(key: $0, count: 0, place: nil) })
        // Ascending, to match the store's oldest-first order — the merged
        // phone-only days slot in by date the same way the server buckets do.
        return buckets.sorted { $0.key < $1.key }
    }
    #endif

    /// The count of media in this grid, closing the scroll the way Photos and
    /// Synology both do. Centered, quiet, and given real vertical room so it
    /// reads as an ending rather than another row.
    #if os(iOS)
    /// How the bottom tab bar shows and hides.
    ///
    /// Hidden while selecting — the selection bar reuses that slot. Otherwise it
    /// splits by OS: on iOS 26 the system's `tabBarMinimizeBehavior` owns the
    /// scroll-driven recede, so we stay out of its way with `.automatic` and let
    /// it track the gesture; below 26 there is no native minimize, so the chrome
    /// flag still drives it — now safe at the end of the grid because
    /// `ScrollProgress` freezes that flag through the bottom bounce.
    private var tabBarVisibility: Visibility {
        if selection.isActive { return .hidden }
        if #available(iOS 26.0, *) { return .automatic }
        return scrollProgress.chromeHidden ? .hidden : .automatic
    }
    #endif

    private func gridFooter(_ count: Int) -> some View {
        Text("\(count.formatted(.number)) \(count == 1 ? "Item" : "Items")")
            .font(.subheadline)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 30)
            .padding(.bottom, 28)
            .accessibilityLabel(
                count == 1 ? "1 item in this library" : "\(count) items in this library"
            )
    }

    #if os(iOS)
    /// The bar that takes the bottom of the screen from the tab bar: the
    /// selection's actions while selecting, a moved batch's review otherwise.
    /// Shared by both grids — the SwiftUI one insets its scroll view by it, the
    /// iPhone one measures it.
    @ViewBuilder
    private func bottomBar(_ store: TimelineStore) -> some View {
        if selection.isActive {
            SelectionBar(selection: selection) {
                // Up at once, the originals coming down behind it.
                guard sharing == nil, let client = session.client, selection.count > 0
                else { return }
                sharing = PendingOriginals(selection.picked, client: client)
            } onAddToAlbum: {
                addRequest = AddToAlbumRequest()
            } onDelete: {
                confirmDelete = true
            } moreMenu: {
                // First, and on its own, because it is the only entry
                // here that puts photos in front of other people rather
                // than annotating them where they sit.
                #if os(iOS)
                Button {
                    addRequest = AddToAlbumRequest(sharedOnly: true)
                } label: {
                    Label("Add to Shared Album", systemImage: "person.2.badge.plus")
                }
                Divider()
                #endif

                Button {
                    showTagEditor = true
                } label: {
                    Label("Edit Tags", systemImage: "tag")
                }

                Divider()
                // Corrections to what the photo says about itself,
                // grouped away from the library actions above: these
                // two change the file on the NAS, not just this library's
                // opinion of it.
                Button {
                    editingItems = selection.picked
                    showDateEditor = true
                } label: {
                    Label("Edit Date & Time", systemImage: "calendar")
                }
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
        } else {
            #if os(iOS)
            // A review bar when a batch has just landed and wants
            // checking; otherwise nothing. The zoom pill used to sit
            // here — density is a rare, deliberate change, not a bar
            // worth floating over every photo — so with it gone the
            // newest row (or the backup banner) meets the tab bar
            // directly, which is what the library opening on the newest
            // wants underneath it.
            if let review, let reviews {
                MoveReviewBar(
                    review: review, onDone: { reviews.end() },
                    onRemoveOriginals: onRemoveOriginals
                )
            }
            #endif
        }
    }
    #endif

    #if os(iOS)
    /// The grid on iPhone and iPad: every day's position known before anything
    /// loads, so nothing moves while you scroll. See `TimelineCollection` for
    /// why it had to be a collection view, and for what was measured.
    ///
    /// The tiles, headings, bars and scrubber are the same views the SwiftUI
    /// grid below draws; only the container differs. So is every way the grid
    /// gets moved — each still sets `pendingJump`, and only the last step, the
    /// jump itself, goes through the collection view instead of `scrollTo`.
    private func collectionGrid(_ store: TimelineStore) -> some View {
        // Read here, in the body, and handed on as values — the tiles and
        // headings are drawn in cells hosted outside it.
        let headingHeight = headerHeight
        let areaHeight = areaHeaderHeight
        let libraryHeight = headerLine + 60
        let badges = familyBadges
        // Grouped once per render, not once per day. See `entries(for:items:queued:)`.
        let queued = queuedByDay
        // Not a day that has loaded and come back empty. That is a day whose
        // last photograph has just been deleted or moved, still in the
        // library's outline only because the outline is fetched again after
        // the change is applied, not with it. Drawn, it was a gray tile where
        // the photograph had been, then nothing: the gap closing in two steps
        // where it should close in one.
        let days = Self.mergedBuckets(store, queued: queued).filter { bucket in
            store.items[bucket.key]?.isEmpty != true || queued[bucket.key]?.isEmpty == false
        }
        let sections = days.map { bucket in
            let items = store.items[bucket.key]
            let dayQueued = queued[bucket.key] ?? []
            guard (bucket.areas?.count ?? 0) > 1 else {
                return TimelineCollection.Section(
                    bucket: bucket,
                    count: entryCount(for: bucket, items: items, queued: dayQueued)
                )
            }
            // A day spent in several areas is laid out area by area, which
            // takes its tiles. Few days are, so building theirs here is cheap.
            let all = entries(for: bucket, items: items, queued: dayQueued)
            return TimelineCollection.Section(
                bucket: bucket,
                count: all.count,
                areas: Self.areaRuns(for: bucket, entries: all).enumerated().map { index, run in
                    TimelineCollection.Area(count: run.count, title: index == 0 ? nil : run.name)
                }
            )
        }

        return ZStack {
            TimelineCollection(
                sections: sections,
                columns: columns,
                spacing: spacing,
                headerHeight: headingHeight,
                areaHeaderHeight: areaHeight,
                libraryHeaderHeight: store.total > 0 ? libraryHeight : 0,
                // The same two margins the SwiftUI grid sets as content margins,
                // for the same reasons: clear of the floating bar at the top,
                // clear of the tab bar at the bottom — or of whichever bar is
                // standing in for the tab bar, in its slot, if that one is
                // taller. Which it measures, where the SwiftUI grid got it for
                // free from `safeAreaInset`.
                //
                // The larger of the two, not both. Added together, starting a
                // selection put a band of black, 57 points of it, between the
                // newest row and the selection bar — the tab bar's clearance
                // kept for a tab bar that had gone — and ending it took the
                // band away again, so the library jumped twice.
                topInset: gridTopInset,
                bottomInset: gridBottomInset,
                progress: scrollProgress,
                controller: gridController,
                selection: selection,
                // The review is observed by the tiles; *which* review it is
                // arrives by value, so a new one has to redraw them. So does
                // the family's badge, which comes and goes with All Photos.
                cellContext: CellContext(
                    review: review.map(ObjectIdentifier.init), badges: badges
                ),
                entries: { bucket in
                    entries(
                        for: bucket,
                        items: store.items[bucket.key],
                        queued: queued[bucket.key] ?? []
                    )
                },
                dayItems: { store.items[$0.key] ?? [] },
                cell: { entry, size, items in
                    AnyView(cell(entry, size: size, dayItems: items, badges: badges))
                },
                header: { AnyView(header($0, height: headingHeight)) },
                areaHeader: { AnyView(areaHeader($0, height: areaHeight)) },
                libraryHeader: { AnyView(gridFooter(store.total).frame(height: libraryHeight)) },
                load: { key in
                    await store.loadBucket(key)
                    await prefetchThumbnails(for: key, in: store)
                },
                loadSource: store.source,
                animatesChanges: store.isCaughtUp
            )
            // Edge to edge, under the clock and the tab bar, the way the
            // SwiftUI grid's content ran — every inset is applied inside.
            .ignoresSafeArea()
            // One grid per library. Switching shared albums reuses this
            // screen, and a collection view carried across would keep the old
            // library's scroll position — and would not open the new one on
            // its newest photograph, which it only does once, on first layout.
            .id(space.id)
        }
        // Where the SwiftUI grid puts the same bar. The grid runs on beneath it;
        // its height comes back through `bottomBarHeight` as an inset.
        //
        // In the tab bar's own slot, measured from the bottom of the display
        // the way the tab bar is (see `FloatingTabBar`): the same place offering
        // something else, as in Photos. It sat seventeen points higher, on the
        // safe area, and that height is what it asked the grid to clear.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) { bottomBar(store) }
                .frame(maxWidth: .infinity)
                // Only under a bar: an empty inset given a negative margin is
                // an inset of negative height.
                .padding(
                    .bottom,
                    selection.isActive || review != nil
                        ? FloatingTabBarMetrics.bottomInset - WindowMetrics.bottomInset : 0
                )
                .background { HeightReader(height: $bottomBarHeight) }
        }
        .overlay(alignment: .trailing) {
            if store.buckets.count > 1 {
                // As in the SwiftUI grid: a phone gets the scrubber, and a
                // phone wide enough to call itself regular gets the rail.
                Group {
                    if wantsRail {
                        TimelineRail(buckets: store.buckets, progress: scrollProgress) { bucket, target in
                            scrubCollection(to: bucket, target: target, in: store)
                        } onScrubEnd: {
                            scrubEnded(in: store)
                        }
                    } else {
                        FastScroller(buckets: store.buckets, progress: scrollProgress) { bucket, target in
                            scrubCollection(to: bucket, target: target, in: store)
                        } onScrubEnd: {
                            scrubEnded(in: store)
                        }
                    }
                }
                // The same line the grid's content keeps at each end, and a
                // little more. This overlay is as tall as the screen, so at 6pt
                // the thumb's travel ran up under the fade and the clock at the
                // oldest photo and down behind the tab bar at the newest — the
                // two places it is most often resting.
                .padding(.top, gridTopInset + 6)
                .padding(.bottom, gridBottomInset + 6)
            }
        }
        .onChange(of: pendingJump) { _, target in
            guard let target else { return }
            gridController.jump(toDay: target)
            pendingJump = nil
        }
        // Walks the grid to whichever moved item is being pointed at. See
        // `revealReviewed`.
        .onChange(of: review?.index) { _, _ in
            guard let assetID = review?.current else { return }
            Task { await revealReviewed(assetID, in: store) }
        }
        .onChange(of: store.buckets.count) { old, new in
            LayoutWatch.shared.note("buckets \(old) → \(new)")
        }
        .onChange(of: store.state) { _, new in
            LayoutWatch.shared.note("store state → \(new)")
        }
        .onChange(of: loadedCount(store)) { old, new in
            LayoutWatch.shared.note("loaded items \(old) → \(new)")
        }
    }

    /// The scrubber, driving the collection grid.
    ///
    /// To the exact point the thumb names rather than to a day or a day's rows:
    /// a collection view can be told how far to go, which is the thing the
    /// SwiftUI grid's `moveGrid` had to approximate. The debounced fetch is the
    /// same as `scrub`'s, for the same reason.
    private func scrubCollection(
        to bucket: TimelineBucket, target: LibrarySpan.Target?, in store: TimelineStore
    ) {
        // The rail as well as the scrubber: see `ScrollProgress.isScrubbing`.
        scrollProgress.isScrubbing = true
        if let target {
            gridController.scroll(toContentY: target.offset)
        } else {
            gridController.jump(toDay: bucket.key)
        }
        scrubTarget = bucket.key
        scrubLoad?.cancel()
        scrubLoad = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await store.loadBucket(bucket.key)
        }
    }
    #endif

    #if os(macOS)
    /// The library on a Mac: laid out whole, drawn only near the window. See
    /// `MacTimelineGrid` for why it replaced `grid` there.
    @available(macOS 15.0, *)
    private func macGrid(_ store: TimelineStore) -> some View {
        let badges = familyBadges
        return MacTimelineGrid(
            // All Photos is a grid of its own: where it was left, and its
            // layout, kept apart from the library's. See `TimelineSource.gridID`.
            space: source.gridID, buckets: store.buckets, items: store.items,
            targetHeight: PhotoGridMetrics.targetRowHeight(for: store.zoom),
            spacing: spacing, headerHeight: headerHeight, areaHeaderHeight: areaHeaderHeight,
            total: store.total, progress: scrollProgress, controller: macGridController,
            loadDay: { key in
                await store.loadBucket(key)
                await prefetchThumbnails(for: key, in: store)
            },
            animatesChanges: store.isCaughtUp,
            onClick: { item, dayItems in macClick(item, dayItems: dayItems) },
            onClickEmpty: {
                guard !NSEvent.modifierFlags.contains(.command) else { return }
                selection.clear()
            },
            menu: { item in macCellMenu(for: item) }
        ) { entry, size, _ in
            macGridTile(entry, size: size, badges: badges)
        } dayHeader: { bucket in
            header(bucket)
        } areaHeader: { name in
            areaHeader(name)
        } libraryHeader: {
            gridFooter(store.total)
        }
        // The top edge only, as the old grid did: no photographs over the
        // window's toolbar. See `TopEdgeClip`.
        .clipShape(TopEdgeClip())
        // A zoom keeping its place, and any other jump to a day.
        .onChange(of: pendingJump) { _, target in
            guard let target else { return }
            macGridController.jump(toDay: target)
            pendingJump = nil
        }
        .overlay(alignment: .trailing) {
            if store.buckets.count > 1 {
                TimelineRail(
                    buckets: store.buckets,
                    progress: scrollProgress
                ) { bucket, target in
                    macScrub(to: bucket, target: target, in: store)
                } onScrubEnd: {
                    scrubEnded(in: store)
                }
                .padding(.vertical, 6)
            }
        }
    }

    /// The rail, driving the Mac grid. To the exact point the thumb names: the
    /// layout is exact, so the span is too. The debounced fetch is `scrub`'s.
    private func macScrub(
        to bucket: TimelineBucket, target: LibrarySpan.Target?, in store: TimelineStore
    ) {
        if let target {
            macGridController.scroll(toY: target.offset)
        } else {
            macGridController.jump(toDay: bucket.key)
        }
        scrubTarget = bucket.key
        scrubLoad?.cancel()
        scrubLoad = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await store.loadBucket(bucket.key)
        }
    }
    #endif

    #if os(tvOS)
    /// The library on a television: the phone's order, oldest at the top and
    /// open on the newest, so a trip runs forward from day to day.
    ///
    /// Drawn upside down, with everything in it turned the right way up again,
    /// so the end it opens on is the end the stack is laid out from. Laid out
    /// from the oldest day and scrolled to the newest, the stack had only
    /// guessed at everything above. Swiping up through that right after
    /// opening left the remote on a row that was never built, with nothing
    /// lit and nowhere to go. This way older days are only ever added past
    /// the far end, and nothing on screen moves as they arrive.
    private func tvGrid(_ store: TimelineStore) -> some View {
        GeometryReader { proxy in
            let width = proxy.size.width - TVTimelineRail.width
            ScrollViewReader { scroller in
            HStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    tvEndRow(store).upsideDown().id(Self.tvEnd)
                    ForEach(store.buckets.reversed()) { bucket in
                        let items = store.items[bucket.key] ?? []
                        let all = entries(for: bucket, items: items)
                        ForEach(tvRows(of: bucket, entries: all, width: width, zoom: store.zoom)) { row in
                            tvRow(
                                row, entries: all, dayItems: items,
                                isNewest: row.isLast && bucket.key == store.buckets.last?.key,
                                isTarget: row.range.lowerBound == 0 && bucket.key == tvTarget
                            )
                                .environment(\.tvDay, bucket.key)
                                .upsideDown()
                                .task {
                                    await store.loadBucket(bucket.key)
                                    if isPushed, !tvHasStarted, bucket.key == store.buckets.last?.key {
                                        tvHasStarted = true
                                        // Asked again until its photo is there to
                                        // take it: the first ask can come before.
                                        // Never after, or it would pull the
                                        // remote back from where it went next.
                                        Task {
                                            for _ in 0..<10 {
                                                tvOnNewest = true
                                                try? await Task.sleep(for: .milliseconds(50))
                                                if tvOnNewest { break }
                                            }
                                        }
                                    }
                                    if row.isLast { await prefetchThumbnails(for: bucket.key, in: store) }
                                    await loadDaysAhead(of: bucket.key, in: store)
                                }
                        }
                        header(bucket).upsideDown().id(Self.tvDate(bucket.key))
                    }
                }
            }
            .scrollIndicators(.hidden)
            // To the edges of the screen whether the tab bar is there or not.
            // Its coming and going changes the safe area, which moved every
            // photo as the remote set off. These are what keep the first and
            // last rows clear of the bar and the edge of the picture.
            .contentMargins(.top, 60, for: .scrollContent)
            .contentMargins(.bottom, isPushed ? 60 : 150, for: .scrollContent)
            .frame(width: width)
            .ignoresSafeArea(edges: .vertical)
            .upsideDown()
            TVTimelineRail(
                buckets: store.buckets, position: tvPosition,
                onGo: { tvGo(to: $0, in: store, with: scroller) },
                onLeave: { tvGo(to: $0, in: store, with: scroller, takingRemote: true) }
            )
            // Clear of the tab bar, and level with it where there is none.
            .padding(.top, isPushed ? 20 : 90)
            .padding(.bottom, 20)
            }
            // Back goes to where the page opens, as it does all over a
            // television, and here that's the newest. The top, since this is
            // upside down.
            .tabBarStaysInReach {
                tvReturn?.cancel()
                tvPosition.day = nil
                scroller.scrollTo(Self.tvEnd, anchor: .top)
            }
            }
        }
    }

    private static let tvEnd = "end"

    /// Starts the screen with a day's date, clear of the tab bar, and then
    /// gives the remote to its first photo if it's leaving the rail for it.
    ///
    /// More than once, because a stack this long only knows a day it hasn't
    /// built by the day's own name, and going to that can land partway into a
    /// busy one, or a day out. By the next turn the date is there to be gone
    /// to. Again once the days around it have loaded, since a day's rows change
    /// height when its photos' shapes arrive.
    private func tvGo(
        to day: String, in store: TimelineStore, with scroller: ScrollViewProxy,
        takingRemote: Bool = false
    ) {
        tvReturn?.cancel()
        // Measured from the bottom, since this is upside down.
        let place = UnitPoint(x: 0.5, y: isPushed ? 0.96 : 0.91)
        scroller.scrollTo(day, anchor: place)
        tvReturn = Task {
            func settle() async -> Bool {
                for _ in 0..<3 {
                    try? await Task.sleep(for: .milliseconds(20))
                    guard !Task.isCancelled else { return false }
                    scroller.scrollTo(Self.tvDate(day), anchor: place)
                }
                return true
            }
            guard await settle() else { return }
            if let index = store.buckets.firstIndex(where: { $0.key == day }) {
                for near in store.buckets[max(index - 1, 0)...min(index + 2, store.buckets.count - 1)] {
                    await store.loadBucket(near.key)
                }
            }
            guard await settle(), takingRemote else { return }
            tvTarget = day
            // Asked until it's there to take it.
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled, !tvOnTarget else { return }
                tvOnTarget = true
            }
        }
    }

    private static func tvDate(_ day: String) -> String { "\(day)#date" }

    /// One row of a day's photos, from its newest up.
    private struct TVRow: Identifiable {
        /// Its day, and where it starts among the day's photos. The stack
        /// takes every day's rows as one list, so a number alone was the same
        /// row over again and only the first was drawn.
        let id: String
        let range: Range<Int>
        let height: CGFloat
        /// The place it opens, for a day spent in more than one.
        let area: String?
        let isLast: Bool
    }

    /// A day's rows, last first: the order the upside-down stack takes them.
    private func tvRows(
        of bucket: TimelineBucket, entries: [GridEntry], width: CGFloat, zoom: TimelineZoom
    ) -> [TVRow] {
        return Self.areaRuns(for: bucket, entries: entries).flatMap { run in
            JustifiedLayout.rows(
                aspectRatios: entries[run.start..<(run.start + run.count)].map(\.aspectRatio),
                width: Double(width),
                targetHeight: Double(PhotoGridMetrics.targetRowHeight(for: zoom)),
                spacing: Double(spacing)
            ).map { row in
                let range = (run.start + row.range.lowerBound)..<(run.start + row.range.upperBound)
                return TVRow(
                    id: "\(bucket.key)#\(range.lowerBound)", range: range, height: CGFloat(row.height),
                    area: run.start > 0 && row.range.lowerBound == 0 ? run.name : nil,
                    isLast: range.upperBound == entries.count
                )
            }
        }
        .reversed()
    }

    private func tvRow(
        _ row: TVRow, entries: [GridEntry], dayItems: [TimelineItem], isNewest: Bool,
        isTarget: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let area = row.area { areaHeader(area) }
            HStack(spacing: spacing) {
                ForEach(entries[row.range]) { entry in
                    cell(
                        entry,
                        size: CGSize(
                            width: JustifiedLayout.width(forRatio: entry.aspectRatio, height: row.height),
                            height: row.height
                        ),
                        dayItems: dayItems, badges: familyBadges
                    )
                    .modifier(TakesRemote(
                        focus: $tvOnNewest, isTaker: isNewest && entry.id == entries.last?.id
                    ))
                    .modifier(TakesRemote(
                        focus: $tvOnTarget, isTaker: isTarget && entry.id == entries.first?.id
                    ))
                }
            }
            // A row is somewhere for the remote to go from anywhere above or
            // below it. See `PhotoGridSection`.
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
            .padding(.bottom, row.isLast ? 0 : spacing)
        }
    }
    #else
    private func grid(_ store: TimelineStore) -> some View {
        GeometryReader { proxy in
            ScrollViewReader { scroller in
            ScrollView {
                // Dates scroll away with their photographs rather than docking
                // at the top.
                //
                // A pinned header has to be opaque — it has content passing
                // under it — and an opaque band held against the top of an
                // edge-to-edge grid is a slab sitting between the glass and the
                // library, directly under the very fade meant to let one dissolve
                // into the other. Letting it go means the top of the screen is
                // photographs and nothing else, which is the whole point of
                // running them up there. Photos does the same.
                //
                // What it costs: deep inside a day of a hundred photographs
                // there is no date on screen. The scrubber answers that on
                // demand, which is where it was already being asked.
                //
                // `spacing: 0` stays, and every gap still lives inside the
                // header. It was that way because stack spacing sits *above* a
                // pinned header and left a gap for a row to slide through, and
                // it is kept because the space above a date and the space below
                // it are doing different jobs — see `header`.
                LazyVStack(alignment: .leading, spacing: 0) {
                    // The library's size, at the top — above the oldest photo,
                    // the way Apple heads a library. The grid runs oldest→newest
                    // and opens on the newest, so you meet this only by scrolling
                    // all the way back. `store.total` is the manifest's own
                    // count, known before any bucket loads.
                    if store.total > 0 {
                        gridFooter(store.total)
                    }

                    ForEach(sections(store)) { bucket in
                        Section {
                            let items = store.items[bucket.key] ?? []
                            let all = entries(for: bucket, items: items)
                            // Area by area for a day spent in more than one,
                            // each its own run of rows under a place line, so
                            // a row never mixes two places.
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Self.areaRuns(for: bucket, entries: all), id: \.start) { run in
                                    if run.start > 0, let name = run.name {
                                        areaHeader(name)
                                    }
                                    PhotoGridSection(
                                        entries: Array(all[run.start..<(run.start + run.count)]),
                                        width: proxy.size.width,
                                        targetHeight: PhotoGridMetrics.targetRowHeight(
                                            for: store.zoom
                                        ),
                                        spacing: spacing,
                                        columns: columns
                                    ) { entry, size in
                                        cell(entry, size: size, dayItems: items, badges: familyBadges)
                                    }
                                }
                            }
                            // The scrubber's fine target: this day's rows,
                            // separate from its heading so a scrub can land
                            // partway down them. See `moveGrid`.
                            .id(Self.rowsID(bucket.key))
                            .task {
                                await store.loadBucket(bucket.key)
                                // Warm this day's thumbnails as soon as its
                                // contents are known. Buckets are fetched as
                                // they come into view, so this runs a screen or
                                // so ahead of the tiles themselves — the bytes
                                // are usually local by the time a cell asks.
                                await prefetchThumbnails(for: bucket.key, in: store)
                            }
                        } header: {
                            // The scrubber's target. On the header rather than
                            // the section, so a jump lands with the date itself
                            // at the top of the screen and its photographs
                            // below — land on the section and the date is the
                            // one thing scrolled off.
                            header(bucket).id(bucket.key)
                        }
                    }

                    // Nothing here, deliberately. The library ends on its last
                    // photograph, which comes to rest eight points above the
                    // floating bar and nothing else.
                    //
                    // A count and a backup status lived here briefly and were
                    // taken out: a line of text at the end of the grid adds its
                    // own height to the distance between the newest row and the
                    // bar, and that space read as a gap rather than as
                    // information. What is being backed up is legible from the
                    // photographs themselves — pending tiles, and a cloud on
                    // each one as it lands — and the total is in More.
                    //
                    // The older rule that emptied this stack still stands and is
                    // the reason a status cannot simply come back when a backup
                    // starts: anything here that appears or disappears resizes
                    // the content under a grid anchored to its own end, and the
                    // library jumps by its height.

                    // macOS rounds the window's bottom corners, which would clip
                    // the newest row now that it rests at the very bottom — the
                    // count footer used to hold this space before it moved to the
                    // top. A little clearance keeps that last row off the curve.
                    #if os(macOS)
                    Color.clear.frame(height: 16)
                    #endif
                }
                // Marks the sections as scroll targets, which is what lets
                // `scrollPosition` below name one. On the stack rather than on
                // the `Section`s — see the note above about wrapping those.
                .scrollTargetLayout()
            }
            // Land on the newest — at the bottom — and scroll up for older, the
            // way Apple's Library opens. The grid runs oldest→newest now (see
            // `TimelineStore.buckets`), so the bottom is the most recent day;
            // this anchors there on first layout and keeps the newest in view as
            // the last day's real heights land. Proven in an isolated repro
            // before it went in: it holds through placeholder→real resizing and
            // clamps at both ends without the overscroll void.
            .defaultScrollAnchor(.bottom)
            // The grid has its own scrubber (`FastScroller` below), so the
            // system indicator is the second bar that showed on the right while
            // scrolling. Hidden here, leaving only the scrubber — the way Photos
            // shows one, not two.
            .scrollIndicators(.hidden)
            // Which section is at the top, maintained by SwiftUI in both
            // directions: it reports where you are as you scroll, and scrolls
            // when it's assigned to.
            //
            // Assigning is how a density change keeps its place. The imperative
            // alternative — `scrollTo` right after swapping every bucket —
            // cannot work: at that instant the lazy stack has realized almost
            // nothing, so the scroll finds no such section and silently does
            // nothing. Timing it with sleeps only turns that into a race, and a
            // race that fights the layout is how the grid ended up frozen.
            // Binding the position lets SwiftUI resolve it once the section
            // actually exists, which is the whole difference.
            //
            // No `anchor: .top`. With it, the binding re-pinned whatever section
            // it tracked to the very top on every layout pass — and in a library
            // only a screen or so tall, pinning a late day to the top leaves the
            // rest of the screen empty below it. That was the black void you
            // could scroll into past the end of the grid. Without the anchor the
            // position still tracks and still scrolls when assigned, but SwiftUI
            // clamps to the content, so the last day rests at the bottom the way
            // Photos ends a library. The scrubber still lands a day up top
            // through its own `scrollTo(_:anchor:.top)`, which clamps and cannot
            // overscroll into empty space.
            // Imperative jumps only — see `pendingJump`. No `.scrollPosition`
            // binding: its two-way write-back turned every content-size wobble
            // into a re-scroll, and the grid never stopped moving.
            .onChange(of: pendingJump) { _, target in
                guard let target else { return }
                scroller.scrollTo(target, anchor: .top)
                pendingJump = nil
            }
            #if os(iOS)
            // Walks the grid to whichever moved item is being pointed at.
            //
            // Scrolls to the item's *section* rather than the tile, because
            // sections are what this grid can be scrolled to — and it is enough:
            // the ring on the tile is what actually finds it once its day is on
            // screen. The bucket has to be loaded to know which day that is, so
            // an item in a day nobody has scrolled to yet is fetched first.
            .onChange(of: review?.index) { _, _ in
                guard let assetID = review?.current else { return }
                Task {
                    if let key = await bucketKey(for: assetID, in: store) {
                        pendingJump = key
                    }
                }
            }
            #endif
            // Not on iOS. The grid's content is *meant* to run up into the
            // status bar and under the Dynamic Island there, the way Photos
            // lets a library reach the top of the display, and `TopEdgeFade`
            // covers that strip instead of a clip cutting it off.
            //
            // The scroll view's own frame is untouched by this — it still stops
            // at the safe area, so the pinned date still pins below the island
            // and nothing about the scroll metrics changes. Only the overflow
            // that was being thrown away is now drawn. Ignoring the safe area
            // here instead was the obvious-looking move and the wrong one: it
            // consumes the inset rather than converting it, so the pinned date
            // came up level with the clock.
            //
            // macOS keeps the trim: it has no fade, and wants no photos over
            // its window's toolbar. A television has nothing up there once its
            // tab bar has gone, and trimming the photos a safe area short of
            // the screen's edge cut them off in mid-air.
            #if os(macOS)
            // The top edge only. `.clipped()` did all four, and the bottom one
            // was the price: see `TopEdgeClip`.
            .clipShape(TopEdgeClip())
            #endif
            #if os(iOS)
            // The top inset, by hand, in two parts.
            //
            // `windowTopInset` is the safe area, which the view gives up at the
            // root (see `body`) so photographs can reach the top of the display
            // — without putting it back here the first row would sit under the
            // Dynamic Island permanently rather than merely passing beneath it.
            // Taken from the window, because by this point the inset has been
            // consumed: `proxy.safeAreaInsets.top` reads 0 here, and using it
            // was how this quietly inset by 54 instead of 113.
            //
            // The bar's height is the second part, so the pinned date comes to
            // rest *below* the controls instead of level with them. Without
            // that the date and the space name shared the same 20pt of screen,
            // and the only way to separate them was a scrim heavy enough to
            // bury one, which dragged the fade a row and a half down the page.
            //
            // A *constant* margin, and that distinction is the whole safety
            // argument. What stormed the layout before was an inset that
            // changed as you scrolled: each change resized the scroll view,
            // which re-realized rows, which resized it again. This one is the
            // same on every frame, so there is no loop to enter — the bar still
            // hides by sliding, as an overlay, touching nothing.
            .contentMargins(
                .top, windowTopInset + TopEdgeFade.barHeight, for: .scrollContent
            )
            // And the same trick at the other end, for the floating tab bar.
            // Photographs still pass *under* the glass as you scroll — a content
            // margin moves where the grid comes to rest, not where it is drawn —
            // but the last row of the library now stops on top of the bar rather
            // than half beneath it.
            .contentMargins(
                .bottom, FloatingTabBarMetrics.contentInset, for: .scrollContent
            )
            #endif
            // Reads the scroll view's own offset rather than inferring it from
            // content geometry: a LazyVStack only measures realized rows, so a
            // background GeometryReader reports a height that grows as you
            // scroll and a fraction that never leaves zero.
            .modifier(ScrollActivityReporter(progress: scrollProgress))
            // The library's true height, refreshed whenever its shape changes —
            // a bucket arriving, the zoom changing, the window resizing. See
            // `librarySpan`.
            .onChange(of: LibraryShapeKey(
                buckets: store.buckets.count,
                items: store.buckets.reduce(0) { $0 + $1.count },
                zoom: store.zoom, width: proxy.size.width
            ), initial: true) { _, _ in
                scrollProgress.span = librarySpan(store, width: proxy.size.width)
            }
            // Which day is at the top — see `ScrollTopSectionReporter` for why
            // this reads rather than binds.
            .modifier(ScrollTopSectionReporter(progress: scrollProgress))
            #if os(iOS)
            // The other half of `LayoutWatch`: the geometry says the grid moved,
            // these say what it was reacting to. Without them a content-height
            // change is a fact with no cause attached, which is exactly how the
            // launch flash got misattributed twice.
            .onChange(of: store.buckets.count) { old, new in
                LayoutWatch.shared.note("buckets \(old) → \(new)")
            }
            .onChange(of: store.state) { _, new in
                LayoutWatch.shared.note("store state → \(new)")
            }
            .onChange(of: loadedCount(store)) { old, new in
                LayoutWatch.shared.note("loaded items \(old) → \(new)")
            }
            #endif
            // Skipped entirely on macOS rather than applied with nothing in
            // it. An inset whose content is empty still lays out, and it
            // covered the grid: every click on a photograph went into an
            // invisible zero-height bar instead of the tile under it, so
            // nothing selected, nothing opened, and right-click raised no menu.
            // The `#if` belongs outside the modifier.
            //
            // Selecting on a Mac is not a *mode* you enter and leave — it is a
            // state a tile is in, the way a file in the Finder is. The bar, the
            // "1 item selected" title and the X to escape were a phone's modal
            // selection transplanted; right-click carries these actions there.
            //
            // Nor a television, which has nothing to put there.
            #if os(iOS)
            .safeAreaInset(edge: .bottom) {
                bottomBar(store)
            }
            #endif
            // No pull-to-refresh. With the library running oldest→newest and
            // opening on the newest, a pull from the top would mean scrolling all
            // the way to the oldest photo first — impossible in a library of
            // thousands. Refresh is automatic instead: a cold open loads fresh,
            // returning to the foreground refreshes (and clears the badges), and
            // the poll keeps it current while you watch. Force-quit and reopen is
            // the manual refresh.
            #if !os(tvOS)
            .overlay(alignment: .trailing) {
                if store.buckets.count > 1 {
                    // A phone gets the scrubber that stays out of the way; a
                    // Mac or an iPad gets the rail, which comes out with years
                    // and bars when asked for. The difference is available
                    // width, not preference — a labeled rail costs horizontal
                    // space a phone has already given to photographs.
                    //
                    // No animation on the scroll in either: an animated scroll
                    // per drag update queues up and the grid slides on after
                    // your finger has already stopped.
                    if wantsRail {
                        TimelineRail(
                            buckets: store.buckets,
                            progress: scrollProgress
                        ) { bucket, target in
                            scrub(to: bucket, target: target, in: store, scroller: scroller)
                        } onScrubEnd: {
                            scrubEnded(in: store)
                        }
                        .padding(.vertical, 6)
                    } else {
                        FastScroller(
                            buckets: store.buckets,
                            progress: scrollProgress
                        ) { bucket, target in
                            scrub(to: bucket, target: target, in: store, scroller: scroller)
                        } onScrubEnd: {
                            scrubEnded(in: store)
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
            #endif
            }
        }
    }
    #endif


    #if os(iOS)
    /// Present while backup is running, because "is my phone backed up" is a
    /// question people ask constantly and a banner that only appears during
    /// work can't answer it.
    ///
    /// Nothing at all when backup is simply off. That case used to raise a
    /// prompt here; it lives in Settings now.
    @ViewBuilder
    private func backupBanner(_ engine: BackupEngine) -> some View {
        // Nothing while the NAS can't be reached, either. `ConnectionPill`
        // says so over every tab, and a backup status under it describing a
        // run that can't move would be the second of two messages about one
        // problem.
        if let connection, connection.state != .online {
            EmptyView()
        } else if space.kind != .personal {
            // Backup is about *this phone's camera roll*, which has nothing to
            // do with a library the family contributes to. Offering "turn on
            // Photo Backup" above a shared space invites the reading that it
            // would back up into that space, and it wouldn't — backup has one
            // target, chosen in its own settings.
            //
            // A broken connection still shows above, because that breaks
            // browsing here as much as anywhere.
            EmptyView()
        } else if !backupSettings.enabled {
            // Nothing. Backup being off used to raise a dismissible prompt here
            // with a "Set Up Now" on it, on the reasoning that a status row you
            // have to know to tap is how people end up months later with nothing
            // backed up. It has been taken out deliberately: turning backup on
            // lives in Settings, and a panel that appears over the newest row of
            // someone's library to tell them about a setting is the kind of
            // thing that makes an app feel like it is selling you something.
            //
            // The connection banner above is not the same kind of thing and
            // stays — that one explains why the tiles are gray, which is the app
            // accounting for its own state rather than nagging about a choice.
            EmptyView()
        } else {
            runningBanner(engine)
        }
    }

    /// The status row, once backup is actually on.
    private func runningBanner(_ engine: BackupEngine) -> some View {
        Button { showBackup = true } label: {
            HStack(spacing: 12) {
                Image(systemName: bannerIcon(engine))
                    .font(.title3)
                    .foregroundStyle(bannerTint(engine))

                VStack(alignment: .leading, spacing: 1) {
                    Text(bannerTitle(engine))
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                    if let detail = bannerDetail(engine) {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                // Reachable from the bar itself, not only from inside the hub.
                //
                // The moment somebody wants to force a backlog through is the
                // moment they are looking at this bar and seeing a number that
                // is not moving fast enough — whether the backup is running,
                // paused, or suspended because the NAS was unreachable an hour
                // ago. Making them open Photo Backup first to find it puts two
                // taps between the impulse and the thing.
                if backupSettings.enabled, engine.progress.pending > 0 {
                    Button {
                        showFocusedBackup = true
                    } label: {
                        Text("Focus")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(.tint.opacity(0.18), in: Capsule())
                            .foregroundStyle(.tint)
                    }
                    .buttonStyle(.plain)
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
    }

    /// Off is a status too — hiding the bar when backup is disabled leaves the
    /// question "is my phone backed up?" unanswered, which is the one thing
    /// this bar exists to answer.
    private func bannerTitle(_ engine: BackupEngine) -> String {
        engine.status.title
    }

    private func bannerDetail(_ engine: BackupEngine) -> String? {
        guard backupSettings.enabled else { return "Tap to turn on" }
        guard engine.progress.pending > 0 else { return nil }
        let count = engine.progress.pending
        return "\(count) item\(count == 1 ? "" : "s") left"
    }

    private func bannerIcon(_ engine: BackupEngine) -> String {
        engine.status == .complete ? "checkmark.icloud.fill" : engine.status.icon
    }

    private func bannerTint(_ engine: BackupEngine) -> Color {
        engine.status == .off ? .secondary : engine.status.tint
    }
    #endif

    /// The date that rides at the top of the grid.
    ///
    /// Pinned, so it holds at the top of the viewport while its own photos
    /// scroll under it and then gets pushed off by the next date coming up —
    /// the hand-off in screenshots two through four. Two details make that read
    /// correctly rather than merely happen:
    ///
    /// The breathing room above a date is *inside* the header. It has to be:
    /// spacing between stack children stays behind when a header pins, so a gap
    /// carried by the stack becomes a window onto the photos sliding past.
    ///
    /// And the fill is opaque to the leading edge. A translucent header lets the
    /// row underneath ghost through it, and two dates overlapping mid-hand-off
    /// is the exact thing this layout is supposed to avoid.
    /// The date a group of photographs was taken, and where.
    ///
    /// Between an edge-to-edge grid and the glass at the top, this is the only
    /// piece of the screen that is plain text on the page, so its typography is
    /// carrying the whole thing. Three deliberate choices:
    ///
    /// **Baselines, not centers.** Two sizes on one line aligned by their boxes
    /// sit at visibly different heights, which is what made the date and the
    /// place read as two things that happened to collide rather than one line.
    ///
    /// **A real step in size.** `.headline` beside `.subheadline` is 17 against
    /// 15 — too close to establish which is the heading, so the pair read as
    /// undifferentiated small text and the band around them looked like padding
    /// with nothing in it. `.title3` gives the date somewhere to stand.
    ///
    /// **Weighted spacing.** Three times as much room above as below, so the
    /// header binds to the photographs it belongs to rather than floating
    /// between two days. It was 16 and 8, which is the right idea and not enough
    /// of it to read.
    ///
    /// No background. It had one only because it used to pin, and a pinned
    /// header needs something opaque to hide the row passing beneath it. These
    /// scroll now, so nothing passes beneath — and having none is what lets a
    /// date wash out under the top fade on its way off screen, exactly as the
    /// photographs around it do, instead of riding up as a solid black bar.
    ///
    /// `height` is handed in by the collection grid, which draws its headings
    /// outside this view's body where `@ScaledMetric` can't be relied on to
    /// read the text size — see `gridCell` for the same problem with the
    /// namespace.
    private func header(_ bucket: TimelineBucket, height: CGFloat? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(Self.displayDate(bucket.key))
                .font(.subheadline.weight(.semibold))
            if let place = bucket.place {
                Text("· \(place)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        // Measured off Synology's grid rather than chosen: its heading sits
        // about eleven points below the previous day's last row and ten above
        // its own first, at roughly fifteen points of type. This was `.title3`
        // — twenty points — with twenty-four above, so each day cost about
        // twenty points of vertical space more than it needed and the date
        // competed with the photographs instead of labelling them.
        //
        // The place keeps its own size and stays secondary. Both halves at one
        // size is what the reference does; the grayer place is ours, and it is
        // the part that makes a long county name read as a caption rather than
        // as more heading.
        // Eight, not eleven, because the line box adds about four points of
        // leading above the cap height before any padding applies — so twelve
        // measured as sixteen on screen. Eight lands the visible gap on twelve
        // and the whole day heading on about thirty-four points, which is the
        // reference.
        .padding(.top, 8)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Declared, not discovered — see `headerHeight`. This is the half of
        // "stop the grid lying about how tall it is" that the rows got and the
        // headings did not: a section's rows have always known their own height,
        // and its heading was whatever the type happened to measure.
        #if os(tvOS)
        .frame(height: height ?? headerHeight, alignment: .bottom)
        #else
        .frame(height: height ?? headerHeight)
        #endif
    }

    /// The line that opens each area of a day after its first: where the
    /// photographs below it were taken. The day's heading names the first,
    /// along with the rest.
    ///
    /// Quieter than the heading: a smaller size, secondary, no date. It labels
    /// the photographs under it rather than starting anything new, so it sits
    /// closer to them than to the ones above.
    private func areaHeader(_ name: String, height: CGFloat? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: "mappin")
                .imageScale(.small)
            Text(name)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: height ?? areaHeaderHeight)
        .accessibilityElement(children: .combine)
    }

    #if os(iOS)
    /// Whether the floating bar has slid away on scroll, leaving the top day's
    /// date in its place.
    ///
    /// On every grid now, a shared library's and a shared album's included.
    /// Those kept their bar pinned, because the chevron in it was the only way
    /// out: hiding the navigation bar — which this whole top-edge treatment
    /// depends on — also takes the swipe-from-the-edge that pops a screen
    /// (measured: the same swipe pops a collection's grid, which keeps its
    /// bar, and does nothing here). But a shared album spans months and years,
    /// and pinned, it never showed the date the personal grid shows on
    /// scroll. So the chevron is drawn on its own (`pinnedBack`) and stays,
    /// the date takes the rest of the bar's place beside it, and there's never
    /// a room you can get stuck in.
    private var barHidden: Bool {
        scrollProgress.topBarHidden
    }

    /// Where a pushed grid's date starts: past the pinned chevron.
    private static let pinnedBackWidth: CGFloat = 14 + 38 + 8 - 20

    /// The way back from a pushed grid, where the bar's own chevron sits, but
    /// outside the bar so it doesn't go when the bar does.
    private var pinnedBack: some View {
        Button { dismiss() } label: {
            Image(systemName: "chevron.backward")
                .font(.body.weight(.semibold))
                .frame(width: 38, height: 38)
                .glassCircle(fallback: .regularMaterial)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back")
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    /// The browsing controls, floated over the top of the grid so they can
    /// slide away on scroll without insetting the scroll view (the safe way —
    /// see `ScrollProgress.topBarHidden`). Shown only while browsing; selection
    /// hands the top back to the system bar, so this yields to it then. The grid
    /// runs full height underneath, so what the bar slides off of is more grid.
    @ViewBuilder
    private var floatingTopBar: some View {
        if !selection.isActive {
            TitledBarLayout {
                HStack(spacing: 8) {
                    // Leading, where the system would have put it, and on the same
                    // glass as its neighbours so it reads as part of the bar rather
                    // than as something left over from a navigation bar that isn't
                    // there.
                    // Its place held, so the title stays where it was; the
                    // chevron itself is `pinnedBack`, which doesn't slide.
                    if isPushed {
                        Color.clear
                            .frame(width: 38, height: 38)
                            .accessibilityHidden(true)
                    }

                    // The personal library only, and once, which is the whole point
                    // of it being here.
                    //
                    // Activity is one inbox for the whole account — everything
                    // anyone has added to anything you can see. Repeating its door
                    // on every shared album suggested otherwise: four albums, four
                    // bells, each looking like it might hold that album's news, all
                    // four opening the same list. It belongs on the one screen that
                    // is unambiguously "your library, everything in it", which is
                    // also the screen you land on.
                    if space.kind == .personal {
                        Button { showActivity = true } label: {
                            Image(systemName: (activity?.unreadCount ?? 0) > 0 ? "bell.badge.fill" : "bell")
                                .symbolRenderingMode((activity?.unreadCount ?? 0) > 0 ? .multicolor : .monochrome)
                                .font(.body.weight(.medium))
                                .frame(width: 38, height: 38)
                                .glassCircle(fallback: .regularMaterial)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            (activity?.unreadCount ?? 0) > 0
                                ? "Recent activity, \(activity?.unreadCount ?? 0) new"
                                : "Recent activity"
                        )
                    }
                }

                // Which library this is, by name: "Personal Space" for your
                // own, the library's name for a shared one. It used to be left
                // off, on the argument that a caption was one more thing between
                // you and the photographs — but a shared library and your own
                // look alike from the inside, and without it nothing on screen
                // said which one you were in.
                //
                // On glass, like the buttons either side. The library passes
                // behind this bar, and the first thing it passes behind is the
                // pinned date — two pieces of white text at the same size in the
                // same place read as one broken line, and a surface of its own
                // is what separates them.
                Group {
                    if let spaceSwitcher {
                        spaceSwitcher
                    } else {
                        // "All Photos" while the grid shows every library.
                        Text(gridTitle)
                            .font(.headline)
                            .lineLimit(1)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 38)
                .glassCapsule(interactive: spaceSwitcher != nil, fallback: .regularMaterial)
                .contentShape(Capsule())

                // No magnifier, on a shared album either. Search is the button in
                // the corner of the tab bar, the way Photos has it, and it
                // searches whichever library is on screen — see
                // `RootTabView.spaceOnScreen`.
                HStack(spacing: 8) {
                    // Zoom In / Zoom Out, behind the button beside Add, where
                    // Photos keeps them (View Options, beside Select).
                    if let store {
                        zoomMenu(store) {
                            Image(systemName: "line.3.horizontal.decrease")
                                .font(.body.weight(.medium))
                                .frame(width: 38, height: 38)
                                .glassCircle(fallback: .regularMaterial)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("View Options")
                    }
                    if space.kind == .shared {
                        sharedLibraryActions
                    } else {
                        Button { showPicker = true } label: {
                            Image(systemName: "plus")
                                .font(.body.weight(.medium))
                                .frame(width: 38, height: 38)
                                .glassCircle(fallback: .regularMaterial)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add Photos")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            // No background of its own. `TopEdgeFade` is a separate overlay
            // that stays put when this bar slides away, which is the point —
            // the wash is what keeps the clock readable over the library, so it
            // cannot be something that leaves with the controls. The flat
            // `.bar` fill and the `Divider` that used to be here are precisely
            // what made the library stop dead in a line below the island.
            // Absorb taps across the whole bar so a tap on its empty middle
            // doesn't fall through to a photo behind it — and stop intercepting
            // once it has slid away.
            .contentShape(Rectangle())
            .allowsHitTesting(!barHidden)
            // The slide+fade. Offset alone can't fully clear a bar that begins at
            // the safe-area top, so opacity carries it the rest of the way up.
            .offset(y: barHidden ? -120 : 0)
            .opacity(barHidden ? 0 : 1)
            .animation(.easeOut(duration: 0.26), value: barHidden)
        }
    }

    /// Edit and Add for a shared library, on one piece of glass the way an
    /// album's grid pairs them in its bar.
    ///
    /// Edit is the library's settings — its name, its people, leaving it —
    /// which lived behind an Edit mode on the Albums page. Here they belong to
    /// the library you're looking at.
    private var sharedLibraryActions: some View {
        HStack(spacing: 0) {
            Button { showLibrarySettings = true } label: {
                Text("Edit")
                    .font(.body.weight(.medium))
                    .padding(.leading, 16)
                    .padding(.trailing, 8)
                    .frame(height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button { showPicker = true } label: {
                Image(systemName: "plus")
                    .font(.body.weight(.medium))
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add to \(space.name)")
        }
        .padding(.trailing, 2)
        .glassCapsule(fallback: .regularMaterial)
    }

    /// Adds what the picker sent to the album this grid is, once it's on the
    /// NAS: shared into the album's space, so it turns up here.
    private func addToAlbum(_ albumID: UUID, _ placements: [UUID]) async {
        guard !placements.isEmpty, let client = session.client else { return }
        do {
            _ = try await client.addToAlbum(
                albumID, AlbumAssetsRequest(spaceAssetIDs: placements)
            )
            await store?.refresh()
            await session.albumStore().refresh()
        } catch {
            albumResult = "Couldn't add to \(space.name): \(error.localizedDescription)"
        }
    }
    #endif

    /// Not on a television, which has its two buttons over the grid: see
    /// `tvEndRow`.
    #if !os(tvOS)
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        // Top left, mirroring where Photos and Synology both put activity.
        // `.topBarLeading` doesn't exist on macOS; `.navigation` is the
        // equivalent leading slot there.
        // Selecting strips the bar back to a way out and a count, and nothing
        // else — the count moves into the title, where there is room for it.
        //
        // Everything else up here belongs to *browsing*: activity, search, and
        // adding photos are all things you do to a library, not to a selection.
        // Leaving them alongside the count left six controls fighting over one
        // bar, with both the count and the space name truncated to make room
        // for buttons that did nothing useful in that moment.
        #if !os(tvOS)
        if selection.isActive {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    selection.clear()
                } label: {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel("Done selecting")
            }
        }
        #endif
        #if os(macOS)
        // Zoom In / Zoom Out, behind one button, as Photos keeps them in View
        // Options. Every grid, and up while a photo is picked: a click picks
        // one on a Mac, so hiding it then would make the bar jump.
        if let store {
            ToolbarItem(placement: .primaryAction) {
                zoomMenu(store) {
                    Label("View Options", systemImage: "line.3.horizontal.decrease.circle")
                }
                .help("Zoom in or out")
            }
        }
        // Edit beside Add, for a shared library or a shared album, the way the
        // phone pairs them in its bar and an album's grid pairs them here: its
        // name, its people, leaving it. Up while a photo is picked too — it is
        // about the library, not the selection, and a click picks a photo on a
        // Mac, so hiding it then would make the bar jump with every click.
        if space.kind == .shared {
            ToolbarItem(placement: .primaryAction) {
                Button("Edit") { showLibrarySettings = true }
                    .help(albumID == nil
                          ? "Name, people, and leaving \(space.name)"
                          : "Name, who it's shared with, and deleting or leaving it")
            }
        }
        // Adding from a Mac is choosing files, not backing up a library. The
        // drop target on the grid does the same job for people who drag; this
        // is the same action where a Mac keeps its actions.
        if !selection.isActive {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showFileImporter = true
                } label: {
                    Label("Add Photos", systemImage: "plus")
                }
                .keyboardShortcut("i", modifiers: .command)
            }
        }
        // Only while there is something to report. A permanently parked
        // progress ring is furniture; one that appears when an upload starts is
        // information.
        if macUploads.pending > 0 || macUploads.completed > 0 || macUploads.failed > 0 {
            ToolbarItem(placement: .primaryAction) {
                MacUploadStatusButton(
                    uploads: macUploads, isPresented: $showUploadQueue,
                    tryAgain: {
                        if let client = session.client { macUploads.tryAgain(client: client) }
                    }
                )
            }
        }
        // No Select button. Pressing and holding a photo starts a selection
        // that already holds it, which is both fewer steps and the same gesture
        // the phone uses. A button that only put you *into* a mode, leaving you
        // to then go and pick something, was the longer road to the same place.
        //
        // Your library or every library, where Years / Months / All Photos
        // used to be, as Photos puts its Personal / Shared / Both. Those three
        // went unused; zooming moved to the View Options menu beside them.
        // Only on your own library's grid, and only once the NAS has said it
        // serves All.
        //
        // Up while selecting too, as the zoom control was: the bar jumped every
        // time a selection began, and the choice keeps what's picked anyway.
        if offersScopeSwitch {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $chosenScope) {
                    ForEach(LibraryScope.allCases) { scope in
                        Text(scope.label).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
                .help("Show your own library, or every library you're in")
            }
        }
        #endif

        // Takes the title's slot, and only while browsing.
        if !isSelecting, let spaceSwitcher {
            ToolbarItem(placement: .principal) { spaceSwitcher }
        }

        // The browsing controls, and only while browsing. See the note above.
        if !isSelecting {
            // Personal library only — see the note in `floatingTopBar`. One
            // account-wide inbox deserves one door, not one per album.
            if space.kind == .personal {
                ToolbarItem(placement: Self.leadingPlacement) {
                    Button {
                        showActivity = true
                    } label: {
                        Image(systemName: (activity?.unreadCount ?? 0) > 0
                              ? "bell.badge.fill" : "bell")
                            .symbolRenderingMode((activity?.unreadCount ?? 0) > 0 ? .multicolor : .monochrome)
                    }
                    .accessibilityLabel(
                        (activity?.unreadCount ?? 0) > 0
                            ? "Recent activity, \(activity?.unreadCount ?? 0) new"
                            : "Recent activity"
                    )
                }
            }

            #if os(iOS)
            // No search here either — see the note in `floatingTopBar`.
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showPicker = true
                } label: {
                    Label(
                        space.kind == .shared ? "Add to \(space.name)" : "Add Photos",
                        systemImage: "plus"
                    )
                }
            }
            #endif
        }
    }
    #endif

    /// Whether a selection is open.
    ///
    /// `selection` itself only exists off tvOS — there is no multi-select with a
    /// remote — so anything outside a `#if` has to ask through here. The toolbar
    /// referred to it directly and compiled fine on iOS while breaking the tvOS
    /// build, which is the failure mode this exists to remove.
    private var isSelecting: Bool {
        #if os(tvOS) || os(macOS)
        // macOS has no selection *mode* — see the bottom-bar note. Reporting
        // false keeps the toolbar and the space name where they were.
        return false
        #else
        return selection.isActive
        #endif
    }

    /// Where you are, or what you've picked — never both at once.
    private var selectionTitle: String {
        #if os(tvOS) || os(macOS)
        return gridTitle
        #else
        guard selection.isActive else { return gridTitle }
        return selection.count == 1 ? "1 item selected" : "\(selection.count) items selected"
        #endif
    }

    static var leadingPlacement: ToolbarItemPlacement {
        #if os(macOS)
        return .navigation
        #else
        return .topBarLeading
        #endif
    }

    /// `2026-07-18` → `Jul 18`, `2026-07` → `July 2026`, `2026` → `2026`.
    ///
    /// The formatters are kept rather than made per call. This runs for every
    /// heading that scrolls into view, and a `DateFormatter` is one of the more
    /// expensive things Foundation will build for you — two per heading was
    /// work in the middle of a fling that bought nothing.
    /// Remembered per key: a day's heading is formatted every time its row is
    /// built, and parsing then formatting a date measured as most of the cost
    /// of a heading in a fast scroll. Keyed by the reader's language as well,
    /// which can change underneath a running app.
    static func displayDate(_ key: String) -> String {
        let cacheKey = "\(Locale.autoupdatingCurrent.identifier)|\(key)" as NSString
        if let cached = displayDates.object(forKey: cacheKey) { return cached as String }
        let formatted = formatDisplayDate(key)
        displayDates.setObject(formatted as NSString, forKey: cacheKey)
        return formatted
    }

    private nonisolated(unsafe) static let displayDates = NSCache<NSString, NSString>()

    private static func formatDisplayDate(_ key: String) -> String {
        let parser: DateFormatter
        let display: DateFormatter
        switch key.count {
        case 4:
            return key
        case 7:
            parser = monthKeyParser
            display = monthDisplay
        default:
            parser = dayKeyParser
            display = dayDisplay
        }
        guard let date = parser.date(from: key) else { return key }
        return display.string(from: date)
    }

    private static func keyParser(_ format: String) -> DateFormatter {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(identifier: "UTC")
        parser.dateFormat = format
        return parser
    }

    private static func keyDisplay(_ format: String) -> DateFormatter {
        let display = DateFormatter()
        // The reader's language, followed as it changes — see `keyFormatter`.
        display.locale = .autoupdatingCurrent
        display.timeZone = TimeZone(identifier: "UTC")
        display.dateFormat = format
        return display
    }

    private static let monthKeyParser = keyParser("yyyy-MM")
    private static let dayKeyParser = keyParser("yyyy-MM-dd")
    private static let monthDisplay = keyDisplay("MMMM yyyy")
    private static let dayDisplay = keyDisplay("MMM d")
}

#if os(tvOS)
private struct TVDayKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// The section a photo in the television's grid belongs to.
    fileprivate var tvDay: String? {
        get { self[TVDayKey.self] }
        set { self[TVDayKey.self] = newValue }
    }
}

/// Says which day the remote is on, from inside the photo that has it.
private struct TVReportsDay: View {
    let position: TVTimelinePosition
    @Environment(\.isFocused) private var isFocused
    @Environment(\.tvDay) private var day

    var body: some View {
        Color.clear.onChange(of: isFocused, initial: true) { _, focused in
            if focused, let day { position.day = day }
        }
    }
}

/// Marks the one photo `tvOnNewest` or `tvOnTarget` is about.
private struct TakesRemote: ViewModifier {
    let focus: FocusState<Bool>.Binding
    let isTaker: Bool

    func body(content: Content) -> some View {
        if isTaker {
            content.focused(focus)
        } else {
            content
        }
    }
}
#endif

#if os(macOS)
/// Trims the grid at the top edge and lets it run off the bottom.
///
/// The grid used to be `.clipped()`, which trims all four. The top edge is the
/// one that had to be trimmed — a row drawn above the frame sits under the
/// status bar in plain sight above the pinned date — but the bottom edge came
/// along with it, and that is what stopped the library dead at the tab bar.
/// Photos ended behind a bar with nothing passing under it, so the glass down
/// there had nothing to be glass over and read as a solid slab.
///
/// The overhang has to clear the zoom bar, the tab bar and the home indicator
/// stacked together, and there is nothing below the screen for the surplus to
/// spill onto, so it is set generously rather than measured.
///
/// iPhone and iPad no longer use this. There the row above the frame is wanted
/// — it is the library reaching the top of the display — and `TopEdgeFade`
/// covers that strip rather than a clip removing it. Nor does a television,
/// where photographs run off the top of the screen. The Mac has no such fade,
/// and doesn't want them over its window's toolbar.
private struct TopEdgeClip: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: rect.minX, y: rect.minY,
            width: rect.width, height: rect.height + 320
        ))
    }
}
#endif

#if os(iOS)
/// The floating bar's arrangement: buttons at either end and the title
/// between, centered on the bar, the way a navigation bar places its title.
///
/// Spacers either side of the title centered it between the buttons rather
/// than on the screen, and the two ends aren't the same width — a shared
/// library has one button on the left and Edit and Add on the right — so its
/// name sat off to one side. A name too long to center without running into
/// a button is centered in the room between them instead, and truncated there
/// if it must be.
///
/// Expects three subviews: what goes on the left, the title, and what goes on
/// the right.
private struct TitledBarLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let natural = sizes.reduce(0) { $0 + $1.width }
            + spacing * CGFloat(max(subviews.count - 1, 0))
        return CGSize(
            width: proposal.width ?? natural,
            height: sizes.map(\.height).max() ?? 0
        )
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        guard subviews.count == 3 else {
            // Never the case; laid out in a row rather than not at all.
            var x = bounds.minX
            for subview in subviews {
                let size = subview.sizeThatFits(.unspecified)
                subview.place(
                    at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: .unspecified
                )
                x += size.width + spacing
            }
            return
        }
        let (leading, title, trailing) = (subviews[0], subviews[1], subviews[2])
        let leadingWidth = leading.sizeThatFits(.unspecified).width
        let trailingWidth = trailing.sizeThatFits(.unspecified).width
        leading.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified
        )
        trailing.place(
            at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified
        )

        let left = bounds.minX + leadingWidth + (leadingWidth > 0 ? spacing : 0)
        let right = bounds.maxX - trailingWidth - (trailingWidth > 0 ? spacing : 0)
        let wanted = title.sizeThatFits(.unspecified).width
        let centeredRoom = 2 * min(bounds.midX - left, right - bounds.midX)
        if wanted <= centeredRoom {
            title.place(
                at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                proposal: ProposedViewSize(width: wanted, height: nil)
            )
        } else {
            title.place(
                at: CGPoint(x: (left + right) / 2, y: bounds.midY), anchor: .center,
                proposal: ProposedViewSize(width: max(right - left, 0), height: nil)
            )
        }
    }
}

/// The fade Photos runs across the top of the library.
///
/// Blur rather than a tint: a flat color over a photograph reads as a panel
/// laid on top of it, and what is being imitated here is the library carrying on
/// underneath.
///
/// It reaches full strength at the very top rather than easing in from nothing,
/// because the clock and the battery have to stay readable over a bright photo,
/// and it is a material rather than a color so they stay readable over a dark
/// one too.
///
/// Where full strength has to reach is not negotiable: the controls sit on it,
/// and it must still be solid at the bottom of them. So the mask holds flat to
/// there and spends its whole falloff below, on grid — `hold`, computed from the
/// inset it is handed, is that point.
///
/// **This is the app's own fade and not the system's, deliberately.** iOS 26
/// draws exactly this — a true progressive blur with no tint — for
/// `scrollEdgeEffectStyle(.soft, for: .top)`, and it was tried here. It renders
/// nothing: the effect attaches to a *bar*, and this screen hides the navigation
/// bar so the browsing controls can be a floating overlay that slides away on
/// scroll. Verified by removing this view on 26 and finding the photographs
/// sharp and unwashed right up to the clock. Do not re-add it expecting it to
/// take over; it will look correct in the source and do nothing on screen.
/// Reports a view's height back into state, including when it falls to zero.
///
/// Measured on a container rather than on the bar itself: when nothing is
/// selected the bar is not there at all, and a reader attached to a view that
/// doesn't exist never gets the chance to say it's gone — the grid would keep
/// its inset for a bar nobody can see.
private struct HeightReader: View {
    @Binding var height: CGFloat

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { height = proxy.size.height }
                .onChange(of: proxy.size.height) { _, next in height = next }
        }
    }
}

/// The date that takes the floating bar's place once it has slid away — the
/// day whose photographs are passing under the top edge.
///
/// The bar leaves by sliding up and fading; this arrives in the same beat by
/// rising a few points out of a slight blur, so the corner hands over from one
/// to the other instead of going empty in between. A day turning over while it
/// is up rolls its digits rather than swapping the whole line.
private struct TopDayLabel: View {
    let progress: ScrollProgress
    let shown: Bool

    var body: some View {
        let title = progress.topDay.flatMap(Self.title(forKey:))
        Text(title ?? " ")
            .font(.title2.weight(.bold))
            .foregroundStyle(.primary)
            .shadow(color: .black.opacity(0.25), radius: 6, y: 1)
            .lineLimit(1)
            .contentTransition(.numericText())
            .animation(.smooth(duration: 0.3), value: title)
            .padding(.horizontal, 20)
            .frame(height: TopEdgeFade.barHeight)
            .opacity(shown && title != nil ? 1 : 0)
            .blur(radius: shown ? 0 : 4)
            .offset(y: shown ? 0 : 10)
            .animation(.smooth(duration: 0.32), value: shown)
            .allowsHitTesting(false)
            .accessibilityHidden(!shown)
            .accessibilityAddTraits(.isHeader)
    }

    /// "Nov 13, 2026", "November 2026" or "2026", by the key's own shape.
    /// Formatters kept: this runs each time a day crosses the top edge.
    static func title(forKey key: String) -> String? {
        switch key.count {
        case 10:
            return dayParser.date(from: key).map { dayFormat.string(from: $0) }
        case 7:
            return monthParser.date(from: key).map { monthFormat.string(from: $0) }
        case 4:
            return key
        default:
            return nil
        }
    }

    private static func parser(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter
    }

    private static func display(_ template: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter
    }

    private static let dayParser = parser("yyyy-MM-dd")
    private static let monthParser = parser("yyyy-MM")
    private static let dayFormat = display("MMMdyyyy")
    private static let monthFormat = display("MMMMyyyy")
}

private struct TopEdgeFade: View {
    /// 38pt button + 8pt above and below, from `floatingTopBar`. Also what the
    /// grid holds clear at the top of its content, so the pinned date comes to
    /// rest below the bar instead of inside it.
    static let barHeight: CGFloat = 54

    /// Long enough to read as a fade rather than an edge, and no longer: past
    /// this it stops looking like an edge treatment and starts looking like a
    /// panel.
    private static let taper: CGFloat = 26
    /// Full strength fills whatever is left.
    ///
    /// The two together come to exactly `barHeight`, so the wash finishes on the
    /// same line where the grid's content begins — and that is a constraint, not
    /// a coincidence. Whatever sits at that line is opaque: either the first row
    /// of photographs or, when a date is pinned there, its own background. A
    /// fade that runs past it has its tail painted over, which stops the ramp
    /// dead partway down and draws the hard line across the screen that it was
    /// supposed to prevent. It was 40 + 26 against a 54pt margin, so the last
    /// 12pt of gradient was being covered by the pinned date's black.
    private static let crown: CGFloat = barHeight - taper

    /// The status bar's own height, handed in rather than sensed. The grid gives
    /// the safe area up at the root so photographs can reach the top of the
    /// display, and a given-up inset reads as zero everywhere below it.
    let topInset: CGFloat

    var body: some View {
        // One sheet, and Liquid Glass where there is Liquid Glass to be had.
        //
        // It was two materials stacked, on the theory that a material samples
        // what is behind it, so the upper sheet re-blurs the lower one's output
        // and the blur genuinely *weakens* where only one is left, rather than
        // merely going transparent. That is true, and it was the wrong trade. A
        // material in dark mode does not only blur — it darkens — and two of
        // them compound the darkening as surely as the blur, which is how the
        // top of the library ended up a gray slab you could not read a
        // photograph through. Apple's is a blur with almost no tint at all: on
        // theirs you can still make out the turf, the netting, the map.
        //
        // Glass is the closer instrument on 26 — it is built to be seen
        // through, where a material is built to obscure. Below 26 a single
        // `.ultraThinMaterial` is the lightest thing available, and one sheet of
        // it is a great deal lighter than the two it replaces.
        //
        // Still one view and not two stacked end to end: a material's blur
        // kernel is clamped at its own bounds, so adjacent sheets cannot blend
        // and leave a ruler-straight seam across the screen no matter how
        // exactly their alphas match at the join.
        let total = topInset + Self.crown + Self.taper
        let hold = (topInset + Self.crown) / max(total, 1)

        Color.clear
            .frame(height: total)
            .glassBackground(
                in: Rectangle(),
                // Nothing here is pressed; `interactive` is a touch affordance
                // and this is scenery.
                interactive: false,
                fallback: .ultraThinMaterial
            )
            .mask { Self.falloff(holdingTo: hold) }
            // Decoration. The bar in front does its own hit testing, and a tap
            // on the strip beside it belongs to the grid underneath.
            .allowsHitTesting(false)
    }

    /// An eased ramp rather than a straight one. A linear fade holds too much
    /// weight through its middle and then stops, which is the banding you see
    /// across a cheap scrim; easing it off at both ends leaves no edge to find.
    private static func falloff(holdingTo hold: CGFloat) -> LinearGradient {
        let span = max(1 - hold, 0.0001)
        return LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: hold),
                .init(color: .black.opacity(0.94), location: hold + span * 0.25),
                .init(color: .black.opacity(0.72), location: hold + span * 0.5),
                .init(color: .black.opacity(0.34), location: hold + span * 0.75),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}
#endif


#if os(macOS)
/// The Mac grid's window furniture, as a modifier rather than more lines of
/// `body`. See `TimelineView.macChrome`.
private struct MacTimelineChrome: ViewModifier {
    @Binding var openItem: OpenedPhoto?
    @Binding var showFileImporter: Bool
    @Binding var isDropTargeted: Bool
    let space: SpaceDTO
    /// The album shared with people this grid is. See `TimelineView.albumID`.
    let albumID: UUID?
    @Bindable var session: AppSession
    let uploads: MacUploads
    /// The library each photo is in. See `TimelineView.library(of:)`.
    let libraryOf: (TimelineItem) -> SpaceDTO
    /// See `TimelineView.daysThroughNextVideo`.
    let followingDays: (TimelineItem) async -> [TimelineItem]
    /// The viewer closed on this photo. See `TimelineView.macReturn`.
    let onReturn: (TimelineItem) -> Void
    /// The photo the open viewer is showing.
    @State private var showing: TimelineItem?

    func body(content: Content) -> some View {
        content
            .navigationDestination(item: $openItem) { opened in
                AssetDetailView(
                    item: opened.item, space: libraryOf(opened.item), session: session,
                    dayItems: opened.dayItems, pageItems: opened.pageItems,
                    showsInfoInitially: opened.showsInfo,
                    onFocus: { showing = $0 }
                )
                // Each photo in its own library as the viewer pages through.
                .spaces(libraryOf)
                .continuing(followingDays)
            }
            .onChange(of: openItem) { old, new in
                if let new {
                    showing = new.item
                } else if let shown = showing ?? old?.item {
                    showing = nil
                    onReturn(shown)
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: MacUploads.acceptedTypes,
                allowsMultipleSelection: true
            ) { result in
                guard case .success(let urls) = result else { return }
                upload(urls)
            }
            // Dropping onto the library is the gesture a Mac user reaches for
            // first, and it is the same action as the toolbar button — same
            // queue, same code path, so the two cannot behave differently.
            .dropDestination(for: URL.self) { urls, _ in
                upload(urls)
            } isTargeted: { isDropTargeted = $0 }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.tint, lineWidth: 3)
                        .padding(6)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: isDropTargeted)
    }

    /// Sends files to this library — or, for an album shared with people, to
    /// your own library and then into the album, the way adding to an album
    /// always works. Sent straight to the album's space they'd show in its
    /// grid and not be in the album.
    @discardableResult
    private func upload(_ urls: [URL]) -> Bool {
        guard let client = session.client else { return false }
        if let albumID {
            guard let personal = session.personalSpace else { return false }
            uploads.add(urls, to: personal.id, joining: albumID, client: client)
        } else {
            uploads.add(urls, to: space.id, client: client)
        }
        return true
    }
}
#endif

#if !os(tvOS)
/// Settings for a shared library or album, opened from the iPhone bar or Mac toolbar.
private struct SharedSettingsPresentation: ViewModifier {
    @Bindable var session: AppSession
    let space: SpaceDTO
    /// The album the grid is, if it's one. See `TimelineView.albumID`.
    let albumID: UUID?
    @Binding var isPresented: Bool
    let leave: DismissHandle
    /// Asks for the grid's photos again.
    let reload: () async -> Void
    /// Set by an album's settings when they delete it or leave it.
    @State private var albumGone = false

    func body(content: Content) -> some View {
        if space.kind == .shared {
            content
                .background { DismissCatcher(handle: leave) }
                .sheet(isPresented: $isPresented, onDismiss: closed) { settings }
        } else {
            content
        }
    }

    @ViewBuilder
    private var settings: some View {
        if let albumID {
            let store = session.albumStore()
            if let album = store.albums.first(where: { $0.id == albumID }) {
                AlbumSettingsSheet(
                    session: session, album: album, store: store, library: nil,
                    onDeleted: { albumGone = true }
                ) { isPresented = false }
            } else {
                NavigationStack {
                    ContentUnavailableView {
                        Label("Album Unavailable", systemImage: "person.2.slash")
                    } description: {
                        Text("This isn't shared with you anymore.")
                    }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { isPresented = false }
                        }
                    }
                }
            }
        } else {
            LibrarySettingsSheet(session: session, space: space) { isPresented = false }
        }
    }

    /// A new name reaches the title and the Albums page; leaving takes you
    /// back out, rather than leaving you in a library or album that is no
    /// longer yours to look at.
    ///
    /// An album made personal again — shared with nobody — stays on screen:
    /// the screen showing it opens it as an album from then on. See
    /// `SharedAlbumRoute.target`.
    private func closed() {
        if albumID != nil {
            if albumGone {
                albumGone = false
                leave.dismiss()
                return
            }
            Task {
                await session.albumStore().refresh()
                await reload()
            }
            return
        }
        let spaceID = space.id
        Task {
            await session.refreshSpaces()
            if !session.spaces.contains(where: { $0.id == spaceID }) {
                leave.dismiss()
                return
            }
            await session.albumStore().refresh()
        }
    }
}
#endif

/// Which tiles in a grid carry the family's two-people badge. See
/// `PhotoCell.familyBadge`.
struct FamilyBadges: Hashable {
    /// Your library, whose photos carry none. Nil: no tile does.
    var own: UUID?

    static let none = FamilyBadges(own: nil)

    func marks(_ item: TimelineItem) -> Bool {
        guard let own else { return false }
        return item.spaceID != own
    }
}

#if os(iOS)
/// What the iPhone grid's tiles are drawn from that isn't in their own
/// entries: a change to either redraws them. See
/// `TimelineCollection.cellContext`.
private struct CellContext: Hashable {
    var review: ObjectIdentifier?
    var badges: FamilyBadges
}
#endif
