import FrameStationAPI
import FrameStationKit
import XCTest

final class RecentlyDeletedFolderTests: XCTestCase {
    private let mine = UUID()
    private let family = UUID()
    private let trip = UUID()

    private func item(in space: UUID, asset: UUID = UUID(), purged seconds: TimeInterval?) -> TimelineItem {
        TimelineItem(
            id: UUID(), spaceID: space, assetID: asset, capturedAt: Date(timeIntervalSince1970: 0),
            aspectRatio: 1, mediaType: .photo, durationMs: nil, thumbHash: nil, isFavorite: false,
            uploadedBy: UUID(), isDerived: false,
            purgeAt: seconds.map { Date(timeIntervalSince1970: $0) }
        )
    }

    private func album(space: UUID?, mayAdd: Bool, people: [UserDTO]?) -> AlbumDTO {
        AlbumDTO(
            id: UUID(), name: "Trip", itemCount: 1, coverAssetID: nil, createdAt: Date(),
            updatedAt: Date(), spaceID: space, canManage: false, canAdd: mayAdd, people: people
        )
    }

    func testMadeFromEveryLibraryAndSharedAlbumYouCanAddTo() {
        let personal = SpaceDTO(id: mine, kind: .personal, name: "Mine", role: .owner, memberCount: 1)
        let shared = SpaceDTO(id: family, kind: .shared, name: "Family", role: .contributor, memberCount: 3)
        let second = SpaceDTO(id: UUID(), kind: .shared, name: "Cousins", role: .contributor, memberCount: 9)
        let viewed = SpaceDTO(id: UUID(), kind: .shared, name: "Club", role: .viewer, memberCount: 9)
        let found = RecentlyDeletedFolder.libraries(
            of: [personal, shared, second, viewed],
            albums: [
                album(space: trip, mayAdd: true, people: []),
                album(space: UUID(), mayAdd: false, people: []),
                // In a shared library, whose own answer has its photos.
                album(space: family, mayAdd: true, people: nil),
                // Yours alone.
                album(space: nil, mayAdd: true, people: nil),
            ]
        )
        XCTAssertEqual(found.map(\.id), [mine, family, second.id, trip])
    }

    func testTheLastDeletedComesFirstWhicheverLibraryItWasIn() {
        let old = item(in: mine, purged: 10)
        let new = item(in: mine, purged: 40)
        let shared = item(in: family, purged: 30)
        let album = item(in: trip, purged: 20)
        XCTAssertEqual(
            RecentlyDeletedFolder.merged([[new, old], [shared], [album]]).map(\.id),
            [new, shared, album, old].map(\.id)
        )
    }

    func testDeletedTogetherKeepsTheNASOrder() {
        let together = (0..<40).map { _ in item(in: mine, purged: 10) }
        let undated = item(in: family, purged: nil)
        XCTAssertEqual(
            RecentlyDeletedFolder.merged([[undated], together]).map(\.id),
            together.map(\.id) + [undated.id]
        )
    }

    func testEachLibraryIsAskedOnlyAboutItsOwn() {
        // The same file, removed from two places: two items, one request each.
        let file = UUID()
        let first = item(in: mine, asset: file, purged: 3)
        let second = item(in: family, asset: file, purged: 2)
        let third = item(in: mine, purged: 1)
        let batches = RecentlyDeletedFolder.batches([first, second, third])
        XCTAssertEqual(batches.map(\.spaceID), [mine, family])
        XCTAssertEqual(batches.map { $0.items.map(\.id) }, [[first.id, third.id], [second.id]])
    }

    func testNoRequestIsBiggerThanTheNASTakes() {
        let many = (0..<7).map { item(in: $0 == 3 ? family : mine, purged: 1) }
        let batches = RecentlyDeletedFolder.batches(many, limit: 4)
        XCTAssertEqual(batches.map(\.items.count), [4, 1, 2])
        XCTAssertEqual(Set(batches.flatMap(\.items).map(\.id)), Set(many.map(\.id)))
        XCTAssertTrue(RecentlyDeletedFolder.batches([]).isEmpty)
    }
}
