import FrameStationAPI
import Foundation
import SQLKit
import Vapor

/// What every album on someone's Albums page is called, by this version of the
/// server: `analysis album-titles "<person>"`.
///
/// For checking a change to how albums are found or named against a real
/// library before anyone sees it. The version running now lists its names,
/// the new one lists its own beside them, and with `--compare` prints only
/// what would change:
///
///     album-titles "Pat" | album-titles "Pat" --compare
///
/// each half from its own image. See DEPLOY.md, "Album names before an
/// update".
///
/// Changes nothing. What a new version would score differently is worked out
/// in temporary tables only this command's connection can see, which stand in
/// front of the real ones (Postgres looks in a session's temporary schema
/// first), so the page's own queries read them. The page is then built inside
/// a read-only transaction.
struct AlbumTitlesCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "person", help: "Display name, DSM account name or id")
        var person: String
        @Flag(name: "compare", help: "Read another version's list from standard input and print what differs")
        var compare: Bool
    }
    var help: String { "List what every album is called, or what another version calls differently. Changes nothing." }

    /// One album's name, as a line of the list.
    struct Line: Hashable {
        /// The days it covers, or a yearly card's id.
        let key: String
        let title: String

        /// Tabs, which a title never has, after a mark that nothing the
        /// server logs begins with.
        var text: String { "album\t\(key)\t\(title)" }

        init(key: String, title: String) {
            self.key = key
            self.title = title
        }

        init?(_ text: Substring) {
            let parts = text.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "album" else { return nil }
            self.init(key: String(parts[1]), title: String(parts[2]))
        }
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = context.application
        // Read first, so the version before this one has finished with the
        // database.
        var before: [Line] = []
        if signature.compare {
            while let line = readLine() {
                if let line = Line(Substring(line)) { before.append(line) }
            }
            guard !before.isEmpty else {
                throw Abort(.badRequest, reason: "No list to compare with came in on standard input.")
            }
        }
        let person = try await AnalysisCommand.find(signature.person, sql: app.sql)
        let scorer = NASScorer(app: app, concepts: try SceneConcepts.load())
        let (lines, moments) = try await app.withPinnedConnection { sql in
            (try await Self.titles(of: person.id, scorer: scorer, app: app, on: sql),
             try await Self.moments(on: sql))
        }
        guard signature.compare else {
            for line in lines { context.console.print(line.text) }
            return
        }
        for line in Self.differences(from: before, to: lines) + ["", moments] { context.console.print(line) }
    }

    /// How many photos the NAS read each moment and each occasion in, for
    /// judging the bars in `CurationVocabulary.moments` and `occasions` on a
    /// real library: nothing to set them by
    /// comes from the devices, which have no word for these. From the tables
    /// `titles` made.
    static func moments(on sql: any SQLDatabase) async throws -> String {
        struct Row: Decodable { let id: String; let sure: Int; let maybe: Int }
        let words = CurationVocabulary.momentLabels.union(CurationVocabulary.occasionLabels).sorted()
        let rows = try await sql.raw("""
            SELECT l->>'id' AS id,
                   (count(*) FILTER (WHERE (l->>'confidence')::real >= 0.8))::int AS sure,
                   (count(*) FILTER (WHERE (l->>'confidence')::real >= 0.3))::int AS maybe
            FROM nas_observations o, jsonb_array_elements(o.labels) AS l
            WHERE l->>'id' = ANY(\(bind: words)::text[])
            GROUP BY 1
            """).all(decoding: Row.self)
        let found = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return "The NAS saw (surely, of maybe): " + words.map {
            "\($0) \(found[$0]?.sure ?? 0) of \(found[$0]?.maybe ?? 0)"
        }.joined(separator: ", ")
    }

    /// Everything on the person's Albums page that has a name: trips and
    /// occasions, Over the Years and each of its years, and the days too thin
    /// for an album of their own that a featured photo may still name.
    static func titles(
        of userID: UUID, scorer: NASScorer, app: Application, on sql: any SQLDatabase
    ) async throws -> [Line] {
        struct Space: Decodable { let id: UUID }
        guard let space = try await sql.raw("""
            SELECT s.id FROM spaces s
            JOIN space_members m ON m.space_id = s.id AND m.user_id = \(bind: userID)
            WHERE s.kind = 'personal' LIMIT 1
            """).first(decoding: Space.self)
        else { throw Abort(.notFound, reason: "They have no personal library.") }

        for table in ["media_observations", "nas_observations"] {
            try await sql.raw("""
                CREATE TEMPORARY TABLE \(unsafeRaw: table) (LIKE public.\(unsafeRaw: table) INCLUDING DEFAULTS)
                """).run()
            try await sql.raw("""
                INSERT INTO pg_temp.\(unsafeRaw: table)
                SELECT * FROM public.\(unsafeRaw: table) WHERE user_id = \(bind: userID)
                """).run()
            try await sql.raw("ALTER TABLE pg_temp.\(unsafeRaw: table) ADD PRIMARY KEY (user_id, sha256)").run()
        }
        await CurationVocabulary.retag(on: sql, logger: app.logger)
        try await scorer.rescore(userID: userID, on: sql)
        for table in ["media_observations", "nas_observations"] {
            try await sql.raw("ANALYZE pg_temp.\(unsafeRaw: table)").run()
        }

        try await sql.raw("BEGIN READ ONLY").run()
        let page: CollectionsController.Page
        do {
            page = try await CollectionsController().page(
                CollectionsController.PageAsked(spaceID: space.id, userID: userID, today: Date(), report: true),
                geocoder: app.geocoder, logger: app.logger, on: sql
            )
        } catch {
            try? await sql.raw("ROLLBACK").run()
            throw error
        }
        try await sql.raw("ROLLBACK").run()

        var lines = (page.answer.allTrips ?? []).map { Line(key: $0.key, title: $0.title) }
        lines += (page.answer.allOccasions ?? []).map { Line(key: $0.key, title: $0.title) }
        lines += page.thinDays.map { Line(key: $0.key, title: $0.title) }
        lines.sort { ($0.key, $0.title) > ($1.key, $1.title) }
        for tradition in page.answer.traditions ?? [] {
            lines.append(Line(key: tradition.id, title: tradition.title))
            lines += tradition.years.map { Line(key: "\(tradition.id) \($0.key)", title: $0.title) }
        }
        return lines
    }

    /// What one list calls differently from another, for a person to read.
    static func differences(from before: [Line], to after: [Line]) -> [String] {
        let old = Dictionary(before.map { ($0.key, $0.title) }, uniquingKeysWith: { first, _ in first })
        let new = Dictionary(after.map { ($0.key, $0.title) }, uniquingKeysWith: { first, _ in first })
        let renamed = after.filter { line in old[line.key].map { $0 != line.title } ?? false }
        let added = after.filter { old[$0.key] == nil }
        let gone = before.filter { new[$0.key] == nil }

        func when(_ key: String) -> String {
            // A year of a yearly card is said by its days; the card itself by
            // where it is.
            let days = key.split(separator: " ").last?.split(separator: "~").first.map(String.init) ?? key
            let ends = days.components(separatedBy: "..").compactMap(CollectionsController.longDay)
            return ends.isEmpty ? "Over the Years" : ends.joined(separator: " – ")
        }
        func section(_ title: String, _ lines: [String]) -> [String] {
            // An occasion and the same day among a yearly card's years.
            var seen = Set<String>()
            let once = lines.filter { seen.insert($0).inserted }
            return once.isEmpty ? [] : ["", "\(title): \(once.count)"] + once.map { "  " + $0 }
        }
        let report = section("Would be renamed", renamed.map { "\(when($0.key)): \(old[$0.key] ?? "") → \($0.title)" })
            + section("New", added.map { "\(when($0.key)): \($0.title)" })
            + section("No longer there", gone.map { "\(when($0.key)): \($0.title)" })
        return ["\(before.count) names before, \(after.count) after."] + (report.isEmpty ? ["Nothing would change."] : report)
    }
}
