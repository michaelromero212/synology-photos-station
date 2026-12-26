import Foundation
import FrameStationAPI
import FrameStationKit
import Testing

struct SharedAlbumSectionTests {
    let space = UUID()
    let id = UUID()
    let card = CollectionSummary(
        kind: .trip, key: "trip", title: "Trip", subtitle: nil, count: 4, coverAssetIDs: []
    )

    func album(shared: Bool = true) -> AlbumDTO {
        AlbumDTO(
            id: id, name: "Renamed", itemCount: 4, coverAssetID: nil,
            createdAt: Date(), updatedAt: Date(), spaceID: space, people: shared ? [] : nil
        )
    }

    @Test func libraryNeedsCards() {
        let empty = SharedAlbums(spaceID: space, name: "Library", cards: [])
        let full = SharedAlbums(spaceID: space, name: "Library", cards: [card])
        #expect(SharedAlbumSection(empty, albums: []) == nil)
        #expect(SharedAlbumSection(full, albums: [album()])?.name == "Library")
    }

    @Test func currentAlbumSuppliesNameAndWholeAlbumLink() {
        let current = album()
        for cards in [[card], []] {
            let row = SharedAlbums(spaceID: space, albumID: id, name: "Old", cards: cards)
            let section = SharedAlbumSection(row, albums: [current])
            #expect(section?.name == "Renamed")
            #expect(section?.row.cards == cards)
            #expect(section?.album == current)
            #expect(SharedAlbumSection(row, albums: []) == nil)
            #expect(SharedAlbumSection(row, albums: [album(shared: false)]) == nil)
        }
    }

    @Test func bothIDsMustMatch() {
        let otherSpace = SharedAlbums(spaceID: UUID(), albumID: id, name: "Old", cards: [card])
        let otherAlbum = SharedAlbums(spaceID: space, albumID: UUID(), name: "Old", cards: [card])
        #expect(SharedAlbumSection(otherSpace, albums: [album()]) == nil)
        #expect(SharedAlbumSection(otherAlbum, albums: [album()]) == nil)
    }

    @Test func beforeFirstListOnlyShowCards() {
        let full = SharedAlbums(spaceID: space, albumID: id, name: "Old", cards: [card])
        let empty = SharedAlbums(spaceID: space, albumID: id, name: "Old", cards: [])
        #expect(SharedAlbumSection(full, albums: nil)?.name == "Old")
        #expect(SharedAlbumSection(empty, albums: nil) == nil)
    }
}
