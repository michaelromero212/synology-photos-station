import SwiftUI

#if os(iOS)
/// Where the bar sits and how much room it needs, for everything that has to
/// keep clear of it.
///
/// Measured off Photos on the same phone rather than chosen. Every number came
/// from counting pixels in a screenshot on a 402-point screen, which is worth
/// saying because several of them are not the round numbers anyone would have
/// guessed: the pill and the circle are both sixty-two points tall, and the bar
/// clears the leading edge, the trailing edge and the bottom of the screen by
/// twenty-one points each — *inside* the thirty-four point safe area, over the
/// home indicator's margin, which is exactly where Photos puts it.
///
/// Out here rather than nested in the bar because the bar is generic, and a
/// generic type cannot hold stored statics.
enum FloatingTabBarMetrics {
    /// Pill and circle: the same height, so they read as one row.
    static let height: CGFloat = 62
    /// Glass between the pill's edge and an item's box.
    static let pillPadding: CGFloat = 4
    /// One item at full size. It gives way on a narrower screen — see the note
    /// on `FloatingTabBar.body`.
    static let itemWidth: CGFloat = 91
    /// Between the pill and the circle.
    static let gap: CGFloat = 17
    static let sideInset: CGFloat = 21
    /// From the bottom of the *screen*, not of the safe area.
    static let bottomInset: CGFloat = 21
    /// Both glyphs, the tabs' and the magnifier's.
    static let glyph: CGFloat = 22
    /// Tall enough for the tallest symbol in the bar, so that a short one — the
    /// ellipsis — does not pull its own label up level with the icons beside it.
    static let glyphBox: CGFloat = 26
    static let label: CGFloat = 10

    /// From the bottom of the screen to where a screen's content should stop:
    /// over the bar, with a row's worth of air above it.
    static let clearance = bottomInset + height + 8

    /// What a screen has to add to the safe area it already has.
    ///
    /// The bottom safe area is the home indicator's margin, which the content is
    /// already being kept out of; the bar needs the rest. Asked of the window
    /// rather than of a `GeometryReader` for the reason `WindowMetrics` gives at
    /// length — a reader answers about its own region, and answers zero during
    /// the first layout pass on real hardware.
    @MainActor static var contentInset: CGFloat {
        max(0, clearance - WindowMetrics.bottomInset)
    }
}

/// What is on screen that the bar has to get out of the way of.
///
/// Three things put a bar of their own along the bottom of the screen.
/// Selecting in a grid does (Share, Add to Album, Delete), and so does the
/// photo viewer, with Share, Favorite, Info and Delete. So does the review a
/// share lands you in ("2 items shared here", the arrows, Done). Drawn in the
/// same strip as this one, any of them was illegible. The viewer's buttons
/// couldn't be pressed at all, and the review sat behind this bar with only its
/// two ends showing. Two bars competing for one strip is not a stacking problem
/// to be spaced out of. Only one of them is the answer to "what do I do now",
/// and while you are choosing photographs, looking at one or checking what just
/// arrived, it is not this one.
///
/// A singleton because the ends are far apart and cannot be wired together
/// directly: the selection lives in a `TimelineView`'s `@State`, the viewer is
/// pushed inside a tab's navigation stack, and the bar is an overlay on the
/// `TabView` well above both — with a tab and a navigation stack in between,
/// neither of which carries a preference up reliably.
@Observable
@MainActor
final class GridChrome {
    static let shared = GridChrome()

    /// The screens whose own bar has the bottom of the screen, each by a token
    /// of its own.
    ///
    /// A set for the same reason `openViewers` is one. This was a single flag,
    /// which every screen wrote on appearing and cleared on leaving, so the
    /// last screen to report won. Following a share is exactly when two screens
    /// report at once, the grid you leave and the album you arrive in, and the
    /// album's claim for its review would have depended on the order they ran.
    private(set) var bottomBars: Set<UUID> = []

    func set(_ token: UUID, claimsBottom: Bool) {
        // Only on a change. Every write to an observed property redraws the bar,
        // and screens report on every appearance.
        guard bottomBars.contains(token) != claimsBottom else { return }
        if claimsBottom {
            bottomBars.insert(token)
        } else {
            bottomBars.remove(token)
        }
    }

    /// The photo viewers on screen, each by a token of its own.
    ///
    /// A set rather than a flag, so that one viewer leaving can never bring the
    /// bar back over another still open — the search sheet can hold a viewer of
    /// its own — and a viewer that reports twice counts once.
    private(set) var openViewers: Set<UUID> = []

    func viewerOpened(_ token: UUID) { openViewers.insert(token) }
    func viewerClosed(_ token: UUID) { openViewers.remove(token) }

    /// Whether the bar should be out of the way.
    var hidesTabBar: Bool { !bottomBars.isEmpty || !openViewers.isEmpty }

    /// Whether the bar is open on the Photos tab, rather than folded.
    ///
    /// As Photos does it (his call, 2026-12-17): at the bottom of your
    /// library, on its newest photos — where the grid opens — the whole bar
    /// shows. Swipe up into the library and it folds to the tab's own circle,
    /// Personal | All, and search, and stays folded anywhere above the bottom;
    /// back at the bottom it opens again by itself. A tap on the circle opens
    /// it anywhere (`openTabBar`) until you scroll on or change tabs. A
    /// selection's own bar replaces it either way (`hidesTabBar`). Elsewhere
    /// the bar never folds, whatever this says. See `FloatingTabBar.foldable`.
    ///
    /// Here, beside `hidesTabBar`, for the same reason that is: the grid that
    /// scrolls and the bar that folds are far apart. Written only on a change,
    /// from a tap or a scroll — never from a view's body — and read only by
    /// the bar.
    var tabBarOpen: Bool { libraryAtNewest || openedByTap }

    /// Whether your library's grid is resting on its newest photos, as its
    /// `ScrollProgress` last reported. True until it says otherwise: the grid
    /// opens there.
    private(set) var libraryAtNewest = true

    /// Whether a tap on the folded circle opened the bar.
    private(set) var openedByTap = false

    func noteLibraryAtNewest(_ atNewest: Bool) {
        if libraryAtNewest != atNewest { libraryAtNewest = atNewest }
    }

    func openTabBar() {
        if !openedByTap { openedByTap = true }
    }

    /// Puts away what a tap opened: a scroll does, and so does changing tabs.
    /// At the bottom of the library the bar stays open regardless.
    func foldTabBar() {
        if openedByTap { openedByTap = false }
    }
}

/// The bar moved out of the way while `GridChrome` says it should be, and back.
///
/// Moved off the bottom of the screen and faded, not taken out. Taken out, the
/// bar was built again each time it came back, glass and all — forty to fifty
/// milliseconds of the main thread, measured, and it came back in the very
/// frame a photo set off home to the grid. That was a stall at the start of
/// every close. A bar that's kept only has to move.
///
/// A modifier of its own so that only this reads `hidesTabBar`: read in the
/// root's body, every change rebuilt the root as well.
///
/// The animation is on the bar alone. It sat on the whole tab container once,
/// and an `.animation(_:value:)` animates everything beneath it that changes
/// in the same moment as its value — the lesson `RootView` records about the
/// sign-in fade. A photo opening hides the bar in the very frame its zoom out
/// of the grid begins, and the zoom was taken over by this quarter-second
/// ease.
struct TabBarStepsAside: ViewModifier {
    /// Far enough down to clear the screen, shadow and all.
    private static let drop = FloatingTabBarMetrics.height + FloatingTabBarMetrics.bottomInset + 16

    func body(content: Content) -> some View {
        let hides = GridChrome.shared.hidesTabBar
        content
            .offset(y: hides ? Self.drop : 0)
            .opacity(hides ? 0 : 1)
            .allowsHitTesting(!hides)
            .accessibilityHidden(hides)
            .animation(.easeInOut(duration: 0.22), value: hides)
    }
}

/// The bar along the bottom: three places in a pill, and search on its own.
///
/// Drawn here rather than by the system, which is a decision worth the cost of
/// explaining. A tab declared with `role: .search` is supposed to be pulled out
/// of the bar and drawn as a separate circle, and on a simulator running iOS 26
/// built with Xcode 27 it is. On his iPhone, same source, same OS family, the
/// same declaration renders as a fourth item inside the pill — almost certainly
/// because iOS gives an app the tab bar appearance of the SDK its binary was
/// linked against, and a rebuild is not something a photo library should depend
/// on to look right.
///
/// Hand-rolling it removes that dependency entirely: the bar is the same
/// wherever it runs, and it is something that can be checked on a simulator and
/// trusted on a phone. It also fixes a shape the system would not give us — with
/// the search tab removed, the system centers a three-item pill and leaves about
/// sixty-nine points beside it, which a sixty-two point circle cannot sit in
/// without touching. Leading-aligned, the pill and the circle both have room.
///
/// The cost is real and worth naming: no system search-field transformation on
/// 26, and no tab-bar minimize behavior. Neither was happening on his device
/// anyway, and the minimize behavior is one this app already turns off — it
/// resizes the scroll view's safe area on every toggle and feeds a layout storm.
/// See `ScrollProgress`.
///
/// On the Photos tab it folds, as Photos' own bar does on iOS 26: the tab's
/// circle, Personal | All between, and search. See `foldable`.
struct FloatingTabBar<Tab: Hashable>: View {
    struct Item: Identifiable {
        let tab: Tab
        let title: String
        let symbol: String
        var id: Tab { tab }
    }

    let items: [Item]
    @Binding var selection: Tab
    let onSearch: () -> Void
    /// A tap on the tab already showing — the Photos tab's "take me back to
    /// the newest".
    var onReselect: (Tab) -> Void = { _ in }
    /// Whether the bar folds here, once you're into the library and away from
    /// its newest photos: the current tab's circle, Personal | All, search
    /// (`GridChrome.tabBarOpen` says when). The Photos tab's library, on a
    /// NAS that serves All; false
    /// everywhere else, where the bar is what it always was. Open or folded,
    /// it's the same height in the same place, so nothing under it moves —
    /// `FloatingTabBarMetrics.contentInset` is one number for both.
    var foldable = false

    @Namespace private var morph
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private typealias Metrics = FloatingTabBarMetrics

    var body: some View {
        // Read here, in the bar's own body, so that only the bar redraws when
        // it opens or folds. See `TabBarStepsAside` for what reading it higher
        // up cost.
        let folded = foldable && !GridChrome.shared.tabBarOpen
        // One container, so the pill and the circle are one piece of glass
        // changing shape rather than two swapping places. The spacing is less
        // than the gap, so the pieces don't run together at rest.
        GlassGroup(spacing: Metrics.gap / 2) {
            // Sized by the stack rather than by a `Spacer`, so the arithmetic
            // is decided rather than discovered. The circle is rigid and the
            // pill is not, so the circle is served first and the pill is
            // handed whatever is left up to its full width: on a 402-point
            // screen that is exactly its full width, and on a 375-point one the
            // three items quietly give up nine points each rather than
            // shouldering the search button off the end of the screen.
            //
            // Folded takes the same width, the switch giving up what the tab's
            // circle and a gap take, so search stays exactly where it was.
            HStack(spacing: Metrics.gap) {
                if folded, let current = items.first(where: { $0.tab == selection }) {
                    foldedTab(current)
                        .transition(pieceTransition)
                    LibraryScopeSwitch(morph: morphSpace)
                        .frame(maxWidth: fullPillWidth - Metrics.height - Metrics.gap)
                        .transition(pieceTransition)
                } else {
                    pill.frame(maxWidth: fullPillWidth)
                        .transition(pieceTransition)
                }
                search
            }
        }
        .padding(.horizontal, Metrics.sideInset)
        // Measured from the bottom of the display, where Photos measures from,
        // which on a phone with a home indicator is *below* where an overlay is
        // put by default — hence a negative number on those phones and a
        // positive one on the phones without an indicator. `ignoresSafeArea`
        // was the obvious move and does nothing here: by the time an overlay's
        // content is laid out the inset has already been applied to it, and
        // declining it after the fact declines nothing.
        //
        // This moves the *bar*. What keeps photographs from coming to rest
        // underneath it is `Metrics.contentInset`, applied once per screen.
        .padding(.bottom, Metrics.bottomInset - WindowMetrics.bottomInset)
        // On the bar alone, as `TabBarStepsAside` keeps its own: whatever
        // folds it — a tap, a scroll, a change of tab — it folds the same way.
        .animation(foldAnimation, value: folded)
    }

    /// The pill's glass and the folded circle's are one piece under one
    /// name, which is what lets the one become the other.
    private static var tabsGlass: String { "tabs" }

    private var fullPillWidth: CGFloat {
        CGFloat(items.count) * Metrics.itemWidth + Metrics.pillPadding * 2
    }

    /// The glass morph's names, or none with Reduce Motion, which gets a plain
    /// cross-fade instead of shapes stretching into each other.
    private var morphSpace: Namespace.ID? {
        reduceMotion ? nil : morph
    }

    /// A short spring, as Photos' own bar moves; with Reduce Motion, a fade.
    private var foldAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.35, bounce: 0.15)
    }

    /// How a piece comes and goes. On 26 the glass itself morphs, so what's
    /// on it only has to fade. Before 26 there's no morph, so the piece grows
    /// out of the bar's leading end as it fades in, and shrinks back into it.
    private var pieceTransition: AnyTransition {
        if reduceMotion { return .opacity }
        if #available(iOS 26.0, *) { return .opacity }
        return .opacity.combined(with: .scale(scale: 0.85, anchor: .leading))
    }

    private var pill: some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                Button {
                    // A second tap on the tab you are already on is not a
                    // change, and treating it as one re-runs every `.task`
                    // keyed on the selection.
                    guard selection != item.tab else {
                        onReselect(item.tab)
                        return
                    }
                    selection = item.tab
                } label: {
                    label(for: item)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selection == item.tab ? [.isSelected] : [])
            }
        }
        .padding(Metrics.pillPadding)
        .glassCapsule(interactive: false, fallback: .regularMaterial)
        .glassMorphID(Self.tabsGlass, in: morphSpace)
    }

    /// The folded bar's first piece: the tab you're on, as a circle of its
    /// own, which opens the bar. Its glass is the pill's, so on 26 the pill
    /// draws itself in to become it and back out again.
    ///
    /// For VoiceOver it says what it does, and carries the other tabs as
    /// actions, so they're one swipe away without opening anything.
    private func foldedTab(_ item: Item) -> some View {
        Button {
            GridChrome.shared.openTabBar()
        } label: {
            Image(systemName: item.symbol)
                .font(.system(size: Metrics.glyph, weight: .regular))
                // The bar's one color, as `label(for:)` says.
                .foregroundStyle(Color.primary)
                .frame(width: Metrics.height, height: Metrics.height)
                .glassCircle(interactive: false, fallback: .regularMaterial)
                .glassMorphID(Self.tabsGlass, in: morphSpace)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.title), show tabs")
        .accessibilityActions {
            ForEach(items.filter { $0.tab != item.tab }) { other in
                Button(other.title) { selection = other.tab }
            }
        }
    }

    private func label(for item: Item) -> some View {
        VStack(spacing: 2) {
            Image(systemName: item.symbol)
                .font(.system(size: Metrics.glyph, weight: .regular))
                // A fixed box, so the three labels share a baseline. Without it
                // the stack centers each item on its own glyph and "More" — an
                // ellipsis a third the height of a photograph icon — rides up
                // level with its neighbors' pictures.
                .frame(height: Metrics.glyphBox)
            Text(item.title)
                .font(.system(size: Metrics.label, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        // One color for every item, selected or not: white in the app's dark
        // appearance, which reads over any photograph. The accent's red was
        // the hardest thing on the bar to see over a photo (his call,
        // 2026-12-17), so the bars carry no tint at all.
        .foregroundStyle(Color.primary)
        .frame(maxWidth: Metrics.itemWidth)
        .frame(height: Metrics.height - Metrics.pillPadding * 2)
        // The selected item is marked by a lozenge, not a color, which is
        // what makes the current tab findable at a glance over a bright photo
        // — a color alone disappears against a red sunset.
        .background {
            if selection == item.tab {
                SelectedLozenge()
            }
        }
        .contentShape(Capsule())
    }

    private var search: some View {
        Button(action: onSearch) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: Metrics.glyph, weight: .regular))
                .foregroundStyle(Color.primary)
                .frame(width: Metrics.height, height: Metrics.height)
                .glassCircle(interactive: false, fallback: .regularMaterial)
                .glassMorphID("search", in: morphSpace)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Search")
    }
}

/// The capsule behind the bar's selected item: the tab you're on, and the
/// chosen Personal or All.
///
/// Darker than the glass around it, as Photos marks its own choice. It was a
/// white wash at 12%, too faint to say at a glance which item was chosen
/// (his call, 2026-12-17), and the white labels read better on a darker
/// lozenge, not worse. In Light appearance the labels are black on light
/// glass, so there it stays a light gray: a dark one would swallow the label.
private struct SelectedLozenge: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Capsule().fill(.black.opacity(colorScheme == .dark ? 0.35 : 0.14))
    }
}

/// Personal | All, in the folded bar: your own library, or every library
/// you're in. Writes the same remembered choice the Mac's toolbar control
/// does. See `LibraryScope`.
///
/// Drawn like the bar's own pill — a selected lozenge on glass, in the bar's
/// one color — rather than as a system segmented control, which at the
/// bar's height reads as a form field dropped onto the glass. VoiceOver gets
/// a real segmented picker in its place, which reads the choice out.
private struct LibraryScopeSwitch: View {
    /// The bar's morph names, or nil. See `FloatingTabBar.morphSpace`.
    let morph: Namespace.ID?

    @AppStorage(LibraryScope.storageKey) private var scope: LibraryScope = .personal
    @Namespace private var lozenge
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private typealias Metrics = FloatingTabBarMetrics

    var body: some View {
        HStack(spacing: 0) {
            ForEach(LibraryScope.allCases) { option in
                Button {
                    // Not in `withAnimation`: everything that reads the choice
                    // would change inside that animation, the grid under the
                    // bar included. The grid keeps its own place, as
                    // `TimelineView.switchTimeline` says; only the lozenge
                    // slides, below.
                    scope = option
                } label: {
                    Text(option.label)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(Color.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: Metrics.height - Metrics.pillPadding * 2)
                        .background {
                            if scope == option {
                                SelectedLozenge()
                                    .matchedGeometryEffect(id: "selected", in: lozenge)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        // The lozenge slides to the new choice, here and nowhere else.
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: scope)
        .padding(Metrics.pillPadding)
        .glassCapsule(interactive: false, fallback: .regularMaterial)
        .glassMorphID("scope", in: morph)
        .accessibilityRepresentation {
            Picker("Show", selection: $scope) {
                ForEach(LibraryScope.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
        }
    }
}
#endif

extension View {
    /// Tells the floating bar to step aside while this screen has a bar of its
    /// own at the bottom: a selection's actions, or a share's review.
    ///
    /// Three moments rather than one, because a selection can leave the screen
    /// without ending: `onAppear` covers arriving at a grid that is *still*
    /// selecting after a tab switch, `onChange` the selection starting and
    /// ending under your finger, and `onDisappear` backing out of a shared album
    /// mid-selection — which would otherwise leave the bar hidden on a screen
    /// with nothing to replace it.
    ///
    /// Each screen reports under its own token, so one screen leaving can only
    /// withdraw its own claim. See `GridChrome.bottomBars`.
    @ViewBuilder
    func floatingTabBarHidden(while ownsBottom: Bool) -> some View {
        #if os(iOS)
        modifier(FloatingTabBarHidden(ownsBottom: ownsBottom))
        #else
        self
        #endif
    }

    /// Keeps a screen's content clear of the floating bar.
    ///
    /// A hidden system bar takes its inset with it, so without this every screen
    /// comes to rest with its last row underneath the glass: the bottom of the
    /// library, the last row of a list, the backup banner.
    ///
    /// Applied *inside* a screen's `NavigationStack` rather than to the tab that
    /// holds it, which is where it went first and did nothing — measured twice,
    /// once as `safeAreaPadding` and once as this, with the More list still
    /// running off the bottom of the display underneath the bar both times. A
    /// stack re-establishes the safe area for the screens it shows, so anything
    /// set outside one never reaches them.
    ///
    /// A constant, and that is the safety argument. What stormed this app's
    /// layout twice was an inset that *changed* as you scrolled: each change
    /// resized the scroll view, which re-realized rows, which resized it again.
    /// This one is the same on every frame, so there is no loop to enter.
    ///
    /// `when` is for the handful of screens that are shown both ways — pushed
    /// under the bar from one place and presented as a sheet from another, where
    /// there is no bar and this would be a gap at the bottom of a card.
    ///
    /// The library's own grid takes the same measurement as a content margin
    /// instead, beside the one it already uses at the top — it is the one screen
    /// with a hand-built top inset to sit beside, and keeping both ends of it in
    /// one place is worth more there than using the same modifier as everywhere
    /// else. See `TimelineView`.
    ///
    /// Nothing outside iOS: a Mac has a sidebar and a television keeps the
    /// system's own bar.
    @ViewBuilder
    func floatingTabBarClearance(when apply: Bool = true) -> some View {
        #if os(iOS)
        safeAreaInset(edge: .bottom, spacing: 0) {
            // Nothing to see and nothing to touch: it exists to take up room.
            // Left hit-testable it would swallow taps meant for the photograph
            // passing behind the bar.
            Color.clear
                .frame(height: apply ? FloatingTabBarMetrics.contentInset : 0)
                .allowsHitTesting(false)
        }
        #else
        self
        #endif
    }
}

#if os(iOS)
/// One screen's claim on the bottom of the screen. See `floatingTabBarHidden`.
private struct FloatingTabBarHidden: ViewModifier {
    let ownsBottom: Bool
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { GridChrome.shared.set(token, claimsBottom: ownsBottom) }
            .onChange(of: ownsBottom) { _, owns in
                GridChrome.shared.set(token, claimsBottom: owns)
            }
            .onDisappear { GridChrome.shared.set(token, claimsBottom: false) }
    }
}
#endif
