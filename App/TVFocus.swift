import SwiftUI

/// What a button is, for how it shows the remote is on it.
enum FocusLook {
    /// A card on the Albums page: it lifts off the page and catches the light.
    case card
    /// The big cards along the top of Albums, with rounder corners.
    case hero
    /// A photo in a grid: a white edge inside its own bounds. It doesn't grow,
    /// because the photos around it are touching it.
    case photo
    /// A row or pill that is its own rounded box: the box turns white.
    case pill
    /// A line in a list, given room around it for the white box.
    case row
    /// A capsule, like a search to try.
    case chip
    /// Words on the page, like a section's title: a white capsule behind them.
    case text
    /// A line of settings: a glass box that turns white.
    case setting
    /// A search to try: a glass capsule that turns white.
    case glassChip
    /// A round glass button over a photo, as the phone's viewer has.
    case glassCircle
}

extension View {
    /// A button drawn as what's in it, on every device.
    ///
    /// `.plain` everywhere but a television. There, `.plain` puts the system's
    /// white slab behind whatever has the focus, bigger than the thing itself:
    /// in the grid it covered the date above a photo and the photos either
    /// side, and on Albums it swallowed the cards' names.
    @ViewBuilder
    func contentButton(_ look: FocusLook) -> some View {
        #if os(tvOS)
        buttonStyle(TVFocusStyle(look: look))
        #else
        buttonStyle(.plain)
        #endif
    }

    /// A screen's title.
    ///
    /// A television draws a navigation title over the top of the screen and
    /// leaves it there while the page scrolls underneath, so it lands on top of
    /// photos and names. There the page draws the title itself, as the first
    /// thing in what scrolls (see `underScreenTitle`), so it goes away with the
    /// page and photos run off the top of the screen, as in Apple's own apps.
    /// Given a band of its own above the page, it cut them off in mid-air. Nil
    /// says this is a tab, which the tab bar already names, and an empty title
    /// that the page names itself.
    ///
    /// A titled screen there is a pushed one, and hides the tab bar. Left up,
    /// the bar took the remote while the page was still loading and had nothing
    /// to land on, and Back from the bar leaves the app.
    @ViewBuilder
    func screenTitle(_ title: String, onTV tvTitle: String?) -> some View {
        #if os(tvOS)
        environment(\.tvScreenTitle, tvTitle ?? "")
            .toolbar(.hidden, for: .navigationBar)
            .modifier(CoversTabBar(covers: tvTitle != nil))
        #else
        navigationTitle(title)
        #endif
    }

    /// What scrolls on a titled screen: on a television, the title and then
    /// this. Goes on what's directly inside the `ScrollView`. `spacing` is more
    /// over cards, which grow with the remote on them and ran into the title.
    @ViewBuilder
    func underScreenTitle(spacing: CGFloat = 12) -> some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: spacing) {
            TVScreenTitle()
            self
        }
        #else
        self
        #endif
    }

    func screenTitle(_ title: String) -> some View {
        screenTitle(title, onTV: title)
    }

    /// A sheet's title. A television's sheet is a rounded box with no margins of
    /// its own, so the line above the page needs some.
    @ViewBuilder
    func sheetTitle(_ title: String) -> some View {
        #if os(tvOS)
        VStack(spacing: 20) {
            Text(title)
                .font(.title3.weight(.bold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            self.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.top, 40)
        .toolbar(.hidden, for: .navigationBar)
        #else
        navigationTitle(title)
        #endif
    }

    /// Somewhere for the remote to be that isn't a button: the parts of a page
    /// of words, which a television scrolls only as far as the next thing that
    /// can have the focus, and a spinner, so that what replaces it is given the
    /// focus. With nothing holding it, the first press on a page went to waste.
    @ViewBuilder
    func remoteStop() -> some View {
        #if os(tvOS)
        focusable()
        #else
        self
        #endif
    }

    /// A page with nothing on it but a message. On a television, that's with the
    /// page's title over it and somewhere for the remote to be. With nothing to
    /// hold it, the first Back went to waste and the next one left the app.
    /// `hasButton` where the message has a button, which is somewhere already.
    @ViewBuilder
    func emptyPage(hasButton: Bool = false) -> some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: 12) {
            TVScreenTitle()
            frame(maxWidth: .infinity, maxHeight: .infinity).focusable(!hasButton)
        }
        #else
        self
        #endif
    }

    /// One band of a page, for the remote: moving down from anywhere in the
    /// band above lands in this one, even with nothing directly underneath.
    @ViewBuilder
    func focusBand() -> some View {
        #if os(tvOS)
        focusSection()
        #else
        self
        #endif
    }
}

#if os(tvOS)
private struct TVScreenTitleKey: EnvironmentKey {
    static let defaultValue = ""
}

extension EnvironmentValues {
    /// Set by `screenTitle`, for the page to draw where it scrolls.
    var tvScreenTitle: String {
        get { self[TVScreenTitleKey.self] }
        set { self[TVScreenTitleKey.self] = newValue }
    }
}

/// The screen's title, as the first line of its page. Nothing where the screen
/// has none.
struct TVScreenTitle: View {
    @Environment(\.tvScreenTitle) private var title

    var body: some View {
        if !title.isEmpty {
            Text(title)
                .font(.title2.weight(.bold))
                .lineLimit(1)
                .padding(.horizontal, 14)
                .accessibilityAddTraits(.isHeader)
        }
    }
}

private struct CoversTabBar: ViewModifier {
    let covers: Bool

    func body(content: Content) -> some View {
        content.toolbar(covers ? .hidden : .automatic, for: .tabBar)
    }
}

private struct TVFocusStyle: ButtonStyle {
    let look: FocusLook

    func makeBody(configuration: Configuration) -> some View {
        Drawn(look: look, configuration: configuration)
    }

    /// A view, because a style can't read the focus itself.
    private struct Drawn: View {
        let look: FocusLook
        let configuration: Configuration
        @Environment(\.isFocused) private var isFocused
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            content
                .opacity(configuration.isPressed ? 0.8 : 1)
                .animation(.easeOut(duration: 0.15), value: isFocused)
        }

        @ViewBuilder
        private var content: some View {
            switch look {
            case .card, .hero:
                // The system's own, as on Apple's posters: the card comes off
                // the page, tilts with a thumb on the remote and catches the
                // light.
                poster(cornerRadius: look == .hero ? 20 : CollectionsLayout.cornerRadius)
            case .photo:
                configuration.label.focusRing(isFocused)
            case .pill:
                configuration.label
                    .background {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(.white.opacity(isFocused ? 1 : 0))
                            .shadow(color: .black.opacity(isFocused ? 0.35 : 0), radius: 10, y: 4)
                    }
                    // Dark words on the white box, which has a shadow so it still
                    // shows with the television set to light.
                    .environment(\.colorScheme, isFocused ? .light : scheme)
                    .scaleEffect(isFocused ? 1.03 : 1)
            case .row:
                configuration.label
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                    .background {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(.white.opacity(isFocused ? 1 : 0))
                            .shadow(color: .black.opacity(isFocused ? 0.35 : 0), radius: 10, y: 4)
                    }
                    .environment(\.colorScheme, isFocused ? .light : scheme)
            case .chip:
                configuration.label
                    .background {
                        Capsule()
                            .fill(.white.opacity(isFocused ? 1 : 0))
                            .shadow(color: .black.opacity(isFocused ? 0.35 : 0), radius: 10, y: 4)
                    }
                    .environment(\.colorScheme, isFocused ? .light : scheme)
                    .scaleEffect(isFocused ? 1.05 : 1)
            case .text:
                configuration.label
                    .background {
                        Capsule()
                            .fill(.white.opacity(isFocused ? 1 : 0))
                            .shadow(color: .black.opacity(isFocused ? 0.35 : 0), radius: 10, y: 4)
                            .padding(.horizontal, -18)
                            .padding(.vertical, -8)
                    }
                    .environment(\.colorScheme, isFocused ? .light : scheme)
            case .setting:
                onGlass(RoundedRectangle(cornerRadius: 24, style: .continuous), growth: 1.02)
            case .glassChip:
                onGlass(Capsule(), growth: 1.06)
            case .glassCircle:
                // Less than the phone's tint: the bar these sit on is dark already.
                onGlass(Circle(), tint: .black.opacity(0.15), growth: 1.14)
            }
        }

        @ViewBuilder
        private func poster(cornerRadius: CGFloat) -> some View {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            if #available(tvOS 18.0, *) {
                configuration.label
                    .contentShape(.hoverEffect, shape)
                    .hoverEffect(.highlight)
            } else {
                configuration.label
                    .overlay { shape.strokeBorder(.white, lineWidth: isFocused ? 6 : 0) }
                    .shadow(color: .black.opacity(isFocused ? 0.5 : 0), radius: 18, y: 10)
                    .scaleEffect(isFocused ? 1.05 : 1)
            }
        }

        /// Glass that turns white, and stands off the page, with the remote.
        /// Both are always there and one is clear, so what's in the button isn't
        /// built again as the remote passes.
        private func onGlass(_ shape: some Shape, tint: Color? = nil, growth: CGFloat) -> some View {
            configuration.label
                .background {
                    Color.clear
                        .glassBackground(in: shape, tint: tint, interactive: false, fallback: .regularMaterial)
                        .opacity(isFocused ? 0 : 1)
                    shape
                        .fill(.white.opacity(isFocused ? 1 : 0))
                        .shadow(color: .black.opacity(isFocused ? 0.4 : 0), radius: 16, y: 8)
                }
                .environment(\.colorScheme, isFocused ? .light : scheme)
                .scaleEffect(isFocused ? growth : 1)
        }
    }
}
#endif

#if os(tvOS)
import UIKit

extension View {
    /// The ring around the photo the remote is on. The dark line inside keeps
    /// the white one visible on a white photo.
    func focusRing(_ isFocused: Bool) -> some View {
        overlay {
            if isFocused {
                Rectangle().strokeBorder(.white, lineWidth: 8)
                Rectangle().inset(by: 8).strokeBorder(.black.opacity(0.55), lineWidth: 2)
            }
        }
    }

    /// Keeps the tab bar within reach of a grid that opens at its far end.
    ///
    /// A television ties its tab bar to the page's scroll view: the bar sits
    /// above the first row, and Back reaches it by scrolling all the way up.
    /// The library's first row is its oldest day, so the bar was off the
    /// screen from the start, holding a remote that then did nothing, and Back
    /// would have left this week for the far end of the library.
    ///
    /// Here the bar follows a scroll view of its own, with nothing in it, which
    /// never moves. So the bar stays up over the photos as they scroll, and
    /// Back goes straight to it, when `onBack` takes the grid to where it
    /// opened.
    func tabBarStaysInReach(onBack: @escaping () -> Void) -> some View {
        background { TabBarReach(onBack: onBack).accessibilityHidden(true) }
    }
}

private struct TabBarReach: UIViewControllerRepresentable {
    let onBack: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onBack = onBack
        controller.claim()
    }

    final class Controller: UIViewController {
        /// What the tab bar follows. Always at the top, where the bar shows.
        private let stand = UIScrollView()
        private var isOnPage = false
        var onBack: () -> Void = {}

        override func viewDidLoad() {
            super.viewDidLoad()
            view.isUserInteractionEnabled = false
            stand.contentInsetAdjustmentBehavior = .never
            stand.isHidden = true
            view.addSubview(stand)
            NotificationCenter.default.addObserver(
                self, selector: #selector(focusMoved),
                name: UIFocusSystem.didUpdateNotification, object: nil
            )
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            stand.frame = view.bounds
            stand.contentSize = view.bounds.size
            claim()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            claim()
        }

        /// On every controller between here and the tab bar, since which of
        /// them it asks is the system's business.
        func claim() {
            whiten(tabBarController?.tabBar)
            var above = parent
            while let controller = above, !(controller is UITabBarController) {
                if controller.contentScrollView(for: .top) !== stand {
                    controller.setContentScrollView(stand, for: .top)
                }
                above = controller.parent
            }
        }

        /// The tab you're in, told apart by its lozenge and not a color, as on
        /// the phone's bar. The app's red was hard to read over photos. In the
        /// bar's appearance, since its tint is set back to the app's as the
        /// tabs change; with no background of its own, which keeps the
        /// system's glass.
        private func whiten(_ bar: UITabBar?) {
            guard let bar, bar.standardAppearance.inlineLayoutAppearance.selected.iconColor != .label
            else { return }
            let look = UITabBarAppearance()
            look.configureWithTransparentBackground()
            for items in [look.inlineLayoutAppearance, look.stackedLayoutAppearance,
                          look.compactInlineLayoutAppearance] {
                items.selected.iconColor = .label
                items.selected.titleTextAttributes = [.foregroundColor: UIColor.label]
                items.focused.iconColor = .black
                items.focused.titleTextAttributes = [.foregroundColor: UIColor.black]
            }
            bar.standardAppearance = look
            bar.scrollEdgeAppearance = look
        }

        @objc private func focusMoved(_ note: Notification) {
            guard view.window != nil, let bar = tabBarController?.tabBar,
                  let context = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey]
                    as? UIFocusUpdateContext,
                  let next = context.nextFocusedItem else { return }
            claim()
            let onBar = (next as? UIView)?.isDescendant(of: bar) ?? false
            if onBar, isOnPage { onBack() }
            isOnPage = !onBar
        }
    }
}
#endif
