import FrameStationAPI
import Foundation
import Testing
@testable import FrameStationKit

/// Answers most requests with an empty 200. A path containing "hang"
/// can only end by being called off. Social pending simulates an older server,
/// and the host "refusing.test" one that has ended the sign-in.
/// Kept apart from `StubServer`, whose queued answers other suites share.
final class ReportingStub: URLProtocol {
    struct Request {
        let url: URL
        let method: String?
        let body: Data
    }

    nonisolated(unsafe) private static var asked: [Request] = []
    private static let lock = NSLock()
    static var requests: [Request] { lock.withLock { asked } }
    static var requested: [URL] { requests.map(\.url) }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReportingStub.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        // A body stream can only be read once.
        let sent = Request(url: url, method: request.httpMethod, body: Self.body(of: request))
        Self.lock.withLock { Self.asked.append(sent) }
        guard !url.path.contains("hang") else { return }
        let status = url.host() == "refusing.test" ? 401
            : url.path.hasSuffix("/social/pending") ? 404 : 200
        let response = HTTPURLResponse(
            url: url, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: nil
        )!
        let body: Data
        if url.path.hasSuffix("/curation/social") || url.path.hasSuffix("/social/exclusions") {
            body = Data(#"{"accepted":1}"#.utf8)
        } else if url.path.hasSuffix("/playback") {
            body = Data(#"{"url":"https://nas.test/v1/stream/x","expiresAt":"2030-01-01T00:00:00Z","kind":"direct"}"#.utf8)
        } else if url.path.hasSuffix("/deleted/restore") || url.path.hasSuffix("/deleted/purge") {
            // As many as were asked for, as the NAS answers when all of them
            // were still in Recently Deleted.
            let asked = (try? JSONSerialization.jsonObject(with: sent.body))
                .flatMap { ($0 as? [String: Any])?["assetIDs"] as? [Any] }?.count ?? 0
            body = Data(#"{"updated":\#(asked),"relocated":0}"#.utf8)
        } else {
            body = Data()
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// A request's body, which `URLProtocol` may hand over as a stream.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

/// What the client's observers heard, from whichever thread they heard it on.
private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var _writes: [String] = []
    private var _outcomes: [TransferFailure?] = []

    private var _deleted: [Int] = []
    private var _deletedIn: [UUID] = []

    var writes: [String] { lock.withLock { _writes } }
    var deleted: [Int] { lock.withLock { _deleted } }
    var deletedIn: [UUID] { lock.withLock { _deletedIn } }
    func deleted(in space: UUID, _ change: Int) {
        lock.withLock {
            _deletedIn.append(space)
            _deleted.append(change)
        }
    }
    var outcomes: [TransferFailure?] { lock.withLock { _outcomes } }

    func write(_ path: String) { lock.withLock { _writes.append(path) } }
    func outcome(_ failure: TransferFailure?) { lock.withLock { _outcomes.append(failure) } }
}

@Suite("The client reports what the app's pages and banner need to know")
struct ClientReportingTests {
    private func client(heard: Heard) async -> FrameStationClient {
        let client = FrameStationClient(
            configuration: .init(baseURL: URL(string: "https://nas.test")!, token: "token"),
            session: ReportingStub.session()
        )
        await client.observeWrites { heard.write($0) }
        await client.observeOutcomes { heard.outcome($0) }
        return client
    }

    @Test("Social Media uses the personal space and tolerates a server before screenshot readings")
    func socialRequests() async throws {
        let client = await client(heard: Heard())
        let space = UUID()
        let photo = UUID()
        let pending = try await client.pendingSocial(spaceID: space, readingVersion: 3, limit: 12)
        #expect(pending == nil)
        let submitted = try await client.submitSocial(
            spaceID: space, .init(readingVersion: 3, photos: [.init(assetID: photo, platform: "x")])
        )
        let excluded = try await client.setSocialExclusions(
            spaceID: space, .init(assetIDs: [photo], excluded: true)
        )
        #expect(submitted.accepted == 1)
        #expect(excluded.accepted == 1)
        let requests = ReportingStub.requests.filter { $0.url.path.contains(space.uuidString) }
        let path = "/v1/spaces/\(space)/curation/social"
        #expect(requests.map(\.method) == ["GET", "POST", "POST"])
        #expect(requests.map(\.url.path) == [path + "/pending", path, path + "/exclusions"])
        #expect(requests.first?.url.query == "readingVersion=3&limit=12")
    }

    /// New apps ask for the family's photos on the Albums page, inside an
    /// album and in People; an older NAS ignores the parameter.
    @Test("The Albums page, an album and People ask for the family's photos")
    func albumRequestsCarryTheFamilyFlag() async throws {
        let client = await client(heard: Heard())
        let space = UUID()
        _ = try? await client.collections(spaceID: space)
        _ = try? await client.collectionItems(
            spaceID: space, kind: .trip, key: "2026-07-18", highlights: 30, offset: 60
        )
        _ = try? await client.people(spaceID: space)

        let asked = ReportingStub.requested.filter { $0.path.contains(space.uuidString) }
            .map { $0.absoluteString }
        let page = try #require(asked.first { $0.contains("/collections?") })
        #expect(page.hasSuffix("&family=1&albumRows=1"))
        let items = try #require(asked.first { $0.contains("/collections/items") })
        #expect(items.contains("&highlights=30&offset=60&family=1"))
        let people = try #require(asked.first { $0.contains("/people") })
        #expect(people.hasSuffix("/people?family=1"))
    }

    /// A shared library's own albums are that library's alone: opened from
    /// its page, an album leaves the flag off.
    @Test("A shared library's own album doesn't ask for the family's photos")
    func sharedLibraryAlbumLeavesTheFlagOff() async throws {
        let client = await client(heard: Heard())
        let space = UUID()
        _ = try? await client.collectionItems(
            spaceID: space, kind: .day, key: "2025-12-25", family: false
        )
        let asked = ReportingStub.requested.filter { $0.path.contains(space.uuidString) }
            .map { $0.absoluteString }
        let items = try #require(asked.first { $0.contains("/collections/items") })
        #expect(!items.contains("family"))
    }

    /// Every screen that leaves cancels what it was loading. Counted as a
    /// failure, each one sent the connection monitor to check the NAS, and on
    /// a phone just back from the background that check could fail too.
    @Test("A request the app called off isn't evidence about the NAS")
    func cancellationIsNotAFailure() async throws {
        #expect(FrameStationClient.isCancellation(URLError(.cancelled)))
        #expect(FrameStationClient.isCancellation(CancellationError()))
        #expect(!FrameStationClient.isCancellation(URLError(.timedOut)))
        #expect(!FrameStationClient.isCancellation(URLError(.cannotConnectToHost)))

        let heard = Heard()
        let client = await client(heard: heard)
        let request = Task { try await client.sendEmpty(.get, "v1/hang") }
        try await Task.sleep(for: .milliseconds(200))
        request.cancel()
        await #expect(throws: (any Error).self) { try await request.value }
        #expect(heard.outcomes.isEmpty)
    }

    /// A server from before ladders reads `quality` and nothing else, so the
    /// question rides beside it: asked as a quality of its own, an old server
    /// would have taken it for a request for the original, a 51 Mbps file on a
    /// cellular link.
    @Test("A ladder is asked for beside the quality, never in its place")
    func adaptiveIsAskedBesideTheQuality() async throws {
        let client = await client(heard: Heard())
        let asset = UUID()
        _ = try await client.playbackURL(assetID: asset, quality: .mobile, adaptive: true)
        _ = try await client.playbackURL(assetID: asset, quality: .original)
        let asked = ReportingStub.requested.filter { $0.path.contains(asset.uuidString) }
        let queries = asked.map { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems ?? [] }
        #expect(queries.count == 2)
        #expect(queries.first == [
            URLQueryItem(name: "quality", value: "mobile"), URLQueryItem(name: "adaptive", value: "1"),
        ])
        #expect(queries.last == [URLQueryItem(name: "quality", value: "original")])
    }

    @Test("Writes the server accepted are reported by path, and reads aren't")
    func writesAreReported() async throws {
        let heard = Heard()
        let client = await client(heard: heard)
        let asset = "v1/spaces/\(UUID())/assets/\(UUID())"

        try await client.sendEmpty(.get, asset)
        #expect(heard.writes.isEmpty)

        try await client.sendEmpty(.delete, asset)
        #expect(heard.writes == ["/" + asset])
        // Still a success to the banner, as every answered request is.
        #expect(heard.outcomes.count == 2 && heard.outcomes.allSatisfy { $0 == nil })
    }

    @Test("Signing a device out asks the NAS to, by the device's own address")
    func signingOutDevices() async throws {
        let heard = Heard()
        let client = await client(heard: heard)
        let device = UUID()
        try await client.signOutDevice(device)
        try await client.signOutOtherDevices()
        try await client.signOutThisDevice()
        #expect(heard.writes == [
            "/v1/devices/\(device)", "/v1/devices/others", "/v1/devices/current",
        ])
        let asked = ReportingStub.requests.filter { $0.url.path == "/v1/devices/\(device)" }
        #expect(asked.map(\.method) == ["DELETE"])
    }

    /// The app signs itself out on this, so a wrong password typed at the
    /// sign-in screen mustn't be taken for it.
    @Test("Only a refused sign-in is reported as one, and not a wrong password")
    func refusedSignInIsReported() async throws {
        let refused = Heard()
        func client(host: String) async -> FrameStationClient {
            let client = FrameStationClient(
                configuration: .init(baseURL: URL(string: "https://\(host)")!, token: "token"),
                session: ReportingStub.session()
            )
            await client.observeRefusedSignIn { refused.write(host) }
            return client
        }

        let ended = await client(host: "refusing.test")
        await #expect(throws: (any Error).self) {
            try await ended.signInWithDSM(
                DSMLoginRequest(username: "x", password: "x", deviceName: "x", platform: .ios)
            )
        }
        #expect(refused.writes.isEmpty)
        await #expect(throws: (any Error).self) { try await ended.me() }
        #expect(refused.writes == ["refusing.test"])

        // Any other answer, from a NAS that still knows this device.
        let fine = await client(host: "nas.test")
        try await fine.sendEmpty(.delete, "v1/devices/current")
        await #expect(throws: (any Error).self) {
            try await fine.sendEmpty(.get, "v1/social/pending")
        }
        #expect(refused.writes == ["refusing.test"])
    }

    @Test("Restoring and deleting for good each send the selected photos to the right address")
    func restoreAndPurgeSendTheSelectedPhotos() async throws {
        struct Selection: Decodable {
            let assetIDs: [UUID]
        }

        let client = await client(heard: Heard())
        let space = UUID()
        let restoring = [UUID(), UUID()]
        let purging = [UUID(), UUID(), UUID()]

        // Other tests use the same stub at the same time.
        func requestsInSpace() -> [ReportingStub.Request] {
            ReportingStub.requests.filter { request in
                request.url.pathComponents.contains { UUID(uuidString: $0) == space }
            }
        }

        func path(_ request: ReportingStub.Request) -> String {
            request.url.path().split(separator: "/", omittingEmptySubsequences: false)
                .map { UUID(uuidString: String($0))?.uuidString ?? String($0) }
                .joined(separator: "/")
        }

        try await client.restore(spaceID: space, assetIDs: restoring)
        let afterRestore = requestsInSpace()
        try #require(afterRestore.count == 1)
        let restore = afterRestore[0]
        #expect(restore.method == "POST")
        #expect(path(restore) == "/v1/spaces/\(space)/collections/deleted/restore")
        let restored = try JSONDecoder().decode(Selection.self, from: restore.body)
        #expect(restored.assetIDs == restoring)

        try await client.purge(spaceID: space, assetIDs: purging)
        let afterPurge = requestsInSpace()
        try #require(afterPurge.count == 2)
        let purge = afterPurge[1]
        #expect(purge.method == "POST")
        #expect(path(purge) == "/v1/spaces/\(space)/collections/deleted/purge")
        let purged = try JSONDecoder().decode(Selection.self, from: purge.body)
        #expect(purged.assetIDs == purging)
    }

    /// The Albums page's Recently Deleted count changes as the NAS accepts
    /// each of these, without waiting for the page to be asked for again.
    @Test("Removing, restoring and deleting for good report Recently Deleted's change")
    func recentlyDeletedChangesAreReported() async throws {
        let heard = Heard()
        let client = await client(heard: heard)
        let space = UUID()
        await client.observeRecentlyDeleted { heard.deleted(in: $0, $1) }

        try await client.removeAsset(spaceID: space, assetID: UUID())
        try await client.restore(spaceID: space, assetIDs: [UUID(), UUID()])
        try await client.purge(spaceID: space, assetIDs: [UUID(), UUID(), UUID()])
        // Nothing restored is nothing to report.
        try await client.restore(spaceID: space, assetIDs: [])

        #expect(heard.deleted == [1, -2, -3])
        #expect(heard.deletedIn == [space, space, space])
    }
}
