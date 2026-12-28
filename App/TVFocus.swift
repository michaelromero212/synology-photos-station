import SwiftUI

/// What a button is, for how it shows the remote is on it.
enum FocusLook {
    /// A card on the Albums page: it lifts, with a white edge.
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
    /// photos and names. There it takes a line of its own above the page
    /// instead; nil says this is a tab, which the tab bar already names, and
    /// an empty one that the page names itself.
    ///
    /// A titled screen there is a pushed one, and hides the tab bar. Left up,
    /// the bar took the remote while the page was still loading and had nothing
    /// to land on, and Back from the bar leaves the app.
    @ViewBuilder
    func screenTitle(_ title: String, onTV tvTitle: String?) -> some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: 12) {
            if let tvTitle, !tvTitle.isEmpty {
                Text(tvTitle)
                    .font(.title2.weight(.bold))
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .accessibilityAddTraits(.isHeader)
            }
            self.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar(.hidden, for: .navigationBar)
        .modifier(CoversTabBar(covers: tvTitle != nil))
        #else
        navigationTitle(title)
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
                configuration.label
                    .overlay {
                        RoundedRectangle(
                            cornerRadius: look == .hero ? 20 : CollectionsLayout.cornerRadius,
                            style: .continuous
                        )
                        .strokeBorder(.white, lineWidth: isFocused ? 6 : 0)
                    }
                    .shadow(color: .black.opacity(isFocused ? 0.5 : 0), radius: 18, y: 10)
                    .scaleEffect(isFocused ? 1.05 : 1)
            case .photo:
                configuration.label
                    .overlay {
                        if isFocused {
                            // The dark line inside keeps the white one visible
                            // on a white photo.
                            Rectangle().strokeBorder(.white, lineWidth: 8)
                            Rectangle().inset(by: 8).strokeBorder(.black.opacity(0.55), lineWidth: 2)
                        }
                    }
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
            }
        }
    }
}
#endif
