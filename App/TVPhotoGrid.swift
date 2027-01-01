#if os(tvOS)
import FrameStationAPI
import FrameStationKit
import SwiftUI
import UIKit

/// How the rest of the screen moves the television's grid.
@MainActor
final class TVGridController {
    fileprivate weak var grid: TVPhotoGrid.Controller?

    /// Starts the screen with a day's date, clear of the tab bar.
    func show(day: String) { grid?.show(day: day) }
    /// Gives the remote to a day's first photo.
    func giveRemote(toDay day: String) { grid?.giveRemote(toDay: day) }
    /// Gives it back to the photo that had it last.
    func giveRemoteBack() { grid?.giveRemoteBack() }
    /// Back to where the page opens.
    func returnToNewest() { grid?.returnToNewest() }
    /// The viewer has gone on to another photo, which is the one to come back to.
    func follow(_ item: TimelineItem) { grid?.follow(item) }
}

/// The library on a television: the phone's order, oldest at the top and open
/// on the newest, so a trip runs forward from day to day.
///
/// A collection view, like the phone's. It was a SwiftUI `LazyVStack`, which
/// offers the remote the whole height of the library and not what's on screen:
/// with 40,000 photos, one press of Up was a search through 13,000 regions,
/// each against all the others, and the app stopped for half a minute. A
/// collection view offers the photos on screen, so a press costs the same in
/// any library.
///
/// Every row is placed before any is drawn, by the Mac grid's layout. A day
/// that hasn't loaded is laid out as squares, so its height changes when its
/// photos' shapes arrive. Nothing on screen moves when that happens: the
/// content is shifted to keep the photo with the remote where it is, and the
/// scroll view's insets take up the difference. See `Controller.relayout`.
struct TVPhotoGrid: UIViewControllerRepresentable {
    let library: UUID
    let buckets: [TimelineBucket]
    let items: [String: [TimelineItem]]
    let badges: FamilyBadges
    let rowHeight: CGFloat
    let headerHeight: CGFloat
    let areaHeaderHeight: CGFloat
    /// Room at the top for the tab bar, or the edge of the picture.
    let topClearance: CGFloat
    /// Whether to ask for the remote on opening. A tab leaves it on the bar.
    let takesRemote: Bool
    let loader: ThumbnailLoader?
    let position: TVTimelinePosition
    /// The years down the side, and whether they're open.
    let timeline: AnyView
    let isTimelineOpen: Bool
    let controller: TVGridController
    let header: (TimelineBucket) -> AnyView
    let areaHeader: (String) -> AnyView
    /// What's under the newest day.
    let end: AnyView
    let load: (String) async -> Void
    let open: (TimelineItem, _ day: [TimelineItem]) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(grid: self) }

    func updateUIViewController(_ view: Controller, context: Context) {
        controller.grid = view
        view.name = context.environment.tvScreenTitle
        view.update(self)
    }

    final class Controller: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
        private enum Anchor {
            case end
            case day(String)
            case photo(Place)
        }

        /// A photo, by its day and its place there. Both, because a photo has
        /// no name until its day has loaded.
        private struct Place {
            let day: String
            let index: Int
            let id: String
        }

        private var grid: TVPhotoGrid
        private let cache = MacGridLayoutCache()
        private var layout = MacGridLayout()
        private let placed = TVGridLayout()
        private lazy var collection = TVGridCollection(frame: .zero, collectionViewLayout: placed)
        private let end: UIHostingController<AnyView>
        private let timeline: TVTimelineHost
        /// What stays where it is on screen when the heights around it change.
        private var anchor = Anchor.end
        /// The photo that has the remote, or had it last. Nil is the newest.
        private var last: Place?
        /// The photo being asked to take the remote. Apart from `last`, since
        /// the system can put it somewhere else on the way.
        private var asked: Place?
        private var hasStarted = false
        /// Where the viewer over this has gone on to. Apart from `last`: coming
        /// back, the system first puts the remote on the photo that was clicked.
        private var followed: Place?
        /// A shared library's, for the row at the end. Empty for your own.
        fileprivate var name = ""
        private var asking: Task<Void, Never>?
        /// The way in from the tab bar. With only a photo or two on a row, Down
        /// from a tab had nothing underneath it and went nowhere.
        private let way = UIFocusGuide()

        private static let bottomClearance: CGFloat = 60

        init(grid: TVPhotoGrid) {
            self.grid = grid
            end = UIHostingController(rootView: grid.end)
            timeline = TVTimelineHost(rootView: grid.timeline)
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            collection.backgroundColor = .clear
            collection.contentInsetAdjustmentBehavior = .never
            collection.showsVerticalScrollIndicator = false
            collection.remembersLastFocusedIndexPath = false
            collection.dataSource = self
            collection.delegate = self
            collection.register(TVPhotoGridCell.self, forCellWithReuseIdentifier: "photo")
            for kind in [TVGridLayout.day, TVGridLayout.area] {
                collection.register(
                    TVPhotoGridCell.self, forSupplementaryViewOfKind: kind, withReuseIdentifier: kind
                )
            }
            view.addSubview(collection)
            addChild(end)
            end.view.backgroundColor = .clear
            end.safeAreaRegions = []
            collection.addSubview(end.view)
            end.didMove(toParent: self)
            addChild(timeline)
            timeline.view.backgroundColor = .clear
            timeline.safeAreaRegions = []
            timeline.onLeft = { [weak self] in self?.grid.position.isOpen = false }
            timeline.isHandingOver = { [weak self] in self?.grid.position.isHandingOver ?? false }
            view.addSubview(timeline.view)
            timeline.didMove(toParent: self)
            way.preferredFocusEnvironments = [collection]
            view.addLayoutGuide(way)
            NSLayoutConstraint.activate([
                way.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                way.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                way.topAnchor.constraint(equalTo: view.topAnchor, constant: grid.topClearance - 20),
                way.heightAnchor.constraint(equalToConstant: 20),
            ])
        }

        /// Only from outside, or Up through the photos would run into it.
        override func didUpdateFocus(
            in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator
        ) {
            super.didUpdateFocus(in: context, with: coordinator)
            collection.keepsOn = context.nextFocusedItem.flatMap { isInside($0, end.view) ? end.view : nil }
            way.isEnabled = !(context.nextFocusedItem.map { isInside($0, view) } ?? false)
        }

        /// The one place the remote is sent to either from. It only goes where
        /// it's asked to from something that holds both.
        override var preferredFocusEnvironments: [UIFocusEnvironment] {
            timeline.isOpen ? [timeline] : [collection]
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            let margin = view.window?.safeAreaInsets.left ?? 0
            var frame = view.bounds
            frame.origin.x = margin
            frame.size.width -= margin + TVTimelineBrowser.closedWidth
            timeline.view.frame = CGRect(
                x: view.bounds.width - TVTimelineBrowser.openWidth, y: 0,
                width: TVTimelineBrowser.openWidth, height: view.bounds.height
            )
            guard collection.frame != frame, frame.width > 0 else { return }
            collection.frame = frame
            relayout()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            wantDays()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            isCovered = false
            guard let place = followed else { return }
            followed = nil
            last = place
            askForPhoto()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            asking?.cancel()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            isCovered = true
        }

        func update(_ new: TVPhotoGrid) {
            grid = new
            guard isViewLoaded else { return }
            end.rootView = AnyView(new.end.environment(\.tvScreenTitle, name))
            timeline.rootView = new.timeline
            if timeline.isOpen != new.isTimelineOpen {
                timeline.isOpen = new.isTimelineOpen
                // Opened from the photos, by going through them in a hurry:
                // the remote is still over there.
                if new.isTimelineOpen { askForRemote { [timeline] in timeline.hasRemote } }
            }
            relayout()
        }

        // MARK: Layout

        private func relayout() {
            guard isViewLoaded, collection.bounds.width > 0 else { return }
            let old = layout
            let new = cache.layout(
                library: grid.library, buckets: grid.buckets, items: grid.items, animatesChanges: false,
                metrics: MacGridMetrics(
                    width: collection.bounds.width, targetHeight: grid.rowHeight,
                    spacing: PhotoGridMetrics.spacing, headerHeight: grid.headerHeight,
                    areaHeaderHeight: grid.areaHeaderHeight, libraryHeaderHeight: 0, bottomClearance: 0
                )
            )
            let endHeight = end.sizeThatFits(
                in: CGSize(width: collection.bounds.width, height: .greatestFiniteMagnitude)
            ).height
            let endFits = endHeight == placed.endHeight
            guard new.revision != old.revision || !endFits else { return }

            let isFirst = old.revision == 0
            let origin = isFirst ? 0 : placed.origin + y(of: anchor, in: old) - y(of: anchor, in: new)
            let isSameShape = old.days.count == new.days.count && zip(old.days, new.days).allSatisfy {
                $0.bucket.key == $1.bucket.key && $0.entries.count == $1.entries.count
            }
            let offset = collection.contentOffset
            layout = new
            placed.layout = new
            placed.origin = origin
            placed.endHeight = endHeight
            if isSameShape {
                placed.invalidateLayout()
                redrawVisible(from: old)
            } else {
                collection.reloadData()
                // Other days, or Personal | All: the same places on screen can
                // be days that haven't been asked for.
                wantedAround = nil
            }
            collection.contentInset = UIEdgeInsets(
                top: grid.topClearance - origin, left: 0, bottom: Self.bottomClearance, right: 0
            )
            end.view.frame = CGRect(
                x: 0, y: origin + new.total, width: collection.bounds.width, height: endHeight
            )
            if isFirst || isAtEnd {
                collection.contentOffset.y = endOffset
            } else if collection.contentOffset != offset {
                collection.contentOffset = offset
            }
            collection.layoutIfNeeded()
            wantDays()
            if !hasStarted, !new.days.isEmpty {
                hasStarted = true
                if grid.takesRemote { askForPhoto() }
            }
        }

        private var isAtEnd: Bool { if case .end = anchor { true } else { false } }

        private var endOffset: CGFloat {
            max(
                placed.origin + layout.total + placed.endHeight + Self.bottomClearance
                    - collection.bounds.height,
                placed.origin - grid.topClearance
            )
        }

        /// How far down a layout something is. A day that has gone is where
        /// the one before it is.
        private func y(of anchor: Anchor, in layout: MacGridLayout) -> CGFloat {
            switch anchor {
            case .end:
                return layout.total
            case .day(let key):
                return section(of: key, in: layout).map { layout.days[$0].start } ?? layout.total
            case .photo(let place):
                guard let path = path(of: place, in: layout) else {
                    return y(of: .day(place.day), in: layout)
                }
                return row(of: path, in: layout)?.y ?? layout.days[path.section].start
            }
        }

        private func section(of key: String, in layout: MacGridLayout) -> Int? {
            layout.dayIndex[key] ?? layout.days.lastIndex { $0.bucket.key <= key }
        }

        private func path(of place: Place, in layout: MacGridLayout) -> IndexPath? {
            guard let section = layout.dayIndex[place.day] else { return nil }
            let entries = layout.days[section].entries
            guard !entries.isEmpty else { return nil }
            let index = entries.firstIndex { $0.id == place.id } ?? min(place.index, entries.count - 1)
            return IndexPath(item: index, section: section)
        }

        private func row(of path: IndexPath, in layout: MacGridLayout) -> MacGridRow? {
            rowIndex(of: path, in: layout).map { layout.rows[$0] }
        }

        private func rowIndex(of path: IndexPath, in layout: MacGridLayout) -> Int? {
            guard layout.days.indices.contains(path.section) else { return nil }
            let day = layout.days[path.section]
            return layout.rows(from: day.start, to: day.start + day.height).first {
                if case .tiles(let range, _) = layout.rows[$0].kind {
                    return layout.rows[$0].day == path.section && range.contains(path.item)
                }
                return false
            }
        }

        // MARK: Loading

        private var wanted: [String] = []
        private var fetching: Set<String> = []
        private var wantedAround: ClosedRange<Int>?
        /// Behind a photo or another tab. Nothing is fetched then: with the NAS
        /// out of reach, a day asked for from here came straight back to be
        /// asked for again, about 1,200 times a second. `viewDidAppear` picks
        /// up where this left off.
        private var isCovered = false

        /// Fetches the days on screen and those a remote could reach next,
        /// nearest first, a few at a time. A day fetched before it's on screen
        /// is already the right shape when it gets there.
        private func wantDays() {
            let top = collection.contentOffset.y - placed.origin
            guard let first = layout.day(at: top),
                  let final = layout.day(at: top + collection.bounds.height) else { return }
            if wantedAround != first...final {
                wantedAround = first...final
                var order = Array(first...final)
                for distance in 1...8 {
                    order += [first - distance, final + distance].filter(layout.days.indices.contains)
                }
                wanted = order.map { layout.days[$0].bucket.key }
            }
            fetch()
        }

        private func fetch() {
            guard !isCovered else { return }
            while fetching.count < 4, let key = wanted.first(where: {
                !fetching.contains($0) && grid.items[$0] == nil
            }) {
                fetching.insert(key)
                Task { [weak self, load = grid.load] in
                    await load(key)
                    // Not there: the NAS couldn't be reached, or the library
                    // was still opening. Asked again, less and less often,
                    // while it's still wanted.
                    var pause = Duration.milliseconds(30)
                    while let self, self.grid.items[key] == nil, self.wanted.contains(key),
                          !self.isCovered {
                        try? await Task.sleep(for: pause)
                        guard self.grid.items[key] == nil else { break }
                        await self.grid.load(key)
                        pause = min(pause * 2, .seconds(8))
                    }
                    self?.fetching.remove(key)
                    self?.fetch()
                }
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) { wantDays() }

        // MARK: Photos

        func numberOfSections(in collectionView: UICollectionView) -> Int { layout.days.count }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            layout.days[section].entries.count
        }

        func collectionView(
            _ collectionView: UICollectionView, cellForItemAt path: IndexPath
        ) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "photo", for: path)
            draw(path, in: cell)
            return cell
        }

        /// A cell made ready before it was needed can be out of date by now:
        /// its day has loaded, and its row is another height.
        func collectionView(
            _ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt path: IndexPath
        ) {
            draw(path, in: cell)
        }

        private func draw(_ path: IndexPath, in cell: UICollectionViewCell) {
            guard let cell = cell as? TVPhotoGridCell else { return }
            let entry = layout.days[path.section].entries[path.item]
            let height = row(of: path, in: layout)?.height ?? grid.rowHeight
            let badge = if case .item(let item) = entry { grid.badges.marks(item) } else { false }
            let drawn = TVPhotoGridCell.Drawn(entry: entry, height: height, familyBadge: badge)
            guard cell.drawn != drawn else { return }
            cell.drawn = drawn
            let size = CGSize(
                width: JustifiedLayout.width(forRatio: entry.aspectRatio, height: Double(height)), height: height
            )
            let loader = grid.loader
            cell.content = { state in
                AnyView(
                    TVPhotoTile(
                        entry: entry, size: size, loader: loader, familyBadge: badge,
                        isFocused: state.isFocused, isPressed: state.isHighlighted
                    )
                    .id(entry.id)
                )
            }
        }

        func collectionView(
            _ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String,
            at path: IndexPath
        ) -> UICollectionReusableView {
            let view = collectionView.dequeueReusableSupplementaryView(
                ofKind: kind, withReuseIdentifier: kind, for: path
            )
            if let cell = view as? TVPhotoGridCell { draw(kind, at: path, in: cell) }
            return view
        }

        private func draw(_ kind: String, at path: IndexPath, in cell: TVPhotoGridCell) {
            let words: AnyView
            if kind == TVGridLayout.day {
                words = grid.header(layout.days[path.section].bucket)
            } else if let row = placed.areaRow(at: path), case .area(let name) = row.kind {
                words = grid.areaHeader(name)
            } else {
                words = AnyView(EmptyView())
            }
            cell.content = { _ in words }
        }

        private func redrawVisible(from old: MacGridLayout) {
            func changed(_ section: Int) -> Bool {
                old.days[section].version != layout.days[section].version
            }
            for path in collection.indexPathsForVisibleItems where changed(path.section) {
                if let cell = collection.cellForItem(at: path) { draw(path, in: cell) }
            }
            for kind in [TVGridLayout.day, TVGridLayout.area] {
                for path in collection.indexPathsForVisibleSupplementaryElements(ofKind: kind)
                where changed(path.section) {
                    if let cell = collection.supplementaryView(forElementKind: kind, at: path)
                        as? TVPhotoGridCell {
                        draw(kind, at: path, in: cell)
                    }
                }
            }
        }

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt path: IndexPath) {
            let day = layout.days[path.section]
            if case .item(let item) = day.entries[path.item] { grid.open(item, day.items) }
        }

        // MARK: The remote

        func indexPathForPreferredFocusedView(in collectionView: UICollectionView) -> IndexPath? {
            if let place = asked ?? last, let path = path(of: place, in: layout) { return path }
            guard let newest = layout.days.last, !newest.entries.isEmpty else { return nil }
            return IndexPath(item: newest.entries.count - 1, section: layout.days.count - 1)
        }

        /// Up and Down go to the next row, always. Left to itself the remote
        /// goes to whatever is straight above or below, and from the right of
        /// a full row that skipped a short one, and the day it was on. From the
        /// page's buttons, over a day or two of only a few photos, it went to
        /// the tab bar.
        func collectionView(
            _ collectionView: UICollectionView, shouldUpdateFocusIn context: UICollectionViewFocusUpdateContext
        ) -> Bool {
            let step = context.focusHeading.contains(.up) ? -1 : context.focusHeading.contains(.down) ? 1 : 0
            guard step != 0 else { return true }
            let current: Int, middle: CGFloat
            if let from = context.previouslyFocusedIndexPath {
                guard let row = rowIndex(of: from, in: layout),
                      let frame = placed.layoutAttributesForItem(at: from)?.frame else { return true }
                (current, middle) = (row, frame.midX)
            } else if step < 0, let from = context.previouslyFocusedItem, isInside(from, end.view) {
                (current, middle) = (layout.rows.count, end.view.frame.maxX)
            } else {
                return true
            }
            var next = current + step
            while layout.rows.indices.contains(next) {
                if case .tiles = layout.rows[next].kind { break }
                next += step
            }
            guard layout.rows.indices.contains(next), case .tiles(let range, _) = layout.rows[next].kind
            else { return true }
            let section = layout.rows[next].day
            if let to = context.nextFocusedIndexPath, to.section == section, range.contains(to.item) {
                return true
            }
            let nearest = range.min { one, other in
                distance(from: middle, to: IndexPath(item: one, section: section))
                    < distance(from: middle, to: IndexPath(item: other, section: section))
            }
            guard let nearest else { return true }
            last = place(at: IndexPath(item: nearest, section: section))
            DispatchQueue.main.async { [weak self] in self?.askForPhoto() }
            return false
        }

        private func distance(from x: CGFloat, to path: IndexPath) -> CGFloat {
            guard let frame = placed.layoutAttributesForItem(at: path)?.frame else { return .infinity }
            return max(frame.minX - x, x - frame.maxX, 0)
        }

        func collectionView(
            _ collectionView: UICollectionView, didUpdateFocusIn context: UICollectionViewFocusUpdateContext,
            with coordinator: UIFocusAnimationCoordinator
        ) {
            guard let path = context.nextFocusedIndexPath, layout.days.indices.contains(path.section) else {
                // Under the photos, on the page's buttons.
                if let next = context.nextFocusedItem, isInside(next, end.view) { anchor = .end }
                return
            }
            let here = place(at: path)
            last = here
            anchor = .photo(here)
            guard let row = row(of: path, in: layout) else { return }
            grid.position.reached(TVPlace(day: here.day, row: row.id, photo: here.id))
        }

        private func isInside(_ item: UIFocusEnvironment, _ view: UIView) -> Bool {
            var environment: UIFocusEnvironment? = item
            while let here = environment {
                if here === view { return true }
                environment = here.parentFocusEnvironment
            }
            return false
        }

        private func place(at path: IndexPath) -> Place {
            let day = layout.days[path.section]
            return Place(day: day.bucket.key, index: path.item, id: day.entries[path.item].id)
        }

        /// The one that had it last, or the newest.
        private func askForPhoto() {
            collection.keepsOn = nil
            asked = nil
            asked = indexPathForPreferredFocusedView(in: collection).map(place(at:))
            if timeline.isOpen {
                timeline.isOpen = false
                grid.position.isOpen = false
            }
            askForRemote { [weak self] in
                guard let self, let path = self.indexPathForPreferredFocusedView(in: self.collection)
                else { return true }
                return self.collection.cellForItem(at: path)?.isFocused == true
            }
        }

        /// Asked until it comes: the system won't move it while it's still
        /// settling somewhere else.
        private func askForRemote(until hasIt: @escaping () -> Bool) {
            asking?.cancel()
            asking = Task { [weak self] in
                for _ in 0..<20 {
                    guard let self, !Task.isCancelled else { return }
                    self.setNeedsFocusUpdate()
                    self.updateFocusIfNeeded()
                    if hasIt() { break }
                    try? await Task.sleep(for: .milliseconds(30))
                }
                if !Task.isCancelled { self?.asked = nil }
            }
        }

        func show(day: String) {
            guard let section = section(of: day, in: layout) else { return }
            asking?.cancel()
            asked = nil
            anchor = .day(day)
            scroll(to: placed.origin + layout.days[section].start - grid.topClearance)
        }

        func giveRemote(toDay day: String) {
            guard let section = section(of: day, in: layout), !layout.days[section].entries.isEmpty
            else { return giveRemoteBack() }
            show(day: day)
            last = place(at: IndexPath(item: 0, section: section))
            askForPhoto()
        }

        func giveRemoteBack() {
            guard let last, let path = path(of: last, in: layout), let row = row(of: path, in: layout) else {
                returnToNewest()
                return askForPhoto()
            }
            anchor = .photo(last)
            scroll(to: placed.origin + row.y + row.height / 2 - collection.bounds.height / 2)
            askForPhoto()
        }

        /// Behind the viewer, so that Back is to the photo that was on screen
        /// and not the one that was clicked, which can be days away by then.
        func follow(_ item: TimelineItem) {
            let id = GridEntry.item(item).id
            guard (followed ?? last)?.id != id, let section = section(holding: id),
                  let index = layout.days[section].entries.firstIndex(where: { $0.id == id }),
                  let row = row(of: IndexPath(item: index, section: section), in: layout) else { return }
            let here = place(at: IndexPath(item: index, section: section))
            followed = here
            anchor = .photo(here)
            let top = placed.origin + row.y
            let seenFrom = collection.contentOffset.y + grid.topClearance
            let seenTo = collection.contentOffset.y + collection.bounds.height - Self.bottomClearance
            if top < seenFrom || top + row.height > seenTo {
                scroll(to: top + row.height / 2 - collection.bounds.height / 2)
            }
        }

        /// The day with a photo in it, nearest first: the viewer goes from one
        /// photo to the next.
        private func section(holding id: String) -> Int? {
            let days = layout.days
            let start = (followed ?? last).flatMap { layout.dayIndex[$0.day] } ?? days.count - 1
            for distance in 0..<max(days.count, 1) {
                for section in Set([start - distance, start + distance]) where days.indices.contains(section) {
                    if days[section].entries.contains(where: { $0.id == id }) { return section }
                }
            }
            return nil
        }

        func returnToNewest() {
            asking?.cancel()
            asked = nil
            last = nil
            anchor = .end
            scroll(to: endOffset)
        }

        private func scroll(to y: CGFloat) {
            collection.setContentOffset(
                CGPoint(x: 0, y: max(min(y, endOffset), placed.origin - grid.topClearance)), animated: false
            )
            collection.layoutIfNeeded()
        }
    }
}

/// The grid's photos, and the page's buttons under them.
private final class TVGridCollection: UICollectionView {
    /// The buttons, while the remote is on them. Given new photos the grid asks
    /// again where the remote goes, and the answer was a photo: a click on All
    /// took the remote off the switch it was on.
    weak var keepsOn: UIView?

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        keepsOn.map { [$0] } ?? super.preferredFocusEnvironments
    }
}

/// A photo, or a line of words, in the television's grid.
///
/// With a hosting controller of its own, not `UIHostingConfiguration`. That
/// one keeps what's in it out of the screen's safe area, and near the edges of
/// a television it pushed a photo out of its cell and over the row beside.
private final class TVPhotoGridCell: UICollectionViewCell {
    struct Drawn: Equatable {
        let entry: GridEntry
        let height: CGFloat
        let familyBadge: Bool
    }

    var drawn: Drawn?
    var content: ((UICellConfigurationState) -> AnyView)? {
        didSet { setNeedsUpdateConfiguration() }
    }
    private let host = UIHostingController(rootView: AnyView(EmptyView()))

    override init(frame: CGRect) {
        super.init(frame: frame)
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.frame = contentView.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(host.view)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func updateConfiguration(using state: UICellConfigurationState) {
        if let content { host.rootView = content(state) }
    }
}

/// A photo in the television's grid, ringed when the remote is on it. The same
/// ring as `FocusLook.photo`.
private struct TVPhotoTile: View {
    let entry: GridEntry
    let size: CGSize
    let loader: ThumbnailLoader?
    let familyBadge: Bool
    let isFocused: Bool
    let isPressed: Bool

    var body: some View {
        Group {
            switch entry {
            case .item(let item): PhotoCell(item: item, loader: loader, size: size, familyBadge: familyBadge)
            case .placeholder: Rectangle().fill(.quaternary)
            }
        }
        .frame(width: size.width, height: size.height)
        .focusRing(isFocused)
        .opacity(isPressed ? 0.8 : 1)
        .animation(.easeOut(duration: 0.15), value: isFocused)
    }
}

/// Puts the rows of a `MacGridLayout` in a collection view.
private final class TVGridLayout: UICollectionViewLayout {
    static let day = "day"
    static let area = "area"

    var layout = MacGridLayout()
    /// Where the oldest day starts. Moves instead of the photos on screen, as
    /// the days above them change height.
    var origin: CGFloat = 0
    var endHeight: CGFloat = 0

    override var collectionViewContentSize: CGSize {
        CGSize(width: collectionView?.bounds.width ?? 0, height: max(origin + layout.total + endHeight, 0))
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        layout.rows(from: rect.minY - origin, to: rect.maxY - origin).flatMap { index in
            let row = layout.rows[index]
            switch row.kind {
            case .library: return [UICollectionViewLayoutAttributes]()
            case .day: return [words(Self.day, IndexPath(item: 0, section: row.day), row)]
            case .area:
                let number = index - firstRow(of: row.day)
                return [words(Self.area, IndexPath(item: number, section: row.day), row)]
            case .tiles(let range, _): return photos(range, in: row)
            }
        }
    }

    override func layoutAttributesForItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard layout.days.indices.contains(path.section) else { return nil }
        let day = layout.days[path.section]
        for index in layout.rows(from: day.start, to: day.start + day.height) {
            let row = layout.rows[index]
            if row.day == path.section, case .tiles(let range, _) = row.kind, range.contains(path.item) {
                return photos(range, in: row)[path.item - range.lowerBound]
            }
        }
        return nil
    }

    override func layoutAttributesForSupplementaryView(
        ofKind kind: String, at path: IndexPath
    ) -> UICollectionViewLayoutAttributes? {
        guard layout.days.indices.contains(path.section) else { return nil }
        if kind == Self.day { return words(kind, path, layout.rows[firstRow(of: path.section)]) }
        return areaRow(at: path).map { words(kind, path, $0) }
    }

    func areaRow(at path: IndexPath) -> MacGridRow? {
        let index = firstRow(of: path.section) + path.item
        guard layout.rows.indices.contains(index), layout.rows[index].day == path.section else { return nil }
        return layout.rows[index]
    }

    /// A day's date, which is its first row.
    private func firstRow(of section: Int) -> Int {
        layout.rows(from: layout.days[section].start, to: layout.days[section].start + 1).lowerBound
    }

    private func words(
        _ kind: String, _ path: IndexPath, _ row: MacGridRow
    ) -> UICollectionViewLayoutAttributes {
        let place = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: kind, with: path)
        place.frame = CGRect(
            x: 0, y: origin + row.y, width: collectionViewContentSize.width, height: row.height
        )
        return place
    }

    private func photos(_ range: Range<Int>, in row: MacGridRow) -> [UICollectionViewLayoutAttributes] {
        let entries = layout.days[row.day].entries
        var x: CGFloat = 0
        return range.map { index in
            let place = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: row.day))
            let width = CGFloat(
                JustifiedLayout.width(forRatio: entries[index].aspectRatio, height: Double(row.height))
            )
            place.frame = CGRect(x: x, y: origin + row.y, width: width, height: row.height)
            x += width + PhotoGridMetrics.spacing
            return place
        }
    }
}
#endif
