#if os(tvOS)
import FrameStationAPI
import SwiftUI

/// What's under the newest day on a television, where the grid opens: how many
/// photos, Personal | All, and the zoom, one press down from the last photo.
///
/// The zoom was a pill floating over the bottom of the photos, and the remote
/// had to cross the whole grid to reach it. A shared library or album says its
/// name here too, since the top of the page is its oldest day.
struct TVGridEnd: View {
    let count: Int
    /// Nil where there's no choice to make: a shared library or album, or a
    /// NAS that can't do All.
    let scope: LibraryScope?
    let zoom: TimelineZoom
    let onScope: (LibraryScope) -> Void
    let onZoom: (TimelineZoom) -> Void

    enum Spot: Hashable {
        case scope(LibraryScope)
        case zoomOut, zoomIn
    }

    @FocusState private var focused: Spot?
    /// The zoom button just clicked, for the remote to stay on.
    @State private var zoomed: Spot?

    /// Where the remote goes in this row. The grid asks again once a click has
    /// changed the photos. Otherwise it's the switch: left to itself, Down from
    /// a photo went to the zoom, at the far end.
    private var home: Spot? { zoomed ?? scope.map(Spot.scope) }

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            // The row has its own margin already.
            TVScreenTitle().padding(.leading, -14)
            Text("\(count.formatted(.number)) \(count == 1 ? "Item" : "Items")")
                .font(.headline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Spacer()
            if let scope { TVScopeSwitch(scope: scope, focused: $focused, onChange: onScope) }
            ZoomBar(zoom: zoom, focused: $focused) { new in
                // Not read from `focused`, which hasn't caught up with a quick
                // press.
                zoomed = new == zoom.zoomedOut ? .zoomOut : .zoomIn
                onZoom(new)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 20)
        .focusSection()
        .defaultFocus($focused, home, priority: .userInitiated)
        .onChange(of: focused) { _, spot in
            if spot != .zoomOut, spot != .zoomIn { zoomed = nil }
        }
    }
}

/// Personal | All on a television: your own library, or every library you're
/// in. The same choice as the phone's bar and the Mac's toolbar. See
/// `LibraryScope`.
///
/// Two buttons and not a segmented control, which changes as the remote passes
/// over it: on the way to the zoom beside it, that would have swapped the whole
/// library. Here it takes a click. The one you're in has the tab bar's lozenge,
/// and the one with the remote is white.
struct TVScopeSwitch: View {
    let scope: LibraryScope
    let focused: FocusState<TVGridEnd.Spot?>.Binding
    let onChange: (LibraryScope) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(LibraryScope.allCases) { option in
                Button { onChange(option) } label: {
                    Text(option.label)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 30)
                        .frame(height: 62)
                        .background {
                            if option == scope { Capsule().fill(Color.primary.opacity(0.2)) }
                        }
                        .contentShape(Capsule())
                }
                .contentButton(.chip)
                .focused(focused, equals: .scope(option))
                .accessibilityAddTraits(option == scope ? .isSelected : [])
            }
        }
        .padding(5)
        .glassCapsule(interactive: false, fallback: .regularMaterial)
    }
}
#endif
