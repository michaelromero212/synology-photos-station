import Foundation
import FrameStationAPI
import SocialPosts
import SQLKit
import Vapor

/// Has the analyzer read people's screenshots, and keeps which ones are posts
/// on a social app, for the Social Media album. See NAS-ANALYSIS.md §10.
///
/// The iPhone reads them as well, but only while its app is open, and a
/// library can hold tens of thousands. This goes on around the clock and needs
/// no one's phone.
///
/// The words live only in this file's `read`: from the analyzer's socket, into
/// `SocialPost`, and gone. They're never stored, logged, put in an error or
/// sent anywhere. What's kept is the app's name, or that it isn't a post.
///
/// Only people's own libraries, since only those have the album. Part of
/// `AnalysisWorker`, which owns the analyzer: it handles one request at a
/// time, and photos and videos nobody has looked at yet come before any
/// screenshot.
extension AnalysisWorker {
    /// Few enough that a new photo never waits long behind them.
    static let screenshotBatch = 10

    struct Screenshot: Decodable {
        let userID: UUID
        let sha256: String
        let blobExt: String
        let storagePath: String?
    }

    /// Reads the next few screenshots. False when none are waiting, or the
    /// analyzer is from before it could read.
    func readScreenshots(health: AnalyzerClient.Health) async throws -> Bool {
        guard let reader = health.reader?.version else { return false }
        let batch = try await waitingScreenshots(reader: reader)
        if batch.isEmpty {
            await reportScreenshots(reader: reader, force: true)
            return false
        }
        for item in batch {
            try Task.checkCancellation()
            try await read(item, reader: reader)
        }
        await reportScreenshots(reader: reader, force: false)
        return true
    }

    private func read(_ item: Screenshot, reader: Int) async throws {
        guard let path = storedFile(sha256: item.sha256, blobExt: item.blobExt, storagePath: item.storagePath) else {
            try await keep(item, reader: reader, platform: nil, error: "missing-file")
            return
        }
        do {
            var found = SocialPost.find(in: try await client.read(path: path, large: false))
            // Part of a post, but not whose: a second look at more of the
            // detail, as the iPhone takes one at the preview.
            if found == .unsure {
                found = SocialPost.find(in: try await client.read(path: path, large: true))
            }
            var platform: String?
            if case .post(let app) = found { platform = app.rawValue }
            try Task.checkCancellation()
            try await keep(item, reader: reader, platform: platform, error: nil)
            missesInARow = 0
        } catch let failure as AnalyzerClient.Failure {
            // A request cut off by the server shutting down says nothing
            // about the screenshot.
            try Task.checkCancellation()
            switch failure {
            case .unreachable:
                // It answered a moment ago, so this one may have taken it
                // down. Counted before backing off, so a screenshot that
                // always does is set aside after three tries.
                try await keep(item, reader: reader, platform: nil, error: "analyzer-stopped")
                throw failure
            case .rejected(let code):
                if Self.mountCodes.contains(code) {
                    missesInARow += 1
                    if missesInARow >= Self.missesBeforePausing {
                        missesInARow = 0
                        throw Paused(code: code)
                    }
                }
                try await keep(item, reader: reader, platform: nil, error: code)
            case .status(let status):
                try await keep(item, reader: reader, platform: nil, error: "status-\(status)")
            case .malformed:
                try await keep(item, reader: reader, platform: nil, error: "malformed")
            }
        }
    }

    /// One reading, unless its person switched this off while it was made. A
    /// read that failed leaves an earlier answer standing.
    private func keep(_ item: Screenshot, reader: Int, platform: String?, error: String?) async throws {
        try await app.sql.raw("""
            INSERT INTO nas_social (user_id, sha256, reader_version, rules_version, platform, error)
            SELECT u.id, \(bind: item.sha256), \(bind: reader), \(bind: SocialPost.rulesVersion),
                   \(bind: platform), \(bind: error)
            FROM users u
            WHERE u.id = \(bind: item.userID) AND \(Self.readsScreenshots)
            ON CONFLICT (user_id, sha256) DO UPDATE SET
                attempts = CASE WHEN EXCLUDED.error IS NOT NULL AND nas_social.error IS NOT NULL
                                 AND nas_social.reader_version = EXCLUDED.reader_version
                                 AND nas_social.rules_version = EXCLUDED.rules_version
                                THEN nas_social.attempts + 1 ELSE 1 END,
                platform = CASE WHEN EXCLUDED.error IS NULL THEN EXCLUDED.platform ELSE nas_social.platform END,
                reader_version = EXCLUDED.reader_version, rules_version = EXCLUDED.rules_version,
                error = EXCLUDED.error, read_at = now()
            """).run()
        if error == nil { screenshots.read += 1 } else { screenshots.failed += 1 }
    }

    /// Whose screenshots are read. `u` is the person.
    private static var readsScreenshots: SQLQueryString {
        "u.nas_screenshots AND u.nas_analysis <> 'off' AND u.curation_enabled AND u.deleted_at IS NULL"
    }

    /// A screenshot still to be read, or read again: no reading by this reader
    /// and these rules, or one that failed with tries left. The alias is the
    /// person's `nas_social`, left-joined.
    static func unreadScreenshot(reader: Int, as alias: String) -> SQLQueryString {
        let n = SQLQueryString(stringLiteral: alias)
        return """
        (\(n).sha256 IS NULL
         OR \(n).reader_version < \(bind: reader) OR \(n).rules_version < \(bind: SocialPost.rulesVersion)
         OR (\(n).error IS NOT NULL AND \(n).attempts < \(bind: maxAttempts)))
        """
    }

    /// Screenshots with no reading by this reader and these rules, or one that
    /// failed and may yet work.
    private static func owed(reader: Int) -> SQLQueryString {
        """
        FROM users u
        JOIN space_members m ON m.user_id = u.id
        JOIN spaces s ON s.id = m.space_id AND s.kind = 'personal'
        JOIN space_assets sa ON sa.space_id = s.id AND sa.deleted_at IS NULL
        JOIN assets a ON a.id = sa.asset_id
        LEFT JOIN nas_social n ON n.user_id = u.id AND n.sha256 = a.sha256
        WHERE \(readsScreenshots)
          AND a.derived_at IS NOT NULL AND \(unsafeRaw: TimelineController.visible)
          AND \(CollectionsController.subtypeFilter(.screenshot))
          AND (n.sha256 IS NULL
               OR n.reader_version < \(bind: reader) OR n.rules_version < \(bind: SocialPost.rulesVersion)
               OR (n.error IS NOT NULL AND n.attempts < \(bind: maxAttempts)
                   AND n.read_at < now() - interval '6 hours'))
        """
    }

    /// Everyone in turn, each person's newest first: what people look for is
    /// recent. In one line by date, someone with a few hundred waited behind
    /// every newer one in a library of tens of thousands, so theirs stood still
    /// for hours at a time and finished last.
    private func waitingScreenshots(reader: Int) async throws -> [Screenshot] {
        try await app.sql.raw("""
            SELECT "userID", sha256, "blobExt", "storagePath"
            FROM (
                SELECT u.id AS "userID", a.sha256, a.blob_ext AS "blobExt", a.storage_path AS "storagePath",
                       \(unsafeRaw: TimelineController.localTime) AS taken,
                       row_number() OVER (
                           PARTITION BY u.id ORDER BY \(unsafeRaw: TimelineController.localTime) DESC, a.id
                       ) AS turn
                \(Self.owed(reader: reader))
            ) waiting
            WHERE turn <= \(bind: Self.screenshotBatch)
            ORDER BY turn, taken DESC, "userID"
            LIMIT \(bind: Self.screenshotBatch)
            """).all(decoding: Screenshot.self)
    }

    /// A line every ten minutes while there's work, and one when it runs out.
    /// How many were posts isn't said.
    private func reportScreenshots(reader: Int, force: Bool) async {
        let elapsed = ContinuousClock.now - screenshots.started
        guard screenshots.read + screenshots.failed > 0, force || elapsed >= .seconds(600) else { return }
        struct Count: Decodable { let count: Int }
        let left = (try? await app.sql.raw("SELECT count(*)::int AS count \(Self.owed(reader: reader))")
            .first(decoding: Count.self)?.count).map(String.init) ?? "unknown"
        let minutes = max(1, Int(elapsed.components.seconds / 60))
        app.logger.info("screenshots: \(screenshots.read) read, \(screenshots.failed) failed in \(minutes) min; \(left) waiting")
        screenshots = Screenshots()
    }
}

/// `FrameStationServer analysis screenshots on | off | compare <person>`.
///
/// `everyone` stands for all the people the NAS analyzes.
///
///     sudo docker compose exec server ./FrameStationServer analysis screenshots on "Liam Rivera"
///     sudo docker compose exec server ./FrameStationServer analysis screenshots compare "Liam Rivera"
///     sudo docker compose exec server ./FrameStationServer analysis screenshots on everyone
struct ScreenshotsCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "action", help: "on, off or compare")
        var action: String
        @Argument(name: "person", help: "Display name, DSM account name or id, or everyone")
        var person: String
        @Flag(name: "dates", help: "With compare, when the screenshots that differ were taken, to find them in the app")
        var dates: Bool
    }

    var help: String { "Have the NAS read screenshots for the Social Media album, stop, or compare with the iPhone." }

    func run(using context: CommandContext, signature: Signature) async throws {
        let sql = context.application.sql
        let people: [AnalysisCommand.Person]
        if signature.person == "everyone" {
            people = try await sql.raw("""
                SELECT id, display_name AS name FROM users
                WHERE deleted_at IS NULL AND (nas_analysis <> 'off' OR nas_screenshots)
                ORDER BY display_name, id
                """).all(decoding: AnalysisCommand.Person.self)
        } else {
            people = [try await AnalysisCommand.find(signature.person, sql: sql)]
        }
        guard !people.isEmpty else {
            context.console.info("Nobody's library is analyzed by the NAS yet. Start one with `analysis enroll <person>`.")
            return
        }
        for person in people {
            switch signature.action {
            case "on": try await turnOn(person, context: context, sql: sql)
            case "off": try await turnOff(person, context: context, sql: sql)
            case "compare": try await compare(person, dates: signature.dates, context: context, sql: sql)
            default: throw Abort(.badRequest, reason: "Say on, off or compare.")
            }
        }
    }

    private func turnOn(_ person: AnalysisCommand.Person, context: CommandContext, sql: any SQLDatabase) async throws {
        let on = try await sql.raw("""
            UPDATE users SET nas_screenshots = true
            WHERE id = \(bind: person.id) AND nas_analysis <> 'off'
            RETURNING id
            """).first() != nil
        context.console.info(on
            ? "\(person.name): the NAS reads their screenshots for Social Media, once every photo has been analyzed."
            : "\(person.name): not analyzed by the NAS. Start with `analysis enroll`, which includes screenshots.")
    }

    private func turnOff(_ person: AnalysisCommand.Person, context: CommandContext, sql: any SQLDatabase) async throws {
        try await sql.raw("UPDATE users SET nas_screenshots = false WHERE id = \(bind: person.id)").run()
        let removed = try await sql.raw("DELETE FROM nas_social WHERE user_id = \(bind: person.id) RETURNING 1").all().count
        context.console.info("\(person.name): the NAS no longer reads their screenshots; \(removed) readings deleted. Their iPhone's stay.")
    }

    /// What the NAS made of the screenshots the iPhone read too. Counts, and
    /// dates only when asked for: never what a screenshot says.
    private func compare(
        _ person: AnalysisCommand.Person, dates: Bool, context: CommandContext, sql: any SQLDatabase
    ) async throws {
        struct Pair: Decodable {
            let phone: String?
            let nas: String?
            let taken: String
        }
        let pairs = try await sql.raw("""
            SELECT DISTINCT ON (o.sha256) o.social AS phone, n.platform AS nas,
                   to_char(\(unsafeRaw: TimelineController.localTime), 'YYYY-MM-DD HH24:MI') AS taken
            FROM media_observations o
            JOIN nas_social n ON n.user_id = o.user_id AND n.sha256 = o.sha256 AND n.error IS NULL
            JOIN assets a ON a.sha256 = o.sha256
            WHERE o.user_id = \(bind: person.id) AND o.social_version IS NOT NULL
            ORDER BY o.sha256, a.id
            """).all(decoding: Pair.self)
        let console = context.console
        guard !pairs.isEmpty else {
            console.info("\(person.name): no screenshot has been read by both their iPhone and the NAS yet.")
            return
        }
        let same = pairs.filter { $0.phone == $0.nas }
        let differ = pairs.filter { $0.phone != $0.nas }
        let posts = same.filter { $0.phone != nil }.count
        console.info("\(person.name): \(pairs.count) screenshots read by both their iPhone and the NAS.")
        console.info("  Same answer: \(same.count) (\(posts) posts, \(same.count - posts) not)")
        console.info("  Different: \(differ.count) (a post only to the iPhone \(differ.filter { $0.nas == nil }.count), "
            + "only to the NAS \(differ.filter { $0.phone == nil }.count), "
            + "another app \(differ.filter { $0.phone != nil && $0.nas != nil }.count))")
        guard dates else { return }
        for pair in differ.sorted(by: { $0.taken > $1.taken }).prefix(50) {
            console.info("  \(pair.taken)  iPhone: \(pair.phone ?? "not a post"), NAS: \(pair.nas ?? "not a post")")
        }
    }
}
