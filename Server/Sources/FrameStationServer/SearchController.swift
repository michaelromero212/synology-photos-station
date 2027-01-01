import FrameStationAPI
import Foundation
import SQLKit
import Vapor

extension PlacesResponse: @retroactive Content {}
extension ThingsResponse: @retroactive Content {}
extension SearchResults: @retroactive Content {}
extension SearchSuggestionsResponse: @retroactive Content {}

/// Search: where a photo was taken, when, and what's in it.
///
/// Place is a column the library already has for every photo with GPS, filled
/// in at import by the offline geocoder. What's in a photo comes from what the
/// person's own devices recognized (`media_observations.terms`, see
/// `CurationVocabulary.terms`), and from the NAS's reading where they haven't
/// looked: see `SearchReading`. Neither needs an ML runtime here, and nothing
/// leaves the NAS.
struct SearchController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let protected = routes
            .grouped(DeviceTokenAuthenticator())
            .grouped(AuthenticatedDevice.guardMiddleware())

        protected.get("spaces", ":spaceID", "places", use: places)
        protected.get("spaces", ":spaceID", "things", use: things)
        protected.get("spaces", ":spaceID", "search", use: search)
        protected.get("spaces", ":spaceID", "search", "suggestions", use: suggestions)
    }

    // MARK: - Things

    /// What this library's photos were seen to show, commonest first: the
    /// search screen's other list, beside places.
    ///
    /// Only what was recognized for the caller, by their own devices or by the
    /// NAS (see `SearchReading`), so a photo someone else shared into a library
    /// shows up here once either has read it for them. With nothing typed, only
    /// what someone might look for (see `CurationVocabulary.suggestionGroups`):
    /// an app from before the search screen's suggestions lists these, and it
    /// used to open on "Conveyance", "Portal" and "Furniture". Typing still
    /// finds any label.
    @Sendable
    func things(req: Request) async throws -> ThingsResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)
        let limit = min(max(req.query[Int.self, at: "limit"] ?? Self.placesPageSize, 1), 500)
        let typed = (req.query[String.self, at: "q"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        try await SpaceAccess.requireMembership(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )
        guard let reading = try await SearchReading.of(device.userID, on: req.sql) else {
            return ThingsResponse(things: [], total: 0)
        }

        // "birthday cake" is stored as birthday_cake.
        let normalized = typed.replacingOccurrences(of: " ", with: "_")
        let pattern = normalized.isEmpty ? "%" : "%\(escapeForLike(normalized))%"
        let offered: SQLQueryString = typed.isEmpty
            ? "AND t.term = ANY(\(bind: CurationVocabulary.suggestable.sorted())::text[])"
            : ""

        struct ThingRow: Decodable { let term: String; let count: Int }
        let rows = try await req.sql.raw("""
            SELECT t.term, count(*)::int AS count
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            \(reading.joined(for: device.userID))
            CROSS JOIN LATERAL unnest(o.terms) AS t(term)
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
              AND t.term LIKE \(bind: pattern)
              \(offered)
            GROUP BY t.term
            ORDER BY count DESC, t.term
            LIMIT \(bind: limit)
            """).all(decoding: ThingRow.self)

        struct CountRow: Decodable { let total: Int }
        let total = try await req.sql.raw("""
            SELECT count(DISTINCT t.term)::int AS total
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            \(reading.joined(for: device.userID))
            CROSS JOIN LATERAL unnest(o.terms) AS t(term)
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
              AND t.term LIKE \(bind: pattern)
              \(offered)
            """).first(decoding: CountRow.self)?.total ?? 0

        return ThingsResponse(
            things: rows.map {
                ThingSummary(term: $0.term, name: CurationVocabulary.spoken($0.term), count: $0.count)
            },
            total: total
        )
    }

    // MARK: - Suggestions

    /// What the search screen offers before anything is typed: a few searches
    /// this library will answer, each a different kind, so they show what can
    /// be searched for as well as being somewhere to start.
    ///
    /// The most photographed places, the commonest subjects from different
    /// groups (see `CurationVocabulary.suggestions`), and a recent year. Every
    /// one finds photos, because each comes from counting them.
    @Sendable
    func suggestions(req: Request) async throws -> SearchSuggestionsResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)
        try await SpaceAccess.requireMembership(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )
        var suggestions: [SearchSuggestion] = []

        let place = TimelineController.placeName
        let places = try await req.sql.raw("""
            SELECT \(unsafeRaw: place) AS name, count(*)::int AS count
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND \(unsafeRaw: place) IS NOT NULL
              AND \(unsafeRaw: TimelineController.visible)
            GROUP BY 1
            ORDER BY count DESC, name ASC
            LIMIT \(bind: Self.suggestedPlaces)
            """).all(decoding: PlaceRow.self)
        suggestions += places.map {
            SearchSuggestion(kind: .place, title: Self.shortName(of: $0.name), query: $0.name)
        }

        // What's in the photos, for someone with curation on.
        let reading = try await SearchReading.of(device.userID, on: req.sql)
        if let reading {
            struct ThingRow: Decodable { let term: String; let count: Int }
            let counted = try await req.sql.raw("""
                SELECT t.term, count(*)::int AS count
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                \(reading.joined(for: device.userID))
                CROSS JOIN LATERAL unnest(o.terms) AS t(term)
                WHERE sa.space_id = \(bind: spaceID)
                  AND sa.deleted_at IS NULL
                  AND \(unsafeRaw: TimelineController.visible)
                  AND t.term = ANY(\(bind: CurationVocabulary.suggestable.sorted())::text[])
                GROUP BY t.term
                HAVING count(*) >= \(bind: Self.suggestedThingMinimum)
                """).all(decoding: ThingRow.self)
            let counts = Dictionary(counted.map { ($0.term, $0.count) }, uniquingKeysWith: max)
            suggestions += CurationVocabulary.suggestions(from: counts, limit: Self.suggestedThings)
                .map { term in
                    let name = CurationVocabulary.spoken(term)
                    return SearchSuggestion(kind: .thing, title: name, query: name)
                }
        }

        // Last year, or the latest before it with photos. A year shows that
        // years can be searched; this one is recent enough to remember.
        struct YearRow: Decodable { let year: Int }
        let years = try await req.sql.raw("""
            SELECT DISTINCT EXTRACT(YEAR FROM \(unsafeRaw: TimelineController.localTime))::int AS year
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
            ORDER BY 1 DESC
            """).all(decoding: YearRow.self)
        let thisYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        if let year = years.first(where: { $0.year < thisYear }) ?? years.first {
            let text = String(year.year)
            suggestions.append(SearchSuggestion(kind: .year, title: text, query: text))
        }

        return SearchSuggestionsResponse(suggestions: suggestions, recognizesContent: reading != nil)
    }

    static let suggestedPlaces = 2
    static let suggestedThings = 3
    /// Fewer than this and a subject may be one photo Vision misread.
    static let suggestedThingMinimum = 3

    /// "Linton Hall, Virginia" → "Linton Hall": short enough for a chip. The
    /// search itself is for the whole name.
    static func shortName(of place: String) -> String {
        place.split(separator: ",", maxSplits: 1).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? place
    }

    // MARK: - Places

    private struct PlaceRow: Decodable {
        let name: String
        let count: Int
    }

    /// The places this space has photos from, commonest first, by the names
    /// they go by: a photo taken at Walt Disney World counts there, not in the
    /// town beside it. See `Destinations`.
    ///
    /// Commonest rather than alphabetical because the top of this list is the
    /// screen you land on before typing anything: it should open on where the
    /// family actually lives and holidays, not wherever happens to start with A.
    ///
    /// Bounded, and that matters more than it sounds. A library accumulates one
    /// row per town anyone ever drove through, so ordering by count produces a
    /// genuinely useful handful followed by a very long tail of places with a
    /// count of one — and the tail is most of the list *and* most of the
    /// payload. `limit` is what lets the landing screen ask for the handful.
    ///
    /// `q` filters by name, so a caller holding only the top twelve can still
    /// offer search over all of them without downloading the vocabulary first.
    /// Sorted by count here too: typing "spring" should offer the Springfield
    /// with four hundred photos before the one with two.
    @Sendable
    func places(req: Request) async throws -> PlacesResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)
        let limit = min(max(req.query[Int.self, at: "limit"] ?? Self.placesPageSize, 1), 2000)
        let sort = req.query[String.self, at: "sort"] ?? "count"

        let query = (req.query[String.self, at: "q"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        try await SpaceAccess.requireMembership(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )

        // Matches everything when nothing was typed, so one query serves both
        // the landing screen and search rather than two that can disagree.
        let pattern = query.isEmpty ? "%" : "%\(escapeForLike(query))%"

        // Alphabetical is the right order for the full list, where the job is
        // finding a name you already have in mind rather than being shown what
        // you shoot most. Two screens, two jobs, two orders.
        let ordering = sort == "name"
            ? "name ASC"
            : "count DESC, name ASC"

        let place = TimelineController.placeName
        let rows = try await req.sql.raw("""
            SELECT \(unsafeRaw: place) AS name, count(*)::int AS count
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND \(unsafeRaw: place) IS NOT NULL
              AND \(unsafeRaw: TimelineController.visible)
              AND \(unsafeRaw: place) ILIKE \(bind: pattern)
            GROUP BY 1
            ORDER BY \(unsafeRaw: ordering)
            LIMIT \(bind: limit)
            """).all(decoding: PlaceRow.self)

        // Counted separately rather than inferred from `rows`, which is capped:
        // the "See All" row has to be able to say 340 while holding 12.
        struct CountRow: Decodable { let total: Int }
        let total = try await req.sql.raw("""
            SELECT count(DISTINCT \(unsafeRaw: place))::int AS total
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND \(unsafeRaw: place) IS NOT NULL
              AND \(unsafeRaw: TimelineController.visible)
              AND \(unsafeRaw: place) ILIKE \(bind: pattern)
            """).first(decoding: CountRow.self)?.total ?? 0

        return PlacesResponse(
            places: rows.map { PlaceSummary(name: $0.name, count: $0.count) },
            total: total
        )
    }

    /// What the landing screen asks for when it doesn't say.
    static let placesPageSize = 12

    // MARK: - Search

    /// How many results one page carries.
    static let pageSize = 120

    /// `q` is whatever was typed, read by `plan`. `place` is the place-only
    /// search older apps send, unchanged: one place name, matched as a
    /// substring.
    @Sendable
    func search(req: Request) async throws -> SearchResults {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)
        let offset = max(req.query[Int.self, at: "offset"] ?? 0, 0)
        let limit = min(max(req.query[Int.self, at: "limit"] ?? Self.pageSize, 1), 500)

        let text = (req.query[String.self, at: "q"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let place = (req.query[String.self, at: "place"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !place.isEmpty else {
            return SearchResults(items: [], total: 0, nextOffset: nil)
        }

        try await SpaceAccess.requireMembership(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )

        // Whose reading of a photo a word is matched against. Nil with curation
        // off, when a word means a place or a month and nothing more.
        let reading = try await SearchReading.of(device.userID, on: req.sql)
        let joined = (reading ?? .devices).joined(for: device.userID)

        let filters: SQLQueryString
        if !text.isEmpty {
            guard let planned = try await plan(text, userID: device.userID, reading: reading, on: req.sql) else {
                return SearchResults(items: [], total: 0, nextOffset: nil)
            }
            filters = planned
        } else {
            // Substring, so typing "Virginia" finds "Culpeper County, Virginia"
            // and picking a place off the list finds exactly itself. `ILIKE`
            // with a leading wildcard cannot use a btree index, which is fine
            // at this scale — a sequential scan over one text column for a
            // library of this size is milliseconds, and a trigram index is one
            // migration away if that ever stops being true.
            filters = """
                AND \(unsafeRaw: TimelineController.placeName)
                    ILIKE \(bind: "%\(escapeForLike(place))%")
                """
        }

        // At most one row per photo: each has one reading. See `SearchReading`.
        struct CountRow: Decodable { let total: Int }
        let total = try await req.sql.raw("""
            SELECT count(*)::int AS total
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            \(joined)
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
              \(filters)
            """).first(decoding: CountRow.self)?.total ?? 0

        let rows = try await req.sql.raw("""
            SELECT \(unsafeRaw: TimelineController.itemColumns),
                   EXISTS (
                       SELECT 1 FROM space_asset_favorites f
                       WHERE f.space_asset_id = sa.id AND f.user_id = \(bind: device.userID)
                   ) AS "isFavorite"
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            \(joined)
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
              \(filters)
            ORDER BY \(unsafeRaw: TimelineController.localTime) DESC, sa.id
            LIMIT \(bind: limit) OFFSET \(bind: offset)
            """).all(decoding: TimelineController.ItemRow.self)

        let consumed = offset + rows.count
        return SearchResults(
            items: rows.map { $0.toItem() },
            total: total,
            nextOffset: consumed < total ? consumed : nil
        )
    }

    // MARK: - Reading what was typed

    /// Turns what was typed into filters, every one of which has to hold.
    ///
    /// A year ("2024") narrows to that year. Any other word can mean what's in
    /// a photo or where it was taken, and either will do. So "beach" finds a
    /// beach in a photo and photos taken at Virginia Beach, and "dog Culpeper"
    /// finds the dog photographed in Culpeper. Rather than guess which "Duck"
    /// was meant (the bird or the town), it finds both. A month name can also
    /// mean the month: "july 2024". A place is its town or the name it goes by,
    /// so "disney" finds Walt Disney World, and a few words mean a place beyond
    /// their letters: "obx", or "orlando" for Disney World and Universal too.
    /// See `Destinations`.
    ///
    /// Nil when nothing usable was typed.
    private func plan(
        _ text: String, userID: UUID, reading: SearchReading?, on sql: any SQLDatabase
    ) async throws -> SQLQueryString? {
        var words = Self.words(in: text)
        var years: [Int] = []
        words.removeAll { word in
            guard word.count == 4, let year = Int(word), (1900...2100).contains(year) else {
                return false
            }
            years.append(year)
            return true
        }
        guard !words.isEmpty || !years.isEmpty else { return nil }

        // With curation off, a word means a place or a month and nothing more.
        let curated = reading != nil
        let local = TimelineController.localTime
        var filters: SQLQueryString = ""
        var index = 0
        while index < words.count {
            var phrase = words[index]
            // A single word is matched against the words inside every term,
            // so "cake" finds `birthday_cake`. A pair that is one term is
            // matched against the terms themselves, which is more exact.
            var shown: SQLQueryString =
                "o.words && \(bind: curated ? Self.termCandidates(phrase) : [])::text[]"
            // Two words that are one thing to Vision, such as "birthday cake"
            // or "christmas tree", are taken together when this person's
            // photos hold the pair as one term.
            if let reading, index + 1 < words.count {
                let compound = Self.termForm(words[index]) + "_" + Self.termForm(words[index + 1])
                if try await reading.has(compound, userID: userID, on: sql) {
                    phrase = words[index] + " " + words[index + 1]
                    shown = "o.terms && ARRAY[\(bind: compound)]::text[]"
                    index += 1
                }
            }
            index += 1

            let pattern = "%\(escapeForLike(phrase))%"
            // The town or the name the place goes by, so "disney" finds Walt
            // Disney World and "celebration" still finds the town it sits
            // beside.
            var either: SQLQueryString = """
                \(shown) OR a.place_name ILIKE \(bind: pattern) OR a.destination ILIKE \(bind: pattern)
                """
            // What a word means beyond its letters: "obx" is the Outer Banks,
            // and "orlando" is everywhere around it, Disney World included.
            let meanings = Destinations.meanings(of: phrase)
            if !meanings.labels.isEmpty {
                either = "\(either) OR a.destination = ANY(\(bind: meanings.labels))"
            }
            for area in meanings.areas {
                either = "\(either) OR \(Destinations.inside(area.circles))"
            }
            if let month = Self.months[phrase] {
                either = "\(either) OR EXTRACT(MONTH FROM \(unsafeRaw: local))::int = \(bind: month)"
            }
            filters = "\(filters) AND (\(either))"
        }
        if !years.isEmpty {
            filters = "\(filters) AND EXTRACT(YEAR FROM \(unsafeRaw: local))::int = ANY(\(bind: years))"
        }
        return filters
    }

    /// Lowercased words. Apostrophes and hyphens stay inside a word, since
    /// they're part of place names.
    static func words(in text: String) -> [String] {
        let separators = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "'’-"))
            .inverted
        return text.lowercased().components(separatedBy: separators).filter { !$0.isEmpty }
    }

    /// A word spelled the way terms are: "valentine's" → "valentines".
    static func termForm(_ word: String) -> String {
        word.replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "-", with: "_")
    }

    /// Every term a word could stand for: itself, the word people type for it
    /// ("xmas"), and its singular ("dogs", "parties", "beaches").
    static func termCandidates(_ word: String) -> [String] {
        let base = termForm(word)
        var candidates: Set<String> = [base]
        if let synonym = CurationVocabulary.synonyms[base] { candidates.insert(synonym) }
        if base.hasSuffix("ies"), base.count > 4 { candidates.insert(String(base.dropLast(3)) + "y") }
        if base.hasSuffix("es"), base.count > 3 { candidates.insert(String(base.dropLast(2))) }
        if base.hasSuffix("s"), base.count > 3 { candidates.insert(String(base.dropLast())) }
        return candidates.sorted()
    }

    static let months: [String: Int] = [
        "january": 1, "jan": 1, "february": 2, "feb": 2, "march": 3, "mar": 3,
        "april": 4, "apr": 4, "may": 5, "june": 6, "jun": 6, "july": 7, "jul": 7,
        "august": 8, "aug": 8, "september": 9, "sep": 9, "sept": 9,
        "october": 10, "oct": 10, "november": 11, "nov": 11, "december": 12, "dec": 12,
    ]

    /// `%`, `_` and `\` are wildcards to `LIKE`. Someone searching for a place
    /// with an underscore in it should find that place, not every place.
    private func escapeForLike(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}

/// Whose reading of a photo search goes by.
///
/// The person's own devices', and the NAS's for a photo none of them has read.
/// An iPad reads a library mostly while the app is open, which for tens of
/// thousands of photos may never finish, and the NAS has read them all. So "beach"
/// finds the beach whether or not anybody left an iPad open.
///
/// Never both for one photo. Where a device has looked, its reading stands,
/// as it does for a day on the Albums page (`CollectionsController.reading`).
///
/// A blank one isn't a look. Until 2027-01-01 a photo the device failed on was
/// sent as showing nothing, and that was kept for good. Going by it hid what
/// the NAS had seen there.
enum SearchReading: Sendable, Equatable {
    /// The devices' alone, for someone the NAS doesn't analyze.
    case devices
    /// The NAS's alone: they've switched to it, or they're previewing it.
    case nas
    case devicesThenNAS

    /// Nil when curation is off.
    static func of(_ userID: UUID, on sql: any SQLDatabase) async throws -> SearchReading? {
        struct Row: Decodable { let enabled: Bool; let nas: String; let nasPreview: Bool }
        guard let row = try await sql.raw("""
            SELECT curation_enabled AS enabled, nas_analysis AS nas, nas_preview AS "nasPreview"
            FROM users WHERE id = \(bind: userID)
            """).first(decoding: Row.self), row.enabled
        else { return nil }
        if ObservationSource(nas: row.nas, preview: row.nasPreview) == .nas { return .nas }
        return row.nas == "off" ? .devices : .devicesThenNAS
    }

    /// The readings, one row per file: `sha256`, `terms` and `words`.
    ///
    /// One list rather than a join to each table. Postgres can tell how many
    /// photos a word will match, so a search of 45,000 photos takes as long as
    /// it does with a single reading. With a join to each it took twice that.
    private func readings(of userID: UUID) -> SQLQueryString {
        let devices: SQLQueryString = """
            SELECT o.sha256, o.terms, o.words FROM media_observations o
            WHERE o.user_id = \(bind: userID)
            """
        let nas: SQLQueryString = """
            SELECT n.sha256, n.terms, n.words FROM nas_observations n
            WHERE n.user_id = \(bind: userID)
            """
        switch self {
        case .devices: return devices
        case .nas: return nas
        case .devicesThenNAS:
            // Anything a device did read has a looks score or a label.
            let looked: SQLQueryString = "(o.aesthetic IS NOT NULL OR o.labels <> '[]'::jsonb)"
            return """
                \(devices) AND \(looked)
                UNION ALL
                \(nas)
                  AND NOT EXISTS (SELECT 1 FROM media_observations o
                                  WHERE o.user_id = n.user_id AND o.sha256 = n.sha256 AND \(looked))
                """
        }
    }

    /// Joins the readings to `assets a` as `o`. At most one per photo, so a
    /// count stays a count of photos. A photo nobody has read has null `terms`
    /// and `words`, which match nothing.
    func joined(for userID: UUID) -> SQLQueryString {
        "LEFT JOIN (\(readings(of: userID))) o ON o.sha256 = a.sha256"
    }

    /// Whether any of this person's photos carry a term. An index lookup.
    func has(_ term: String, userID: UUID, on sql: any SQLDatabase) async throws -> Bool {
        try await sql.raw("""
            SELECT 1 AS found FROM (\(readings(of: userID))) o
            WHERE o.terms @> ARRAY[\(bind: term)]::text[]
            LIMIT 1
            """).first() != nil
    }
}
