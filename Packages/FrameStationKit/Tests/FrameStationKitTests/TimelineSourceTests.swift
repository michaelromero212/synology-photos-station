import Foundation
import FrameStationAPI
import Testing
@testable import FrameStationKit

// All Photos is a second timeline beside each library's, asked of its own
// routes and kept under its own snapshot. These pin both halves: that it asks
// where the NAS answers it, and that a library's timeline still asks exactly
// what it asked before All Photos existed — an older app's requests, and the
// snapshots already on people's phones, depend on that.

private let day = "2025-06-15"

private func item(_ id: UUID, in space: UUID, _ iso: String) -> TimelineItem {
    TimelineItem(
        id: id, spaceID: space, assetID: id,
        capturedAt: ISO8601DateFormatter().date(from: iso)!, aspectRatio: 1,
        mediaType: .photo, durationMs: nil, thumbHash: nil, isFavorite: false,
        uploadedBy: UUID(), isDerived: true
    )
}

@Suite("A timeline's source")
struct TimelineSourceTests {
    @Test("A library's snapshot keeps the name it always had")
    func librarySnapshotName() {
        let id = UUID()
        #expect(TimelineSource.library(id).snapshotName(zoom: .day) == "\(id)-day")
        #expect(TimelineSource.library(id).snapshotName(zoom: .year) == "\(id)-year")
    }

    @Test("All Photos is kept apart from the library it's named for")
    func allSnapshotName() {
        let personal = UUID()
        let all = TimelineSource.allLibraries(personal: personal)
        #expect(all.snapshotName(zoom: .month) == "all-\(personal)-month")
        #expect(all.snapshotName(zoom: .day) != TimelineSource.library(personal).snapshotName(zoom: .day))
        #expect(
            TimelineSnapshotStore.file(source: all, zoom: .day)
                != TimelineSnapshotStore.file(source: .library(personal), zoom: .day)
        )
    }

    @Test("Both are named for a library: the one, or your own")
    func spaceID() {
        let id = UUID()
        #expect(TimelineSource.library(id).spaceID == id)
        #expect(TimelineSource.allLibraries(personal: id).spaceID == id)
    }

    @Test("A store made for a library is that library's, either way it's made")
    @MainActor
    func libraryInitializers() {
        let client = FrameStationClient(
            configuration: .init(baseURL: URL(string: "https://nas.test")!, token: "token"),
            session: StubServer.session()
        )
        let id = UUID()
        #expect(TimelineStore(client: client, spaceID: id).source == .library(id))
        #expect(TimelineStore(client: client, source: .library(id)).spaceID == id)
    }
}

@Suite("All Photos asks its own routes", .serialized)
@MainActor
struct AllPhotosRequestTests {
    let personal = UUID()

    private var client: FrameStationClient {
        FrameStationClient(
            configuration: .init(baseURL: URL(string: "https://nas.test")!, token: "token"),
            session: StubServer.session()
        )
    }

    private func manifest(cursor: Int64, count: Int) -> TimelineManifest {
        TimelineManifest(
            spaceID: personal, zoom: .day, total: count, cursor: cursor,
            buckets: [TimelineBucket(key: day, count: count, place: nil)]
        )
    }

    @Test("Outline, day and changes all come from /v1/library")
    func asksTheLibraryRoutes() async {
        let mine = UUID(), family = UUID()
        let familyLibrary = UUID()
        // A cursor no other test here uses, so the request log can't mix them up.
        StubServer.answer("/v1/library/timeline?zoom=day", with: manifest(cursor: 701, count: 1))
        StubServer.answer("/v1/library/timeline/\(day)?zoom=day", with: TimelineBucketPage(
            key: day, zoom: .day, items: [item(mine, in: personal, "2025-06-15T09:00:00Z")]
        ))
        StubServer.answer("/v1/library/changes?since=701&limit=500", with: SpaceChanges(
            cursor: 702, hasMore: false,
            changes: [SpaceChange(
                seq: 702, op: .insert, entityID: family,
                item: item(family, in: familyLibrary, "2025-06-15T10:00:00Z")
            )]
        ))
        StubServer.answer("/v1/library/timeline?zoom=day", with: manifest(cursor: 702, count: 2))

        let store = TimelineStore(client: client, source: .allLibraries(personal: personal))
        defer { forgetSnapshots(of: store.source) }
        await store.refresh()
        await store.loadBucket(day)
        await store.refresh()
        await store.revalidation?.value

        #expect(store.spaceID == personal)
        #expect(store.cursor == 702)
        // The family's photo keeps its own library, which every action on it
        // goes by.
        #expect(store.items[day]?.map(\.id) == [mine, family])
        #expect(store.items[day]?.last?.spaceID == familyLibrary)
        #expect(StubServer.requests(matching: "/v1/library/changes?since=701&limit=500").count == 1)
        #expect(StubServer.requests(matching: "/v1/spaces/\(personal)").isEmpty)
    }

    @Test("A library's store still asks the routes it always did")
    func libraryKeepsItsRoutes() async {
        let space = UUID(), a = UUID()
        StubServer.answer("/v1/spaces/\(space)/timeline?zoom=day", with: TimelineManifest(
            spaceID: space, zoom: .day, total: 1, cursor: 3,
            buckets: [TimelineBucket(key: day, count: 1, place: nil)]
        ))
        StubServer.answer("/v1/spaces/\(space)/timeline/\(day)?zoom=day", with: TimelineBucketPage(
            key: day, zoom: .day, items: [item(a, in: space, "2025-06-15T09:00:00Z")]
        ))
        StubServer.answer(
            "/v1/spaces/\(space)/changes?since=3&limit=500",
            with: SpaceChanges(cursor: 3, hasMore: false, changes: [])
        )

        let store = TimelineStore(client: client, source: .library(space))
        defer { forgetSnapshots(of: store.source) }
        await store.refresh()
        await store.loadBucket(day)
        await store.refresh()

        #expect(store.items[day]?.map(\.id) == [a])
        #expect(StubServer.requests(matching: "/v1/spaces/\(space)/timeline?zoom=day").count == 1)
        #expect(StubServer.requests(matching: "/v1/spaces/\(space)/timeline/\(day)?zoom=day").count == 1)
        #expect(StubServer.requests(matching: "/v1/spaces/\(space)/changes?since=3&limit=500").count == 1)
    }

    @Test("Each opens on its own snapshot, never the other's")
    func snapshotsStayApart() async {
        let mine = UUID(), family = UUID()
        let all = TimelineSource.allLibraries(personal: personal)
        defer {
            forgetSnapshots(of: all)
            forgetSnapshots(of: .library(personal))
        }
        TimelineSnapshotStore.save(
            manifest: manifest(cursor: 40, count: 1),
            items: [day: [item(mine, in: personal, "2025-06-15T09:00:00Z")]],
            cursor: 40, source: .library(personal), zoom: .day
        )
        TimelineSnapshotStore.save(
            manifest: manifest(cursor: 41, count: 1),
            items: [day: [item(family, in: UUID(), "2025-06-15T09:00:00Z")]],
            cursor: 41, source: all, zoom: .day
        )

        // Out of reach: nothing is queued, so both stay on what they saved.
        let personalStore = TimelineStore(client: client, source: .library(personal))
        let allStore = TimelineStore(client: client, source: all)
        #expect(allStore.showSaved())
        await personalStore.refresh()

        #expect(personalStore.items[day]?.map(\.id) == [mine])
        #expect(allStore.items[day]?.map(\.id) == [family])
        #expect(allStore.cursor == 41)
    }

    @Test("A timeline shown from its snapshot still asks for its outline next")
    func savedTimelineAsksForItsOutline() async {
        let all = TimelineSource.allLibraries(personal: personal)
        defer { forgetSnapshots(of: all) }
        let a = UUID()
        TimelineSnapshotStore.save(
            manifest: manifest(cursor: 801, count: 1),
            items: [day: [item(a, in: personal, "2025-06-15T09:00:00Z")]],
            cursor: 801, source: all, zoom: .day
        )
        StubServer.answer("/v1/library/timeline?zoom=day", with: manifest(cursor: 801, count: 1))

        let store = TimelineStore(client: client, source: all)
        #expect(store.showSaved())
        #expect(store.isFromSnapshot)
        await store.refresh()

        // The outline was asked for, as a first load asks, rather than the
        // saved one being taken as current.
        #expect(!store.isFromSnapshot)
        #expect(store.items[day]?.map(\.id) == [a])
    }

    @Test("Nothing saved is nothing to show")
    func nothingSaved() {
        let store = TimelineStore(client: client, source: .allLibraries(personal: UUID()))
        #expect(!store.showSaved())
        #expect(store.manifest == nil)
    }

    /// Takes away what a test saved. A save the store scheduled itself can
    /// still land a moment later, as it can for every other suite here.
    private func forgetSnapshots(of source: TimelineSource) {
        for zoom in [TimelineZoom.day, .month, .year] {
            if let file = TimelineSnapshotStore.file(source: source, zoom: zoom) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}
