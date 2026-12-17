import FrameStationAPI
import Foundation

/// Which timeline a `TimelineStore` follows: one library, or every library the
/// person is in as one grid, the same file once (All Photos, see ALL-PHOTOS.md).
///
/// The three questions a timeline asks — its outline, a day, what changed —
/// are the same for both and only the address differs (`timeline(source:)`
/// and its two neighbors), so a library's timeline keeps asking exactly what it
/// always has.
public enum TimelineSource: Hashable, Sendable {
    /// One library: your own, a shared library, or a shared album's own space.
    case library(UUID)
    /// Every library you're in. Carries your own library, which the NAS names
    /// as the manifest's space and which keeps this timeline's snapshot apart
    /// from any other account's.
    case allLibraries(personal: UUID)

    /// The library the timeline is named for: the one library, or your own.
    public var spaceID: UUID {
        switch self {
        case .library(let id): id
        case .allLibraries(let personal): personal
        }
    }

    /// The name the timeline's snapshot is kept under. A library's is the name
    /// it has always had, so a snapshot saved before this existed still opens;
    /// All Photos has its own, so switching never shows one in place of the
    /// other.
    func snapshotName(zoom: TimelineZoom) -> String {
        switch self {
        case .library(let id): "\(id)-\(zoom.rawValue)"
        case .allLibraries(let personal): "all-\(personal)-\(zoom.rawValue)"
        }
    }
}
