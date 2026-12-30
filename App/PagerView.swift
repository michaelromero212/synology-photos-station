import FrameStationAPI
import Observation
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Which page the viewer is on.
///
/// An observable rather than a plain `@State` on the viewer because the pages
/// are hosted inside UIKit view controllers built once and kept. They need to
/// notice becoming current — a video three swipes away must not be playing —
/// and reading it from here lets them, without the pager rebuilding every
/// page's root view on each change.
@Observable
@MainActor
final class PagerFocus {
    var currentID: UUID

    /// The page a swipe is on its way to, from the moment it starts moving
    /// until it lands or springs back. Nil at rest.
    ///
    /// `currentID` only changes once a swipe has landed, which is the right
    /// moment for most things and too late for some. A clip's transport is
    /// drawn over the whole viewer rather than on its page, so it stayed up
    /// over the photo coming in until the swipe had settled — up to a second
    /// after the photo arrived. Read against this, it goes as the swipe begins.
    fileprivate(set) var heading: TimelineItem?

    /// Whether the next move should cut straight to its page instead of
    /// sliding there. Consumed by the move it applies to.
    ///
    /// Set only by `cut(to:)`. Ignored by observation because it only ever
    /// changes together with `currentID`, which is what triggers the move.
    @ObservationIgnored fileprivate(set) var cutsNextMove = false

    init(currentID: UUID) {
        self.currentID = currentID
    }

    /// Goes to a page with no slide — the way one video follows another.
    ///
    /// A player moving to the next clip is not the same act as a person
    /// swiping to the next photograph. The slide says "you moved along the
    /// library"; between two videos it put a quarter-second of the first
    /// sliding off and the second sliding on — both still frames — in the
    /// middle of what should read as one continuous watch.
    func cut(to id: UUID) {
        cutsNextMove = true
        currentID = id
    }

    fileprivate func consumeCut() -> Bool {
        defer { cutsNextMove = false }
        return cutsNextMove
    }
}

#if os(iOS)
/// Exists only to tell the coordinator when it has joined the navigation
/// hierarchy. There is no representable callback for that, and it is the moment
/// the back-swipe can be claimed.
private final class HostedPageViewController: UIPageViewController {
    var onAppear: (() -> Void)?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onAppear?()
    }
}

/// One page, which knows whose it is after the coordinator has let go of it.
private final class PageController<Page: View>: UIHostingController<Page> {
    var itemID: UUID?
}

/// A pager that can actually be told where to go.
///
/// `TabView(.page)` cannot, and that is why video auto-advance dead-ended: it
/// materialises pages lazily, and setting its selection to a page it has not
/// built does nothing at all. The trace was unambiguous — the outgoing page
/// deselected, the incoming one never appeared, never loaded, and the viewer
/// sat on a frame with no player. No amount of deferring the assignment or
/// forcing view identity helps, because the destination does not exist.
///
/// `UIPageViewController` navigates by view controller rather than by tag, so
/// "go to this one" always has something to go to. It also asks its data source
/// for the pages either side as soon as it settles, which is the hook
/// preloading needs: the next video can start buffering while the current one
/// is still playing. `TabView` gives no such signal — in a full session it
/// built exactly one page.
///
/// The paging gesture is the same `UIScrollView` one either way, so the zoom
/// hand-off this viewer depends on is unchanged: a pinched photo keeps the drag
/// until its own content runs out, then the pager takes over.
struct PagerView<Page: View>: UIViewControllerRepresentable {
    /// A drag down that puts the viewer away — see `ViewerStage`.
    struct DismissDrag {
        /// Asked as a drag starts. False while a photo is zoomed, when a drag
        /// down means looking at another part of it.
        let canBegin: () -> Bool
        let onChange: (CGSize) -> Void
        /// With the translation and the velocity at release.
        let onEnd: (CGSize, CGSize) -> Void
    }

    let items: [TimelineItem]
    let focus: PagerFocus
    /// Clear rather than black behind the pages, for a viewer over the grid:
    /// the black there is a layer of its own, which a drag fades.
    var transparent = false
    var dismissDrag: DismissDrag?
    @ViewBuilder let page: (TimelineItem) -> Page

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = HostedPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 12]
        )
        // At appear rather than in `updateUIViewController`: the controller is
        // not in the navigation hierarchy yet when the representable first
        // updates, so `navigationController` is nil and the swipe stays stolen.
        controller.onAppear = { [weak controller] in
            guard let controller else { return }
            context.coordinator.claimHorizontalDrags(in: controller)
            context.coordinator.installDismissDrag(on: controller)
        }
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.view.backgroundColor = transparent ? .clear : .black

        if let start = context.coordinator.controller(for: focus.currentID) {
            controller.setViewControllers([start], direction: .forward, animated: false)
        }
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.parent = self

        // Never while a swipe is in flight, and this is the whole reason
        // backwards paging appeared broken.
        //
        // During an interactive transition `viewControllers.first` already
        // reports the *incoming* page, so any SwiftUI update mid-drag — and a
        // playing video causes plenty — saw a controller that didn't match
        // `focus`, decided the pager was in the wrong place, and called
        // `setViewControllers` back to where the swipe started. The drag was
        // being canceled by its own view update, a frame before it committed.
        guard !context.coordinator.isTransitioning else { return }

        guard let target = context.coordinator.controller(for: focus.currentID) else { return }
        let showing = controller.viewControllers?.first
        guard showing !== target else { return }

        // Direction matters for more than polish: paging backwards with a
        // forward animation looks like the library jumped somewhere else.
        let from = showing.flatMap { context.coordinator.index(of: $0) } ?? 0
        let to = context.coordinator.index(of: target) ?? 0
        // A cut when one video is following another — see `PagerFocus.cut`.
        controller.setViewControllers(
            [target], direction: to >= from ? .forward : .reverse,
            animated: !focus.consumeCut()
        )
        context.coordinator.keepPages(near: focus.currentID)
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource,
                             UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: PagerView
        /// The page on screen and those close to it, kept so that paging back
        /// finds them as they were. See `keepPages`.
        private var kept: [UUID: PageController<Page>] = [:]
        /// How many are kept each side.
        private let reach = 2
        /// Every page there still is. UIKit holds on to a page or two of its
        /// own, and handed a second one for the same photo it would show the
        /// one while the viewer looked for the other.
        private let alive = NSMapTable<NSUUID, PageController<Page>>.strongToWeakObjects()
        private var dismissPan: UIPanGestureRecognizer?
        private weak var pagingPan: UIPanGestureRecognizer?

        /// True from the moment a swipe starts moving a page until it lands or
        /// springs back. `updateUIViewController` must keep its hands off the
        /// pager for that whole window.
        private(set) var isTransitioning = false

        init(_ parent: PagerView) {
            self.parent = parent
        }

        /// Gives horizontal drags to the pager, and leaves everything else alone.
        ///
        /// Paging backwards was broken and this is why: the zoom navigation
        /// transition installs an interactive dismiss that takes a rightward
        /// drag before the pager's scroll view ever sees it. The data source was
        /// never even asked for the previous page — swiping right from a video
        /// popped the whole viewer back to the grid.
        ///
        /// Rather than switching either gesture off, the dismiss ones are made
        /// to *wait* for the pager's pan to fail. A horizontal drag is one the
        /// pan recognizes, so it pages; a vertical drag is one it fails, so the
        /// dismiss runs. That is Photos' split exactly — sideways moves between
        /// photos, downwards puts them away — and it keeps the zoom animation,
        /// which is the whole reason the transition is there.
        func claimHorizontalDrags(in controller: UIPageViewController) {
            guard let pan = controller.view.subviews
                .compactMap({ $0 as? UIScrollView })
                .first?.panGestureRecognizer
            else { return }

            // Ancestors only. The pager's own recognizers must not be told to
            // wait for themselves, and nothing below this screen is ours to
            // reorder.
            var ancestor = controller.view.superview
            while let view = ancestor {
                for recognizer in view.gestureRecognizers ?? [] where recognizer !== pan {
                    recognizer.require(toFail: pan)
                }
                ancestor = view.superview
            }
            controller.navigationController?
                .interactivePopGestureRecognizer?.require(toFail: pan)
        }

        /// Adds the drag down that closes the viewer, once, if there is one.
        ///
        /// On the pager's own view, so it sees a drag wherever it starts on the
        /// photo. The paging pan waits for it to decline, which it does at once
        /// for anything that isn't mostly downward — so a sideways swipe pages
        /// as it always did, and only a drag down puts the photo away.
        func installDismissDrag(on controller: UIPageViewController) {
            guard parent.dismissDrag != nil, dismissPan == nil else { return }
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            controller.view.addGestureRecognizer(pan)
            dismissPan = pan
            if let paging = controller.view.subviews
                .compactMap({ $0 as? UIScrollView }).first?.panGestureRecognizer {
                paging.require(toFail: pan)
                pagingPan = paging
            }
        }

        @objc private func handleDismissPan(_ pan: UIPanGestureRecognizer) {
            guard let drag = parent.dismissDrag, let view = pan.view else { return }
            let translation = pan.translation(in: view)
            let velocity = pan.velocity(in: view)
            switch pan.state {
            case .began, .changed:
                drag.onChange(CGSize(width: translation.x, height: translation.y))
            case .ended:
                drag.onEnd(
                    CGSize(width: translation.x, height: translation.y),
                    CGSize(width: velocity.x, height: velocity.y)
                )
            case .cancelled, .failed:
                drag.onEnd(.zero, .zero)
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard recognizer === dismissPan, let pan = recognizer as? UIPanGestureRecognizer,
                  let drag = parent.dismissDrag
            else { return true }
            // Which way the finger has gone, rather than how fast: asked at
            // the moment the pan decides, the speed can still read zero.
            let moved = pan.translation(in: pan.view)
            let direction = moved == .zero ? pan.velocity(in: pan.view) : moved
            return direction.y > 0 && abs(direction.y) > abs(direction.x) * 1.2
                && drag.canBegin()
        }

        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            // Alongside anything inside the page — the photo's own zoom view,
            // a video's taps — which can't use a drag down at rest anyway. Not
            // alongside paging, which waits for this to decline instead.
            recognizer === dismissPan && other !== pagingPan
        }

        func controller(for id: UUID) -> UIViewController? {
            guard let item = parent.items.first(where: { $0.id == id }) else { return nil }
            if let existing = alive.object(forKey: id as NSUUID) {
                kept[id] = existing
                return existing
            }
            let created = PageController(rootView: parent.page(item))
            created.itemID = id
            created.view.backgroundColor = parent.transparent ? .clear : .black
            // The viewer runs edge to edge under floating chrome.
            created.safeAreaRegions = []
            alive.setObject(created, forKey: id as NSUUID)
            kept[id] = created
            return created
        }

        func index(of controller: UIViewController) -> Int? {
            guard let id = (controller as? PageController<Page>)?.itemID else { return nil }
            return parent.items.firstIndex { $0.id == id }
        }

        /// Lets go of the pages well behind the one on screen.
        ///
        /// They were all kept for as long as the viewer was open. Each holds a
        /// picture, and one left by a cut to the next clip still holds that
        /// clip's player: off screen by then, it never hears that it should
        /// put it down.
        func keepPages(near id: UUID) {
            guard let index = parent.items.firstIndex(where: { $0.id == id }) else { return }
            let near = parent.items[
                max(0, index - reach)...min(parent.items.count - 1, index + reach)
            ]
            let wanted = Set(near.map(\.id))
            kept = kept.filter { wanted.contains($0.key) }
        }

        // MARK: - Data source
        //
        // These are what build the neighbours, and they run as soon as a page
        // settles rather than when a swipe starts — which is why a video can be
        // buffering before anyone asks for it.

        func pageViewController(
            _ controller: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let index = index(of: viewController), index > 0 else { return nil }
            return self.controller(for: parent.items[index - 1].id)
        }

        func pageViewController(
            _ controller: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let index = index(of: viewController),
                  index + 1 < parent.items.count else { return nil }
            return self.controller(for: parent.items[index + 1].id)
        }

        // MARK: - Delegate

        func pageViewController(
            _ controller: UIPageViewController,
            willTransitionTo pendingViewControllers: [UIViewController]
        ) {
            isTransitioning = true
            if let pending = pendingViewControllers.first, let index = index(of: pending) {
                parent.focus.heading = parent.items[index]
            }
        }

        func pageViewController(
            _ controller: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            isTransitioning = false
            // After the page it landed on is current, in the same update, so
            // nothing belonging to the page left behind shows again between.
            defer { parent.focus.heading = nil }
            // Only when the swipe actually landed. A drag that springs back
            // must not renumber the viewer.
            guard completed, let showing = controller.viewControllers?.first,
                  let index = index(of: showing) else { return }
            parent.focus.currentID = parent.items[index].id
            keepPages(near: parent.items[index].id)
        }
    }
}
#endif
