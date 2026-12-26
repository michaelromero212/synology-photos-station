import FrameStationAPI
import Foundation
import SQLKit
import Vapor

// MARK: - The family's photos in your albums
//
// When the family goes away together, everyone's photos land in Family
// Shared, and your albums held only the ones you took: "the curated albums
// will only consist of the media that I took during the vacation and not the
// media that my whole family took" (his word, 2026-12-16). So each of your
// albums now takes in the photos from your other libraries that were taken
// near its own, and each shared library you're in finds albums of its own:
// the ones you were at join yours, and the rest go in that library's row.
// CURATED-ALBUMS.md §12.
//
// Finding cards in album spaces also requires `albumRows=1` alongside
// `family=1`. An older app acts on the library it opened, so a photo
// from another library would be acted on in the wrong one.
//
// Nothing here is saved. Worked out from what each library holds now, so a
// photo deleted from a shared library, or a library left, leaves the albums
// at once, and none of it is ever kept by `CuratedAlbums`. What a shared
// library's albums are is held in memory only while the library is unchanged
// (`FoundBook`); everything else is read on every visit.

enum FamilyAlbums {
    // MARK: Bars

    /// Another library's photo joins a trip when it was taken the same day
    /// this near one of the trip's photos away from home: the same beach
    /// house, the same theme park, the restaurant in the next town. Farther
    /// is another trip, even on the same days.
    static let tripReach: Double = 50_000

    /// An occasion's photos are its place, `EventScope.samePlace` (a
    /// kilometer), and on an event day its time too, `EventScope.reach`
    /// either side of its first and last photo: the same party, not the
    /// cousins' soccer game across town that afternoon.
    static let dayReach = EventScope.samePlace

    /// How long a photographer's home is kept before it's worked out again.
    /// Where most of someone's library is changes over years, and working it
    /// out reads all of it.
    static let homeLifetime: TimeInterval = 3 * 60 * 60

    /// How long what a shared library's albums were found to be is kept,
    /// however little seems to have changed: a place named on the NAS after
    /// its photo arrived, say. See `FoundBook`.
    static let foundLifetime: TimeInterval = 60 * 60

    // MARK: - The libraries a person can see

    struct Library: Sendable, Decodable {
        let id: UUID
        let name: String
        var albumID: UUID?
    }

    /// Every library the person is in, read fresh on every request: one they
    /// left adds nothing from the moment they leave.
    struct Libraries: Sendable {
        var personal: UUID?
        /// Shared libraries, each with a From row, by name.
        var shared: [Library] = []
        /// All album spaces in copy preference order, including old shares.
        var albums: [UUID] = []

        /// Every one, in the order a file's copies are taken in when more
        /// than one has it: your own, then the shared libraries, then shared
        /// albums.
        var all: [UUID] { [personal].compactMap { $0 } + shared.map(\.id) + albums }

        /// Where an album found in `home` takes photos from.
        func others(than home: UUID) -> [UUID] { all.filter { $0 != home } }
    }

    static func libraries(of userID: UUID, on sql: any SQLDatabase) async throws -> Libraries {
        struct Row: Decodable {
            let id: UUID
            let kind: String
            let name: String
            let createdBy: UUID
        }
        let rows = try await sql.raw("""
            SELECT s.id, s.kind, s.name, s.created_by AS "createdBy"
            FROM spaces s
            JOIN space_members m ON m.space_id = s.id AND m.user_id = \(bind: userID)
            ORDER BY s.name, s.id
            """).all(decoding: Row.self)
        var libraries = Libraries()
        for row in rows {
            switch row.kind {
            case "personal" where row.createdBy == userID: libraries.personal = row.id
            case "shared": libraries.shared.append(Library(id: row.id, name: row.name))
            case "album": libraries.albums.append(row.id)
            default: continue
            }
        }
        return libraries
    }

    /// Row order is independent of copy preference. Unsharing leaves the
    /// owner in the old space, and renaming changes the album's name.
    static func albumRows(of viewer: UUID, on sql: any SQLDatabase) async throws -> [Library] {
        try await sql.raw("""
            SELECT s.id, a.id AS "albumID", a.name
            FROM space_members m
            JOIN spaces s ON s.id = m.space_id AND s.kind = 'album'
            JOIN albums a ON a.space_id = s.id
            WHERE m.user_id = \(bind: viewer)
              AND EXISTS (
                  SELECT 1 FROM space_members other
                  WHERE other.space_id = s.id AND other.user_id <> m.user_id
              )
            ORDER BY a.name, a.id
            """).all(decoding: Library.self)
    }

    // MARK: - Photos

    /// One photo, as far as filling an album needs it.
    struct Photo: Sendable {
        /// The placement, where the caller needs its item. Nil on the page,
        /// which only counts.
        let id: UUID?
        /// The file, by a 64-bit hash of its SHA-256: a shared copy of a file
        /// is its own row with the same SHA-256, and the same photo.
        let file: Int64
        /// Seconds, on the photo's own wall clock.
        let at: Double
        /// NaN where the photo has no location.
        let lat: Double
        let lon: Double
        /// Whoever took it, or was credited with it.
        let photographer: UUID
        /// A photo in its own right (not a Live Photo's video half or a
        /// stacked file), and not hidden from the viewer by a report or a
        /// block.
        let usable: Bool
        /// Left out of its library's event album by `EventScope`.
        let outside: Bool
        /// What a shared library's trip on the page needs besides: the
        /// asset, for a cover; its place's name, for a title; and its place
        /// in `trips`'s cover order, best first (`cover`, then `seed`). Nil
        /// and zero for anything read without them. See `Stop`.
        var asset: UUID?
        var place: String?
        var cover = 0
        var seed = ""

        var isLocated: Bool { !lat.isNaN && !lon.isNaN }
    }

    /// Photos by library, then by day.
    typealias Photos = [UUID: [String: [Photo]]]

    /// Every photo on `days` in `spaces`, the person's own libraries and no
    /// others.
    ///
    /// A day at a time off the capture-time index, as `EventScope` reads its
    /// days, and one row per library and day with the photos in arrays: a
    /// page reads a few hundred days, and decoding tens of thousands of rows
    /// one by one cost more than the query. A photo with no capture time of
    /// its own isn't on any day here.
    ///
    /// With `details`, each photo carries its asset, its place's name and its
    /// place in the cover order too, for a shared library's trips. See
    /// `Photo.asset`.
    static func photos(
        on days: Set<String>, in spaces: [UUID], viewer: UUID, outside: Set<UUID>,
        placements: Bool = false, details: Bool = false, on sql: any SQLDatabase
    ) async throws -> Photos {
        guard !days.isEmpty, !spaces.isEmpty else { return [:] }
        struct Row: Decodable {
            let spaceID: UUID
            let day: String
            let files: [Int64]
            let times: [Double]
            let lats: [Double]
            let lons: [Double]
            let photographers: [UUID]
            let usable: [Bool]
            let outside: [Bool]
            var ids: [UUID]?
            var assets: [UUID]?
            var places: [String]?
            var covers: [Int]?
            var seeds: [String]?
        }
        let ids: SQLQueryString = placements ? ", array_agg(sa.id) AS ids" : ""
        // `trips`'s cover order, as one number: each of its preferences a
        // bit, the first the highest, and its seeded shuffle to break ties.
        let more: SQLQueryString = details ? """
            ,
                   array_agg(a.id) AS assets,
                   array_agg(COALESCE(\(unsafeRaw: TimelineController.placeName), '')) AS places,
                   array_agg((
                       CASE WHEN a.derived_at IS NOT NULL THEN 32 ELSE 0 END
                     + CASE WHEN COALESCE(o.is_utility OR 'utility' = ANY(o.tags), false) THEN 0 ELSE 16 END
                     + CASE WHEN COALESCE(o.aesthetic, 0) > \(unsafeRaw: String(CollectionsController.goodLooking)) THEN 8 ELSE 0 END
                     + CASE WHEN a.camera_make IS NOT NULL THEN 4 ELSE 0 END
                     + CASE WHEN a.burst_id IS NULL OR a.burst_pick THEN 2 ELSE 0 END
                     + CASE WHEN a.media_type = 'photo' THEN 1 ELSE 0 END
                   )::int8) AS covers,
                   array_agg(md5(a.id::text || '\(unsafeRaw: CollectionsController.coverSeed)')) AS seeds
            """ : ""
        let observed: SQLQueryString = details ? CollectionsController.observed(by: viewer) : ""
        let rows = try await sql.raw("""
            SELECT sa.space_id AS "spaceID", w.day,
                   array_agg(hashtextextended(a.sha256, 0)) AS files,
                   array_agg(extract(epoch FROM a.local_captured_at)::float8) AS times,
                   array_agg(COALESCE(a.lat, 'NaN'::float8)) AS lats,
                   array_agg(COALESCE(a.lon, 'NaN'::float8)) AS lons,
                   array_agg(COALESCE(sa.credited_to_user_id, sa.uploaded_by_user_id)) AS photographers,
                   array_agg(\(unsafeRaw: TimelineController.visible)
                             AND \(Hidden.excluded(for: viewer))) AS usable,
                   array_agg(sa.id = ANY(\(bind: Array(outside))::uuid[])) AS outside
                   \(ids)\(more)
            FROM unnest(\(bind: days.sorted())::text[]) AS w(day)
            -- A day at a time on the capture-time index. As a plain join the
            -- planner can't size a day, and for one library's details it
            -- chose to filter every photo against every day: 350 ms where
            -- this takes 30 (2026-12-16). OFFSET 0 keeps it from folding
            -- back into one.
            CROSS JOIN LATERAL (
                SELECT * FROM assets
                WHERE local_captured_at >= w.day::timestamp
                  AND local_captured_at < w.day::timestamp + interval '1 day'
                OFFSET 0
            ) a
            JOIN space_assets sa ON sa.asset_id = a.id AND sa.deleted_at IS NULL
                                AND sa.space_id = ANY(\(bind: spaces)::uuid[])
            \(observed)
            GROUP BY sa.space_id, w.day
            """).all(decoding: Row.self)

        var photos: Photos = [:]
        for row in rows {
            let count = row.files.count
            guard row.times.count == count, row.lats.count == count, row.lons.count == count,
                  row.photographers.count == count, row.usable.count == count,
                  row.outside.count == count else { continue }
            var day: [Photo] = []
            day.reserveCapacity(count)
            for index in 0..<count {
                var photo = Photo(
                    id: row.ids.flatMap { index < $0.count ? $0[index] : nil },
                    file: row.files[index], at: row.times[index],
                    lat: row.lats[index], lon: row.lons[index],
                    photographer: row.photographers[index],
                    usable: row.usable[index], outside: row.outside[index]
                )
                if let assets = row.assets, let places = row.places, let covers = row.covers,
                   let seeds = row.seeds, assets.count == count, places.count == count,
                   covers.count == count, seeds.count == count {
                    photo.asset = assets[index]
                    photo.place = places[index].isEmpty ? nil : places[index]
                    photo.cover = covers[index]
                    photo.seed = seeds[index]
                }
                day.append(photo)
            }
            photos[row.spaceID, default: [:]][row.day] = day
        }
        return photos
    }

    // MARK: - Homes

    /// A point on the map, in degrees.
    struct Place: Sendable, Equatable {
        let lat: Double
        let lon: Double
    }

    /// Where the people whose photos are in a shared library live, so a
    /// trip there is judged from the home of whoever took it.
    ///
    /// Each one's home is where most of their own library is, as `trips`
    /// finds home for it: the middle of the place it holds the most photos
    /// of. Someone with no library of their own, or none with places in it,
    /// lives where most of what they gave this library is, and anyone else
    /// where most of the library is. Never sent to a device.
    struct Homes: Sendable {
        var byPhotographer: [UUID: Place] = [:]
        var library: Place?

        func home(of photographer: UUID) -> Place? { byPhotographer[photographer] ?? library }
    }

    /// Homes, kept a few hours. Working one out reads a whole library, and a
    /// home changes over years, not between two visits to a page.
    actor HomeBook {
        static let shared = HomeBook()

        private var personal: [UUID: (home: Place?, at: Date)] = [:]
        private var libraries: [UUID: (homes: Homes, at: Date)] = [:]

        /// Where most of a person's own library is.
        func home(of userID: UUID, on sql: any SQLDatabase) async throws -> Place? {
            try await personalHomes(of: [userID], on: sql)[userID] ?? nil
        }

        /// Everyone's in one shared library.
        func homes(in spaceID: UUID, on sql: any SQLDatabase) async throws -> Homes {
            if let kept = libraries[spaceID], Date().timeIntervalSince(kept.at) < homeLifetime {
                return kept.homes
            }
            struct Row: Decodable {
                let photographer: UUID
                let place: String?
                let n: Int
                let lat: Double
                let lon: Double
            }
            let rows = try await sql.raw("""
                SELECT COALESCE(sa.credited_to_user_id, sa.uploaded_by_user_id) AS photographer,
                       \(unsafeRaw: TimelineController.placeName) AS place,
                       count(*)::int AS n, avg(a.lat) AS lat, avg(a.lon) AS lon
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                WHERE sa.space_id = \(bind: spaceID) AND sa.deleted_at IS NULL
                  AND a.lat IS NOT NULL AND a.lon IS NOT NULL
                GROUP BY 1, 2
                """).all(decoding: Row.self)

            // The busiest place, and its middle, as `trips` picks it: the
            // most photos, the first name of equals.
            func busiest(_ places: [(name: String, n: Int, lat: Double, lon: Double)]) -> Place? {
                places.min { ($1.n, $0.name) < ($0.n, $1.name) }.map { Place(lat: $0.lat, lon: $0.lon) }
            }
            var theirs: [UUID: [(name: String, n: Int, lat: Double, lon: Double)]] = [:]
            var everyone: [String: (n: Int, lat: Double, lon: Double)] = [:]
            for row in rows {
                // Listed even with no place named, so their own library's home
                // is looked up.
                if theirs[row.photographer] == nil { theirs[row.photographer] = [] }
                guard let place = row.place else { continue }
                theirs[row.photographer, default: []].append((place, row.n, row.lat, row.lon))
                var sum = everyone[place] ?? (0, 0, 0)
                sum.lat += row.lat * Double(row.n)
                sum.lon += row.lon * Double(row.n)
                sum.n += row.n
                everyone[place] = sum
            }
            let own = try await personalHomes(of: Set(theirs.keys), on: sql)
            var homes = Homes(library: busiest(everyone.map { name, sum in
                (name, sum.n, sum.lat / Double(sum.n), sum.lon / Double(sum.n))
            }))
            for (photographer, places) in theirs {
                if let home = (own[photographer] ?? nil) ?? busiest(places) {
                    homes.byPhotographer[photographer] = home
                }
            }
            libraries[spaceID] = (homes, Date())
            return homes
        }

        private func personalHomes(of users: Set<UUID>, on sql: any SQLDatabase) async throws -> [UUID: Place?] {
            let now = Date()
            var found: [UUID: Place?] = [:]
            var wanted: [UUID] = []
            for user in users {
                if let kept = personal[user], now.timeIntervalSince(kept.at) < homeLifetime {
                    found[user] = kept.home
                } else {
                    wanted.append(user)
                }
            }
            guard !wanted.isEmpty else { return found }
            struct Row: Decodable {
                let userID: UUID
                let lat: Double
                let lon: Double
            }
            // `trips`'s `busiest` and `home`, for each of them at once.
            let rows = try await sql.raw("""
                WITH located AS (
                    SELECT s.created_by AS who, \(unsafeRaw: TimelineController.placeName) AS place_name,
                           a.lat, a.lon
                    FROM spaces s
                    JOIN space_assets sa ON sa.space_id = s.id AND sa.deleted_at IS NULL
                    JOIN assets a ON a.id = sa.asset_id
                    WHERE s.kind = 'personal' AND s.created_by = ANY(\(bind: wanted)::uuid[])
                      AND a.lat IS NOT NULL AND a.lon IS NOT NULL
                ),
                places AS (
                    SELECT who, place_name, count(*) AS n, avg(lat) AS lat, avg(lon) AS lon
                    FROM located WHERE place_name IS NOT NULL
                    GROUP BY who, place_name
                )
                SELECT DISTINCT ON (who) who AS "userID", lat, lon
                FROM places
                ORDER BY who, n DESC, place_name
                """).all(decoding: Row.self)
            let homes = Dictionary(rows.map { ($0.userID, Place(lat: $0.lat, lon: $0.lon)) }, uniquingKeysWith: { first, _ in first })
            for user in wanted {
                let home = homes[user]
                personal[user] = (home, now)
                found[user] = home
            }
            return found
        }
    }

    /// What each shared library's albums were found to be, for each person,
    /// kept while nothing they were found from has changed.
    ///
    /// Finding them is most of the library's own Albums page over again: its
    /// trips, the person's NAS analysis of it, its occasions, and then its
    /// trips again place by place. Half a second on a Mac for a library of
    /// 11,000 photos (2026-12-16), on a NAS about six times slower, on every
    /// visit to the page. Kept until the library changes (every upload, edit
    /// and deletion is in its change log, and its count of files catches
    /// anything written around that), the person's analysis has something
    /// new, they report a photo or block someone or take either back, or
    /// `foundLifetime` has passed.
    ///
    /// Which libraries someone is in is never kept: it's read on every visit,
    /// so one they've left adds nothing from the moment they leave.
    actor FoundBook {
        static let shared = FoundBook()

        struct Key: Hashable {
            let viewer: UUID
            let library: UUID
            /// The settings it was found under.
            let enabled: Bool
            let holidays: Bool
        }

        /// Where the library, the person's analysis, and what they've hidden
        /// stood.
        struct Stamp: Equatable, Sendable {
            let changes: Int64
            let files: Int
            let observed: Int
            let scored: Double
            /// Their reports and blocks, by how many and the latest: a trip
            /// of the library's on their page leaves out what they've hidden
            /// (`Photo.usable`), so one more or one fewer is another page.
            let hidden: Int
            let hiddenAt: Double
        }

        private var kept: [Key: (found: CollectionsController.FamilyFound, stamp: Stamp, at: Date)] = [:]

        func found(_ key: Key, stamp: Stamp) -> CollectionsController.FamilyFound? {
            guard let entry = kept[key], entry.stamp == stamp,
                  Date().timeIntervalSince(entry.at) < foundLifetime
            else { return nil }
            return entry.found
        }

        func keep(_ found: CollectionsController.FamilyFound, for key: Key, stamp: Stamp) {
            let now = Date()
            kept = kept.filter { now.timeIntervalSince($0.value.at) < foundLifetime }
            kept[key] = (found, stamp, now)
        }
    }

    /// Where each shared library, and the person's analysis, stand now: one
    /// query for the page, every part of it an index or a count. See
    /// `FoundBook`.
    static func stamps(
        of libraries: [UUID], viewer: UUID, on sql: any SQLDatabase
    ) async throws -> [UUID: FoundBook.Stamp] {
        guard !libraries.isEmpty else { return [:] }
        struct Row: Decodable {
            let library: UUID
            let changes: Int64
            let files: Int
            let observed: Int
            let scored: Double
            let hidden: Int
            let hiddenAt: Double
        }
        // The analysis by when it was scored, not analyzed: the tags a day's
        // evidence reads are scored again whenever the vocabulary changes.
        // What's hidden is what `Hidden.excluded` reads: a family's few rows.
        let rows = try await sql.raw("""
            WITH seen AS (
                SELECT count(*)::int AS observed,
                       COALESCE(extract(epoch FROM max(scored_at)), 0)::float8 AS scored
                FROM nas_observations WHERE user_id = \(bind: viewer)
            ), reports AS (
                SELECT count(*)::int AS n, max(created_at) AS at
                FROM content_reports WHERE reporter_id = \(bind: viewer)
            ), blocks AS (
                SELECT count(*)::int AS n, max(created_at) AS at
                FROM user_blocks WHERE blocker_id = \(bind: viewer)
            )
            SELECT l.id AS library,
                   COALESCE((SELECT max(c.seq) FROM change_log c WHERE c.space_id = l.id), 0)::int8 AS changes,
                   (SELECT count(*) FROM space_assets sa WHERE sa.space_id = l.id AND sa.deleted_at IS NULL)::int AS files,
                   seen.observed, seen.scored,
                   reports.n + blocks.n AS hidden,
                   COALESCE(extract(epoch FROM GREATEST(reports.at, blocks.at)), 0)::float8 AS "hiddenAt"
            FROM unnest(\(bind: libraries)::uuid[]) AS l(id), seen, reports, blocks
            """).all(decoding: Row.self)
        var stamps: [UUID: FoundBook.Stamp] = [:]
        for row in rows {
            stamps[row.library] = FoundBook.Stamp(
                changes: row.changes, files: row.files, observed: row.observed, scored: row.scored,
                hidden: row.hidden, hiddenAt: row.hiddenAt
            )
        }
        return stamps
    }

    // MARK: - Matching

    /// How an album takes in other libraries' photos: a trip by place alone,
    /// an occasion by place and, on an event day, time.
    enum Rule: Hashable, Sendable {
        case trip, day

        init?(_ card: CollectionSummary) {
            switch card.kind {
            case .trip, .anniversary: self = .trip
            case .day where !card.isFeaturedPhoto: self = .day
            default: return nil
            }
        }
    }

    /// An album, by the library it was found in and its days.
    struct Album: Hashable, Sendable {
        let home: UUID
        let rule: Rule
        let key: String

        var days: [String] { CollectionsController.days(inKey: FamilyAlbums.place(inKey: key).days) }
    }

    // MARK: - A shared library's trips, place by place

    /// Photos farther apart than this on the same days are two trips, not
    /// one: Lorie in Maine and Morgan in North Carolina the same week. A
    /// shared library finds its trips a day at a time, and their two weeks
    /// were one "Fourth of July in Maine and North Carolina 2025", which
    /// your own week at the beach then hid altogether. Nearer than this,
    /// one place leading to the next, is one trip: a drive down the coast.
    static let splitKilometers: Double = 300

    /// The key of a shared library's trip on your page: its days, and the
    /// middle of where it was, "2025-08-05..2025-08-10@44.39,-68.20". The
    /// library's own page keys it by its days alone and shows all of them;
    /// this one is its photos away from home in that one place (`Stop`),
    /// on the page and when it's opened. The place tells two trips on the
    /// same days apart.
    static func tripKey(days: String, at center: Place) -> String {
        days + "@" + String(format: "%.2f,%.2f", center.lat, center.lon)
    }

    /// A key's days, and its place where it has one.
    static func place(inKey key: String) -> (days: String, center: Place?) {
        guard let at = key.firstIndex(of: "@") else { return (key, nil) }
        let days = String(key[..<at])
        let parts = key[key.index(after: at)...].split(separator: ",")
        guard parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]) else { return (days, nil) }
        return (days, Place(lat: lat, lon: lon))
    }

    /// One place a shared library's trip went: its photos taken away from
    /// home there, by day.
    struct Stop {
        var photos: [String: [Photo]] = [:]
        var center: Place
        var count: Int
    }

    /// A trip's photos away from home, by where they were: each within
    /// `splitKilometers` of another is in the same place as it. Biggest
    /// first.
    static func stops(of away: [String: [Photo]]) -> [Stop] {
        // In squares a tenth of a degree across (11 km): a week at the beach
        // is a handful of them, and only squares are measured between.
        func square(_ photo: Photo) -> [Int] {
            [Int((photo.lat * 10).rounded(.down)), Int((photo.lon * 10).rounded(.down))]
        }
        let days = away.keys.sorted()
        var index: [[Int]: Int] = [:]
        var spots: [Place] = []
        for day in days {
            for photo in away[day] ?? [] where photo.isLocated && index[square(photo)] == nil {
                index[square(photo)] = spots.count
                spots.append(Place(lat: photo.lat, lon: photo.lon))
            }
        }
        var parent = Array(spots.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        let reach = splitKilometers * 1_000
        let degrees = splitKilometers / 111
        for i in spots.indices {
            for j in spots.indices where j > i && abs(spots[i].lat - spots[j].lat) <= degrees {
                guard EventScope.meters((spots[i].lat, spots[i].lon), (spots[j].lat, spots[j].lon)) <= reach
                else { continue }
                let (a, b) = (root(i), root(j))
                if a != b { parent[max(a, b)] = min(a, b) }
            }
        }

        var grouped: [Int: (photos: [String: [Photo]], lat: Double, lon: Double, n: Int)] = [:]
        for day in days {
            // In the order they were taken, so the middle comes out the same
            // however the database handed them over.
            let ordered = (away[day] ?? []).filter(\.isLocated).sorted { ($0.at, $0.file) < ($1.at, $1.file) }
            for photo in ordered {
                guard let spot = index[square(photo)] else { continue }
                let group = root(spot)
                var stop = grouped[group] ?? ([:], 0, 0, 0)
                stop.photos[day, default: []].append(photo)
                stop.lat += photo.lat
                stop.lon += photo.lon
                stop.n += 1
                grouped[group] = stop
            }
        }
        return grouped.values
            .map { Stop(photos: $0.photos, center: Place(lat: $0.lat / Double($0.n), lon: $0.lon / Double($0.n)), count: $0.n) }
            .sorted { ($1.count, $0.center.lat, $0.center.lon) < ($0.count, $1.center.lat, $1.center.lon) }
    }

    /// A trip's covers from its photos, as `trips` picks them: the best of
    /// its latest day first. See `Photo.cover`.
    static func covers(of photos: [String: [Photo]]) -> [UUID] {
        var picked: [UUID] = []
        for day in photos.keys.sorted(by: >) {
            let best = (photos[day] ?? []).sorted { ($1.cover, $0.seed) < ($0.cover, $1.seed) }
            picked += best.prefix(CollectionsController.coverDepth).compactMap(\.asset)
            if picked.count >= CollectionsController.coverDepth { break }
        }
        return Array(picked.prefix(CollectionsController.coverDepth))
    }

    /// One day of a stop, as `trips` reads a day away, for naming it.
    static func tripDay(_ day: String, _ photos: [Photo], home: String?) -> CollectionsController.TripDay {
        // Places holding at least a fifth of the day, most first.
        var named: [String: (n: Int, lat: Double, lon: Double)] = [:]
        for photo in photos {
            guard let place = photo.place else { continue }
            var sum = named[place] ?? (0, 0, 0)
            sum.n += 1
            sum.lat += photo.lat
            sum.lon += photo.lon
            named[place] = sum
        }
        let total = named.values.reduce(0) { $0 + $1.n }
        let main = named.filter { $0.value.n * 5 >= total }
            .sorted { $0.value.n != $1.value.n ? $0.value.n > $1.value.n : $0.key < $1.key }
        return CollectionsController.TripDay(
            day: day, count: photos.count,
            places: main.map(\.key), placeCounts: main.map(\.value.n),
            placeLatitudes: main.map { $0.value.lat / Double($0.value.n) },
            placeLongitudes: main.map { $0.value.lon / Double($0.value.n) },
            home: home, coverAssetIDs: covers(of: [day: photos]),
            moments: Set(photos.map { Int(($0.at / 60).rounded(.down)) }).count
        )
    }

    /// Where an album's own photos were on one day, and when: what another
    /// library's photo has to be near to join it.
    struct Anchors {
        struct Spot {
            let lat: Double
            let lon: Double
        }
        var spots: [Spot]
        /// Every file the album's own library has that day, so a copy of one
        /// is never added beside it.
        var files: Set<Int64>
        /// An event's stretch of the day, and `EventScope.reach` either side.
        var window: ClosedRange<Double>?
        let reach: Double

        /// Whether a photo was taken near enough, and in time.
        func takes(_ photo: Photo) -> Bool {
            guard photo.isLocated else { return false }
            if let window, !window.contains(photo.at) { return false }
            // A degree of latitude is 111 km anywhere: most spots are ruled
            // out without the trigonometry.
            let degrees = reach / 111_000
            for spot in spots where abs(spot.lat - photo.lat) <= degrees {
                if EventScope.meters((spot.lat, spot.lon), (photo.lat, photo.lon)) <= reach { return true }
            }
            return false
        }
    }

    /// Everything the matching reads, for one request.
    struct Matcher {
        let personal: UUID?
        let libraries: Libraries
        let photos: Photos
        /// Where most of the person's own library is: home for their own
        /// trips, as `trips` finds it.
        let viewerHome: Place?
        /// Each shared library's photographers' homes, for its trips.
        let homes: [UUID: Homes]
        /// By library, the days its event albums are a stretch of the day.
        let eventDays: [UUID: Set<String>]
        /// A shared library's trips on your page, each its photos away from
        /// home in one place, by day. See `Stop`.
        var stops: [Album: [String: [Photo]]] = [:]

        /// The library's photos that day.
        func photos(in space: UUID, on day: String) -> [Photo] {
            photos[space]?[day] ?? []
        }

        /// Whether a photo of a trip was taken away from home: the person's
        /// own home in their library, its photographer's anywhere else.
        func isAway(_ photo: Photo, in space: UUID) -> Bool {
            guard photo.isLocated else { return false }
            let home = space == personal ? viewerHome : homes[space]?.home(of: photo.photographer)
            guard let home else { return false }
            return EventScope.meters((home.lat, home.lon), (photo.lat, photo.lon))
                > Double(CollectionsController.awayKilometers) * 1_000
        }

        /// An album's own photos that day: a trip's all of them, an event's
        /// those inside its stretch of the day, and a shared library's trip
        /// on your page its photos away from home in its one place.
        func own(_ album: Album, on day: String) -> [Photo] {
            if let stop = stops[album] { return stop[day] ?? [] }
            let photos = photos(in: album.home, on: day)
            return album.rule == .day ? photos.filter { !$0.outside } : photos
        }

        /// The photos that say where an album was and who was there: a
        /// trip's taken away from home, an occasion's own. Morgan's photos at
        /// home the week Lorie was in Maine are his week, not her trip.
        func about(_ album: Album, on day: String) -> [Photo] {
            let photos = own(album, on: day)
            return album.rule == .trip && stops[album] == nil ? photos.filter { isAway($0, in: album.home) } : photos
        }

        /// What another library's photo has to be near to join `album` that
        /// day. Nil where nothing can: no photo of its own there with a place.
        func anchors(of album: Album, on day: String) -> Anchors? {
            let all = photos(in: album.home, on: day)
            guard !all.isEmpty else { return nil }
            let usable = all.filter { $0.usable && (album.rule == .trip || !$0.outside) }
            let placed: [Photo]
            switch album.rule {
            case .trip where stops[album] != nil: placed = stops[album]?[day] ?? []
            case .trip: placed = usable.filter { isAway($0, in: album.home) }
            case .day: placed = usable.filter(\.isLocated)
            }
            guard !placed.isEmpty else { return nil }
            // Ten meters apart is the same spot, and a day of photos is a
            // handful of spots: the burst at the cake is one.
            var seen = Set<[Int]>()
            var spots: [Anchors.Spot] = []
            for photo in placed where seen.insert([Int((photo.lat * 10_000).rounded()), Int((photo.lon * 10_000).rounded())]).inserted {
                spots.append(Anchors.Spot(lat: photo.lat, lon: photo.lon))
            }
            var window: ClosedRange<Double>?
            if album.rule == .day, eventDays[album.home]?.contains(day) == true,
               let first = usable.map(\.at).min(), let last = usable.map(\.at).max() {
                window = (first - EventScope.reach)...(last + EventScope.reach)
            }
            return Anchors(
                spots: spots, files: Set(all.map(\.file)), window: window,
                reach: album.rule == .trip ? tripReach : dayReach
            )
        }

        /// The photos from the person's other libraries that an album takes
        /// in: the same day, near its own, each file once and never beside a
        /// copy the album already has. Its own library's copy first, then
        /// the others in `Libraries.all`'s order.
        func fill(_ album: Album) -> [Photo] {
            let sources = libraries.others(than: album.home)
            var seen = Set<Int64>()
            var taken: [Photo] = []
            for day in album.days {
                guard let anchors = anchors(of: album, on: day) else { continue }
                for space in sources {
                    for photo in photos(in: space, on: day)
                    where photo.usable && !anchors.files.contains(photo.file) && !seen.contains(photo.file)
                        && anchors.takes(photo) {
                        seen.insert(photo.file)
                        taken.append(photo)
                    }
                }
            }
            return taken
        }

        /// Whether any of another album's photos would be in `album`: taken
        /// near its own, or the same file.
        func joins(_ others: [Photo], album: Album, on day: String) -> Bool {
            guard let anchors = anchors(of: album, on: day) else { return false }
            return others.contains { $0.usable && (anchors.files.contains($0.file) || anchors.takes($0)) }
        }

        /// When reusing a promotion in an album row, a copy at a different
        /// stop on the same day doesn't make this the same trip.
        func joinsPromotion(_ others: [Photo], album: Album, on day: String) -> Bool {
            guard let stop = stops[album] else { return joins(others, album: album, on: day) }
            guard let anchors = anchors(of: album, on: day) else { return false }
            let files = Set((stop[day] ?? []).map(\.file))
            return others.contains { $0.usable && (files.contains($0.file) || anchors.takes($0)) }
        }
    }

    // MARK: - Names

    /// "Morgan", "Morgan and Lorie", "Morgan and 2 others": who took an
    /// album's photos, the most first.
    static func photographers(_ counts: [UUID: Int], names: [UUID: String]) -> String? {
        var ranked: [(name: String, n: Int)] = []
        for (id, n) in counts {
            guard let full = names[id] else { continue }
            let name = CollectionsController.firstName(full)
            if !name.isEmpty { ranked.append((name, n)) }
        }
        ranked.sort { $0.n != $1.n ? $0.n > $1.n : $0.name < $1.name }
        switch ranked.count {
        case 0: return nil
        case 1: return ranked[0].name
        case 2: return "\(ranked[0].name) and \(ranked[1].name)"
        default: return "\(ranked[0].name) and \(ranked.count - 1) others"
        }
    }

    static func names(of users: Set<UUID>, on sql: any SQLDatabase) async throws -> [UUID: String] {
        guard !users.isEmpty else { return [:] }
        struct Row: Decodable {
            let id: UUID
            let name: String
        }
        let rows = try await sql.raw("""
            SELECT id, display_name AS name FROM users WHERE id = ANY(\(bind: Array(users))::uuid[])
            """).all(decoding: Row.self)
        return Dictionary(rows.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    /// The files the person's "This is me" is in, by `Photo.file`.
    static func filesOfMe(_ userID: UUID, on sql: any SQLDatabase) async throws -> Set<Int64> {
        struct Row: Decodable { let file: Int64 }
        let rows = try await sql.raw("""
            SELECT DISTINCT hashtextextended(pf.sha256, 0) AS file
            FROM people p
            JOIN person_faces pf ON pf.person_id = p.id AND pf.user_id = p.user_id
            WHERE p.user_id = \(bind: userID) AND p.is_me
              AND pf.state IN ('auto', 'confirmed')
            """).all(decoding: Row.self)
        return Set(rows.map(\.file))
    }
}

// MARK: - On the Albums page

extension CollectionsController {
    /// What a shared library's photos make, as the person's own page would
    /// find it, with three differences: each photo is away or not from the
    /// home of whoever took it, only albums worth having about someone else's
    /// life (`CurationVocabulary.familyEvents`, and a holiday only where it
    /// looked like itself), and what's in the photos is the NAS's reading of
    /// them for the person asking. Held by `FamilyAlbums.FoundBook` while
    /// the library and that reading stay as they were.
    struct FamilyFound: Sendable {
        var trips: [CollectionSummary] = []
        var occasions: [Occasion] = []
        var scope = EventScope()
        /// What naming a trip again, place by place, reads: see
        /// `familyTrips(_:in:found:matcher:geocoder:)`.
        var evidence: [String: DayEvidence] = [:]
        var tripHolidays: [String: String] = [:]
        /// The library's busiest place, by name, as `trips` read it.
        var home: String?
        /// Its trips as your page shows them, place by place, once worked
        /// out from the photos (`familyTrips`): kept with the rest, so a
        /// page in an unchanged library doesn't read or name them again.
        var split: [SplitTrip]?
    }

    /// A shared library's trip on your page and its photos away from home
    /// in its one place, by day. See `familyTrips`.
    struct SplitTrip: Sendable {
        let card: CollectionSummary
        let photos: [String: [FamilyAlbums.Photo]]
    }

    /// The holidays someone else's photos show: only one with evidence to
    /// ask of it, and only where its photos gave it. Never the date alone,
    /// which says nothing of how somebody else spent it.
    static func familyHolidays(
        _ calendar: [String: String], by evidence: [String: DayEvidence]
    ) -> [String: String] {
        calendar.filter { day, name in
            CurationVocabulary.holidayEvidence[name] != nil && looksLike(name, on: day, by: evidence) == true
        }
    }

    /// The events someone else's photos show that are worth an album on your
    /// page: a wedding, a party, a game. Never an everyday outing.
    static func familyEvents(
        in evidence: [String: DayEvidence], holidays: [String: String]
    ) -> [String: CurationVocabulary.Event] {
        events(in: evidence, excluding: holidays).filter { _, event in
            CurationVocabulary.familyEvents.contains(event.tag)
                && !CurationVocabulary.everydayOutings.contains(event.tag)
        }
    }

    func familyFound(
        in spaceID: UUID, viewer: UUID, curation: CurationController.Context, homes: FamilyAlbums.Homes,
        hasObservations: Bool, geocoder: Geocoder?, on sql: any SQLDatabase
    ) async throws -> FamilyFound {
        let years = curation.holidays ? try await libraryYears(spaceID: spaceID, on: sql) : []
        let evidence = curation.enabled && hasObservations
            ? try await dayEvidence(spaceID: spaceID, userID: viewer, source: .nas, on: sql)
            : [:]
        let calendar = curation.holidays ? Holidays.table(forYears: years) : [:]
        let holidays = Self.familyHolidays(calendar, by: evidence)
        let events = Self.familyEvents(in: evidence, holidays: holidays)
        // A trip over Christmas is still named for it, as your own are.
        let tripHolidays = holidays.merging(
            calendar.filter { YearlyPatterns.gatherings.contains(YearlyPatterns.family(of: $0.value)) },
            uniquingKeysWith: { evidenced, _ in evidenced }
        )
        let found = try await trips(
            spaceID: spaceID, userID: viewer, holidays: tripHolidays, evidence: evidence,
            geocoder: geocoder, homes: homes, on: sql
        )
        let claimed = Set(found.cards.flatMap { Self.days(inKey: $0.key) })
        let scope = events.isEmpty
            ? EventScope()
            : try await Self.eventScope(
                spaceID: spaceID, userID: viewer, source: .nas, events: events, named: [:], on: sql
            )
        let occasions = holidays.isEmpty && events.isEmpty
            ? []
            : try await occasions(
                spaceID: spaceID, userID: viewer, named: [:], holidays: holidays, events: events,
                excluding: claimed, recurring: [], yearly: YearlyPatterns(), scope: scope,
                holidayPlace: true, on: sql
            ).occasions
        return FamilyFound(
            trips: Array(found.cards.prefix(Self.allTripsLimit + Self.allOccasionsLimit)),
            occasions: occasions, scope: scope,
            evidence: evidence, tripHolidays: tripHolidays,
            home: found.away.values.lazy.compactMap(\.home).first
        )
    }

    /// A shared library's trip as your page shows it: one card for each
    /// place it went (`FamilyAlbums.Stop`), each of only its photos taken
    /// away from home, by the home of whoever took them, with that stop's
    /// photos by day. Counted, covered and keyed by them
    /// (`FamilyAlbums.tripKey`), so Lorie's week in Maine is Lorie's photos
    /// in Maine and not Morgan's at home that week too: nothing rather than
    /// wrong (his rule). A stop that isn't a trip by `isTrip` is left out.
    ///
    /// The trip's own name where it went to one place. Two, and each is
    /// named again from its own photos, as `trips` names one.
    static func familyTrips(
        _ card: CollectionSummary, in library: UUID, found: FamilyFound,
        matcher: FamilyAlbums.Matcher, geocoder: Geocoder?
    ) -> [SplitTrip] {
        var away: [String: [FamilyAlbums.Photo]] = [:]
        for day in days(inKey: card.key) {
            let photos = matcher.photos(in: library, on: day).filter { $0.usable && matcher.isAway($0, in: library) }
            if !photos.isEmpty { away[day] = photos }
        }
        // Each stop's days in runs, as `trips` makes them: the same place
        // again a week later is another trip.
        var runs: [(center: FamilyAlbums.Place, days: [TripDay], photos: [String: [FamilyAlbums.Photo]])] = []
        for stop in FamilyAlbums.stops(of: away) {
            let rows = stop.photos.keys.sorted(by: >).map { day in
                FamilyAlbums.tripDay(day, stop.photos[day] ?? [], home: found.home)
            }
            for run in tripRuns(from: rows) where isTrip(run, geocoder: geocoder) {
                let photos = Dictionary(uniqueKeysWithValues: run.map { ($0.day, stop.photos[$0.day] ?? []) })
                var lat = 0.0
                var lon = 0.0
                var n = 0
                for day in photos.keys.sorted() {
                    for photo in photos[day] ?? [] {
                        lat += photo.lat
                        lon += photo.lon
                        n += 1
                    }
                }
                runs.append((FamilyAlbums.Place(lat: lat / Double(n), lon: lon / Double(n)), run, photos))
            }
        }

        return runs.map { run in
            let named = describeTrip(
                run.days, holidays: found.tripHolidays,
                event: tripEvent(days: run.days.map(\.day), evidence: found.evidence), geocoder: geocoder
            )
            let trip = CollectionSummary(
                kind: card.kind, key: FamilyAlbums.tripKey(days: named.key, at: run.center),
                title: runs.count == 1 ? card.title : named.title, subtitle: named.subtitle,
                count: named.count, coverAssetIDs: named.coverAssetIDs, isNamed: card.isNamed,
                recursAnnually: card.recursAnnually, kicker: card.kicker, tradition: card.tradition,
                spaceID: card.spaceID
            )
            return SplitTrip(card: trip, photos: run.photos)
        }
    }

    /// An event album's stretch of the day in a shared library, as the page
    /// found it there. See `eventScope(forDays:spaceID:userID:family:on:)`.
    func familyScope(
        forDays days: [String], spaceID: UUID, userID: UUID, holidays wanted: Bool,
        on sql: any SQLDatabase
    ) async throws -> EventScope {
        struct Row: Decodable { let kind: String }
        let kind = try await sql.raw("SELECT kind FROM spaces WHERE id = \(bind: spaceID)")
            .first(decoding: Row.self)?.kind
        guard kind == "shared" || kind == "album" else { return EventScope() }
        let evidence = try await dayEvidence(spaceID: spaceID, userID: userID, source: .nas, days: days, on: sql)
        guard !evidence.isEmpty else { return EventScope() }
        let years = Set(days.compactMap { Int($0.prefix(4)) }).sorted()
        let calendar = wanted ? Holidays.table(forYears: years) : [:]
        let events = Self.familyEvents(in: evidence, holidays: Self.familyHolidays(calendar, by: evidence))
        guard !events.isEmpty else { return EventScope() }
        return try await Self.eventScope(
            spaceID: spaceID, userID: userID, source: .nas, events: events, named: [:], on: sql
        )
    }

    /// What the family's photos add to someone's own Albums page.
    struct FamilyPage {
        let personal: UUID
        /// The shared libraries' albums you were at, each `inSpace` its
        /// library: for Trips, and for Holidays & Occasions.
        var trips: [CollectionSummary] = []
        var occasions: [Occasion] = []
        /// Your own occasions that are part of one of `trips`, by key: the
        /// trip shows them, so their rows leave them to it.
        var inTrips: Set<String> = []
        /// Nonempty From rows, then a row for each eligible album.
        var shared: [SharedAlbums] = []
        /// How many photos each album takes in from your other libraries.
        var fills: [FamilyAlbums.Album: Int] = [:]

        func filled(_ card: CollectionSummary) -> CollectionSummary {
            guard let rule = FamilyAlbums.Rule(card),
                  let more = fills[FamilyAlbums.Album(home: card.spaceID ?? personal, rule: rule, key: card.key)],
                  more > 0 else { return card }
            return card.withCount(card.count + more)
        }

        /// Each year filled, and the whole with every year's.
        func filled(_ tradition: Tradition) -> Tradition {
            let years = tradition.years.map(filled)
            let more = zip(years, tradition.years).reduce(0) { $0 + $1.0.count - $1.1.count }
            guard more > 0 else { return tradition }
            return Tradition(
                id: tradition.id, title: tradition.title, subtitle: tradition.subtitle,
                count: tradition.count + more, coverAssetIDs: tradition.coverAssetIDs,
                coverVersions: tradition.coverVersions, years: years, next: tradition.next,
                naming: tradition.naming
            )
        }

        /// The whole page, every trip and occasion filled, with the From rows.
        func filled(
            _ answer: CollectionsResponse, mark: (CollectionSummary) -> CollectionSummary
        ) -> CollectionsResponse {
            // Reuse the finished personal card, including people, tradition
            // and cover choices. Older trips can fall outside the list limits.
            var personalCards: [String: CollectionSummary] = [:]
            if shared.contains(where: { $0.albumID != nil }) {
                let years = (answer.traditions ?? []).flatMap(\.years)
                for card in (answer.allTrips ?? []) + (answer.allOccasions ?? []) + years
                where card.spaceID == nil && personalCards[card.id] == nil {
                    personalCards[card.id] = card
                }
            }
            return CollectionsResponse(
                hero: answer.hero.map(filled),
                trips: answer.trips.map(filled),
                days: answer.days.map(filled),
                revisits: answer.revisits,
                mediaTypes: answer.mediaTypes,
                recentlyDeleted: answer.recentlyDeleted,
                recentlyAdded: answer.recentlyAdded,
                favorites: answer.favorites,
                allTrips: answer.allTrips?.map(filled),
                allOccasions: answer.allOccasions?.map(filled),
                featured: answer.featured?.map(filled),
                traditions: answer.traditions?.map(filled),
                wideTrips: answer.wideTrips?.map(filled),
                wideDays: answer.wideDays?.map(filled),
                people: answer.people,
                together: answer.together,
                shared: shared.map { row in
                    SharedAlbums(spaceID: row.spaceID, albumID: row.albumID, name: row.name, cards: row.cards.map {
                        filled(personalCards[$0.id] ?? mark($0))
                    })
                }
            )
        }
    }

    /// The family's photos on someone's own page: their albums filled, and
    /// the albums the shared libraries they're in make, sorted into theirs
    /// or each library's row.
    ///
    /// `trips`, `occasions` and `traditions` are the person's own, as the
    /// page shows them; `scope` is their own library's event scope.
    func familyPage(
        viewer: UUID, personal: UUID, albumRows: Bool, curation: CurationController.Context, geocoder: Geocoder?,
        trips: [CollectionSummary], occasions: [Occasion], traditions: [Tradition], scope: EventScope,
        on sql: any SQLDatabase
    ) async throws -> FamilyPage {
        var page = FamilyPage(personal: personal)
        let libraries = try await FamilyAlbums.libraries(of: viewer, on: sql)
        guard libraries.personal == personal, !libraries.others(than: personal).isEmpty else { return page }

        let book = FamilyAlbums.HomeBook.shared
        let viewerHome = try await book.home(of: viewer, on: sql)

        // Your own albums, the trips by the trip rule and the rest by the day
        // rule, wherever on the page they are.
        var cards: [FamilyAlbums.Album: CollectionSummary] = [:]
        var ownTrips: [FamilyAlbums.Album] = []
        var ownDays: [FamilyAlbums.Album] = []
        func add(_ card: CollectionSummary) {
            guard let rule = FamilyAlbums.Rule(card) else { return }
            let album = FamilyAlbums.Album(home: personal, rule: rule, key: card.key)
            guard cards[album] == nil else { return }
            cards[album] = card
            if rule == .trip { ownTrips.append(album) } else { ownDays.append(album) }
        }
        trips.forEach(add)
        occasions.map(\.summary).forEach(add)
        traditions.flatMap(\.years).forEach(add)

        // Libraries have first claim on promotions. Album rows are opt-in
        // because older apps open their cards in the wrong space.
        let extra = albumRows && !libraries.albums.isEmpty
            ? try await FamilyAlbums.albumRows(of: viewer, on: sql) : []
        let sources = libraries.shared + extra
        var homes: [UUID: FamilyAlbums.Homes] = [:]
        var found: [UUID: FamilyFound] = [:]
        let kept = FamilyAlbums.FoundBook.shared
        let stamps = try await FamilyAlbums.stamps(of: sources.map(\.id), viewer: viewer, on: sql)
        var missing: [(id: UUID, homes: FamilyAlbums.Homes, hasObservations: Bool)] = []
        for library in sources {
            guard let stamp = stamps[library.id], stamp.files > 0 else { continue }
            let key = FamilyAlbums.FoundBook.Key(
                viewer: viewer, library: library.id, enabled: curation.enabled, holidays: curation.holidays
            )
            if let albums = await kept.found(key, stamp: stamp) {
                found[library.id] = albums
            } else {
                // Read homes serially so sources sharing photographers reuse
                // HomeBook's results before any finder tasks start.
                try Task.checkCancellation()
                let theirs = try await book.homes(in: library.id, on: sql)
                homes[library.id] = theirs
                missing.append((library.id, theirs, stamp.observed > 0))
            }
        }

        // The pool allows four connections per event loop. Each finder
        // releases its connection before requesting another, so concurrent
        // pages can queue without holding connections while they wait.
        if !missing.isEmpty {
            typealias SourceResult = (id: UUID, albums: FamilyFound)
            try await withThrowingTaskGroup(of: SourceResult.self) { group in
                var pending = missing.makeIterator()
                func startNext() throws {
                    try Task.checkCancellation()
                    guard let source = pending.next() else { return }
                    group.addTask {
                        try Task.checkCancellation()
                        let albums = try await familyFound(
                            in: source.id, viewer: viewer, curation: curation, homes: source.homes,
                            hasObservations: source.hasObservations, geocoder: geocoder, on: sql
                        )
                        return (source.id, albums)
                    }
                }
                for _ in 0..<min(4, missing.count) { try startNext() }
                while let result = try await group.next() {
                    found[result.id] = result.albums
                    try startNext()
                }
            }
        }

        // Every day any of it covers, read once for every library.
        var days = Set<String>()
        var outside = scope.outside
        var eventDays = [personal: Set(scope.tags.keys)]
        for album in ownTrips + ownDays { days.formUnion(album.days) }
        for (space, albums) in found {
            for card in albums.trips + albums.occasions.map(\.summary) { days.formUnion(Self.days(inKey: card.key)) }
            outside.formUnion(albums.scope.outside)
            eventDays[space] = Set(albums.scope.tags.keys)
        }
        // Every library's photos those days, a shared library's with what
        // its trips' covers and names need besides where they're not kept.
        let unsplit = found.compactMap { $0.value.split == nil ? $0.key : nil }
        var photos = try await FamilyAlbums.photos(
            on: days, in: libraries.all.filter { !unsplit.contains($0) }, viewer: viewer,
            outside: outside, on: sql
        )
        if !unsplit.isEmpty {
            photos.merge(
                try await FamilyAlbums.photos(
                    on: days, in: unsplit, viewer: viewer, outside: outside, details: true, on: sql
                ),
                uniquingKeysWith: { first, _ in first }
            )
        }
        var matcher = FamilyAlbums.Matcher(
            personal: personal, libraries: libraries, photos: photos, viewerHome: viewerHome,
            homes: homes, eventDays: eventDays
        )
        // Each shared library's trips, place by place, of their photos away
        // from home alone. Kept from here, stamped as the library stood
        // before this looked, so a change while it looks is found again next
        // time.
        for library in unsplit {
            guard var shown = found[library] else { continue }
            shown.split = shown.trips.flatMap { card in
                Self.familyTrips(card, in: library, found: shown, matcher: matcher, geocoder: geocoder)
            }
            found[library] = shown
            if let stamp = stamps[library] {
                await kept.keep(shown, for: FamilyAlbums.FoundBook.Key(
                    viewer: viewer, library: library, enabled: curation.enabled, holidays: curation.holidays
                ), stamp: stamp)
            }
        }
        var sharedTrips: [UUID: [CollectionSummary]] = [:]
        var stops: [FamilyAlbums.Album: [String: [FamilyAlbums.Photo]]] = [:]
        for (library, shown) in found {
            for trip in shown.split ?? [] {
                sharedTrips[library, default: []].append(trip.card)
                stops[FamilyAlbums.Album(home: library, rule: .trip, key: trip.card.key)] = trip.photos
            }
        }
        matcher.stops = stops
        let me = curation.showsPeople ? try await FamilyAlbums.filesOfMe(viewer, on: sql) : []

        let ownOccasionKeys = Set(occasions.map(\.summary.key))
        // Your albums by each of their days.
        var ownTripDays: [String: [FamilyAlbums.Album]] = [:]
        var ownDayDays: [String: [FamilyAlbums.Album]] = [:]
        for album in ownTrips { for day in album.days { ownTripDays[day, default: []].append(album) } }
        for album in ownDays { for day in album.days { ownDayDays[day, default: []].append(album) } }

        var promoted: [String: [FamilyAlbums.Album]] = [:]
        var fromRows: [UUID: [CollectionSummary]] = [:]
        var albums = ownTrips + ownDays
        var photographers: [CollectionSummary: [UUID: Int]] = [:]
        for library in sources {
            guard let shown = found[library.id] else { continue }
            var seen = Set<String>()
            func show(_ card: CollectionSummary) {
                if seen.insert(card.id).inserted { fromRows[library.id, default: []].append(card) }
            }
            let candidates: [(card: CollectionSummary, occasion: Occasion?)] =
                (sharedTrips[library.id] ?? []).map { ($0, nil) } + shown.occasions.map { ($0.summary, $0) }
            for (card, occasion) in candidates {
                let rule: FamilyAlbums.Rule = occasion == nil ? .trip : .day
                let album = FamilyAlbums.Album(home: library.id, rule: rule, key: card.key)
                let albumDays = album.days

                // You have an album there already: yours takes its photos.
                // The same days and the same place, never the days alone, or
                // a cousin's week in Maine went missing behind your week in
                // Florida.
                func covering(
                    using joins: ([FamilyAlbums.Photo], FamilyAlbums.Album, String) -> Bool,
                    _ candidates: (String) -> [FamilyAlbums.Album]
                ) -> CollectionSummary? {
                    for day in albumDays {
                        let theirs = matcher.about(album, on: day).filter(\.isLocated)
                        for other in candidates(day) where joins(theirs, other, day) {
                            return cards[other]
                        }
                    }
                    return nil
                }
                if let own = covering(using: matcher.joins, { day in
                    (ownTripDays[day] ?? []) + (rule == .day ? ownDayDays[day] ?? [] : [])
                }) {
                    if library.albumID != nil { show(own) }
                    continue
                }

                // You were there: a photo of yours near its own that day, or
                // your face in them.
                let mine = albumDays.contains { day in
                    guard let anchors = matcher.anchors(of: album, on: day) else { return false }
                    return matcher.photos(in: personal, on: day).contains { $0.usable && anchors.takes($0) }
                } || (!me.isEmpty && albumDays.contains { day in
                    matcher.own(album, on: day).contains { $0.usable && me.contains($0.file) }
                })

                if mine {
                    // A trip of theirs to where you live isn't one of yours:
                    // grandparents visiting for a birthday are the birthday,
                    // which your own album holds, filled with their photos.
                    if rule == .trip, Self.isVisit(album, matcher: matcher, home: viewerHome) { continue }
                    // The same card twice in one row is one an app can't tell
                    // apart from the other. (A trip's key has its place in
                    // it, and never is one of yours.)
                    let joined = card.inSpace(library.id)
                    if rule == .day, ownOccasionKeys.contains(card.key) {
                        if library.albumID != nil {
                            show(joined)
                            albums.append(album)
                        }
                        continue
                    }
                    if library.albumID != nil {
                        if let earlier = covering(using: matcher.joinsPromotion, { day in
                            (promoted[day] ?? []).filter {
                                $0.home != album.home && ($0.rule == .trip || rule == .day)
                            }
                        }) {
                            show(earlier)
                            continue
                        }
                        show(joined)
                    }
                    if !extra.isEmpty {
                        cards[album] = joined
                        for day in albumDays { promoted[day, default: []].append(album) }
                    }
                    if let occasion {
                        page.occasions.append(Occasion(
                            summary: joined, occasion: occasion.occasion,
                            isEvent: occasion.isEvent, isHoliday: occasion.isHoliday
                        ))
                    } else {
                        page.trips.append(joined)
                        // Your own occasions that were part of it.
                        for own in occasions {
                            let ownAlbum = FamilyAlbums.Album(home: personal, rule: .day, key: own.summary.key)
                            let part = ownAlbum.days.contains { day in
                                albumDays.contains(day)
                                    && matcher.joins(matcher.own(ownAlbum, on: day).filter(\.isLocated), album: album, on: day)
                            }
                            if part { page.inTrips.insert(own.summary.key) }
                        }
                    }
                    albums.append(album)
                } else {
                    // You weren't: its library's row, led by who was there.
                    var counts: [UUID: Int] = [:]
                    for day in albumDays {
                        for photo in matcher.about(album, on: day) where photo.usable {
                            counts[photo.photographer, default: 0] += 1
                        }
                    }
                    let joined = card.inSpace(library.id)
                    photographers[joined] = counts
                    show(joined)
                    albums.append(album)
                }
            }
        }

        // Who took the photos in each row's albums, by first name.
        let everyone = Set(photographers.values.flatMap(\.keys))
        let names = try await FamilyAlbums.names(of: everyone, on: sql)
        for library in sources {
            let cards = fromRows[library.id] ?? []
            guard library.albumID != nil || !cards.isEmpty else { continue }
            let newest = cards.sorted { $0.key > $1.key }.prefix(Self.allTripsLimit + Self.allOccasionsLimit)
            page.shared.append(SharedAlbums(
                spaceID: library.id, albumID: library.albumID, name: library.name,
                cards: newest.map { card in
                    guard let who = FamilyAlbums.photographers(photographers[card] ?? [:], names: names) else { return card }
                    let line = [who, card.subtitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    return card.withSubtitle(line)
                }
            ))
        }

        for album in Set(albums) {
            page.fills[album] = matcher.fill(album).count
        }
        return page
    }

    /// Whether a shared library's trip was to where the person lives: most
    /// of its photos away from its photographers' homes were taken within
    /// `awayKilometers` of theirs.
    static func isVisit(_ album: FamilyAlbums.Album, matcher: FamilyAlbums.Matcher, home: FamilyAlbums.Place?) -> Bool {
        guard let home else { return false }
        var near = 0
        var all = 0
        for day in album.days {
            for photo in matcher.about(album, on: day) where photo.usable {
                all += 1
                if EventScope.meters((home.lat, home.lon), (photo.lat, photo.lon))
                    <= Double(awayKilometers) * 1_000 { near += 1 }
            }
        }
        return all > 0 && near * 2 > all
    }
}

// MARK: - In an album

extension CollectionsController {
    /// What an album opened with `family=1` holds besides what its library
    /// would show of those days.
    struct FamilyTaken {
        /// The album's own placements where they aren't every one its library
        /// has those days: a shared library's trip on your page, its photos
        /// away from home in its one place. Nil for every other album.
        var own: [UUID]?
        /// The photos from the person's other libraries it takes in, as
        /// items, in the order they were taken.
        var more: [TimelineItem] = []
    }

    /// The photos from the person's other libraries that a trip or an
    /// occasion in `spaceID` takes in, and for a shared library's trip on
    /// the page, which of its own it is. The page counted the same ones. See
    /// `FamilyAlbums.Matcher` and `familyTrips(_:in:found:matcher:geocoder:)`.
    func familyItems(
        kind: CollectionKind, key: String, spaceID: UUID, viewer: UUID, scope: EventScope,
        on sql: any SQLDatabase
    ) async throws -> FamilyTaken {
        let rule: FamilyAlbums.Rule
        switch kind {
        case .trip, .anniversary: rule = .trip
        case .day: rule = .day
        default: return FamilyTaken()
        }
        let libraries = try await FamilyAlbums.libraries(of: viewer, on: sql)
        guard libraries.all.contains(spaceID) else { return FamilyTaken() }
        let album = FamilyAlbums.Album(home: spaceID, rule: rule, key: key)
        let days = Set(album.days)
        guard !days.isEmpty else { return FamilyTaken() }
        // A shared library's trip as the page showed it: the stop nearest
        // the place its key names, of the same photos away from home.
        let shared = libraries.shared.contains { $0.id == spaceID } || libraries.albums.contains(spaceID)
        let center = rule == .trip && shared ? FamilyAlbums.place(inKey: key).center : nil
        // One with no place in its key is from the library's own page, which
        // opens on its own photos as it always has: every trip of a shared
        // library on your page names its place (`FamilyAlbums.tripKey`).
        if rule == .trip, shared, center == nil { return FamilyTaken() }
        guard center != nil || !libraries.others(than: spaceID).isEmpty else { return FamilyTaken() }

        let book = FamilyAlbums.HomeBook.shared
        var viewerHome: FamilyAlbums.Place?
        var homes: [UUID: FamilyAlbums.Homes] = [:]
        if rule == .trip {
            if spaceID == libraries.personal {
                viewerHome = try await book.home(of: viewer, on: sql)
            } else {
                homes[spaceID] = try await book.homes(in: spaceID, on: sql)
            }
        }
        let photos = try await FamilyAlbums.photos(
            on: days, in: libraries.all, viewer: viewer, outside: scope.outside, placements: true, on: sql
        )
        var matcher = FamilyAlbums.Matcher(
            personal: libraries.personal, libraries: libraries, photos: photos, viewerHome: viewerHome,
            homes: homes, eventDays: [spaceID: Set(scope.tags.keys)]
        )
        var taken = FamilyTaken()
        if let center {
            var away: [String: [FamilyAlbums.Photo]] = [:]
            for day in days {
                let theirs = matcher.photos(in: spaceID, on: day).filter { $0.usable && matcher.isAway($0, in: spaceID) }
                if !theirs.isEmpty { away[day] = theirs }
            }
            let stop = FamilyAlbums.stops(of: away).min {
                EventScope.meters((center.lat, center.lon), ($0.center.lat, $0.center.lon))
                    < EventScope.meters((center.lat, center.lon), ($1.center.lat, $1.center.lon))
            }
            matcher.stops[album] = stop?.photos ?? [:]
            taken.own = (stop.map { $0.photos.values.flatMap { $0 } } ?? []).compactMap(\.id)
        }
        let ids = matcher.fill(album).compactMap(\.id)
        guard !ids.isEmpty else { return taken }

        // A report or block may have landed since fill checked Photo.usable.
        let rows = try await sql.raw("""
            SELECT \(unsafeRaw: TimelineController.itemColumns),
                   EXISTS (
                       SELECT 1 FROM space_asset_favorites f
                       WHERE f.space_asset_id = sa.id AND f.user_id = \(bind: viewer)
                   ) AS "isFavorite"
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.id = ANY(\(bind: ids)::uuid[])
              AND sa.deleted_at IS NULL
              AND \(Hidden.excluded(for: viewer))
            ORDER BY \(unsafeRaw: TimelineController.localTime) ASC, sa.id
            LIMIT 500
            """).all(decoding: TimelineController.ItemRow.self)
        taken.more = rows.map { $0.toItem() }
        return taken
    }

    /// An album's own items and the ones it took in, in the order they were
    /// taken; its own first where two were taken in the same instant.
    static func merged(_ own: [TimelineItem], _ more: [TimelineItem]) -> [TimelineItem] {
        guard !more.isEmpty else { return own }
        var result: [TimelineItem] = []
        result.reserveCapacity(own.count + more.count)
        var i = own.startIndex
        var j = more.startIndex
        while i < own.endIndex || j < more.endIndex {
            if j == more.endIndex || (i < own.endIndex && own[i].capturedAt <= more[j].capturedAt) {
                result.append(own[i])
                i += 1
            } else {
                result.append(more[j])
                j += 1
            }
        }
        return result
    }
}
