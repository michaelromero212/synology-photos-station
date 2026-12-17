import FrameStationAPI
import FrameStationKit
import Observation
import SwiftUI

#if !os(tvOS)

/// Apple Photos-style scrubber down the trailing edge.
///
/// Two jobs, and they're easy to conflate: at rest it *reports* where you are in
/// the library, and under a drag it *drives* where you go. A library spanning
/// fifteen years is thousands of scroll-pages, so dragging a finger down the
/// edge is the only way to get from 2026 to 2011 without flinging repeatedly.
struct FastScroller: View {
    let buckets: [TimelineBucket]
    /// Where the viewport sits, 0…1. An object rather than a `Double` so that
    /// reading it invalidates *this* view and not the grid — see `ScrollProgress`.
    let progress: ScrollProgress
    /// Called continuously while dragging: the day under the thumb, for the
    /// pill and the fetch, and where to send the grid — see
    /// `LibrarySpan.target(atFraction:viewport:)`. The target is nil until the
    /// library has been measured, and the grid then falls back to landing on
    /// whole days the way it always did.
    let onScrub: (TimelineBucket, LibrarySpan.Target?) -> Void
    let onScrubEnd: () -> Void

    @State private var isDragging = false
    @State private var dragFraction: Double = 0
    @State private var label: String?

    private let trackWidth: CGFloat = 44
    private let thumbHeight: CGFloat = 36

    var body: some View {
        GeometryReader { proxy in
            let track = proxy.size.height - thumbHeight
            // While dragging the thumb follows the finger; otherwise it follows
            // the scroll view. Using the finger position during a drag matters —
            // deriving it from scroll offset makes the thumb lag its own gesture.
            let fraction = isDragging ? dragFraction : progress.fraction
            // Explicit CGFloat: `track` is CGFloat and `fraction` is Double, and
            // on a 64-bit platform those are the same type by typealias but not
            // to the type checker. Left implicit it cannot decide, and reports
            // the failure against whatever arithmetic it reaches next.
            let y: CGFloat = track * CGFloat(fraction.clamped(to: 0...1))
            let pillOffset: CGFloat = y + (thumbHeight - 32) / 2

            ZStack(alignment: .topTrailing) {
                Color.clear

                if isDragging, let label {
                    ScrubberPill(text: label)
                        .offset(x: -trackWidth, y: pillOffset)
                        // Pops out on touch, and is simply gone on release.
                        // It used to fade and shrink away with the thumb (his
                        // word, 2026-11-16: "no need to fade").
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.9)),
                            removal: .identity
                        ))
                        .allowsHitTesting(false)
                }

                thumb
                    .offset(y: y)
            }
            .frame(width: trackWidth, alignment: .trailing)
            // Only a band around the thumb starts a scrub. This gesture used to
            // sit on the whole full-height strip with `minimumDistance: 0`, so
            // any swipe that *began* anywhere in the trailing 44pt was captured
            // as a scrub instead of a scroll — and on a short library a stray
            // scrub flung the grid past its end into empty space, the "grid goes
            // away" bug. Restricting the hit region to the thumb lets an ordinary
            // swipe fall straight through to the scroll view, which stops at the
            // last row on its own. `contentShape` governs only where a touch may
            // *start*: a scrub already under way keeps tracking past the band, so
            // the thumb still follows your finger the length of the track.
            // Verified in an isolated simulator repro — a swipe off the band
            // scrolls (and clamps), a swipe on it scrubs.
            .contentShape(ScrubberGrab(thumbY: y, thumbHeight: thumbHeight, pad: 22))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isDragging {
                            isDragging = true
                            progress.isScrubbing = true
                            #if os(iOS)
                            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                            #endif
                        }
                        // Center the thumb on the finger rather than pinning its
                        // top there, or the grid sits half a thumb off from
                        // where you're pointing.
                        let raw = Double(value.location.y - thumbHeight / 2)
                            / Double(max(track, 1))
                        dragFraction = raw.clamped(to: 0...1)
                        if let bucket = bucket(at: dragFraction) {
                            // The day under the thumb, measured the way the
                            // grid is measured — by height, not by photograph
                            // count. The pill was naming one month while the
                            // scroll went to another; see
                            // `LibrarySpan.target`. Falls back to the item
                            // count only before the library has been measured.
                            let target = progress.span?.target(
                                atFraction: dragFraction, viewport: progress.viewport
                            )
                            let named = target.flatMap { spot in
                                buckets.first { $0.key == spot.day }
                            } ?? bucket

                            if label != Self.label(for: named) {
                                #if os(iOS)
                                UISelectionFeedbackGenerator().selectionChanged()
                                #endif
                            }
                            label = Self.label(for: named)
                            onScrub(named, target)
                        }
                    }
                    .onEnded { _ in
                        isDragging = false
                        progress.isScrubbing = false
                        label = nil
                        onScrubEnd()
                    }
            )
            .animation(.easeOut(duration: 0.15), value: isDragging)
        }
        .frame(width: trackWidth)
    }

    /// Extracted rather than inlined.
    ///
    /// Not style: the enclosing `body` builds a ZStack whose contents depend on
    /// drag state, with offsets computed from a GeometryReader, and older
    /// Swift versions give up type-checking it and report the failure against
    /// whichever modifier they reached last — a misleading "ambiguous use of
    /// 'font'" on a line that is nothing of the sort. Small views keep each
    /// expression inside what the type checker will actually solve.
    private struct ScrubberPill: View {
        let text: String

        var body: some View {
            Text(text)
                .font(.subheadline)
                .fontWeight(.semibold)
                .fixedSize()
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassCapsule(interactive: false, fallback: .regularMaterial)
        }
    }

    /// The band, centered on the thumb, where a touch may begin a scrub.
    ///
    /// Everything outside it falls through to the scroll view, which is what
    /// keeps an ordinary swipe near the right edge from being hijacked into a
    /// scrub. `pad` widens the thin thumb into a comfortable target without
    /// making the whole strip greedy.
    private struct ScrubberGrab: Shape {
        let thumbY: CGFloat
        let thumbHeight: CGFloat
        let pad: CGFloat
        func path(in rect: CGRect) -> Path {
            let top = max(thumbY - pad, 0)
            let bottom = min(thumbY + thumbHeight + pad, rect.height)
            return Path(CGRect(x: 0, y: top, width: rect.width, height: max(bottom - top, 0)))
        }
    }

    private var thumb: some View {
        Capsule()
            .fill(isDragging ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .frame(width: isDragging ? 8 : 4, height: thumbHeight)
            .padding(.trailing, isDragging ? 6 : 8)
            .shadow(color: .black.opacity(isDragging ? 0.25 : 0), radius: 3)
    }

    /// Which bucket a position along the track lands on.
    ///
    /// Shared with the zoom, which needs the same answer to know what to anchor
    /// on — two copies of this would eventually disagree, and the symptom would
    /// be a zoom that lands somewhere the scrubber says you weren't.
    private func bucket(at fraction: Double) -> TimelineBucket? {
        buckets.bucket(atFraction: fraction)
    }

    /// `2026-07-18` → `JUL 2026`. Day precision is noise on a scrubber — you're
    /// navigating by season, not by date — and the short form keeps the pill
    /// narrow enough to sit beside the thumb without covering the grid.
    static func label(for bucket: TimelineBucket) -> String {
        let key = bucket.key
        if key.count == 4 { return key }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(identifier: "UTC")
        parser.dateFormat = key.count == 7 ? "yyyy-MM" : "yyyy-MM-dd"
        guard let date = parser.date(from: key) else { return key }
        let display = DateFormatter()
        display.timeZone = TimeZone(identifier: "UTC")
        display.locale = Locale(identifier: "en_US_POSIX")
        display.dateFormat = "MMM yyyy"
        return display.string(from: date).uppercased()
    }
}

#endif

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

/// One reading of the grid's scroll position.
struct ScrollReport: Equatable {
    var offset: Double
    var scrollable: Double
    /// How much further the grid could travel toward the newest, in points.
    ///
    /// Taken from where the visible window sits within the content, not from
    /// `offset` and `scrollable`. Those two are the scrubber's arithmetic and
    /// deliberately ignore insets, so their difference is not zero at the end —
    /// measured, it rests at around 54 on this layout and around 137 once the
    /// bottom inset is added back, either of which is wider than the window this
    /// is meant to detect and both of which move with the chrome. The bottom of
    /// the visible rect meeting the bottom of the content is the same fact
    /// stated in a way no inset can shift. Goes negative while bounced past the
    /// end.
    var toEnd: Double
    /// The full height of the scroll content, and the top inset applied to it.
    ///
    /// Neither is used for scrolling — they are here so `LayoutWatch` can see
    /// the grid being resized underneath the user, which is what a glitch
    /// actually is.
    var contentHeight: Double = 0
    /// The viewport's height. Part of the scrubber's arithmetic once that stops
    /// trusting `scrollable` — the travel is the library's height less one
    /// screen, and the screen has to come from somewhere real.
    var container: Double = 0
    var insetTop: Double = 0
}

/// Where the grid is scrolled to, and which way it's going.
///
/// A shared object rather than values passed down from the grid, and this is a
/// performance fix rather than a tidying one. `onScrollGeometryChange` fires
/// every frame of a scroll. Writing that into the grid's own `@State`
/// re-evaluated the entire timeline body at display rate — every section, every
/// cell, the merged backup queue, the lot — which is precisely what stopped a
/// fling from gliding. Holding it out here means each value lands only on the
/// views that read it.
///
/// The split matters: `fraction` changes every frame and belongs to the
/// scrubber alone, while `chromeHidden` flips a handful of times per scroll and
/// is the only property the grid itself reads. `@Observable` tracks per
/// property, so the grid is invalidated by the flip and never by the frame.
@Observable
@MainActor
final class ScrollProgress {
    var fraction: Double = 0

    /// Set by the grid whenever the library's shape changes. Nil falls back to
    /// the scroll view's own geometry, which is what every platform without a
    /// square grid still uses.
    @ObservationIgnored var span: LibrarySpan? {
        didSet { refreshRailMarks() }
    }

    /// How tall the scroll view is, as it last reported itself.
    ///
    /// Kept here because the scrubber needs it and has no way to ask: it is an
    /// overlay beside the grid, not inside it, so its own `GeometryReader`
    /// measures the track and not the viewport. Both ends of the library are
    /// one screen wide in this arithmetic — see `LibrarySpan.target`.
    @ObservationIgnored var viewport: Double = 0 {
        didSet { if viewport != oldValue { refreshRailMarks() } }
    }

    /// Where the rail's years and months sit, measured as the drag measures.
    ///
    /// Observed where `span` and `viewport` aren't, and set only when a mark
    /// actually moves: the span is replaced on every layout and the viewport
    /// reported on every scroll, and the rail should redraw for neither unless
    /// a label goes somewhere new. Nil until the grid has measured the library.
    private(set) var railMarks: RailMarks?

    private func refreshRailMarks() {
        let next = span.flatMap { $0.total > 0 ? $0.marks(viewport: viewport) : nil }
        if next != railMarks { railMarks = next }
    }

    /// The topmost day on screen, reported one-way by the scroll view.
    ///
    /// One-way matters: a `scrollPosition` *binding* writes back, and its
    /// write-back turned every content-size wobble into a re-scroll — the grid
    /// never stopped moving. This only ever reads.
    @ObservationIgnored var topKey: String? {
        didSet {
            guard topKey != oldValue else { return }
            // Re-baselined at every day boundary. The scroll view's *total* is a
            // guess, but its *rate* is true over content it has actually built,
            // so measuring from the top of the current day keeps the error
            // inside one day and resets it a few seconds later.
            baseline = nil
        }
    }

    private var baseline: Double?

    /// Names this grid's scroll view for the diagnostics, and nothing else.
    ///
    /// A serial rather than `ObjectIdentifier`, which is an address: free one of
    /// these and the next allocation can land on it, and a brand new grid would
    /// then inherit a dead one's geometry as its baseline — reviving the
    /// cross-view confusion `LayoutWatch.saw(_:from:)` exists to prevent, but
    /// only now and then, which is worse than always. A number handed out once
    /// can't be reused.
    @ObservationIgnored let scrollID = ScrollProgress.nextID()

    private static var issued = 0
    private static func nextID() -> Int {
        issued += 1
        return issued
    }

    /// Was true while the chrome "stood down" on scroll; a constant now. Hiding
    /// a bar resizes the scroll view's safe area, and on a short library that
    /// resize re-realized a grid row, which changed the content height, which
    /// toggled the chrome again — a feedback loop that flung the grid past its
    /// end (confirmed on device). Static bars break it. Left in place, rather
    /// than deleted from every reader, so the nav bar, tab bar and zoom pill
    /// just stay up.
    let chromeHidden = false

    /// Whether the floating top bar has slid away.
    ///
    /// Driven by scroll *direction* and read only by the overlay bar — never by
    /// the scroll view's insets. That is the whole difference from `chromeHidden`
    /// above: moving an overlay cannot resize the scroll view, so flipping this
    /// can't feed the layout storm that toggling the real bar did. Scrolling up
    /// into older photos slides the bar away for room; scrolling back down
    /// toward the newest brings it back. Flips a handful of times per scroll
    /// (never per frame), so the one view that reads it is cheap to invalidate.
    var topBarHidden = false

    /// The day key ("yyyy-MM-dd", or "yyyy-MM"/"yyyy" zoomed out) whose
    /// photographs sit just under the floating bar, for the date that takes
    /// the bar's place once it slides away.
    ///
    /// Separate from `topKey` on purpose: setting that one switches the
    /// scrubber onto the manifest arithmetic, which the UIKit grid must not do.
    /// Observed, but it changes only when a day boundary crosses the top edge,
    /// and only `TopDayLabel` reads it — never the grid's own body.
    var topDay: String?

    /// True while a finger is on the scrubber's thumb.
    ///
    /// A scrub navigates by date, so the date stays up for the length of it:
    /// the bar and the date trade places on swipes only. Scrubbing can still
    /// carry the bar away (moving toward older photos, as a swipe would), but
    /// never brings it back — not on the way down, and not on arriving at the
    /// newest, where the bar would otherwise snatch the date away just as the
    /// pill names the last day.
    @ObservationIgnored var isScrubbing = false

    /// True while somebody is moving the grid — a finger or a trackpad, and
    /// the fling after it — and not the app moving it for them. The iPad's
    /// rail comes out for it. Observed, and read only by the rail; it flips
    /// twice a scroll, not once a frame.
    var isUserScrolling = false

    /// The pointer is in the last few points of the grid's right edge, which
    /// on an iPad with a trackpad or a mouse calls the rail out — see
    /// `TimelineRail.edgeReach`. The grid reports it: while the rail is away
    /// it takes no pointer of its own there, so the photos beside it stay
    /// clickable.
    var pointerAtEdge = false

    func noteTopDay(_ key: String?) {
        if topDay != key { topDay = key }
    }

    func noteUserScrolling(_ scrolling: Bool) {
        if isUserScrolling != scrolling { isUserScrolling = scrolling }
    }

    func notePointerAtEdge(_ near: Bool) {
        if pointerAtEdge != near { pointerAtEdge = near }
    }

    /// Where the grid is in the *library*, rather than in the scroll view's idea
    /// of itself. Nil when there is no manifest to go on.
    ///
    /// Two parts: the days above the one on screen, which the manifest gives
    /// exactly, and how far through that day the grid has come, which only the
    /// scroll view knows. The second is what keeps the thumb gliding through a
    /// holiday of three hundred photographs instead of resting on its day and
    /// stepping when the day turns.
    private func trueFraction(_ report: ScrollReport) -> Double? {
        guard let span, span.total > 0, let topKey,
              let start = span.start[topKey], let height = span.height[topKey]
        else { return nil }

        if baseline == nil { baseline = report.offset }
        let within = height > 1
            ? ((report.offset - (baseline ?? report.offset)) / height).clamped(to: 0...1)
            : 0
        // The travel is the library less one screen: at the end, the last screen
        // is on screen, and the thumb belongs at the bottom rather than a
        // screen short of it.
        let travel = max(span.total - report.container, 1)
        return ((start + within * height) / travel).clamped(to: 0...1)
    }

    private var lastOffset: Double = 0
    private var haveOffset = false
    /// One-way accumulated travel, so a decisive run flips the bar rather than a
    /// stray pixel of jitter.
    private var travel: Double = 0

    #if os(iOS)
    /// Whether this grid's place decides the floating tab bar: your library's
    /// own grid, the one the bar folds over. Open on the newest photos, folded
    /// above them, and a tap's opening put away by a scroll. Set by the grid
    /// as it opens, never from a body. See `GridChrome.tabBarOpen`.
    @ObservationIgnored var foldsTabBar = false

    /// How far somebody has scrolled, either way, since the bar was opened.
    @ObservationIgnored private var travelWhileBarOpen: Double = 0

    /// Whether a finger is moving the grid right now: dragging, not the coast
    /// after it. Set by the grid on every scroll, so unobserved.
    @ObservationIgnored var fingerOnGrid = false

    /// Puts away what a tap on the folded circle opened, once somebody has
    /// scrolled a little way with it open: the same twenty-four points the
    /// top bar waits for, either direction.
    ///
    /// A finger on the grid only. The app moving the grid — a jump to a day,
    /// keeping a place through a change — isn't you putting the bar away, and
    /// neither is the coast of a swipe you'd already made: a tap on the circle
    /// while the grid was still gliding opened the bar and the glide folded
    /// it again at once, so the tap seemed to do nothing. Told to `GridChrome`
    /// once, when it crosses, not on every frame, so the bar redraws once.
    private func foldTabBar(after delta: Double) {
        guard foldsTabBar, GridChrome.shared.openedByTap else {
            travelWhileBarOpen = 0
            return
        }
        guard fingerOnGrid else { return }
        travelWhileBarOpen += abs(delta)
        guard travelWhileBarOpen > 24 else { return }
        travelWhileBarOpen = 0
        GridChrome.shared.foldTabBar()
    }
    #endif

    func apply(_ report: ScrollReport) {
        viewport = report.container
        let next = trueFraction(report) ?? (
            report.scrollable > 1
                ? (report.offset / report.scrollable).clamped(to: 0...1)
                : 0
        )
        // Guarded: `@Observable` notifies on every set, equal value or not.
        if fraction != next { fraction = next }
        trackDirection(offset: report.offset)

        // Resting on the newest brings the bar back, whichever way you arrived.
        //
        // This grid runs oldest→newest and opens at the *bottom*, so that end —
        // not the scroll view's top — is the position the library returns to,
        // and chrome you cannot get back by going home is chrome you have lost.
        //
        // It also repairs the case that sent me looking: a fling back to the
        // newest ends in a bounce, and a bounce settles by traveling *backwards*
        // a few points. That trailing reversal was enough to re-hide a bar the
        // fling itself had just brought back, so arriving at the end read as
        // scrolling away from it. Measured in points rather than as a fraction
        // of the range, because on a large library a fraction of the scrollable
        // height is hundreds of points and the bar would return long before you
        // did.
        if report.toEnd < 24, topBarHidden, !isScrubbing {
            topBarHidden = false
            travel = 0
        }
        #if os(iOS)
        noteNewest(report)
        #endif
    }

    #if os(iOS)
    /// Tells the tab bar whether your library rests on its newest photos.
    ///
    /// Arriving there opens the bar however you came — a fling, the Photos
    /// tab's jump to the newest, a switch that lands there. Leaving folds it
    /// only when it's you moving the grid, by finger or by the scrubber, and
    /// only once you're clearly away: forty-eight points, past the end's
    /// twenty-four, so a bounce at the bottom can't flap it. The app moving
    /// the grid elsewhere (a day opened from search, a place kept through a
    /// change) leaves it as it was until your next scroll. Told on a change
    /// only, so the bar redraws once.
    /// You took the grid away from the newest photos some other way than a
    /// scroll — a tap on the status bar, which goes to the oldest.
    func noteLeftNewest() {
        guard foldsTabBar else { return }
        GridChrome.shared.noteLibraryAtNewest(false)
    }

    private func noteNewest(_ report: ScrollReport) {
        guard foldsTabBar else { return }
        if report.toEnd < 24 {
            GridChrome.shared.noteLibraryAtNewest(true)
        } else if report.toEnd > 48, isUserScrolling || isScrubbing {
            GridChrome.shared.noteLibraryAtNewest(false)
        }
    }
    #endif

    /// Brings the bar back for a reason other than scrolling.
    ///
    /// Arriving somewhere is not the same as traveling: coming back from the
    /// viewer, the grid is re-anchored under you by `followViewer`, and that
    /// lands as one enormous offset delta. Counting it as travel would hide the
    /// bar again in the same breath it was shown, so the baseline is dropped
    /// here and the next report re-establishes it without a delta.
    func showTopBar() {
        if topBarHidden { topBarHidden = false }
        travel = 0
        haveOffset = false
    }

    /// Flips `topBarHidden` from the direction of travel, with a small deadband
    /// and a threshold so an ordinary scroll — not jitter — moves the bar.
    private func trackDirection(offset: Double) {
        defer { lastOffset = offset }
        guard haveOffset else { haveOffset = true; return }
        let delta = offset - lastOffset
        guard abs(delta) > 0.5 else { return }
        // A jump this big is not a finger.
        //
        // The lazy grid's content height changes as buckets realize, and the
        // scroll view keeps your position by moving the offset to match — a
        // single report can shift by thousands of points without the grid
        // appearing to move at all. Counting that as travel is how the bar came
        // to hide itself while you were scrolling toward the newest: one
        // correction of -8514pt outweighed the entire gesture. Sixteen
        // milliseconds of even a hard fling is nowhere near this, so anything
        // past it is the content resizing underneath us. Dropped, and the
        // `defer` re-baselines from the new offset.
        guard abs(delta) < 400 else { travel = 0; return }
        #if os(iOS)
        foldTabBar(after: delta)
        #endif
        if delta < 0 {                                   // toward older (up) → hide
            travel = Swift.min(travel, 0) + delta
            if travel < -24, !topBarHidden { travel = 0; topBarHidden = true }
        } else {                                         // toward newer (down) → show
            guard !isScrubbing else { travel = 0; return }
            travel = Swift.max(travel, 0) + delta
            if travel > 24, topBarHidden { travel = 0; topBarHidden = false }
        }
    }
}

/// Feeds `ScrollProgress` from the grid's scroll view.
///
/// `onScrollGeometryChange` is iOS 18; on 17 the scrubber still scrubs and the
/// chrome simply stays up — a graceful loss rather than a broken screen.
/// Reports the topmost day on screen, one way only.
///
/// `scrollPosition` would report the same thing and is a *binding*: it writes
/// back, and the write-back turned every content-size wobble into a re-scroll
/// until the grid never settled. This reads and never writes, which is the only
/// reason the scrubber is allowed to know where the grid is at all.
///
/// iOS 18, like the geometry reporter beside it. Below that the scrubber keeps
/// the scroll view's own arithmetic, which is what it always had.
struct ScrollTopSectionReporter: ViewModifier {
    let progress: ScrollProgress

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, tvOS 18.0, *) {
            content.onScrollTargetVisibilityChange(idType: String.self) { visible in
                guard let first = visible.first else { return }
                progress.topKey = first
            }
        } else {
            content
        }
    }
}

struct ScrollActivityReporter: ViewModifier {
    let progress: ScrollProgress

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, tvOS 18.0, *) {
            content.onScrollGeometryChange(for: ScrollReport.self) { geometry in
                ScrollReport(
                    offset: geometry.contentOffset.y,
                    scrollable: geometry.contentSize.height - geometry.containerSize.height,
                    toEnd: geometry.contentSize.height - geometry.visibleRect.maxY,
                    contentHeight: geometry.contentSize.height,
                    container: geometry.containerSize.height,
                    insetTop: geometry.contentInsets.top
                )
            } action: { _, report in
                progress.apply(report)
                #if os(iOS)
                // The progress object is made once per grid and kept, so its
                // serial is the grid's — which is what the watcher needs to
                // tell two scroll views apart.
                LayoutWatch.shared.saw(report, from: progress.scrollID)
                #endif
            }
        } else {
            content
        }
    }
}

#if os(iOS)
/// Watches the grid for movement the user did not ask for.
///
/// A glitch, described precisely, is one of two things: the scroll *content*
/// changing size under a view that is already settled, or the *offset* jumping
/// without a finger on the glass. Both are visible in the scroll geometry and
/// neither is visible in a screenshot, which is why chasing this by eye kept
/// producing plausible wrong answers.
///
/// Writes into the same ring buffer as everything else, so Settings → Export
/// Playback Logs carries it off a phone that is nowhere near a Mac.
///
/// Deliberately not a debug-only build flag. The bug is intermittent and
/// happens on his device and not this one; something that has to be specially
/// compiled in is something that is never on when the interesting launch
/// happens.
@MainActor
final class LayoutWatch {
    static let shared = LayoutWatch()

    /// Content-height changes below this are the lazy stack breathing as rows
    /// realize, and would drown the signal.
    private static let heightNoise: Double = 1
    /// An offset move larger than this between two reports is not a finger.
    /// A hard fling is ~80pt per frame; 400 leaves five times the headroom, and
    /// is the same number `trackDirection` uses to spot the same thing.
    private static let jumpFloor: Double = 400
    /// Enough to cover a launch and then some, then silence. The failure is in
    /// the first seconds and an unbounded log of every resize would bury it.
    private static let budget = 120

    /// What one scroll view last reported. Keyed per view, which is the whole
    /// point — see `saw(_:from:)`.
    private struct Seen {
        var height: Double
        var offset: Double
        var inset: Double
    }

    private var seen: [Int: Seen] = [:]
    private var spent = 0
    fileprivate var bodyBuilds = 0
    private let startedAt = Date()

    /// `source` identifies the scroll view, and every comparison below is
    /// against what *that* view last said.
    ///
    /// It used to hold one set of last-values for the whole app, and there is
    /// more than one grid — the personal library and each shared space. So a
    /// tab switch compared the newly mounted grid's first report against the
    /// outgoing grid's last one and wrote down the difference as if a single
    /// view had convulsed: a real log reads
    ///
    ///     top inset 116 → 0
    ///     content 32034 → 816 (-31218), offset 141
    ///     offset jumped 31243 → 141 — no gesture moves this far in one frame
    ///
    /// which is three alarms for nothing. Nothing moved; two different scroll
    /// views each reported their own perfectly correct geometry. A recording of
    /// that exact moment shows the headers holding still through the whole
    /// transition.
    ///
    /// That matters more than a tidy log. This instrument exists to be believed
    /// when it accuses the app of a glitch, and one that cries wolf on every tab
    /// switch costs an afternoon chasing a phantom — which is the opposite of
    /// why it was written.
    ///
    /// A view's first report is a baseline, not a change, so it is recorded
    /// silently.
    func saw(_ report: ScrollReport, from source: Int) {
        // Everything below this line runs once per frame of every scroll, so it
        // is comparisons of doubles and nothing else. The messages are
        // `@autoclosure` for the same reason: formatting a timestamp per frame,
        // on the main actor, in the one view whose whole purpose is gliding, is
        // a cost this had no business adding — and the budget only depletes when
        // something actually goes wrong, so on a healthy device it would never
        // have stopped paying it.
        guard spent < Self.budget else { return }

        guard let was = seen[source] else {
            seen[source] = Seen(
                height: report.contentHeight,
                offset: report.offset,
                inset: report.insetTop
            )
            return
        }
        seen[source] = Seen(
            height: report.contentHeight, offset: report.offset, inset: report.insetTop
        )

        // The inset is ours — it comes from `windowTopInset` plus the bar — so a
        // change here is the app moving its own goalposts, not data arriving.
        if abs(report.insetTop - was.inset) > 0.5 {
            spend("top inset \(Self.pt(was.inset)) → \(Self.pt(report.insetTop))")
        }

        if abs(report.contentHeight - was.height) > Self.heightNoise {
            let delta = report.contentHeight - was.height
            spend(
                "content \(Self.pt(was.height)) → \(Self.pt(report.contentHeight))"
                    + " (\(delta > 0 ? "+" : "")\(Self.pt(delta)))"
                    + ", offset \(Self.pt(report.offset))"
            )
        }

        if abs(report.offset - was.offset) > Self.jumpFloor {
            spend(
                "offset jumped \(Self.pt(was.offset)) → \(Self.pt(report.offset))"
                    + " — no gesture moves this far in one frame"
            )
        }
    }

    /// Notes something the grid did to itself, for correlating against the
    /// geometry above — "content grew" is only half an answer without "because
    /// twelve more days arrived".
    func note(_ what: @autoclosure () -> String) {
        guard spent < Self.budget else { return }
        spend(what())
    }

    private func spend(_ message: @autoclosure () -> String) {
        spent += 1
        // The timestamp is built here and nowhere else, so it costs nothing
        // until something is actually worth writing down.
        let since = String(format: "%.2fs", Date().timeIntervalSince(startedAt))
        Diagnostics.shared.log(.layout, "[\(since)] \(message())")
        if spent == Self.budget {
            Diagnostics.shared.log(.layout, "budget spent — no further layout notes")
        }
    }

    private static func pt(_ value: Double) -> String {
        String(format: "%.0f", value)
    }
}
#endif

#if os(iOS)
extension LayoutWatch {
    /// Counts how often the timeline's `body` is rebuilt, and says so the first
    /// few times and then on every tenth.
    ///
    /// A `body` running again is ordinary and says nothing on its own. What is
    /// being looked for is a rebuild that coincides with the grid being thrown
    /// away — so this is only useful read *next to* the store and geometry
    /// notes, never alone.
    func noteBodyBuild() {
        bodyBuilds += 1
        if bodyBuilds <= 3 || bodyBuilds % 10 == 0 {
            note("timeline body build #\(bodyBuilds)")
        }
    }
}
#endif
