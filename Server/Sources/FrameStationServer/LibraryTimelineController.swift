import FrameStationAPI
import Foundation
import SQLKit
import Vapor

/// All Photos: every library a person is in as one timeline, each file once.
/// ALL-PHOTOS.md §3.
///
/// The same three answers a library's own timeline gives (`TimelineController`)
/// — the manifest, a bucket's items, and the changes since a cursor — over
/// the person's own library, every shared library and every shared album
/// they're in, read fresh on every request from `FamilyAlbums.libraries(of:)`.
/// Being in a library is the whole access check: one they leave is gone from
/// the next answer, and one they were never in is never read.
///
/// A file the family shares is a copy, an asset row of its own with the same
/// SHA-256, so the same photo can sit in three libraries. All shows it once:
/// the copy in the library that comes first in `libraries(of:)`'s order (your
/// own, then shared libraries, then shared albums), the oldest placement
/// there, then the lowest id. Only a copy the person could see counts, in
/// being shown and in hiding another: a copy that's deleted, reported, from
/// someone they blocked, or a part of another photo (a Live Photo's motion, a
/// stacked file) leaves the next one in line to stand for the file.
///
/// Every item names the other libraries holding the same file
/// (`TimelineItem.otherLibraries`), which is how an app says where a photo
/// stays when your copy of it goes.
///
/// Nothing is stored for this: the libraries' own rows are read as they are.
struct LibraryTimelineController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let protected = routes
            .grouped(DeviceTokenAuthenticator())
            .grouped(AuthenticatedDevice.guardMiddleware())

        protected.get("library", "timeline", use: manifest)
        protected.get("library", "timeline", ":bucket", use: bucket)
        protected.get("library", "changes", use: changes)
    }

    // MARK: - Which copy is shown

    /// The placements All shows, as `sa` joined to its asset `a`: in one of
    /// `libraries`, visible to `userID`, and the first copy of its file.
    ///
    /// Measured on 70,000 photos of your own and 30,000 of the family's (8,000
    /// of them copies of yours): the anti-join below became a parallel hash
    /// anti-join on the SHA-256, 97 ms for the whole manifest against 63 ms
    /// for the same rows with no copies taken out and 45 ms for your library
    /// alone. `DISTINCT ON (sha256)` sorted every row by a 64-character string
    /// and took 100 ms, and a materialized list of the rows joined to itself
    /// lost the parallel workers and took 122 ms. Written with
    /// `array_position` rather than a joined list of libraries so it stays
    /// parallel: a CTE is never read by a worker. A bucket of a few hundred
    /// rows answers the same test one copy at a time off `assets_sha256` and
    /// `space_assets_asset_id`.
    static func shown(in libraries: [UUID], for userID: UUID) -> SQLQueryString {
        """
        sa.space_id = ANY(\(bind: libraries)::uuid[])
        AND sa.deleted_at IS NULL
        AND \(unsafeRaw: TimelineController.visible)
        AND \(Hidden.excluded(for: userID))
        AND NOT EXISTS (
            SELECT 1 \(copies(in: libraries, for: userID))
              AND (array_position(\(bind: libraries)::uuid[], s2.space_id), s2.uploaded_at, s2.id)
                < (array_position(\(bind: libraries)::uuid[], sa.space_id), sa.uploaded_at, sa.id)
        )
        """
    }

    /// Every placement in `libraries` of the file `a` holds that `userID`
    /// could see, as `s2` and its asset `a2`, `sa`'s own included: a `FROM`
    /// and `WHERE` to finish.
    private static func copies(in libraries: [UUID], for userID: UUID) -> SQLQueryString {
        """
        FROM assets a2
        JOIN space_assets s2 ON s2.asset_id = a2.id
        WHERE a2.sha256 = a.sha256
          AND s2.space_id = ANY(\(bind: libraries)::uuid[])
          AND s2.deleted_at IS NULL
          AND \(unsafeRaw: TimelineController.visible(asset: "a2"))
          AND \(Hidden.excluded(for: userID, placement: "s2"))
        """
    }

    /// The other libraries holding `sa`'s file, in `libraries`' order, as a
    /// `uuid[]` column: empty when there are none.
    private static func otherLibraries(in libraries: [UUID], for userID: UUID) -> SQLQueryString {
        """
        ARRAY(
            SELECT s2.space_id \(copies(in: libraries, for: userID))
              AND s2.space_id <> sa.space_id
            GROUP BY s2.space_id
            ORDER BY min(array_position(\(bind: libraries)::uuid[], s2.space_id))
        )
        """
    }

    /// A row of a bucket or a change: the item, and where else its file is.
    private static func item(from row: any SQLRow) throws -> TimelineItem {
        var item = try row.decode(model: TimelineController.ItemRow.self).toItem()
        let others = try row.decode(column: "otherLibraries", as: [UUID].self)
        item.otherLibraries = others.isEmpty ? nil : others
        return item
    }

    /// Every column an item needs, as `TimelineController.bucket` reads it,
    /// and `otherLibraries`.
    private static func itemColumns(in libraries: [UUID], for userID: UUID) -> SQLQueryString {
        """
        \(unsafeRaw: TimelineController.itemColumns),
        EXISTS (
            SELECT 1 FROM space_asset_favorites f
            WHERE f.space_asset_id = sa.id AND f.user_id = \(bind: userID)
        ) AS "isFavorite",
        \(otherLibraries(in: libraries, for: userID)) AS "otherLibraries"
        """
    }

    // MARK: - Manifest

    @Sendable
    func manifest(req: Request) async throws -> TimelineManifest {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let zoom = TimelineZoom(rawValue: req.query[String.self, at: "zoom"] ?? "day") ?? .day

        let libraries = try await FamilyAlbums.libraries(of: device.userID, on: req.sql)
        guard let personal = libraries.personal else {
            throw Abort(.notFound, reason: "No such space.")
        }
        let ids = libraries.all

        // Before the photos are counted, not after: a change that lands in
        // between is then both counted and replayed, which applying changes
        // idempotently makes harmless, rather than in neither.
        let cursor = try await ChangeHorizon.settled(in: ids, on: req.sql, logger: req.logger) ?? 0

        var buckets: [TimelineBucket]
        if zoom == .day {
            // Every photo shown, read once, a row a day: counted by place
            // here, and the days spent in more than one area grouped from the
            // same photos. A library's own manifest counts in SQL and reads
            // photos only for those days, but the family's photos put most
            // days in more than one place (you at home, your sister at hers),
            // and counting and reading apart took the copies out twice: 420 ms
            // against 335 for this, with 190 for your library alone.
            let photos = try await Self.dayPhotos(in: ids, for: device.userID, on: req.sql)
            let spread: [String]
            (buckets, spread) = TimelineController.buckets(from: Self.placeRows(photos), zoom: zoom)
            if !spread.isEmpty {
                var grouping: [String: [HeaderPlaces.DayPhoto]] = [:]
                for key in spread { grouping[key] = photos[key] }
                buckets = TimelineController.grouped(buckets, by: grouping)
            }
        } else {
            buckets = TimelineController.buckets(
                from: try await Self.placeRows(zoom: zoom, in: ids, for: device.userID, on: req.sql),
                zoom: zoom
            ).buckets
        }

        return TimelineManifest(
            spaceID: personal,
            zoom: zoom,
            total: buckets.reduce(0) { $0 + $1.count },
            cursor: cursor,
            buckets: buckets
        )
    }

    // MARK: - Bucket items

    @Sendable
    func bucket(req: Request) async throws -> TimelineBucketPage {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let key = try req.parameters.require("bucket")
        let zoom = TimelineZoom(rawValue: req.query[String.self, at: "zoom"] ?? "day") ?? .day

        // A key that names no day, month or year at this zoom matches nothing.
        guard let span = TimelineController.span(ofBucket: key, zoom: zoom) else {
            return TimelineBucketPage(key: key, zoom: zoom, items: [])
        }
        let ids = try await FamilyAlbums.libraries(of: device.userID, on: req.sql).all
        guard !ids.isEmpty else { return TimelineBucketPage(key: key, zoom: zoom, items: []) }

        // By capture-time range, which the index answers, as
        // `TimelineController.bucket` finds a library's. The anti-join runs
        // once per photo of the day, off the SHA-256 index. Where each photo
        // was comes along too, for the day's areas.
        let rows = try await req.sql.raw("""
            SELECT \(Self.itemColumns(in: ids, for: device.userID)),
                   \(unsafeRaw: TimelineController.placeName) AS place,
                   a.lat AS latitude, a.lon AS longitude
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE \(Self.shown(in: ids, for: device.userID))
              AND (
                  (a.local_captured_at >= \(unsafeRaw: span.start)
                   AND a.local_captured_at < \(unsafeRaw: span.end))
                  OR (a.local_captured_at IS NULL
                      AND (a.created_at AT TIME ZONE 'UTC') >= \(unsafeRaw: span.start)
                      AND (a.created_at AT TIME ZONE 'UTC') < \(unsafeRaw: span.end))
              )
            ORDER BY \(unsafeRaw: TimelineController.localTime) DESC, sa.id
            """).all()
        var items = try rows.map(Self.item(from:))

        // Areas as a library's own day has them, over the copies shown here:
        // the day's photos are these rows, so they're read once rather than
        // asked for again the way a library's page asks.
        if zoom == .day {
            struct Where: Decodable {
                let place: String?
                let latitude: Double?
                let longitude: Double?
            }
            let photos = try zip(items, rows).map { item, row in
                let location = try row.decode(model: Where.self)
                return HeaderPlaces.DayPhoto(
                    id: item.id, place: location.place,
                    latitude: location.latitude, longitude: location.longitude,
                    contributor: item.uploadedBy, at: item.capturedAt
                )
            }
            TimelineController.group(&items, by: photos)
        }

        return TimelineBucketPage(key: key, zoom: zoom, items: items)
    }

    // MARK: - Areas

    /// A day's photos counted by place, as a library's own manifest counts
    /// them in SQL (`TimelineController.manifest`): one row per place per
    /// day, and one for the photos with none, newest day first. The averages
    /// leave out photos with no location, as `avg` does.
    private static func placeRows(
        _ photos: [String: [HeaderPlaces.DayPhoto]]
    ) -> [TimelineController.BucketPlaceRow] {
        struct Tally {
            var count = 0
            var latitude = 0.0, latitudes = 0
            var longitude = 0.0, longitudes = 0
            var first: Date?
        }
        var rows: [TimelineController.BucketPlaceRow] = []
        for (key, day) in photos {
            var tallies: [String?: Tally] = [:]
            for photo in day {
                var tally = tallies[photo.place] ?? Tally()
                tally.count += 1
                if let latitude = photo.latitude { tally.latitude += latitude; tally.latitudes += 1 }
                if let longitude = photo.longitude { tally.longitude += longitude; tally.longitudes += 1 }
                tally.first = min(tally.first ?? photo.at, photo.at)
                tallies[photo.place] = tally
            }
            for (place, tally) in tallies {
                rows.append(TimelineController.BucketPlaceRow(
                    key: key, place: place, count: tally.count,
                    latitude: tally.latitudes > 0 ? tally.latitude / Double(tally.latitudes) : nil,
                    longitude: tally.longitudes > 0 ? tally.longitude / Double(tally.longitudes) : nil,
                    first: tally.first
                ))
            }
        }
        return rows.sorted(by: Self.inManifestOrder)
    }

    /// Newest bucket first, and in a bucket, places by name with no place
    /// last: the order a library's own manifest reads its rows in, so ties
    /// between places break the same way every time.
    private static func inManifestOrder(
        _ a: TimelineController.BucketPlaceRow, _ b: TimelineController.BucketPlaceRow
    ) -> Bool {
        if a.key != b.key { return a.key > b.key }
        switch (a.place, b.place) {
        case let (a?, b?): return a < b
        case (.some, nil): return true
        default: return false
        }
    }

    /// The photos shown counted by month or year and place, as a library's
    /// own manifest counts them, read a row a bucket with its places in
    /// arrays: 7,000 places by month took longer to decode a row each than
    /// to count (see `dayPhotos`).
    private static func placeRows(
        zoom: TimelineZoom, in libraries: [UUID], for userID: UUID, on sql: any SQLDatabase
    ) async throws -> [TimelineController.BucketPlaceRow] {
        struct Row: Decodable {
            let key: String
            /// Empty where there's no place, which `placed` tells apart
            /// from a place with an empty name.
            let places: [String]
            let placed: [Bool]
            let counts: [Int]
            /// NaN where none of the place's photos has a location.
            let lats: [Double]
            let lons: [Double]
            /// Seconds, on the photos' own wall clock read as UTC.
            let firsts: [Double]
        }
        // Allowlisted, never interpolated from the request.
        let pattern = TimelineController.format(for: zoom)
        let rows = try await sql.raw("""
            SELECT key,
                   array_agg(COALESCE(place, '') ORDER BY place) AS places,
                   array_agg(place IS NOT NULL ORDER BY place) AS placed,
                   array_agg(count ORDER BY place) AS counts,
                   array_agg(COALESCE(latitude, 'NaN') ORDER BY place) AS lats,
                   array_agg(COALESCE(longitude, 'NaN') ORDER BY place) AS lons,
                   array_agg(extract(epoch FROM first)::float8 ORDER BY place) AS firsts
            FROM (
                SELECT to_char(\(unsafeRaw: TimelineController.localTime), \(bind: pattern)) AS key,
                       \(unsafeRaw: TimelineController.placeName) AS place,
                       count(*) AS count,
                       avg(a.lat) AS latitude,
                       avg(a.lon) AS longitude,
                       min(\(unsafeRaw: TimelineController.localTime)) AS first
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                WHERE \(Self.shown(in: libraries, for: userID))
                GROUP BY 1, 2
            ) g
            GROUP BY key
            ORDER BY key DESC
            """).all(decoding: Row.self)

        var out: [TimelineController.BucketPlaceRow] = []
        for row in rows {
            let count = row.places.count
            guard row.placed.count == count, row.counts.count == count, row.lats.count == count,
                  row.lons.count == count, row.firsts.count == count else { continue }
            for index in 0..<count {
                out.append(TimelineController.BucketPlaceRow(
                    key: row.key,
                    place: row.placed[index] ? row.places[index] : nil,
                    count: row.counts[index],
                    latitude: row.lats[index].isNaN ? nil : row.lats[index],
                    longitude: row.lons[index].isNaN ? nil : row.lons[index],
                    first: Date(timeIntervalSince1970: row.firsts[index])
                ))
            }
        }
        return out
    }

    /// Every photo shown, by day, as `HeaderPlaces.group` takes them.
    ///
    /// One row a day with its photos in arrays, as `FamilyAlbums.photos`
    /// reads them: on 94,000 photos, decoding them a row each took longer
    /// than the query. Arrays of plain values, with stand-ins for nothing,
    /// because the driver decodes those natively and an array of optionals
    /// the slow way, which cost another 25 ms.
    private static func dayPhotos(
        in libraries: [UUID], for userID: UUID, on sql: any SQLDatabase
    ) async throws -> [String: [HeaderPlaces.DayPhoto]] {
        struct Row: Decodable {
            let key: String
            let ids: [UUID]
            /// Empty where a photo has no place, which `placed` tells
            /// apart from a place with an empty name.
            let places: [String]
            let placed: [Bool]
            /// NaN where a photo has no location.
            let lats: [Double]
            let lons: [Double]
            let contributors: [UUID]
            /// Seconds, on the photo's own wall clock read as UTC.
            let times: [Double]
        }
        let rows = try await sql.raw("""
            SELECT to_char(\(unsafeRaw: TimelineController.localTime), 'YYYY-MM-DD') AS key,
                   array_agg(sa.id) AS ids,
                   array_agg(COALESCE(\(unsafeRaw: TimelineController.placeName), '')) AS places,
                   array_agg(\(unsafeRaw: TimelineController.placeName) IS NOT NULL) AS placed,
                   array_agg(COALESCE(a.lat, 'NaN')) AS lats,
                   array_agg(COALESCE(a.lon, 'NaN')) AS lons,
                   array_agg(COALESCE(sa.credited_to_user_id, sa.uploaded_by_user_id)) AS contributors,
                   array_agg(extract(epoch FROM \(unsafeRaw: TimelineController.localTime))::float8) AS times
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE \(Self.shown(in: libraries, for: userID))
            GROUP BY 1
            """).all(decoding: Row.self)

        var photos: [String: [HeaderPlaces.DayPhoto]] = [:]
        for row in rows {
            let count = row.ids.count
            guard row.places.count == count, row.placed.count == count,
                  row.lats.count == count, row.lons.count == count,
                  row.contributors.count == count, row.times.count == count else { continue }
            photos[row.key] = (0..<count).map { index in
                HeaderPlaces.DayPhoto(
                    id: row.ids[index],
                    place: row.placed[index] ? row.places[index] : nil,
                    latitude: row.lats[index].isNaN ? nil : row.lats[index],
                    longitude: row.lons[index].isNaN ? nil : row.lons[index],
                    contributor: row.contributors[index],
                    at: Date(timeIntervalSince1970: row.times[index])
                )
            }
        }
        return photos
    }

    // MARK: - Delta sync

    private struct ChangeRow: Decodable {
        let seq: Int64
        let op: String
        let entityID: UUID
    }

    private struct CopyRow: Decodable {
        let id: UUID
        let sha256: String
        let shown: Bool
    }

    /// The changes in every library since `since`, told as All shows them.
    ///
    /// A library's own feed says what happened to each placement. Here a
    /// file can be shown by any one of its copies, and which one can change
    /// when another copy is added, removed or hidden, so each change is told
    /// as where its file now stands: a delete for every copy of it that isn't
    /// the one shown (an app holds at most one, and can't say which), then the
    /// shown copy itself with its item, if any copy is left to show. A
    /// placement whose row is gone gets its delete alone. Told from what the
    /// libraries hold now, the same file changed twice on a page says the
    /// same thing twice, which is said once.
    ///
    /// Paging is the library feed's: a page is up to `limit` rows of the
    /// change log, `cursor` is the last one's `seq`, and `hasMore` says
    /// whether another follows, however many changes a row was told as.
    @Sendable
    func changes(req: Request) async throws -> SpaceChanges {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let since = req.query[Int64.self, at: "since"] ?? 0
        let limit = min(max(req.query[Int.self, at: "limit"] ?? 500, 1), 1000)

        let ids = try await FamilyAlbums.libraries(of: device.userID, on: req.sql).all
        let nothing = SpaceChanges(cursor: since, hasMore: false, changes: [])
        guard !ids.isEmpty else { return nothing }

        // Only as far as no writer can still slip a change in behind. See
        // `ChangeHorizon`; a phone that's turned away asks again on its next
        // poll, which is what it would do with an empty page anyway.
        guard let horizon = try await ChangeHorizon.settled(
            in: ids, on: req.sql, logger: req.logger, giveUp: true
        ) else { return nothing }

        // Each library's next rows off `change_log (space_id, seq)`, then the
        // first of them all: `space_id = ANY(...)` would sort every change
        // since `since` in all of them to find the first 500.
        let rows = try await req.sql.raw("""
            SELECT c.seq, c.op, c.entity_id AS "entityID"
            FROM unnest(\(bind: ids)::uuid[]) l(id)
            CROSS JOIN LATERAL (
                SELECT seq, op, entity_id FROM change_log
                WHERE space_id = l.id
                  AND seq > \(bind: since)
                  AND seq <= \(bind: horizon)
                  AND entity = 'space_asset'
                ORDER BY seq
                LIMIT \(bind: limit + 1)
            ) c
            ORDER BY c.seq
            LIMIT \(bind: limit + 1)
            """).all(decoding: ChangeRow.self)

        let hasMore = rows.count > limit
        let page = hasMore ? Array(rows.prefix(limit)) : rows
        guard !page.isEmpty else { return nothing }

        // Every copy, in these libraries, of each file a change touched, and
        // whether it's the one shown. A changed placement is one of them
        // unless its row is gone. In the order copies are shown in, so the
        // same changes are always told the same way.
        let changed = Array(Set(page.map(\.entityID)))
        let copies = try await req.sql.raw("""
            SELECT sa.id, a.sha256,
                   (\(Self.shown(in: ids, for: device.userID))) AS shown
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = ANY(\(bind: ids)::uuid[])
              AND a.sha256 IN (
                  SELECT f.sha256 FROM space_assets p
                  JOIN assets f ON f.id = p.asset_id
                  WHERE p.id = ANY(\(bind: changed)::uuid[])
              )
            ORDER BY array_position(\(bind: ids)::uuid[], sa.space_id), sa.uploaded_at, sa.id
            """).all(decoding: CopyRow.self)

        var fileOf: [UUID: String] = [:]
        var copiesOf: [String: [UUID]] = [:]
        var shownIDs: [UUID] = []
        for copy in copies {
            fileOf[copy.id] = copy.sha256
            copiesOf[copy.sha256, default: []].append(copy.id)
            if copy.shown { shownIDs.append(copy.id) }
        }

        var shownOf: [String: TimelineItem] = [:]
        if !shownIDs.isEmpty {
            let hydrated = try await req.sql.raw("""
                SELECT \(Self.itemColumns(in: ids, for: device.userID)), a.sha256 AS "file"
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                WHERE sa.id = ANY(\(bind: shownIDs)::uuid[])
                """).all()
            for row in hydrated {
                shownOf[try row.decode(column: "file", as: String.self)] = try Self.item(from: row)
            }
        }

        var told = Set<String>()
        var changes: [SpaceChange] = []
        func tell(_ row: ChangeRow, _ op: ChangeOperation, _ id: UUID, _ item: TimelineItem? = nil) {
            guard told.insert("\(op.rawValue) \(id)").inserted else { return }
            changes.append(SpaceChange(seq: row.seq, op: op, entityID: id, item: item))
        }
        for row in page {
            guard let file = fileOf[row.entityID] else {
                tell(row, .delete, row.entityID)
                continue
            }
            let shown = shownOf[file]
            for copy in copiesOf[file] ?? [] where copy != shown?.id {
                tell(row, .delete, copy)
            }
            if let shown { tell(row, .insert, shown.id, shown) }
        }

        return SpaceChanges(cursor: page.last?.seq ?? since, hasMore: hasMore, changes: changes)
    }
}

// MARK: - A cursor no writer can get behind

/// The newest change in a set of libraries that no change still being
/// written can land behind.
///
/// `change_log.seq` is one sequence for every library, handed out when a row
/// is written and seen only when its transaction commits, so two writers can
/// commit out of order. A library's own feed is safe from that because
/// `ChangeLog.append` holds the library's advisory lock from before it takes a
/// number until it commits: in one library, the numbers commit in order. Two
/// libraries have two locks, and nothing orders one against the other. A
/// phone backing up into your library while the NAS finishes Family Shared's
/// thumbnails can commit 101 in one while 100 is still open in the other; a
/// feed over both that answered 101 would never send 100.
///
/// So the newest committed change in the libraries is read first, then each
/// library's lock is tried, shared, without waiting. If none is held, every
/// change numbered at or below the one read had committed by then, because
/// its writer took the lock before taking the number and let go of it only
/// on committing; a writer that comes after takes a higher number. If one is
/// held, the writer is given a moment to finish and it's asked again. Trying
/// rather than waiting means a feed never holds one library's lock while
/// waiting on another's, which is how it could deadlock with a writer that
/// takes several (`DerivationWorker` tells every library a file is in at
/// once). Nothing waits on a feed either: the shared lock is let go at the
/// end of the statement that takes it.
enum ChangeHorizon {
    /// How long a feed gives writers to finish, in all: they hold the lock
    /// for the last few milliseconds of a commit.
    static let waits: [UInt64] = [2, 5, 10, 20, 40, 80]

    private struct SeqRow: Decodable { let seq: Int64? }
    private struct IdleRow: Decodable { let idle: Bool? }

    /// The newest settled change in `libraries`, or 0 if there's none. If
    /// writers are still busy after every wait: nil with `giveUp`, and
    /// otherwise the newest committed change, as a library's own manifest
    /// would give.
    static func settled(
        in libraries: [UUID], on sql: any SQLDatabase, logger: Logger, giveUp: Bool = false
    ) async throws -> Int64? {
        guard !libraries.isEmpty else { return 0 }
        // `ChangeLog.append` locks on the hash of `UUID.uuidString`.
        let keys = libraries.map(\.uuidString)
        var newest: Int64 = 0
        for wait in [0] + waits {
            if wait > 0 { try await Task.sleep(nanoseconds: wait * 1_000_000) }
            // Each library's newest off its `(space_id, seq)` index, which a
            // single `max` over `space_id = ANY(...)` can't use.
            newest = try await sql.raw("""
                SELECT max(n.seq) AS seq
                FROM unnest(\(bind: libraries)::uuid[]) l(id)
                CROSS JOIN LATERAL (
                    SELECT max(seq) AS seq FROM change_log WHERE space_id = l.id
                ) n
                """).first(decoding: SeqRow.self)?.seq ?? 0
            // A statement of its own, so it runs after the read above.
            let idle = try await sql.raw("""
                SELECT bool_and(pg_try_advisory_xact_lock_shared(hashtext(k)::bigint)) AS idle
                FROM unnest(\(bind: keys)::text[]) k
                """).first(decoding: IdleRow.self)?.idle ?? true
            if idle { return newest }
        }
        logger.warning("library changes: writers still busy after \(waits.reduce(0, +)) ms")
        return giveUp ? nil : newest
    }
}
