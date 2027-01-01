import Foundation
import FrameStationAPI

/// Recently Deleted as the one folder people see, made from what each library
/// keeps.
///
/// The NAS keeps what was removed in the library it was removed from, with that
/// library's rules for who may put it back or delete it for good. Nobody thinks
/// of it that way, and somebody can be in any number of shared libraries and
/// albums, so the apps ask each of them and show the answers together.
public enum RecentlyDeletedFolder {
    /// The libraries it's made from: yours, each shared library, and each album
    /// shared with people, whose photos are in a space of its own
    /// (`AlbumDTO.ownSpace`) that /me never lists. Not one you can only view,
    /// since you could do nothing about what was removed from it.
    public static func libraries(of libraries: [SpaceDTO], albums: [AlbumDTO]) -> [SpaceDTO] {
        var seen = Set<UUID>()
        return (libraries + albums.compactMap(\.ownSpace)).filter {
            $0.role != .viewer && seen.insert($0.id).inserted
        }
    }

    /// Each library's answer put together, the last deleted first, as the NAS
    /// sorts each of them. Two deleted in the same moment stay in the order
    /// they came in.
    public static func merged(_ answers: [[TimelineItem]]) -> [TimelineItem] {
        answers.joined().enumerated().sorted { first, second in
            let (a, b) = (first.element.purgeAt ?? .distantPast, second.element.purgeAt ?? .distantPast)
            return a == b ? first.offset < second.offset : a > b
        }.map(\.element)
    }

    /// One request's worth, from one library.
    public struct Batch: Equatable, Sendable {
        public let spaceID: UUID
        public var items: [TimelineItem]
    }

    /// What to ask of whom: each item's own library, and no more at once than
    /// the NAS takes. The same file can be here from two libraries, and only
    /// the copy that was picked is asked about.
    public static func batches(_ items: [TimelineItem], limit: Int = 500) -> [Batch] {
        var batches: [Batch] = []
        /// Each library's batch still being filled.
        var filling: [UUID: Int] = [:]
        for item in items {
            if let index = filling[item.spaceID], batches[index].items.count < limit {
                batches[index].items.append(item)
            } else {
                filling[item.spaceID] = batches.count
                batches.append(Batch(spaceID: item.spaceID, items: [item]))
            }
        }
        return batches
    }
}
