import Foundation
import FrameStationAPI

extension AlbumDTO {
    /// The space an album shared with people keeps its photos in, as a library
    /// its grid can show. Nil for any other album.
    ///
    /// Only its people are members, and a photo is in it exactly while it is
    /// in the album — taking one out of the album takes it out of the space —
    /// so the space's timeline is the album, by date.
    ///
    /// Shared, so what somebody else added is theirs to remove, and the
    /// album's maker may remove anything (`SpacePermissions.mayRemove`), the
    /// rule the NAS applies to the album's own photos.
    public var ownSpace: SpaceDTO? {
        guard isSharedWithPeople, let spaceID else { return nil }
        return SpaceDTO(
            id: spaceID, kind: .shared, name: name,
            role: mayManage ? .owner : mayAdd ? .contributor : .viewer,
            memberCount: (people?.count ?? 0) + 1
        )
    }
}

extension SpaceDTO {
    /// Albums shared with people have spaces of their own that /me never lists.
    public static func known(
        id: UUID, libraries: [SpaceDTO], albums: @autoclosure () -> [AlbumDTO]
    ) -> SpaceDTO? {
        libraries.first { $0.id == id }
            ?? albums().first { $0.spaceID == id && $0.isSharedWithPeople }?.ownSpace
    }
}

public enum CollectionSource: Equatable, Sendable {
    case page
    case known(SpaceDTO)
    case missing
}

extension CollectionSummary {
    public func source(libraries: [SpaceDTO], albums: @autoclosure () -> [AlbumDTO]) -> CollectionSource {
        guard let spaceID else { return .page }
        guard let space = SpaceDTO.known(id: spaceID, libraries: libraries, albums: albums()) else {
            return .missing
        }
        return .known(space)
    }

    /// Only a request for a named space can say that the card has lost its source.
    public func sourceUnavailable(for error: Error) -> Bool {
        guard spaceID != nil, case FrameStationClientError.http(let status, _) = error else { return false }
        return status == 403 || status == 404
    }
}
