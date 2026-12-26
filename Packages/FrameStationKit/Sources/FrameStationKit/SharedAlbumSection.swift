import Foundation
import FrameStationAPI

public struct SharedAlbumSection: Identifiable {
    public let row: SharedAlbums
    public let album: AlbumDTO?
    public var id: UUID { row.id }
    public var name: String { album?.name ?? row.name }

    /// A nil list means we haven't loaded it yet. Until then we can show
    /// cards from the page, but can't build the link to a whole album.
    public init?(_ row: SharedAlbums, albums: [AlbumDTO]?) {
        self.row = row
        if let albumID = row.albumID, let albums {
            guard let match = albums.first(where: {
                $0.id == albumID && $0.spaceID == row.spaceID && $0.isSharedWithPeople
            }) else { return nil }
            album = match
        } else {
            guard !row.cards.isEmpty else { return nil }
            album = nil
        }
    }
}
