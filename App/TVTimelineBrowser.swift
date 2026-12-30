#if os(tvOS)
import FrameStationAPI
import SwiftUI
import UIKit

/// A photo in the television's grid: its section, its row and itself.
struct TVPlace: Equatable {
    let day: String
    let row: String
    let photo: String
}

/// Where the remote is among the photos, and whether the timeline is open.
///
/// An object of its own so that only the timeline redraws as the remote moves:
/// in the grid's own state, every press would have laid out the whole library
/// again.
@Observable
@MainActor
final class TVTimelinePosition {
    /// The photo that has the remote, or had it last. Nil is the newest.
    private(set) var place: TVPlace?
    /// The list of years is up, and has the remote.
    var isOpen = false
    /// The remote has been sent to a line of the list and isn't there yet. Up
    /// and Down meanwhile are for the line it's on its way to, so the list
    /// takes them instead. See `TVTimelineList.take`.
    @ObservationIgnored var isHandingOver = false

    /// When the remote last reached each of the rows just passed.
    @ObservationIgnored private var passed: [(row: String, at: ContinuousClock.Instant)] = []

    /// The remote reached a photo. Going through rows in a hurry, which is Up
    /// or Down held or a few quick swipes, opens the timeline, as in Apple's
    /// Photos on a television. Told by how fast the rows go by rather than by
    /// the press, so that it's the same for every way of doing it.
    func reached(_ new: TVPlace) {
        place = new
        guard !isOpen, passed.last?.row != new.row else { return }
        let now = ContinuousClock.now
        passed.removeAll { $0.at.duration(to: now) > .milliseconds(1500) }
        passed.append((new.row, now))
        // Pressing over and over by hand is about four a second.
        guard passed.count >= 8 else { return }
        passed = []
        isOpen = true
    }

    func reset() {
        place = nil
        passed = []
        isOpen = false
    }
}

/// The library's years and months, down the right side of a television.
///
/// Closed, it says where you are, in type that reads from a couch: every year,
/// with the one on screen large and its month under it. Open, it's a list of
/// years and the months of the one chosen, each a full-size line the remote
/// goes through as it does any list, and the photos follow. A click or Left
/// stays there; Back returns to the photo it was opened from.
///
/// The list slides out of the years at the edge of the screen and back into
/// them, on glass the photos show through.
///
/// It replaced a thin rail moved a month at a time, which was hard to get to
/// and hard to read.
struct TVTimelineBrowser: View {
    let buckets: [TimelineBucket]
    let position: TVTimelinePosition
    /// Take the photos to this section.
    let onGo: (String) -> Void
    /// Give the remote to this section's first photo.
    let onLeave: (String) -> Void
    /// Give it back to the photo it came from.
    let onReturn: () -> Void

    /// The years beside the photos, to the edge of the screen.
    static let closedWidth: CGFloat = 290
    /// The open list and the shade it stands in. What this is drawn in is
    /// always as wide as this: narrowed as the list closed, it cut the list off
    /// in one frame instead of letting it leave.
    static let openWidth: CGFloat = 1100

    var body: some View {
        TVTimelineList(
            years: TVTimelineYear.all(in: buckets), position: position,
            onGo: onGo, onLeave: onLeave, onReturn: onReturn
        )
    }
}

/// A year, and its months with photos in them. Oldest first, as the grid is.
struct TVTimelineYear: Identifiable, Equatable {
    struct Month: Identifiable, Equatable {
        /// "2026-10", or "2026" where the grid is zoomed out to years.
        let id: String
        let name: String
        /// Its oldest section, which is the first you come to.
        let firstDay: String
    }

    let id: String
    var months: [Month]

    static func all(in buckets: [TimelineBucket]) -> [TVTimelineYear] {
        var years: [TVTimelineYear] = []
        for bucket in buckets {
            let month = String(bucket.key.prefix(7)), year = String(bucket.key.prefix(4))
            if years.last?.id != year { years.append(TVTimelineYear(id: year, months: [])) }
            guard years[years.count - 1].months.last?.id != month else { continue }
            years[years.count - 1].months.append(
                Month(id: month, name: name(of: month), firstDay: bucket.key)
            )
        }
        return years
    }

    private static let names = Calendar.autoupdatingCurrent.standaloneMonthSymbols

    private static func name(of month: String) -> String {
        guard month.count == 7, let number = Int(month.suffix(2)), names.indices.contains(number - 1)
        else { return "" }
        return names[number - 1]
    }
}

private struct TVTimelineList: View {
    let years: [TVTimelineYear]
    let position: TVTimelinePosition
    let onGo: (String) -> Void
    let onLeave: (String) -> Void
    let onReturn: () -> Void

    private enum Line: Hashable {
        case year(String)
        case month(String)
    }

    @FocusState private var line: Line?
    /// The line the remote has been sent to, until it's there.
    @State private var sentTo: Line?
    @State private var sending: Task<Void, Never>?
    /// The month the photos are at. Nil until something else is chosen, when
    /// they're where the remote left them.
    @State private var chosen: String?
    /// The jump waiting for the remote to slow down. See `go`.
    @State private var pending: Task<Void, Never>?
    @State private var lastJump = ContinuousClock.now

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var month: String {
        chosen ?? position.place.map { String($0.day.prefix(7)) } ?? years.last?.months.last?.id ?? ""
    }
    private var year: String { String(month.prefix(4)) }

    var body: some View {
        ZStack(alignment: .trailing) {
            shade.opacity(position.isOpen ? 1 : 0)
            // Not gone while the list is open, only clear: it keeps the remote
            // until a line on its way in can take it. With nowhere to be, the
            // remote lost whatever was pressed in between.
            closed
                .disabled(position.isOpen && line != nil)
            if position.isOpen {
                open
                    // One piece: closed as the year changed, the last year's
                    // months stayed behind in the air as the list slid away.
                    .geometryGroup()
                    // The glass moves and doesn't fade: half clear, it stops
                    // being glass, and came up as a gray slab that turned into
                    // glass at the end.
                    .transition(reduceMotion ? .opacity : .offset(x: Self.width + Self.margin * 2))
                    .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .animation(
            position.isOpen ? .spring(duration: 0.5, bounce: 0.14) : .spring(duration: 0.4, bounce: 0),
            value: position.isOpen
        )
        // Nil, Back is the grid's own.
        .onExitCommand(perform: position.isOpen ? goBack : nil)
        .onMoveCommand { direction in
            // Pressed again before the last press got the remote anywhere, so
            // it counts from where that one was going.
            guard position.isOpen else { return }
            switch (direction, sentTo ?? line) {
            case (.up, _) where sentTo != nil: step(-1)
            case (.down, _) where sentTo != nil: step(1)
            // Not while it's opening: Right, held to the end of a row, went on
            // through the years to the months.
            case (.right, .year) where sentTo == nil: if !(years.first { $0.id == year }?.months.first?.name.isEmpty ?? true) { take(.month(month)) }
            case (.left, .month): take(.year(year))
            case (.left, .year): leave()
            default: break
            }
        }
        .onChange(of: position.isOpen) { _, isOpen in
            pending?.cancel()
            arrived()
            if isOpen {
                chosen = nil
                take(.year(year))
            } else {
                line = nil
                pending = Task {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    chosen = nil
                }
            }
        }
        // Closed on another month, the years say that one until the remote has
        // reached its photos, or a second later if it never does. They went
        // back to the old one for a moment first.
        .onChange(of: position.place) { if !position.isOpen { chosen = nil } }
        .onDisappear {
            pending?.cancel()
            arrived()
        }
    }

    /// Darker toward the edge, so white type reads on the glass whatever photo
    /// is behind it, and the glass itself can stay clear.
    private var shade: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black.opacity(0.28), location: 0.45),
                .init(color: .black.opacity(0.42), location: 1),
            ],
            startPoint: .leading, endPoint: .trailing
        )
        .allowsHitTesting(false)
    }

    // MARK: Closed

    private var closed: some View {
        // Right from the end of a row comes here, and it opens.
        Button { position.isOpen = true } label: {
            VStack(alignment: .trailing, spacing: 0) {
                ForEach(shownYears) { item in
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(item.id)
                            .font(.system(size: item.id == year ? 46 : 25, weight: item.id == year ? .bold : .medium))
                            .foregroundStyle(item.id == year ? .primary : .secondary)
                            .monospacedDigit()
                        if item.id == year, let name = item.months.first(where: { $0.id == month })?.name,
                           !name.isEmpty {
                            Text(name)
                                .font(.system(size: 27, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxHeight: 74)
                    .layoutPriority(item.id == year ? 1 : 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .padding(.trailing, 140)
            .padding(.top, 150)
            .padding(.bottom, 50)
            // Out of the way before the list gets to where they are, and back
            // once it has gone.
            .opacity(position.isOpen ? 0 : 1)
            .animation(
                position.isOpen ? .easeOut(duration: 0.12) : .easeOut(duration: 0.25).delay(0.15),
                value: position.isOpen
            )
            .frame(width: TVTimelineBrowser.closedWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(Quiet(onFocus: { position.isOpen = true }))
        .accessibilityLabel("Timeline")
        .accessibilityValue(year)
    }

    /// Every year while there's room, and past that every second or third, and
    /// always the one you're in.
    private var shownYears: [TVTimelineYear] {
        let step = (years.count + 19) / 20
        guard step > 1 else { return years }
        return years.enumerated().filter { ($0.offset % step == 0) || $0.element.id == year }.map(\.element)
    }

    // MARK: Open

    private static let yearsWidth: CGFloat = 240
    private static let monthsWidth: CGFloat = 310
    private static let padding: CGFloat = 20
    private static let margin: CGFloat = 70
    private static let fade: CGFloat = 64
    /// The glass, with both lists on it.
    private static let width = yearsWidth + monthsWidth + padding * 2

    /// None when the grid is zoomed out to years.
    private var hasMonths: Bool { years.contains { $0.months.contains { !$0.name.isEmpty } } }

    private var open: some View {
        HStack(alignment: .center, spacing: 0) {
            column(
                years.map { ($0.id, $0.id) }, at: year, size: 48, height: 76,
                hasRemote: isOnYear, line: { .year($0) }
            )
            .frame(width: Self.yearsWidth)
            if hasMonths {
                ZStack {
                    column(
                        (years.first { $0.id == year }?.months ?? []).filter { !$0.name.isEmpty }
                            .map { ($0.id, $0.name) },
                        at: month, size: 35, height: 62, hasRemote: isOnMonth, line: { .month($0) }
                    )
                    // Another year's months are another list. The last ones go
                    // first: fading through each other, the names were a blur.
                    .id(year)
                    .transition(.asymmetric(
                        insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.07)),
                        removal: .opacity.animation(.easeOut(duration: 0.07))
                    ))
                }
                .frame(width: Self.monthsWidth)
                .animation(.default, value: year)
            }
        }
        .padding(.horizontal, Self.padding)
        // Glass the photos show through, clear of the tab bar. What makes it
        // readable is the shade behind it: tinted dark instead, it was a black
        // slab.
        .background {
            Color.clear.glassBackground(
                in: RoundedRectangle(cornerRadius: 56, style: .continuous),
                interactive: false, fallback: .regularMaterial
            )
        }
        .padding(.top, 150)
        .padding(.bottom, 50)
        .padding(.trailing, Self.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .environment(\.colorScheme, .dark)
        .onChange(of: line) { _, line in
            if line == sentTo { arrived() }
            switch line {
            case .year(let id) where id != year:
                go(to: years.first { $0.id == id }?.months.first)
            case .month(let id) where id != month:
                go(to: years.flatMap(\.months).first { $0.id == id })
            default: break
            }
        }
    }

    private var isOnYear: Bool { if case .year = line { true } else { false } }
    private var isOnMonth: Bool { if case .month = line { true } else { false } }

    /// A list, and the highlight on it: one capsule that goes from line to line
    /// with the remote, white while the remote is in this list and faint while
    /// it's in the other. Each line used to have its own, and it blinked from
    /// one to the next.
    private func column(
        _ items: [(id: String, title: String)], at current: String, size: CGFloat, height: CGFloat,
        hasRemote: Bool, line of: @escaping (String) -> Line
    ) -> some View {
        let gap: CGFloat = 4
        let index = items.firstIndex { $0.id == current }
        let title = { (item: (id: String, title: String)) in
            Text(item.title)
                .font(.system(size: size, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: height)
        }
        let highlight = Capsule()
            .frame(height: height)
            .scaleEffect(hasRemote ? 1.04 : 1)
            .offset(y: CGFloat(index ?? 0) * (height + gap))
            .animation(.spring(duration: 0.26, bounce: 0.12), value: index)
            .opacity(index == nil ? 0 : 1)
        return GeometryReader { proxy in ScrollViewReader { scroller in
            ScrollView {
                VStack(spacing: gap) {
                    ForEach(items, id: \.id) { item in
                        Button(action: leave) {
                            title(item)
                                .foregroundStyle(.white.opacity(item.id == current ? 1 : 0.8))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(ListLine())
                        .focused($line, equals: of(item.id))
                        .id(item.id)
                    }
                }
                .background(alignment: .top) {
                    highlight
                        .foregroundStyle(.white.opacity(hasRemote ? 1 : 0.2))
                        .shadow(color: .black.opacity(hasRemote ? 0.3 : 0), radius: 14, y: 6)
                }
                // Black wherever the highlight is, and only there. Changed line
                // by line, the next one was black before the white got to it.
                .overlay {
                    VStack(spacing: gap) { ForEach(items, id: \.id) { title($0) } }
                        .foregroundStyle(.black)
                        .mask(alignment: .top) { highlight }
                        .opacity(hasRemote ? 1 : 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .animation(.easeOut(duration: 0.16), value: hasRemote)
                .padding(.vertical, Self.fade)
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity)
                .frame(minHeight: proxy.size.height)
            }
            .scrollIndicators(.hidden)
            // Gone before they reach the edge of the glass. The first line and
            // the last stop short of it, so the highlight on them is whole.
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fade)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fade)
                }
            }
            .onAppear { scroller.scrollTo(current, anchor: .center) }
        } }
    }

    /// Moves the remote to a line. Asked until it's there to take it.
    ///
    /// Never for a line that has gone. Up right after Right used to move the
    /// year while the remote was still on its way to that year's months, and
    /// asked for one that wasn't there any more, the remote went to the top of
    /// the list and took the photos to the oldest year.
    private func take(_ target: Line) {
        sending?.cancel()
        sentTo = target
        position.isHandingOver = true
        sending = Task {
            for _ in 0..<20 {
                guard !Task.isCancelled else { return }
                guard position.isOpen, line != target, lines(beside: target).contains(target) else { break }
                line = target
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard !Task.isCancelled else { return }
            arrived()
        }
    }

    private func arrived() {
        sending?.cancel()
        sentTo = nil
        position.isHandingOver = false
    }

    /// The next line up or down from the one the remote is on its way to.
    private func step(_ by: Int) {
        guard let sentTo else { return }
        let lines = lines(beside: sentTo)
        guard let at = lines.firstIndex(of: sentTo), lines.indices.contains(at + by) else { return }
        take(lines[at + by])
    }

    /// The column a line is in, as it is now.
    private func lines(beside line: Line) -> [Line] {
        switch line {
        case .year: years.map { .year($0.id) }
        case .month: (years.first { $0.id == year }?.months ?? []).map { .month($0.id) }
        }
    }

    private func goBack() {
        pending?.cancel()
        chosen = nil
        onReturn()
    }

    private func leave() {
        pending?.cancel()
        guard let chosen, let found = years.flatMap(\.months).first(where: { $0.id == chosen })
        else { return onReturn() }
        onLeave(found.firstDay)
    }

    /// Moves the photos at most eight times a second. Held down, the remote
    /// names a year faster than that, and laying out every one on the way
    /// would make it lag. The last one always gets there.
    private func go(to month: TVTimelineYear.Month?) {
        guard let month else { return }
        chosen = month.id
        pending?.cancel()
        let gap = Duration.milliseconds(120)
        let since = lastJump.duration(to: .now)
        guard since < gap else {
            lastJump = .now
            onGo(month.firstDay)
            return
        }
        pending = Task {
            try? await Task.sleep(for: gap - since)
            guard !Task.isCancelled else { return }
            lastJump = .now
            onGo(month.firstDay)
        }
    }
}

/// Draws nothing of its own, and says when the remote comes.
private struct Quiet: ButtonStyle {
    let onFocus: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background { Watch(onFocus: onFocus) }
    }

    private struct Watch: View {
        let onFocus: () -> Void
        @Environment(\.isFocused) private var isFocused

        var body: some View {
            Color.clear.onChange(of: isFocused) { _, focused in if focused { onFocus() } }
        }
    }
}

/// A year or a month. The list draws the highlight; see `column`.
private struct ListLine: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// Keeps the remote on the timeline while it's open.
///
/// Up from the first year would have gone to the tab bar, which takes the grid
/// back to the newest, and Left to whichever photo was across from it. So
/// moves out of here by direction are refused; SwiftUI hears of those as move
/// commands, and hands the remote over itself.
final class TVTimelineHost: UIHostingController<AnyView> {
    var isOpen = false
    /// The list has sent the remote to a line, and it isn't there yet.
    var isHandingOver: () -> Bool = { false }
    /// The remote has gone back to the photos.
    var onLeft: () -> Void = {}

    var hasRemote: Bool {
        guard let item = UIFocusSystem.focusSystem(for: self)?.focusedItem else { return false }
        return isInside(item)
    }

    private func isInside(_ item: UIFocusItem) -> Bool {
        var environment: UIFocusEnvironment? = item
        while let here = environment {
            if here === self || here === view { return true }
            environment = here.parentFocusEnvironment
        }
        return false
    }

    override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
        guard isOpen, let from = context.previouslyFocusedItem, isInside(from) else {
            // Coming here opens it, so only Right does, from the end of a
            // row. Not the system finding the remote a place to be.
            if !isOpen, let next = context.nextFocusedItem, isInside(next),
               !context.focusHeading.contains(.right) { return false }
            return super.shouldUpdateFocus(in: context)
        }
        if !context.focusHeading.isDisjoint(with: [.left, .right]) { return false }
        if !context.focusHeading.isDisjoint(with: [.up, .down]),
           isHandingOver() || !(context.nextFocusedItem.map { isInside($0) && isSameColumn(from, $0) } ?? false) {
            return false
        }
        return super.shouldUpdateFocus(in: context)
    }

    private func isSameColumn(_ one: UIFocusItem, _ other: UIFocusItem) -> Bool {
        guard let a = one.focusItemContainerFrame(in: view), let b = other.focusItemContainerFrame(in: view)
        else { return true }
        return abs(a.midX - b.midX) < 100
    }

    override func didUpdateFocus(
        in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator
    ) {
        super.didUpdateFocus(in: context, with: coordinator)
        guard isOpen, let from = context.previouslyFocusedItem, isInside(from),
              let next = context.nextFocusedItem, !isInside(next) else { return }
        onLeft()
    }
}

extension UIFocusItem {
    /// Its frame in a view, for an item of any kind.
    fileprivate func focusItemContainerFrame(in view: UIView) -> CGRect? {
        if let own = self as? UIView { return own.convert(own.bounds, to: view) }
        var environment: UIFocusEnvironment? = parentFocusEnvironment
        while let here = environment {
            if let space = here.focusItemContainer?.coordinateSpace { return space.convert(frame, to: view) }
            environment = here.parentFocusEnvironment
        }
        return nil
    }
}
#endif
