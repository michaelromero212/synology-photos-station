import FrameStationAPI
import FrameStationKit
import XCTest

final class CollectionSourceTests: XCTestCase {
    private let card = CollectionSummary(
        kind: .day, key: "2026-12-01", title: "A day", subtitle: nil, count: 1, coverAssetIDs: []
    )

    func testIdentityIncludesOnlyAnExplicitSpace() throws {
        let first = card.inSpace(UUID())
        let second = card.inSpace(UUID())
        XCTAssertEqual(card.id, "day:2026-12-01")
        XCTAssertEqual(Set([card.id, first.id, second.id]).count, 3)
        XCTAssertEqual(first.withCount(2).id, first.id)
        let data = try JSONEncoder().encode(first)
        XCTAssertEqual(try JSONDecoder().decode(CollectionSummary.self, from: data).id, first.id)
    }

    func testOnlyAnUnscopedCardUsesThePage() {
        let library = SpaceDTO(id: UUID(), kind: .shared, name: "Trips", role: .viewer, memberCount: 2)
        XCTAssertEqual(card.source(libraries: [library], albums: []), .page)
        XCTAssertEqual(card.inSpace(library.id).source(libraries: [library], albums: []), .known(library))
        XCTAssertEqual(card.inSpace(UUID()).source(libraries: [library], albums: []), .missing)
    }

    func testAlbumSpaceBecomesKnownWhenTheListArrives() {
        let id = UUID()
        let album = AlbumDTO(
            id: UUID(), name: "Trips", itemCount: 1, coverAssetID: nil,
            createdAt: Date(), updatedAt: Date(), spaceID: id, canManage: false, canAdd: false, people: []
        )
        let scoped = card.inSpace(id)
        XCTAssertEqual(scoped.source(libraries: [], albums: []), .missing)
        XCTAssertEqual(scoped.source(libraries: [], albums: [album]), .known(
            SpaceDTO(id: id, kind: .shared, name: album.name, role: .viewer, memberCount: 1)
        ))
        XCTAssertEqual(card.inSpace(album.id).source(libraries: [], albums: [album]), .missing)
    }

    func testOnlyAccessAndMissingResponsesForExplicitSpacesClearPhotos() {
        let scoped = card.inSpace(UUID())
        for status in [401, 403, 404, 503] {
            let error = FrameStationClientError.http(status: status, reason: nil)
            XCTAssertFalse(card.sourceUnavailable(for: error))
            XCTAssertEqual(scoped.sourceUnavailable(for: error), status == 403 || status == 404)
        }
        XCTAssertFalse(scoped.sourceUnavailable(for: URLError(.notConnectedToInternet)))
        XCTAssertFalse(scoped.sourceUnavailable(for: URLError(.cannotConnectToHost)))
    }
}
