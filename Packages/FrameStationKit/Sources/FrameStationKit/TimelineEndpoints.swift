import FrameStationAPI
import Foundation
import UniformTypeIdentifiers

extension CharacterSet {
    /// `.urlQueryAllowed` permits `&`, `=` and `+`, which are exactly the
    /// characters that break a *value* inside a query string. A place called
    /// "Baden-Baden & Umgebung" would otherwise arrive as two parameters.
    static let urlQueryValue: CharacterSet = {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return allowed
    }()
}

extension FrameStationClient {

    // MARK: - Timeline

    public func timeline(spaceID: UUID, zoom: TimelineZoom = .day) async throws -> TimelineManifest {
        try await get("v1/spaces/\(spaceID)/timeline?zoom=\(zoom.rawValue)")
    }

    public func bucket(
        spaceID: UUID, key: String, zoom: TimelineZoom = .day
    ) async throws -> TimelineBucketPage {
        try await get("v1/spaces/\(spaceID)/timeline/\(key)?zoom=\(zoom.rawValue)")
    }

    public func changes(
        spaceID: UUID, since: Int64, limit: Int = 500
    ) async throws -> SpaceChanges {
        try await get("v1/spaces/\(spaceID)/changes?since=\(since)&limit=\(limit)")
    }

    // MARK: - Every library at once

    /// The outline of every library the person is in, the same file once.
    /// `spaceID` is their own library. Needs `ServerCapability.allLibraries`.
    public func allLibrariesTimeline(zoom: TimelineZoom = .day) async throws -> TimelineManifest {
        try await get("v1/library/timeline?zoom=\(zoom.rawValue)")
    }

    /// One day, month or year of every library at once. Each item carries its
    /// own library's `spaceID`, and `otherLibraries` when the family has the
    /// same file too.
    public func allLibrariesBucket(
        key: String, zoom: TimelineZoom = .day
    ) async throws -> TimelineBucketPage {
        try await get("v1/library/timeline/\(key)?zoom=\(zoom.rawValue)")
    }

    /// What changed in any of them since `since`, already put the way the
    /// grid shows them: a copy now hidden behind another arrives as a delete,
    /// and the copy that takes its place as an insert.
    public func allLibrariesChanges(
        since: Int64, limit: Int = 500
    ) async throws -> SpaceChanges {
        try await get("v1/library/changes?since=\(since)&limit=\(limit)")
    }

    // MARK: - Either

    /// A timeline's outline, wherever it comes from.
    public func timeline(
        source: TimelineSource, zoom: TimelineZoom = .day
    ) async throws -> TimelineManifest {
        switch source {
        case .library(let id): try await timeline(spaceID: id, zoom: zoom)
        case .allLibraries: try await allLibrariesTimeline(zoom: zoom)
        }
    }

    public func bucket(
        source: TimelineSource, key: String, zoom: TimelineZoom = .day
    ) async throws -> TimelineBucketPage {
        switch source {
        case .library(let id): try await bucket(spaceID: id, key: key, zoom: zoom)
        case .allLibraries: try await allLibrariesBucket(key: key, zoom: zoom)
        }
    }

    public func changes(
        source: TimelineSource, since: Int64, limit: Int = 500
    ) async throws -> SpaceChanges {
        switch source {
        case .library(let id): try await changes(spaceID: id, since: since, limit: limit)
        case .allLibraries: try await allLibrariesChanges(since: since, limit: limit)
        }
    }

    public func detail(spaceID: UUID, assetID: UUID) async throws -> AssetDetail {
        try await get("v1/spaces/\(spaceID)/assets/\(assetID)/detail")
    }

    // MARK: - Search

    /// The places this space has photos from.
    ///
    /// Bounded by `limit`, because the full vocabulary grows one entry per town
    /// anyone ever passed through. `query` filters by name so a caller holding
    /// only the top few can still search all of them; `alphabetical` is for the
    /// full list, where the job is finding a name rather than being shown the
    /// ones you shoot most.
    public func places(
        spaceID: UUID, matching query: String = "",
        limit: Int = 12, alphabetical: Bool = false
    ) async throws -> PlacesResponse {
        var path = "v1/spaces/\(spaceID)/places?limit=\(limit)"
        if alphabetical { path += "&sort=name" }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let encoded = trimmed.addingPercentEncoding(
                withAllowedCharacters: .urlQueryValue
            ) ?? ""
            path += "&q=\(encoded)"
        }
        return try await get(path)
    }

    /// Photos taken somewhere whose name contains `place`.
    public func search(
        spaceID: UUID, place: String, offset: Int = 0, limit: Int = 120
    ) async throws -> SearchResults {
        let encoded = place.addingPercentEncoding(
            withAllowedCharacters: .urlQueryValue
        ) ?? ""
        return try await get(
            "v1/spaces/\(spaceID)/search?place=\(encoded)&offset=\(offset)&limit=\(limit)"
        )
    }

    /// Whatever was typed: places, things in the photos, years and months,
    /// every word of which has to match.
    ///
    /// Sent as `place` as well as `q`. A server that predates `q` ignores it
    /// and answers a place search, which is what typing meant before.
    public func search(
        spaceID: UUID, text: String, offset: Int = 0, limit: Int = 120
    ) async throws -> SearchResults {
        let encoded = text.addingPercentEncoding(
            withAllowedCharacters: .urlQueryValue
        ) ?? ""
        return try await get(
            "v1/spaces/\(spaceID)/search?q=\(encoded)&place=\(encoded)"
            + "&offset=\(offset)&limit=\(limit)"
        )
    }

    /// What this library's photos were seen to show, commonest first, or the
    /// ones matching what's typed. Only what this person's own devices
    /// recognized.
    public func things(
        spaceID: UUID, matching query: String = "", limit: Int = 12
    ) async throws -> ThingsResponse {
        var path = "v1/spaces/\(spaceID)/things?limit=\(limit)"
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let encoded = trimmed.addingPercentEncoding(
                withAllowedCharacters: .urlQueryValue
            ) ?? ""
            path += "&q=\(encoded)"
        }
        return try await get(path)
    }

    /// A few searches the library will answer, for the search screen to offer
    /// before anything is typed. Needs `ServerCapability.searchSuggestions`.
    public func searchSuggestions(spaceID: UUID) async throws -> SearchSuggestionsResponse {
        try await get("v1/spaces/\(spaceID)/search/suggestions")
    }

    // MARK: - Collections

    /// The whole Albums page, including rows for albums shared with people.
    /// Older servers ignore albumRows.
    ///
    /// The device's own date goes up with it. "On this day" means the day the
    /// person is having, and a NAS in another timezone — or simply a request
    /// made at one in the morning — would otherwise answer for the wrong one.
    public func collections(spaceID: UUID, on date: Date = Date()) async throws -> CollectionsResponse {
        try await get("v1/spaces/\(spaceID)/collections?date=\(Self.dayStamp(date))&family=1&albumRows=1")
    }

    /// The photos inside one collection, opened with the key its card carried.
    ///
    /// With `highlights`, the best that many instead, in the order they were
    /// taken, with `total` still counting them all. The answer holds
    /// everything when the server can't choose: the collection isn't analyzed
    /// enough, it's small, or the server predates highlights.
    ///
    /// With `family`, the family's photos too (`family=1`): an album on your
    /// own page, or one found in the family's photos, takes in the photos
    /// from the other libraries you're in, each carrying its own `spaceID`.
    /// Leave it off for a shared library's own page, whose albums are that
    /// library's alone, as its counts are. A server that predates it ignores
    /// the parameter.
    ///
    /// A person's photos come a page at a time, newest first: `nextOffset`
    /// is where the next page starts, passed back as `offset`.
    public func collectionItems(
        spaceID: UUID, kind: CollectionKind, key: String, on date: Date = Date(),
        highlights: Int? = nil, offset: Int? = nil, family: Bool = true
    ) async throws -> SearchResults {
        let encodedKey = key.addingPercentEncoding(
            withAllowedCharacters: .urlQueryValue
        ) ?? ""
        return try await get(
            "v1/spaces/\(spaceID)/collections/items"
            + "?kind=\(kind.rawValue)&key=\(encodedKey)&date=\(Self.dayStamp(date))"
            + (highlights.map { "&highlights=\($0)" } ?? "")
            + (offset.map { "&offset=\($0)" } ?? "")
            + (family ? "&family=1" : "")
        )
    }

    /// The calendar day as the *device* reckons it, which is the only reckoning
    /// that matters for a collection built around "today".
    static func dayStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// Names a day, or clears the name.
    ///
    /// `everyYear` is the birthday-versus-party distinction: a birthday is this
    /// date in every year, an engagement party is this date once. Passing a nil
    /// or empty name forgets whichever one applies.
    public func nameOccasion(
        spaceID: UUID, day: String, name: String?, everyYear: Bool
    ) async throws {
        try await sendBodyNoContent(
            .put, "v1/spaces/\(spaceID)/collections/name",
            body: NameOccasionRequest(day: day, name: name, everyYear: everyYear)
        )
    }

    /// What is still in the bin and still on disk.
    public func deletedItems(spaceID: UUID) async throws -> SearchResults {
        try await get("v1/spaces/\(spaceID)/collections/deleted")
    }

    /// Puts removed photographs back where they were.
    @discardableResult
    public func restore(spaceID: UUID, assetIDs: [UUID]) async throws -> MediaEditResponse {
        let result: MediaEditResponse = try await post(
            "v1/spaces/\(spaceID)/collections/deleted/restore",
            body: RestoreAssetsRequest(assetIDs: assetIDs)
        )
        noteRecentlyDeleted(in: spaceID, change: -result.updated)
        return result
    }

    /// Deletes removed photographs immediately, ahead of the 29-day sweep. The
    /// bytes go; there is no putting these back. The caller confirms first.
    @discardableResult
    public func purge(spaceID: UUID, assetIDs: [UUID]) async throws -> MediaEditResponse {
        let result: MediaEditResponse = try await post(
            "v1/spaces/\(spaceID)/collections/deleted/purge",
            body: PurgeAssetsRequest(assetIDs: assetIDs)
        )
        noteRecentlyDeleted(in: spaceID, change: -result.updated)
        return result
    }

    // MARK: - Media URLs

    /// Built rather than fetched so a grid cell can hand a URL straight to the
    /// image loader without a round trip.
    /// `version` is `assets.thumb_version` (0 when unknown). The server ignores
    /// it — it only makes the URL change when the server regenerates a
    /// thumbnail, so the device stops serving the old bytes from its one-year
    /// immutable cache and fetches the new ones. Adding it at all busts the
    /// pre-versioning cache, since those entries had no `v`.
    public func thumbnailURL(assetID: UUID, size: Int = 256, version: Int = 0) -> URL? {
        URL(string: "v1/assets/\(assetID)/thumb?size=\(size)&v=\(version)", relativeTo: baseURL)
    }

    /// The full-screen picture, versioned the way thumbnails are and for the
    /// same reason: a video's preview is drawn from its poster, so a poster
    /// made again (an HDR clip's, tone-mapped since v5) is a new preview, and
    /// without `v` a device that had opened the clip went on showing the gray
    /// one from its cache. The server reads no `v`.
    public func previewURL(assetID: UUID, version: Int = 0) -> URL? {
        URL(string: "v1/assets/\(assetID)/preview?v=\(version)", relativeTo: baseURL)
    }

    public func originalURL(assetID: UUID) -> URL? {
        URL(string: "v1/assets/\(assetID)/original", relativeTo: baseURL)
    }

    /// The original, written to a file in `directory` as it arrives rather
    /// than held in memory — a video can run to gigabytes, and a phone ends an
    /// app that holds one — named `name` with the extension its type calls
    /// for, or `fallbackExtension` when the NAS doesn't say.
    ///
    /// The bytes are the NAS's own, untouched, which is what lets a copy saved
    /// back to the phone be recognized as the photo it already has.
    ///
    /// `progress` hears how much of the file has arrived, from 0 to 1, for
    /// anyone waiting on a long video. It stays at 0 when the NAS doesn't say
    /// how big the file is.
    public func downloadOriginal(
        assetID: UUID, to directory: URL, name: String, fallbackExtension: String,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard let url = originalURL(assetID: assetID) else {
            throw FrameStationClientError.invalidURL("original")
        }
        var request = URLRequest(url: url)
        if let header = authorizationHeader() {
            request.setValue(header, forHTTPHeaderField: "Authorization")
        }
        let (downloaded, response) = try await URLSession.shared.download(
            for: request, delegate: progress.map(DownloadProgressReporter.init)
        )
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: downloaded)
            throw FrameStationClientError.http(
                status: (response as? HTTPURLResponse)?.statusCode ?? -1, reason: nil
            )
        }
        let ext = http.mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension }
            ?? fallbackExtension
        let file = directory.appendingPathComponent(name).appendingPathExtension(ext)
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: downloaded, to: file)
        return file
    }

    /// Bearer header for media requests, which bypass `send` and go straight
    /// through `URLSession` so they can stream.
    public func authorizationHeader() -> String? {
        currentToken.map { "Bearer \($0)" }
    }
}

extension FrameStationClient {
    /// Per-user favorite. Idempotent in both directions.
    public func setFavorite(
        spaceID: UUID, assetID: UUID, _ favorite: Bool
    ) async throws {
        try await sendEmpty(
            favorite ? .put : .delete,
            "v1/spaces/\(spaceID)/assets/\(assetID)/favorite"
        )
    }
}

// MARK: - Rating and tags

extension FrameStationClient {
    /// Stars, 0–5, where 0 clears the rating.
    ///
    /// Not per-user, unlike `setFavorite`: rating a photo in a shared space
    /// rates it for everyone in that space.
    public func setRating(spaceID: UUID, assetID: UUID, _ rating: Int) async throws {
        try await sendBodyNoContent(
            .put, "v1/spaces/\(spaceID)/assets/\(assetID)/rating",
            body: SetRatingRequest(rating: rating)
        )
    }

    /// Adds and removes tags in one call, returning what the photo carries
    /// afterward — so the viewer can redraw without refetching its detail.
    @discardableResult
    public func editTags(
        spaceID: UUID, assetID: UUID, add: [String] = [], remove: [String] = []
    ) async throws -> [String] {
        let response: TagListResponse = try await post(
            "v1/spaces/\(spaceID)/assets/\(assetID)/tags",
            body: EditTagsRequest(add: add, remove: remove)
        )
        return response.tags
    }

    /// Every tag in use in this library, for the editor to offer.
    public func spaceTags(spaceID: UUID) async throws -> [String] {
        let response: TagListResponse = try await get("v1/spaces/\(spaceID)/tags")
        return response.tags
    }
}

// MARK: - Correcting the record

extension FrameStationClient {
    /// Re-times photos, and moves their files to match.
    ///
    /// One call for the whole selection rather than one per photo: a date change
    /// moves the file on disk, and a partial batch spread over fifty requests is
    /// a much worse thing to recover from than one that either largely worked or
    /// largely didn't.
    ///
    /// Build `items` with `CaptureTimeEdit.plan` — the shift-versus-set-all
    /// arithmetic lives there so the sheet can show exactly what it will apply.
    @discardableResult
    public func setCaptureTimes(
        spaceID: UUID, items: [EditCaptureTimeRequest.Item]
    ) async throws -> MediaEditResponse {
        try await post(
            "v1/spaces/\(spaceID)/assets/capture-time",
            body: EditCaptureTimeRequest(items: items)
        )
    }

    /// Turns photos a quarter or half turn.
    ///
    /// Relative, not absolute: "rotate left" is what the button says, and after
    /// somebody else has already straightened a photo the client's idea of its
    /// current orientation is stale anyway.
    ///
    /// Returns as soon as the record is written. Thumbnails are regenerated in
    /// the background and arrive over the usual delta sync, so a bulk rotate
    /// doesn't hold the app open while a NAS re-renders two hundred images.
    @discardableResult
    public func rotate(
        spaceID: UUID, assetIDs: [UUID], _ rotation: MediaRotation
    ) async throws -> MediaEditResponse {
        try await post(
            "v1/spaces/\(spaceID)/assets/orientation",
            body: RotateMediaRequest(assetIDs: assetIDs, rotation: rotation)
        )
    }

    /// Sets or clears where a photo was taken.
    ///
    /// The place *name* comes back from the server rather than being sent to it:
    /// search matches on the name the server derived, so a client-supplied one
    /// would be a place you could read and not find. Pass nil for both to clear.
    @discardableResult
    public func setLocation(
        spaceID: UUID, assetID: UUID, latitude: Double?, longitude: Double?
    ) async throws -> SetLocationResponse {
        try await put(
            "v1/spaces/\(spaceID)/assets/\(assetID)/location",
            body: SetLocationRequest(latitude: latitude, longitude: longitude)
        )
    }

    /// Puts photos into a shared space, leaving the originals where they are.
    ///
    /// Returns the ids they carry **in the destination**, which are not the ids
    /// that were sent — the destination gets its own rows — so the app can walk
    /// them there rather than asking anyone to take its word for it. The source
    /// ids come back too, for offering to remove the originals afterward.
    @discardableResult
    public func share(
        spaceID: UUID, assetIDs: [UUID], to destinationSpaceID: UUID
    ) async throws -> ShareAssetsResponse {
        try await post(
            "v1/spaces/\(spaceID)/assets/share",
            body: ShareAssetsRequest(
                assetIDs: assetIDs, destinationSpaceID: destinationSpaceID
            )
        )
    }

    /// Corrects who photos are attributed to, or clears the correction.
    ///
    /// Never rewrites who uploaded them — that stays recorded server-side as the
    /// fact it is. Passing nil for `creditedTo` drops the override and returns
    /// the credit to the uploader.
    @discardableResult
    public func setCredit(
        spaceID: UUID, assetIDs: [UUID], creditedTo: UUID?
    ) async throws -> MediaEditResponse {
        try await post(
            "v1/spaces/\(spaceID)/assets/credit",
            body: SetCreditRequest(assetIDs: assetIDs, creditedTo: creditedTo)
        )
    }
}

// MARK: - Spaces

extension FrameStationClient {
    /// Everyone with an account on this NAS, for picking members.
    public func household() async throws -> HouseholdResponse {
        try await get("v1/household")
    }

    public func createSpace(_ body: CreateSpaceRequest) async throws -> SpaceDTO {
        try await post("v1/spaces", body: body)
    }

    public func renameSpace(_ spaceID: UUID, to name: String) async throws -> SpaceDTO {
        try await patch("v1/spaces/\(spaceID)", body: RenameSpaceRequest(name: name))
    }

    public func members(spaceID: UUID) async throws -> SpaceMembersResponse {
        try await get("v1/spaces/\(spaceID)/members")
    }

    public func addMember(
        spaceID: UUID, userID: UUID, role: SpaceRole = .contributor
    ) async throws {
        try await sendBodyNoContent(
            .put, "v1/spaces/\(spaceID)/members/\(userID)", body: AddMemberRequest(role: role)
        )
    }

    public func removeMember(spaceID: UUID, userID: UUID) async throws {
        try await sendEmpty(.delete, "v1/spaces/\(spaceID)/members/\(userID)")
    }
}

// MARK: - DSM sign-in

extension FrameStationClient {
    /// Signs in with a Synology DSM account. The password goes to the server
    /// once and is never stored; the returned token is what the app keeps.
    public func signInWithDSM(_ body: DSMLoginRequest) async throws -> DSMLoginResponse {
        let response: DSMLoginResponse = try await post("v1/auth/dsm", body: body, authenticated: false)
        setToken(response.token)
        return response
    }
}

/// Passes a download's progress on as it arrives. A task's own delegate, held
/// by the task until it ends, so the observation lives exactly as long.
private final class DownloadProgressReporter: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ report: @escaping @Sendable (Double) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let report = report
        observation = task.progress.observe(\.fractionCompleted) { progress, _ in
            report(progress.fractionCompleted)
        }
    }
}
