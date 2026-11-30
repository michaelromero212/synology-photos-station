#if os(tvOS)
import AVKit
import SwiftUI

/// What the action bar's buttons do for a photo, handed to the transport bar
/// for a video.
///
/// A clip fills the screen and keeps the remote's focus so the clickpad,
/// Play/Pause and swipe-to-scrub reach the player the way they do in every
/// Apple TV app. A row of buttons under it would take that focus, so the verbs
/// move into the transport bar's own menu instead.
struct TVTransportActions {
    var isFavorite: Bool
    var toggleFavorite: () -> Void
    var showInfo: () -> Void
    /// Nil when there is no other video from this day in that direction.
    var previous: (() -> Void)?
    var next: (() -> Void)?
    /// Where this clip can be added, and whether it already has been.
    var spaces: [Space] = []
    var isAddedToSpace = false

    struct Space {
        let name: String
        let add: () -> Void
    }

    fileprivate var menuItems: [UIMenuElement] {
        var items: [UIMenuElement] = [
            UIAction(
                title: isFavorite ? "Unfavorite" : "Favorite",
                image: UIImage(systemName: isFavorite ? "heart.fill" : "heart")
            ) { _ in toggleFavorite() },
            UIAction(title: "Info", image: UIImage(systemName: "info.circle")) { _ in
                showInfo()
            },
        ]
        for (title, image, action) in [
            ("Previous Video", "backward.end", previous),
            ("Next Video", "forward.end", next),
        ] {
            guard let action else { continue }
            items.append(UIAction(title: title, image: UIImage(systemName: image)) { _ in action() })
        }
        if !spaces.isEmpty {
            items.append(UIMenu(
                title: "Add to Shared Space",
                image: UIImage(systemName: isAddedToSpace
                    ? "rectangle.stack.badge.person.crop.fill" : "rectangle.stack.badge.plus"),
                children: spaces.map { space in
                    UIAction(title: space.name, image: UIImage(systemName: "person.2")) { _ in
                        space.add()
                    }
                }
            ))
        }
        return items
    }
}

private struct TVTransportActionsKey: EnvironmentKey {
    static let defaultValue: TVTransportActions? = nil
}

extension EnvironmentValues {
    /// Set by the viewer while it shows a video; nil for a photo.
    var tvTransportActions: TVTransportActions? {
        get { self[TVTransportActionsKey.self] }
        set { self[TVTransportActionsKey.self] = newValue }
    }
}

/// AVKit's own player, which is what the Siri Remote is built to drive: click
/// or Play/Pause toggles, left/right on the ring skips ten seconds, a swipe
/// brings up the scrubber, and Menu hides the transport before it leaves.
/// SwiftUI's `VideoPlayer` offers none of the custom menu items.
struct TVPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer
    let actions: TVTransportActions?

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.transportBarCustomMenuItems = actions?.menuItems ?? []
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        // Auto-advance hands this view a different player.
        if controller.player !== player { controller.player = player }
        // Rebuilt on every pass so the favorite's state and symbol are current.
        controller.transportBarCustomMenuItems = actions?.menuItems ?? []
    }
}
#endif
