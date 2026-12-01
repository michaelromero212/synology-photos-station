import FrameStationAPI
import FrameStationKit
import SwiftUI

#if !os(tvOS)

/// The library's shape, down the trailing edge, on screens with room for it.
///
/// `FastScroller` is the phone answer: a slim thumb until you touch it,
/// because a phone has no width to spare. A Mac or an iPad has room for a rail
/// that says more once it's asked for — years, and how much is in each.
///
/// Asked for, not standing there. It used to stay out on both, a strip of bars
/// and labels over every photograph in the grid's last column, for a control
/// used now and then; on an iPad it took every touch in that strip, so a tap
/// on one of those photos scrubbed instead of opening it. Now it's away until
/// wanted. On a Mac, the pointer at the window's edge calls it. On an iPad,
/// scrolling does — the way a scroll indicator comes — or a finger on the
/// thumb that stands in for it at rest, or a trackpad's pointer at the edge.
///
/// What it says is the part worth having. Synology's equivalent is a ruler:
/// evenly spaced years, dots between, so every year looks alike whether you
/// took four photographs that year or four thousand. This one is laid out by
/// height, as the grid and the drag are: a year of four thousand takes its
/// share of the rail, a year of four a sliver, and a label sits exactly where
/// dragging arrives at its year. Months are ticks between. (It used to draw
/// density bars placed by counting days, which a single day of 1,673
/// photographs threw off by half the rail.)
struct TimelineRail: View {
    let buckets: [TimelineBucket]
    let progress: ScrollProgress
    /// The day under the pointer, and where to send the grid — see
    /// `LibrarySpan.target(atFraction:viewport:)`.
    let onScrub: (TimelineBucket, LibrarySpan.Target?) -> Void
    let onScrubEnd: () -> Void

    @State private var isDragging = false
    @State private var dragFraction: Double = 0
    /// Where the pointer is, 0…1, or nil when it isn't over the rail. Distinct
    /// from the drag: hovering asks "what is here?", dragging says "take me
    /// there", and the rail should answer the first without doing the second.
    @State private var hoverFraction: Double?

    /// Out over the grid, or away past the trailing edge.
    @State private var isOut = false
    /// The pointer is over the rail, or over the edge that calls it.
    @State private var pointerNear = false
    @State private var putAway: Task<Void, Never>?

    /// The years and bars.
    private let railWidth: CGFloat = 60
    private let barMaxWidth: CGFloat = 22
    #if os(macOS)
    /// Room around them that still counts as the rail — so a pointer a hair
    /// off a bar keeps it out — and their gap from the window's edge.
    private static let margins = EdgeInsets(top: 12, leading: 9, bottom: 12, trailing: 0)
    #else
    /// None. Above and below, a finger's place on the rail is read straight
    /// off it; beside, every point of the rail is a point of photograph a tap
    /// can't reach while it's out.
    private static let margins = EdgeInsets()
    /// The thumb that stands in for the rail while it's away: the phone's —
    /// see `FastScroller` — and, as there, only a band around it starts a
    /// scrub, so a swipe or a tap anywhere else down the edge reaches the grid.
    private static let thumbHeight: CGFloat = 36
    private static let thumbReach: CGFloat = 22
    private static let thumbGrabWidth: CGFloat = 44
    /// How long the rail stays out after a scroll or a scrub ends: long enough
    /// to reach for it, as a scroll indicator waits.
    private static let lingerAfterTouch: Duration = .milliseconds(1500)
    #endif
    private static let edgeGap: CGFloat = 8
    /// How near the right edge the pointer must come to call the rail out:
    /// the last few points, about where a Mac's own overlay scroll bar sits.
    /// It was 32, and a photo in the grid's last column couldn't be pointed at
    /// near its right side without the rail sliding out over it.
    static let edgeReach: CGFloat = 10
    /// Everything the rail takes from the right edge when it's out.
    private var footprint: CGFloat {
        railWidth + Self.margins.leading + Self.margins.trailing + Self.edgeGap
    }
    /// How many bars the density strip is drawn with.
    ///
    /// Fixed rather than one per bucket: a day-zoomed library has thousands of
    /// buckets and a rail is six hundred points tall, so per-bucket bars would
    /// be sub-pixel slivers costing thousands of draw calls to look like a solid
    /// block. Aggregating into a fixed number of slots is both cheaper and more
    /// legible.
    private let slots = 90

    var body: some View {
        #if os(macOS)
        rail
            // Out past the window's edge while away, so it slides in from it.
            .offset(x: isOut ? 0 : footprint + 4)
            .frame(width: footprint, alignment: .trailing)
            // While away, only a band along the edge takes clicks, so the
            // photos beside it stay clickable; while out, all of it does.
            .contentShape(EdgeBand(width: isOut ? footprint : Self.edgeReach))
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    pointerNear = true
                    putAway?.cancel()
                    // Out only from the band at the edge, measured here: the
                    // hover answers over the whole width whatever the shape
                    // above says, and the rail came out for a pointer
                    // anywhere within 77 points of the edge.
                    if !isOut, point.x >= footprint - Self.edgeReach { isOut = true }
                case .ended:
                    pointerNear = false
                    // A drag may wander off the rail; it goes once you let go.
                    if !isDragging { putAwaySoon() }
                }
            }
            // Quick out, quicker back.
            .animation(isOut ? .snappy(duration: 0.2) : .easeIn(duration: 0.16), value: isOut)
            .onDisappear { putAway?.cancel() }
        #else
        GeometryReader { proxy in
            let height = proxy.size.height
            let thumbY = Self.thumbCenter(fraction: progress.fraction, height: height)

            ZStack(alignment: .topTrailing) {
                Color.clear
                rail
                    // Out past the screen's edge while away, so it slides in
                    // from it.
                    .offset(x: isOut ? 0 : footprint + 4)
                if !isOut {
                    // The phone's thumb, where the rail's line would be.
                    Capsule()
                        .fill(.secondary)
                        .frame(width: 4, height: Self.thumbHeight)
                        .padding(.trailing, 8)
                        .offset(y: thumbY - Self.thumbHeight / 2)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            // Quick out, quicker back. Inside the reader, which would
            // otherwise keep the change to itself.
            .animation(isOut ? .snappy(duration: 0.2) : .easeIn(duration: 0.16), value: isOut)
            // While away, only a band around the thumb takes touches, so the
            // photos down the edge open and scroll; while out, the rail does.
            .contentShape(RailReach(
                isOut: isOut, thumbY: thumbY,
                reach: Self.thumbHeight / 2 + Self.thumbReach, width: Self.thumbGrabWidth
            ))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        // A finger on the thumb brings the rail out under it.
                        if !isDragging {
                            putAway?.cancel()
                            isOut = true
                        }
                        scrub(toFraction: value.location.y / max(height, 1))
                    }
                    .onEnded { _ in
                        endScrub()
                        // A finger says nothing of where it went, so the rail
                        // waits as it does after a scroll, for a second go. A
                        // pointer still on it says so the next time it moves.
                        pointerNear = false
                        putAwaySoon(after: Self.lingerAfterTouch)
                    }
            )
            // A trackpad's or a mouse's pointer, as on a Mac. The grid watches
            // the edge beyond the thumb — see `ScrollProgress.pointerAtEdge`.
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    pointerNear = true
                    putAway?.cancel()
                    if !isOut, point.x >= footprint - Self.edgeReach { isOut = true }
                case .ended:
                    pointerNear = false
                    if !isDragging { putAwaySoon() }
                }
            }
        }
        .frame(width: footprint)
        // Out while you scroll, as a scroll indicator comes, and a moment
        // after — long enough to put a finger on it.
        .onChange(of: progress.isUserScrolling) { _, scrolling in
            if scrolling {
                putAway?.cancel()
                isOut = true
            } else {
                putAwaySoon(after: Self.lingerAfterTouch)
            }
        }
        .onChange(of: progress.pointerAtEdge) { _, near in
            if near {
                putAway?.cancel()
                isOut = true
            } else {
                putAwaySoon()
            }
        }
        .onDisappear { putAway?.cancel() }
        #endif
    }

    /// Away after a beat, not the instant the pointer slips off: brushing past
    /// the rail's edge shouldn't make it flicker. Not while it's in use — held,
    /// pointed at, or, on an iPad, scrolled by or called from the edge.
    private func putAwaySoon(after delay: Duration = .milliseconds(300)) {
        putAway?.cancel()
        putAway = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, !isDragging, !pointerNear else { return }
            #if os(iOS)
            guard !progress.isUserScrolling, !progress.pointerAtEdge else { return }
            #endif
            hoverFraction = nil
            isOut = false
        }
    }

    #if os(iOS)
    /// Where the resting thumb's middle sits: where the rail's line would be,
    /// so a finger that takes hold of it lands the grid where it already is,
    /// kept a half-thumb inside each end.
    private static func thumbCenter(fraction: Double, height: CGFloat) -> CGFloat {
        let half = thumbHeight / 2
        guard height > thumbHeight else { return height / 2 }
        return (height * CGFloat(fraction.clamped(to: 0...1))).clamped(to: half...(height - half))
    }
    #endif

    /// Sends the grid to a point on the rail, 0 at the top to 1 at the bottom.
    private func scrub(toFraction raw: Double) {
        isDragging = true
        dragFraction = raw.clamped(to: 0...1)
        guard let named = bucket(atFraction: dragFraction) else { return }
        let target = progress.span?.target(
            atFraction: dragFraction, viewport: progress.viewport
        )
        onScrub(named, target)
    }

    /// The day at a point on the rail, measured the way the grid is measured —
    /// by height, not by photograph count. The pill was naming one month while
    /// the scroll went to another; see `LibrarySpan.target`. The hover pill
    /// still counted photographs after the drag stopped, so it named a month
    /// the drag wouldn't go to. Falls back to the count only before the library
    /// has been measured.
    private func bucket(atFraction fraction: Double) -> TimelineBucket? {
        if let day = progress.span?.target(atFraction: fraction, viewport: progress.viewport)?.day,
           let bucket = buckets.first(where: { $0.key == day }) {
            return bucket
        }
        return buckets.bucket(atFraction: fraction)
    }

    private func endScrub() {
        isDragging = false
        onScrubEnd()
    }

    private var rail: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            let fraction = isDragging ? dragFraction : progress.fraction

            ZStack(alignment: .topTrailing) {
                Color.clear

                // Its own view, compared by the library it draws, so a scroll
                // — which moves only the line below — doesn't recount every
                // bar and relay every year label sixty times a second.
                Backdrop(
                    buckets: buckets, marks: progress.railMarks, height: height,
                    slots: slots, barMaxWidth: barMaxWidth
                )
                .equatable()
                position(height: height, fraction: fraction)

                // The pill follows the pointer while hovering and the finger
                // while dragging — whichever is asking.
                if let asking = hoverFraction ?? (isDragging ? dragFraction : nil),
                   let bucket = bucket(atFraction: asking) {
                    RailPill(
                        title: Self.pillTitle(for: bucket),
                        count: bucket.count
                    )
                    .offset(x: pillOffset, y: height * asking - 18)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .frame(width: railWidth, alignment: .trailing)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    hoverFraction = (point.y / max(height, 1)).clamped(to: 0...1)
                case .ended:
                    hoverFraction = nil
                }
            }
            #if os(macOS)
            // On an iPad the drag is the whole rail's, thumb and all — see
            // `body`.
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        scrub(toFraction: value.location.y / max(height, 1))
                    }
                    .onEnded { value in
                        endScrub()
                        // Let go off the rail: away it goes. The pointer's
                        // comings and goings aren't reported while the button
                        // is down, so where the drag ended is the only word
                        // on where the pointer is — measured without it, the
                        // rail stayed out, its month pill stuck, until the
                        // pointer next moved.
                        let margins = Self.margins
                        let onRail = value.location.x >= -margins.leading
                            && value.location.x <= railWidth + margins.trailing + Self.edgeGap
                            && value.location.y >= -margins.top
                            && value.location.y <= height + margins.bottom
                        if onRail {
                            // The pill names where you let go, not where the
                            // pointer last hovered before the drag began.
                            pointerNear = true
                            hoverFraction = (value.location.y / max(height, 1)).clamped(to: 0...1)
                        } else {
                            pointerNear = false
                            hoverFraction = nil
                        }
                        if !pointerNear { putAwaySoon() }
                    }
            )
            #endif
            .animation(.easeOut(duration: 0.12), value: hoverFraction == nil)
            .animation(.easeOut(duration: 0.15), value: isDragging)
        }
        .frame(width: railWidth)
        // Straight over the photos, with no panel of its own — it had a dark
        // glass one on a Mac, which was a second thing sliding over the grid
        // for no gain. White, with a shadow under the years and bars (see
        // `Backdrop`), reads over bright photos and dark ones alike.
        .padding(Self.margins)
        .environment(\.colorScheme, .dark)
        .padding(.trailing, Self.edgeGap)
    }

    /// Where the hover pill sits: beside the rail, clear of its years.
    private var pillOffset: CGFloat {
        -(railWidth + Self.margins.leading)
    }

    // MARK: - Where you are

    /// A line rather than a thumb.
    ///
    /// The rail is the drag target now, so a separate grabbable thumb would be
    /// a second thing to aim at that does the same job. A line says where you
    /// are without implying it is the only place you may press.
    private func position(height: CGFloat, fraction: Double) -> some View {
        Rectangle()
            .fill(.tint)
            .frame(width: barMaxWidth + 10, height: isDragging ? 3 : 2)
            .offset(y: height * fraction.clamped(to: 0...1) - 1)
            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
            .allowsHitTesting(false)
    }

    /// `MAR 2021`, and the count beneath it.
    static func pillTitle(for bucket: TimelineBucket) -> String {
        FastScroller.label(for: bucket)
    }

    private struct RailPill: View {
        let title: String
        let count: Int

        var body: some View {
            VStack(alignment: .trailing, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                Text(count == 1 ? "1 photo" : "\(count) photos")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .fixedSize()
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .glassCapsule(interactive: false, fallback: .regularMaterial)
            .shadow(color: .black.opacity(0.22), radius: 8, y: 2)
        }
    }
}

/// The rail's density strip and year labels: everything on it that depends
/// on the library alone, not on where in it you are.
private struct Backdrop: View, Equatable {
    let buckets: [TimelineBucket]
    /// Years and months where the drag arrives at them. Nil until the grid has
    /// measured the library, when the rail falls back to counting days.
    let marks: RailMarks?
    let height: CGFloat
    let slots: Int
    let barMaxWidth: CGFloat

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let marks {
                let years = Self.yearFractions(marks)
                // A long tick only where a year is labeled, so every long tick
                // has its year beside it; a year too thin for a label gets a
                // month's.
                let labeled = Set(Self.visibleYearMarks(
                    years, height: height, minimumGap: Self.labelGap
                ).map(\.year))
                ticks(marks, labeled: labeled, height: height)
                self.years(years, height: height)
            } else {
                density(height: height)
                years(Self.yearFractions(buckets: buckets), height: height)
            }
        }
    }

    static func == (a: Self, b: Self) -> Bool {
        guard a.height == b.height, a.slots == b.slots, a.barMaxWidth == b.barMaxWidth,
              a.marks == b.marks else {
            return false
        }
        // The same array, untouched, in the usual case — so a pointer, not a walk.
        let shared = a.buckets.withUnsafeBufferPointer { x in
            b.buckets.withUnsafeBufferPointer { y in
                x.baseAddress == y.baseAddress && x.count == y.count
            }
        }
        return shared || a.buckets == b.buckets
    }

    // MARK: - Months

    /// A tick where each month begins and a longer one where each year does,
    /// at the point the drag arrives at it.
    ///
    /// Ticks rather than the density bars below, which measured how much is in
    /// each stretch of the rail: laid out by height, as the drag is, every
    /// stretch of the grid is as full as the next, and the bars would all be
    /// one length. Where the months are is what's left to say, and it's the
    /// thing you aim at.
    private func ticks(_ marks: RailMarks, labeled: Set<String>, height: CGFloat) -> some View {
        Canvas { context, size in
            let thickness: CGFloat = 1.5
            func tick(at fraction: Double, width: CGFloat, opacity: Double) {
                let y = (size.height * CGFloat(fraction)).clamped(to: 0...max(0, size.height - thickness))
                context.fill(
                    Path(CGRect(x: size.width - width, y: y, width: width, height: thickness)),
                    with: .color(.primary.opacity(opacity))
                )
            }
            // A run of quiet years or months packs into a few points; closer
            // than four they read as a stack of lines, not as marks. Years
            // first, so a month never takes the place of the year it starts.
            let gap: CGFloat = 4
            var drawn: [CGFloat] = []
            func clear(_ y: CGFloat) -> Bool {
                !drawn.contains { abs($0 - y) < gap }
            }
            for year in marks.years where labeled.contains(year.label) {
                let y = size.height * CGFloat(year.fraction)
                guard clear(y) else { continue }
                drawn.append(y)
                tick(at: year.fraction, width: barMaxWidth, opacity: 0.9)
            }
            var lastMonth = -CGFloat.infinity
            for month in marks.months {
                let y = size.height * CGFloat(month.fraction)
                guard y - lastMonth >= gap, clear(y) else { continue }
                lastMonth = y
                tick(at: month.fraction, width: barMaxWidth * 0.4, opacity: 0.5)
            }
        }
        .shadow(color: .black.opacity(0.45), radius: 1.5)
        .allowsHitTesting(false)
    }

    // MARK: - The strip

    /// The library's density, as bars whose length is how much you shot then.
    /// Only until the grid has measured the library; see `ticks`.
    ///
    /// Square-rooted rather than linear. One extraordinary two weeks — a
    /// wedding, a first vacation with a new camera — is often an order of
    /// magnitude above an ordinary month, and on a linear scale it takes the
    /// whole width while every normal month collapses to an invisible stub. The
    /// root keeps the busy periods obviously busy while leaving the quiet ones
    /// legible, which is the comparison somebody is actually making.
    private func density(height: CGFloat) -> some View {
        Canvas { context, size in
            let weights = Self.weights(buckets: buckets, slots: slots)
            guard let peak = weights.max(), peak > 0 else { return }
            let slotHeight = size.height / CGFloat(slots)

            for (index, weight) in weights.enumerated() {
                guard weight > 0 else { continue }
                let scaled = (weight / peak).squareRoot()
                let width = barMaxWidth * CGFloat(scaled)
                let rect = CGRect(
                    x: size.width - width,
                    y: CGFloat(index) * slotHeight,
                    // A hair over, so neighbouring bars meet rather than
                    // leaving a moiré of gaps at fractional heights.
                    width: width, height: slotHeight + 0.5
                )
                context.fill(
                    Path(rect),
                    with: .color(.primary.opacity(Self.barOpacity(scaled)))
                )
            }
        }
        .shadow(color: .black.opacity(0.45), radius: 1.5)
        .allowsHitTesting(false)
    }

    /// How strongly a bar is drawn, by how full it is: strongly enough to
    /// read straight on the photos, with nothing behind it.
    private static func barOpacity(_ scaled: Double) -> Double {
        0.3 + 0.4 * scaled
    }

    /// How much of the library sits in each slot of the rail.
    ///
    /// By *bucket position*, which is only a stand-in for the height the drag
    /// goes by, and a poor one when one day holds far more than the rest. Used
    /// only until the grid has measured the library.
    static func weights(buckets: [TimelineBucket], slots: Int) -> [Double] {
        guard !buckets.isEmpty, slots > 0 else { return [] }
        var result = [Double](repeating: 0, count: slots)
        for (index, bucket) in buckets.enumerated() {
            let slot = min(slots - 1, index * slots / buckets.count)
            result[slot] += Double(bucket.count)
        }
        return result
    }

    // MARK: - Years

    /// How close two year labels may come before the later one is left out.
    static let labelGap: CGFloat = 20

    /// A year label where that year begins, and only for years you have.
    ///
    /// A rail carrying 2016 for a library with nothing from 2016 is a ruler
    /// pretending to be a library. Labels are dropped when they would collide
    /// rather than shrunk — an unreadable stack of years is worse than fewer.
    private func years(_ fractions: [(year: String, fraction: Double)], height: CGFloat) -> some View {
        // Larger and white, with a shadow to stand on over a bright photo:
        // the thing you read the rail for, and it was the faintest thing on it.
        let font = Font.system(size: 12, weight: .semibold)
        let style = HierarchicalShapeStyle.primary
        let minimumGap = Self.labelGap
        let lift: CGFloat = 8
        let marks = Self.visibleYearMarks(fractions, height: height, minimumGap: minimumGap)

        return ZStack(alignment: .topTrailing) {
            ForEach(marks, id: \.year) { mark in
                Text(mark.year)
                    .font(font)
                    .monospacedDigit()
                    .foregroundStyle(style)
                    .shadow(color: .black.opacity(0.7), radius: 2, y: 0.5)
                    .offset(x: -barMaxWidth - 6, y: mark.y - lift)
            }
        }
        .allowsHitTesting(false)
    }

    /// The year labels that fit, each where its year begins, and how far down.
    ///
    /// One that would crowd the label above it is left out rather than drawn
    /// over it — except the newest year, where the library opens, which is
    /// always labeled, at the expense of whichever came just before it. This
    /// used to be decided while the labels were being drawn, by a running
    /// total the drawing kept; SwiftUI may draw a list's rows in any order and
    /// more than once, so it wasn't a total anything could rely on.
    static func visibleYearMarks(
        _ fractions: [(year: String, fraction: Double)], height: CGFloat, minimumGap: CGFloat
    ) -> [(year: String, y: CGFloat)] {
        let marks = fractions.map { (year: $0.year, y: height * CGFloat($0.fraction)) }
        var kept: [(year: String, y: CGFloat)] = []
        for mark in marks {
            if let last = kept.last, mark.y - last.y < minimumGap { continue }
            kept.append(mark)
        }
        if let newest = marks.last, kept.last?.year != newest.year {
            while let last = kept.last, newest.y - last.y < minimumGap { kept.removeLast() }
            kept.append(newest)
        }
        return kept
    }

    /// Each year where the drag arrives at its first day.
    static func yearFractions(_ marks: RailMarks) -> [(year: String, fraction: Double)] {
        marks.years.map { (year: $0.label, fraction: $0.fraction) }
    }

    /// Each year where it begins among the days, counted rather than measured:
    /// the fallback until the grid has measured the library.
    static func yearFractions(buckets: [TimelineBucket]) -> [(year: String, fraction: Double)] {
        guard !buckets.isEmpty else { return [] }
        var seen = Set<String>()
        var marks: [(String, Double)] = []
        for (index, bucket) in buckets.enumerated() {
            let year = String(bucket.key.prefix(4))
            guard year.count == 4, !seen.contains(year) else { continue }
            seen.insert(year)
            marks.append((year, Double(index) / Double(buckets.count)))
        }
        return marks
    }

}

#if os(iOS)
/// What of the rail takes touches: all of it while it's out, and while it's
/// away only a band around the thumb that stands in for it.
private struct RailReach: Shape {
    var isOut: Bool
    var thumbY: CGFloat
    var reach: CGFloat
    var width: CGFloat

    func path(in rect: CGRect) -> Path {
        if isOut { return Path(rect) }
        let width = min(width, rect.width)
        let top = max(thumbY - reach, rect.minY)
        let bottom = min(thumbY + reach, rect.maxY)
        return Path(CGRect(x: rect.maxX - width, y: top, width: width, height: max(bottom - top, 0)))
    }
}
#endif

#if os(macOS)
/// A strip of `width` along the trailing edge: where the hidden rail listens
/// for the pointer.
private struct EdgeBand: Shape {
    var width: CGFloat

    func path(in rect: CGRect) -> Path {
        let width = min(width, rect.width)
        return Path(CGRect(x: rect.maxX - width, y: rect.minY, width: width, height: rect.height))
    }
}
#endif

#endif
