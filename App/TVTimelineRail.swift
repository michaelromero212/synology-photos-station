#if os(tvOS)
import FrameStationAPI
import SwiftUI
import UIKit

/// Which day the remote is on, for the timeline down the side.
///
/// An object of its own so that only the rail redraws as the remote moves: in
/// the grid's own state, every press would have laid out the whole library
/// again.
@Observable
@MainActor
final class TVTimelinePosition {
    /// The key of the section holding the photo that has the remote.
    var day: String?
}

/// The library's months, down the right side of a television.
///
/// The phone's scrubber and the Mac's rail are dragged. A remote has nothing
/// to drag with, so here the rail is one thing the remote can be on: Right
/// from the last photo of a row goes to it, Up and Down go through the
/// months, held they speed up, and a swipe covers years. The photos follow.
/// Left, or a click, goes back to them there.
///
/// It stands beside the photos rather than over them, always, and says which
/// month they're from.
struct TVTimelineRail: View {
    let buckets: [TimelineBucket]
    let position: TVTimelinePosition
    /// Take the photos to this section.
    let onGo: (String) -> Void
    /// Back to the photos, at this section.
    let onLeave: (String) -> Void

    static let width: CGFloat = 180

    @State private var isFocused = false
    /// The month chosen on the rail. Nil until it has been moved, when it says
    /// where the photos are.
    @State private var chosen: Int?
    /// The jump waiting for the remote to slow down. See `go`.
    @State private var pending: Task<Void, Never>?
    @State private var lastJump = ContinuousClock.now

    var body: some View {
        let scale = TVTimelineScale(buckets)
        GeometryReader { proxy in
            let height = proxy.size.height
            let current = isFocused ? (chosen ?? scale.stop(ofDay: position.day)) : scale.stop(ofDay: position.day)
            let markerY = scale.stops.indices.contains(current) ? scale.y(of: current, height: height) : 0
            ZStack(alignment: .topTrailing) {
                Color.clear
                TVTimelineYears(scale: scale, height: height, hidingNear: markerY, clear: isFocused ? 44 : 34)
                    .opacity(isFocused ? 1 : 0.7)
                if scale.stops.indices.contains(current) {
                    marker(scale.stops[current].title)
                        .frame(height: 0)
                        .offset(y: markerY)
                }
                TVRailRemote(
                    count: scale.stops.count, current: current,
                    onFocus: { focused in
                        isFocused = focused
                        chosen = nil
                        if !focused { pending?.cancel() }
                    },
                    onMove: { stop in
                        chosen = stop
                        go(to: scale.stops[stop].firstDay)
                    },
                    onLeave: {
                        guard scale.stops.indices.contains(current) else { return }
                        pending?.cancel()
                        // Not moved: back to the day it came from.
                        onLeave(chosen == nil ? (position.day ?? scale.stops[current].firstDay)
                                : scale.stops[current].firstDay)
                    }
                )
                .accessibilityLabel("Timeline")
                .accessibilityValue(scale.stops.indices.contains(current) ? scale.stops[current].title : "")
            }
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .frame(width: Self.width)
        .onDisappear { pending?.cancel() }
    }

    /// The month, beside a line that says where on the rail it is.
    private func marker(_ title: String) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: isFocused ? 30 : 26, weight: .semibold))
                .monospacedDigit()
                .fixedSize()
                .foregroundStyle(isFocused ? .black : .primary)
                .padding(.horizontal, isFocused ? 16 : 0)
                .padding(.vertical, isFocused ? 8 : 0)
                .background {
                    if isFocused {
                        Capsule().fill(.white).shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                    }
                }
            Capsule()
                .fill(.primary)
                .frame(width: isFocused ? 30 : 22, height: isFocused ? 6 : 4)
        }
    }

    /// Moves the photos at most eight times a second. Held down, the remote
    /// names a month faster than that, and laying out every one on the way was
    /// what would have made it lag. The last one always gets there.
    private func go(to day: String) {
        pending?.cancel()
        let gap = Duration.milliseconds(120)
        let since = lastJump.duration(to: .now)
        guard since < gap else {
            lastJump = .now
            onGo(day)
            return
        }
        pending = Task {
            try? await Task.sleep(for: gap - since)
            guard !Task.isCancelled else { return }
            lastJump = .now
            onGo(day)
        }
    }
}

/// Where each month sits on the rail.
struct TVTimelineScale {
    /// A month, or a year where the grid is zoomed out to those.
    struct Stop: Equatable {
        /// "Oct 2026".
        let title: String
        let year: String
        /// Its oldest section, which is the first you come to.
        let firstDay: String
    }

    private(set) var stops: [Stop] = []
    /// Each stop's place, 0 at the top to 1 at the bottom, before years are
    /// given their least height. See `y`.
    private var years: [(year: String, stops: Range<Int>, count: Int)] = []
    private var stopOfMonth: [String: Int] = [:]

    /// Oldest first, as `TimelineStore.buckets` is.
    init(_ buckets: [TimelineBucket]) {
        for bucket in buckets {
            let month = String(bucket.key.prefix(7))
            let year = String(month.prefix(4))
            if stopOfMonth[month] == nil {
                stopOfMonth[month] = stops.count
                stops.append(Stop(title: Self.title(month), year: year, firstDay: bucket.key))
                if years.last?.year == year {
                    years[years.count - 1].stops = years[years.count - 1].stops.lowerBound..<stops.count
                } else {
                    years.append((year, (stops.count - 1)..<stops.count, 0))
                }
            }
            years[years.count - 1].count += bucket.count
        }
    }

    /// The newest where nothing has said, which is where the grid opens.
    func stop(ofDay day: String?) -> Int {
        day.flatMap { stopOfMonth[String($0.prefix(7))] } ?? stops.count - 1
    }

    /// A year takes its share of the rail by how much is in it, but never less
    /// than its label needs while there's room for that.
    private func spans(height: CGFloat) -> [(start: CGFloat, height: CGFloat)] {
        let total = max(years.reduce(0) { $0 + $1.count }, 1)
        let least = min(Self.labelHeight, height / CGFloat(max(years.count, 1)))
        let spare = max(height - least * CGFloat(years.count), 0)
        var start: CGFloat = 0
        return years.map { year in
            let own = least + spare * CGFloat(year.count) / CGFloat(total)
            defer { start += own }
            return (start, own)
        }
    }

    static let labelHeight: CGFloat = 38

    func y(of stop: Int, height: CGFloat) -> CGFloat {
        guard let index = years.firstIndex(where: { $0.stops.contains(stop) }) else { return 0 }
        let span = spans(height: height)[index], months = years[index].stops
        return span.start + span.height * (CGFloat(stop - months.lowerBound) + 0.5) / CGFloat(months.count)
    }

    /// Each year's name and where its first month begins, leaving out any that
    /// would land on the one before.
    func yearMarks(height: CGFloat) -> [(year: String, y: CGFloat)] {
        var last = -CGFloat.infinity
        return zip(years, spans(height: height)).compactMap { year, span in
            let y = span.start + min(span.height, Self.labelHeight) / 2
            guard y - last >= Self.labelHeight - 6 else { return nil }
            last = y
            return (year.year, y)
        }
    }

    private static let months = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]

    private static func title(_ month: String) -> String {
        guard month.count == 7, let number = Int(month.suffix(2)), (1...12).contains(number)
        else { return month }
        return "\(months[number - 1]) \(month.prefix(4))"
    }
}

/// The years and a tick for each month.
private struct TVTimelineYears: View {
    let scale: TVTimelineScale
    let height: CGFloat
    /// The marker's place, which a year's name keeps clear of.
    let hidingNear: CGFloat
    let clear: CGFloat

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Canvas { context, size in
                for stop in scale.stops.indices {
                    let y = scale.y(of: stop, height: height)
                    context.fill(
                        Path(CGRect(x: size.width - 8, y: y - 1, width: 8, height: 2)),
                        with: .color(.white.opacity(0.3))
                    )
                }
            }
            ForEach(scale.yearMarks(height: height), id: \.year) { mark in
                Text(mark.year)
                    .font(.system(size: 24, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(height: 0)
                    .padding(.trailing, 32)
                    .offset(y: mark.y)
                    .opacity(abs(mark.y - hidingNear) < clear ? 0 : 1)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// What holds the remote on the rail, and reads it.
///
/// UIKit's, because SwiftUI's `onMoveCommand` says that a direction was
/// pressed and nothing of one being held, or how far a finger went.
private struct TVRailRemote: UIViewRepresentable {
    let count: Int
    let current: Int
    let onFocus: (Bool) -> Void
    let onMove: (Int) -> Void
    let onLeave: () -> Void

    func makeUIView(context: Context) -> Control { Control() }

    func updateUIView(_ view: Control, context: Context) {
        view.count = count
        if !view.isMoving { view.stop = current }
        view.onFocus = onFocus
        view.onMove = onMove
        view.onLeave = onLeave
    }

    static func dismantleUIView(_ view: Control, coordinator: ()) { view.letGo() }

    final class Control: UIView, UIGestureRecognizerDelegate {
        var count = 0
        var stop = 0
        var onFocus: (Bool) -> Void = { _ in }
        var onMove: (Int) -> Void = { _ in }
        var onLeave: () -> Void = {}
        /// Held or swiped just now, so this knows better than the view does
        /// where it is.
        var isMoving: Bool { held != nil || swiping }

        private var held: Task<Void, Never>?
        private var swiping = false
        private var swipeStart = 0
        private var hasAskedToLeave = false
        /// Moved since the remote came to it. Not moved, Left is just Left, to
        /// the photo across from it.
        private var hasMoved = false
        private var pan: UIPanGestureRecognizer?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isAccessibilityElement = true
            let pan = UIPanGestureRecognizer(target: self, action: #selector(swiped))
            pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
            pan.delegate = self
            addGestureRecognizer(pan)
            self.pan = pan
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override var canBecomeFocused: Bool { count > 1 }

        override func didUpdateFocus(
            in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator
        ) {
            super.didUpdateFocus(in: context, with: coordinator)
            hasAskedToLeave = false
            hasMoved = false
            if !isFocused { letGo() }
            onFocus(isFocused)
        }

        /// Up and Down are the months here, not a way off. Left goes back to
        /// the month chosen rather than to whichever photo is across from the
        /// middle of the rail; asked twice, it just goes.
        override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
            guard isFocused, context.previouslyFocusedItem === self else { return true }
            if !context.focusHeading.isDisjoint(with: [.up, .down]) { return false }
            if context.focusHeading.contains(.left) {
                if swiping { return false }
                if hasMoved, !hasAskedToLeave {
                    hasAskedToLeave = true
                    DispatchQueue.main.async { [weak self] in self?.onLeave() }
                    return false
                }
            }
            return true
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            switch presses.first?.type {
            case .upArrow: hold(-1)
            case .downArrow: hold(1)
            case .select: onLeave()
            default: super.pressesBegan(presses, with: event)
            }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            switch presses.first?.type {
            case .upArrow, .downArrow: letGo()
            case .select: break
            default: super.pressesEnded(presses, with: event)
            }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            letGo()
            super.pressesCancelled(presses, with: event)
        }

        func letGo() {
            held?.cancel()
            held = nil
        }

        /// One month for a press. Held, a month at a time and then faster.
        private func hold(_ direction: Int) {
            letGo()
            // The finger is still on the pad while it clicks, and any drift
            // would be a swipe that stopped the hold.
            pan?.isEnabled = false
            pan?.isEnabled = true
            swiping = false
            move(to: stop + direction)
            held = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                var steps = 0
                while !Task.isCancelled, let self {
                    self.move(to: self.stop + direction * (steps < 10 ? 1 : steps < 25 ? 2 : 4))
                    steps += 1
                    try? await Task.sleep(for: .milliseconds(90))
                }
            }
        }

        private func move(to target: Int) {
            let next = target.clamped(to: 0...max(count - 1, 0))
            guard next != stop else { return }
            stop = next
            hasMoved = true
            hasAskedToLeave = false
            onMove(next)
        }

        override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let moved = pan.translation(in: self)
            return isFocused && held == nil && abs(moved.y) > abs(moved.x)
        }

        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        /// A finger the length of the remote's pad covers about a quarter of
        /// the library, and never less than six months.
        @objc private func swiped(_ pan: UIPanGestureRecognizer) {
            switch pan.state {
            case .began:
                letGo()
                swiping = true
                swipeStart = stop
            case .changed:
                let perSwipe = max(Double(count) / 4, 6)
                move(to: swipeStart + Int((pan.translation(in: self).y / 1000 * perSwipe).rounded()))
            default:
                swiping = false
            }
        }
    }
}
#endif
