import FrameStationAPI
import Foundation
import SQLKit
import Vapor

/// `FrameStationServer analysis status | enroll <person> | remove <person>`,
/// and `analysis screenshots`, which has its own notes (`ScreenshotsCommand`).
///
/// It starts one library at a time, from here: nobody's photos are read by
/// the NAS's analyzer until they're enrolled. Their People switch is in the
/// app only from then on, so tell them first. See NAS-ANALYSIS.md §6–7. A
/// person is named by their display name, their DSM account name, or their id.
///
/// On the NAS:
///
///     sudo docker compose exec server ./FrameStationServer analysis status
struct AnalysisCommand: AsyncCommandGroup {
    var help: String { "Show NAS analysis progress, or start or stop it for one person's library." }

    var commands: [String: any AnyAsyncCommand] {
        [
            "status": Status(), "enroll": Enroll(), "remove": Remove(), "verify": Verify(),
            "time-grouping": TimeGrouping(), "people-matches": PeopleMatches(),
            "album-titles": AlbumTitlesCommand(), "screenshots": ScreenshotsCommand(),
            "self-check": SelfCheckCommand(),
        ]
    }

    struct Status: AsyncCommand {
        struct Signature: CommandSignature {}
        var help: String { "Who is analyzed, how far along, and the analyzer's models." }

        func run(using context: CommandContext, signature: Signature) async throws {
            try await AnalysisCommand.status(context: context, sql: context.application.sql)
        }
    }

    struct Enroll: AsyncCommand {
        struct Signature: CommandSignature {
            @Argument(name: "person", help: "Display name, DSM account name or id")
            var person: String
        }
        var help: String { "Start shadow-mode analysis of one person's library and the shared ones they're in." }

        func run(using context: CommandContext, signature: Signature) async throws {
            let sql = context.application.sql
            let person = try await AnalysisCommand.find(signature.person, sql: sql)
            try await sql.raw("""
                UPDATE users SET nas_analysis = 'shadow', nas_screenshots = true
                WHERE id = \(bind: person.id) AND nas_analysis = 'off'
                """).run()
            context.console.info("\(person.name): analyzed by the NAS in shadow mode. Their People page fills in as it reads.")
            context.console.info("The server starts within a minute; `analysis status` shows progress.")
        }
    }

    struct Remove: AsyncCommand {
        struct Signature: CommandSignature {
            @Argument(name: "person", help: "Display name, DSM account name or id")
            var person: String
        }
        var help: String { "Stop analyzing one person's library and delete what was stored, faces included." }

        func run(using context: CommandContext, signature: Signature) async throws {
            let sql = context.application.sql
            let person = try await AnalysisCommand.find(signature.person, sql: sql)
            try await sql.raw("""
                UPDATE users SET nas_analysis = 'off', nas_preview = false, nas_screenshots = false
                WHERE id = \(bind: person.id)
                """).run()
            struct Count: Decodable { let count: Int }
            let removed = try await sql.raw("""
                WITH gone AS (DELETE FROM nas_analysis WHERE user_id = \(bind: person.id) RETURNING 1)
                SELECT count(*)::int AS count FROM gone
                """).first(decoding: Count.self)?.count ?? 0
            try await sql.raw("DELETE FROM people WHERE user_id = \(bind: person.id)").run()
            try await sql.raw("DELETE FROM nas_social WHERE user_id = \(bind: person.id)").run()
            try await SelfCheck.forget(person.id, everything: true, on: sql)
            context.console.info("\(person.name): no longer analyzed by the NAS; \(removed) analyses deleted, faces and people included.")
        }
    }

    /// Opens every sealed face embedding of one person with this server's key.
    /// After restoring a database, or moving one, this says whether the key
    /// in secrets/ is the one the faces were sealed with. Prints counts only.
    struct Verify: AsyncCommand {
        struct Signature: CommandSignature {
            @Argument(name: "person", help: "Display name, DSM account name or id")
            var person: String
        }
        var help: String { "Check that one person's stored faces open with this server's key." }

        func run(using context: CommandContext, signature: Signature) async throws {
            let sql = context.application.sql
            let person = try await AnalysisCommand.find(signature.person, sql: sql)
            let blobRoot = Environment.get("FRAMESTATION_BLOB_ROOT") ?? "/data"
            let seal = try FaceSeal.existing(secretsDirectory: (blobRoot as NSString).appendingPathComponent("secrets"))
            struct Row: Decodable {
                let sha256: String
                let ordinal: Int
                let embedding: Data
            }
            let rows = try await sql.raw("""
                SELECT sha256, ordinal, embedding FROM nas_faces
                WHERE user_id = \(bind: person.id) AND embedding IS NOT NULL
                """).all(decoding: Row.self)
            let opened = rows.filter { row in
                (try? seal.open(row.embedding, userID: person.id, sha256: row.sha256, ordinal: row.ordinal))?
                    .count == AnalyzerClient.faceDimensions * 4
            }.count
            context.console.info("\(person.name): \(opened) of \(rows.count) faces open with this server's key.")
        }
    }

    /// Times People's grouping on this machine, on made-up faces: a first
    /// pass, when nobody is known yet, and a second, once the first pass's
    /// people are. Then the daily check of matching by age, and a pass that
    /// uses it, on as many faces of a family of twenty. Reads nothing and
    /// writes nothing.
    ///
    ///     sudo docker compose exec server ./FrameStationServer analysis time-grouping 30000
    struct TimeGrouping: AsyncCommand {
        struct Signature: CommandSignature {
            @Argument(name: "faces", help: "How many faces, such as 30000")
            var faces: Int
        }
        var help: String { "Time People's grouping on made-up faces. Reads and writes nothing." }

        func run(using context: CommandContext, signature: Signature) async throws {
            guard signature.faces > 0, signature.faces <= 500_000 else {
                throw Abort(.badRequest, reason: "Between 1 and 500,000 faces.")
            }
            var library = PeopleClusterer.standIn(faces: signature.faces)
            let first = ContinuousClock.now
            var strangers = PeopleClusterer.Strangers()
            let plan = PeopleClusterer.plan(library, looks: false, strangers: &strangers)
            let firstTook = ContinuousClock.now - first
            // The second pass starts from the people the first one found.
            Self.know(plan, in: &library)
            let second = ContinuousClock.now
            let again = PeopleClusterer.plan(library, looks: false, strangers: &strangers)
            let secondTook = ContinuousClock.now - second
            context.console.info(
                "\(signature.faces) faces: the first pass found \(plan.created.count) people in \(firstTook); "
                + "the next placed \(again.newAuto.count) more faces in \(secondTook)."
            )

            var family = PeopleClusterer.standIn(faces: signature.faces, people: 20)
            var others = PeopleClusterer.Strangers()
            Self.know(PeopleClusterer.plan(family, looks: false, strangers: &others), in: &family)
            family.named = Set(family.people)
            let third = ContinuousClock.now
            let check = PeopleClusterer.checkAges(family, looks: true)
            let checkTook = ContinuousClock.now - third
            let fourth = ContinuousClock.now
            let aged = PeopleClusterer.plan(family, looks: true, ages: true, strangers: &others)
            let agedTook = ContinuousClock.now - fourth
            context.console.info(
                "A family of \(family.people.count): checking \(check.checked) faces by age took \(checkTook), "
                + "and a pass with ages placed \(aged.newAuto.count) more in \(agedTook)."
            )
        }

        private static func know(_ plan: PeopleClusterer.Plan, in library: inout PeopleClusterer.Library) {
            library.people = plan.created.map(\.id).sorted { $0.uuidString < $1.uuidString }
            let index = Dictionary(uniqueKeysWithValues: library.people.enumerated().map { ($1, $0) })
            library.members = plan.created.flatMap { id, faces in faces.map { ($0, index[id]!) } }
        }
    }

    /// What folding unnamed people into the people someone named would do,
    /// before anything does it. For each unnamed person with a circle: where
    /// they are on the People page, the named person they look most like and
    /// how much, the runner-up, and what each would get under the proposed
    /// thresholds. Then, for scale, how alike the named people are to each
    /// other: siblings set the floor for anything done without asking.
    /// Reads only; writes and logs nothing.
    ///
    ///     sudo docker compose exec server ./FrameStationServer analysis people-matches "Liam Rivera"
    struct PeopleMatches: AsyncCommand {
        struct Signature: CommandSignature {
            @Argument(name: "person", help: "Display name, DSM account name or id")
            var person: String
        }
        var help: String { "Report which unnamed people look like someone named. Changes nothing." }

        /// Only a proposal for questions; folding uses the clusterer's own numbers.
        static let ask: Float = 0.45

        func run(using context: CommandContext, signature: Signature) async throws {
            let app = context.application
            let sql = app.sql
            let console = context.console
            let person = try await AnalysisCommand.find(signature.person, sql: sql)
            struct Space: Decodable { let id: UUID }
            guard let space = try await sql.raw("""
                SELECT s.id FROM spaces s
                JOIN space_members m ON m.space_id = s.id AND m.user_id = \(bind: person.id)
                WHERE s.kind = 'personal' LIMIT 1
                """).first(decoding: Space.self)
            else { throw Abort(.notFound, reason: "\(person.name) has no personal library.") }

            let blobRoot = Environment.get("FRAMESTATION_BLOB_ROOT") ?? "/data"
            let seal = try FaceSeal.existing(secretsDirectory: (blobRoot as NSString).appendingPathComponent("secrets"))
            let clusterer = PeopleClusterer(app: app, seal: seal)
            let (library, _) = try await clusterer.load(person.id)
            let likeness = PeopleClusterer.likenesses(library)
            let withLooks = PeopleClusterer.likenesses(library, looks: true)
            let fold = PeopleClusterer.fold
            let foldMargin = PeopleClusterer.foldMargin

            // The page as the app draws it, so each one can be found there.
            let page = try await PeopleController.summaries(
                userID: person.id, spaceID: space.id, limit: PeopleController.listLimit, on: sql
            )
            let names = Dictionary(uniqueKeysWithValues: page.compactMap { p in p.name.map { (p.id, $0) } })
            var position: [UUID: String] = [:]
            var photos: [UUID: Int] = [:]
            var counts: [PersonTier: Int] = [:]
            for p in page {
                counts[p.place, default: 0] += 1
                photos[p.id] = p.photoCount
                switch p.place {
                case .named: position[p.id] = "named"
                case .suggested: position[p.id] = "Suggested #\(counts[p.place]!)"
                case .more: position[p.id] = "More People #\(counts[p.place]!)"
                }
            }
            func pct(_ s: Float) -> String { String(format: "%.2f", s) }
            func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }

            console.info("\(person.name): \(library.faces.count) faces, \(names.count) named, "
                + "\(counts[.suggested] ?? 0) suggested, \(counts[.more] ?? 0) under More People.")
            console.info("Proposed: fold in at \(pct(fold))+ and \(pct(foldMargin)) clear of the runner-up; ask at \(pct(Self.ask))+.")
            console.info("")
            console.info(pad("Where", 18) + pad("Photos", 8) + pad("Looks most like", 26) + pad("Runner-up", 26) + pad("Would", 10)
                + pad("With looks", 26) + "Would with looks")
            var tally: [String: Int] = [:]
            var tallyLooks: [String: Int] = [:]
            for p in page where p.place != .named {
                // Never someone they're in a photo with, or someone the owner
                // already said a face of theirs isn't.
                let list = (likeness[p.id] ?? []).filter { !$0.together && $0.rejected == 0 }
                var would = "-"
                var best: PeopleClusterer.Likeness?
                var second: PeopleClusterer.Likeness?
                if let first = list.first {
                    best = first
                    second = list.dropFirst().first
                    let margin = first.similarity - (second?.similarity ?? -1)
                    would = first.similarity >= fold && margin >= foldMargin ? "fold in"
                        : first.similarity >= Self.ask ? "ask" : "-"
                }
                tally[would, default: 0] += 1

                // With looks, as the real fold decides: the closest of
                // everyone named, the runner-up among all of them, and then
                // whether the closest is allowed.
                let all = withLooks[p.id] ?? []
                let closest = all.first
                var wouldLooks = "-"
                if let closest {
                    let margin = closest.similarity - (all.dropFirst().first?.similarity ?? -1)
                    // The averages have to point to the same person.
                    let allowed = !closest.together && closest.rejected == 0
                        && !library.hidden.contains(p.id) && !library.hidden.contains(closest.person)
                        && likeness[p.id]?.first?.person == closest.person
                    if allowed, closest.similarity >= fold, margin >= foldMargin {
                        wouldLooks = "fold in"
                    } else if let ask = all.first(where: { !$0.together && $0.rejected == 0 }), ask.similarity >= Self.ask {
                        wouldLooks = "ask"
                    }
                }
                tallyLooks[wouldLooks, default: 0] += 1
                guard would != "-" || wouldLooks != "-" else { continue }
                console.info(pad(position[p.id] ?? "?", 18) + pad("\(p.photoCount)", 8)
                    + pad(best.map { "\(names[$0.person] ?? "?") \(pct($0.similarity))" } ?? "", 26)
                    + pad(second.map { "\(names[$0.person] ?? "?") \(pct($0.similarity))" } ?? "", 26)
                    + pad(would, 10)
                    + pad(closest.map { "\(names[$0.person] ?? "?") \(pct($0.similarity))" } ?? "", 26) + wouldLooks)
            }
            console.info("")
            console.info("Would fold in \(tally["fold in"] ?? 0), ask about \(tally["ask"] ?? 0), leave \(tally["-"] ?? 0).")
            console.info("With looks: would fold in \(tallyLooks["fold in"] ?? 0), ask about \(tallyLooks["ask"] ?? 0), leave \(tallyLooks["-"] ?? 0).")

            // The real pass, both ways. Pure, so nothing is written.
            console.info("")
            console.info("One pass over this library as it stands (only the first pass; later passes may fold more):")
            func ms(_ d: Duration) -> Int { Int(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15) }
            let startedPlain = ContinuousClock.now
            let plain = PeopleClusterer.plan(library, looks: false)
            let plainMS = ms(ContinuousClock.now - startedPlain)
            let startedLooks = ContinuousClock.now
            let planLooks = PeopleClusterer.plan(library, looks: true)
            let looksMS = ms(ContinuousClock.now - startedLooks)
            let toNamed = planLooks.newAuto.filter { library.named.contains($0.person) }.count
            console.info("  Looks off: \(plain.newAuto.count) faces placed, \(plain.created.count) new people, "
                + "\(plain.merges.count) merged, \(plain.folds.count) folded, \(plain.suggestions.count) questions, \(plainMS) ms")
            console.info("  Looks on:  \(planLooks.newAuto.count) faces placed (\(toNamed) to named people), \(planLooks.created.count) new people, "
                + "\(planLooks.merges.count) merged, \(planLooks.folds.count) folded, \(planLooks.suggestions.count) questions, \(looksMS) ms")

            if !planLooks.folds.isEmpty {
                console.info("")
                console.info("Folds with looks on:")
                console.info("  " + pad("Where", 18) + pad("Photos", 8) + pad("Into", 24) + "Likeness")
                for f in planLooks.folds {
                    console.info("  " + pad(position[f.from] ?? "new group", 18) + pad(photos[f.from].map(String.init) ?? "-", 8)
                        + pad(names[f.into] ?? "?", 24) + pct(f.similarity))
                }
            }

            let lookCounts = planLooks.looks.filter { $0.value.looks >= 2 && names[$0.key] != nil }
                .sorted { (names[$0.key] ?? "") < (names[$1.key] ?? "") }
            if !lookCounts.isEmpty {
                console.info("")
                console.info("Named people with more than one look:")
                for (id, count) in lookCounts {
                    console.info("  \(names[id] ?? "?"): \(count.looks) looks, \(count.setAside) set aside")
                }
            }

            console.info("")
            console.info("Named people and the other named person they look most like (siblings set the floor):")
            for p in page where p.place == .named {
                guard let best = likeness[p.id]?.first else { continue }
                console.info("  " + pad(p.name ?? "?", 24) + "\(names[best.person] ?? "?") \(pct(best.similarity))"
                    + (best.together ? " (in photos together)" : ""))
            }
        }
    }

    struct Person: Decodable {
        let id: UUID
        let name: String
    }

    static func find(_ who: String, sql: any SQLDatabase) async throws -> Person {
        guard !who.isEmpty else {
            throw Abort(.badRequest, reason: "Name the person: display name, DSM account name or id.")
        }
        let matches = try await sql.raw("""
            SELECT id, display_name AS name FROM users
            WHERE deleted_at IS NULL
              AND (id::text = \(bind: who.lowercased())
                   OR display_name = \(bind: who)
                   OR dsm_username = \(bind: who))
            """).all(decoding: Person.self)
        guard matches.count == 1, let person = matches.first else {
            throw Abort(.badRequest, reason: matches.isEmpty
                ? "No one is called '\(who)'."
                : "More than one person matches '\(who)'; use their id.")
        }
        return person
    }

    fileprivate static func status(context: CommandContext, sql: any SQLDatabase) async throws {
        let console = context.console
        if let socket = Environment.get("FRAMESTATION_ANALYZER_SOCKET"), !socket.isEmpty {
            let client = AnalyzerClient(socketPath: socket, http: context.application.http.client.shared)
            do {
                let health = try await client.health()
                console.info("Analyzer: ready, version \(health.analyzer), protocol \(health.protocol), \(health.threads) threads")
                console.info("  \(health.modelSummary)")
            } catch {
                console.warning("Analyzer: not answering at its socket (\(error))")
            }
        } else {
            console.warning("Analyzer: FRAMESTATION_ANALYZER_SOCKET is not set, so the server doesn't analyze")
        }

        struct Row: Decodable {
            let name: String
            let state: String
            let curation: Bool
            let done: Int
            let skipped: Int
            let failed: Int
            let faces: Int
            let library: Int
            /// "decode 2, unsupported 1": the codes behind skips and failures.
            let reasons: String
            /// Of their own library, for the Social Media album. Whether the
            /// NAS reads them at all is `readsScreenshots`.
            let readsScreenshots: Bool
            let screenshots: Int
            let screenshotsRead: Int
            let screenshotsFailed: Int
        }
        let rows = try await sql.raw("""
            SELECT u.display_name AS name, u.nas_analysis AS state, u.curation_enabled AS curation,
                   (SELECT count(*)::int FROM nas_analysis n WHERE n.user_id = u.id AND n.status = 'done') AS done,
                   (SELECT count(*)::int FROM nas_analysis n WHERE n.user_id = u.id AND n.status = 'skipped') AS skipped,
                   (SELECT count(*)::int FROM nas_analysis n WHERE n.user_id = u.id AND n.status = 'failed') AS failed,
                   (SELECT count(*)::int FROM nas_faces f WHERE f.user_id = u.id) AS faces,
                   -- Every library they're in, as the worker reads them, each
                   -- file once however many of those hold it.
                   (SELECT count(DISTINCT a.sha256)::int
                    FROM space_members m
                    JOIN spaces s ON s.id = m.space_id AND s.kind IN ('personal', 'shared', 'album')
                    JOIN space_assets sa ON sa.space_id = s.id AND sa.deleted_at IS NULL
                    JOIN assets a ON a.id = sa.asset_id
                    WHERE m.user_id = u.id AND a.derived_at IS NOT NULL
                      AND \(unsafeRaw: TimelineController.visible)) AS library,
                   COALESCE((SELECT string_agg(e.error || ' ' || e.n, ', ' ORDER BY e.n DESC, e.error)
                             FROM (SELECT error, count(*) AS n FROM nas_analysis n
                                   WHERE n.user_id = u.id AND n.status <> 'done' AND n.error IS NOT NULL
                                   GROUP BY error) e), '') AS reasons,
                   u.nas_screenshots AS "readsScreenshots",
                   (SELECT count(DISTINCT a.sha256)::int
                    FROM space_members m
                    JOIN spaces s ON s.id = m.space_id AND s.kind = 'personal'
                    JOIN space_assets sa ON sa.space_id = s.id AND sa.deleted_at IS NULL
                    JOIN assets a ON a.id = sa.asset_id
                    WHERE m.user_id = u.id AND a.derived_at IS NOT NULL
                      AND \(unsafeRaw: TimelineController.visible)
                      AND \(CollectionsController.subtypeFilter(.screenshot))) AS screenshots,
                   (SELECT count(*)::int FROM nas_social n WHERE n.user_id = u.id AND n.error IS NULL) AS "screenshotsRead",
                   (SELECT count(*)::int FROM nas_social n WHERE n.user_id = u.id AND n.error IS NOT NULL) AS "screenshotsFailed"
            FROM users u
            WHERE u.deleted_at IS NULL
              AND (u.nas_analysis <> 'off' OR EXISTS (SELECT 1 FROM nas_analysis n WHERE n.user_id = u.id))
            ORDER BY u.display_name
            """).all(decoding: Row.self)

        // What the scenes mean: how much is scored, and how many labels are
        // calibrated against what the phones found. Counts only.
        struct Scoring: Decodable { let scored: Int; let calibrated: Int; let overlap: Int?; let previewing: Int }
        if let scoring = try await sql.raw("""
            SELECT (SELECT count(*)::int FROM nas_observations) AS scored,
                   (SELECT count(*)::int FROM nas_calibration) AS calibrated,
                   (SELECT max(overlap)::int FROM nas_calibration) AS overlap,
                   (SELECT count(*)::int FROM users WHERE nas_preview AND deleted_at IS NULL) AS previewing
            """).first(decoding: Scoring.self) {
            let against = scoring.overlap.map { " against \($0) photos a phone also analyzed" } ?? ", none yet (it needs 300 photos a phone also analyzed)"
            console.info("Scenes: \(scoring.scored) files scored; \(scoring.calibrated) labels calibrated\(against); \(scoring.previewing) previewing")
        }

        console.info("")
        if rows.isEmpty {
            console.info("Nobody's library is analyzed by the NAS. Start one with `analysis enroll <person>`.")
            return
        }
        for row in rows {
            let state = row.curation ? row.state : "\(row.state), curation off so paused"
            let handled = row.done + row.skipped
            let percent = row.library > 0 ? Int((Double(handled) / Double(row.library) * 100).rounded(.down)) : 0
            console.info("\(row.name) (\(state)): \(handled) of \(row.library) files (\(percent)%), \(row.skipped) skipped, \(row.failed) failed, \(row.faces) faces")
            if !row.reasons.isEmpty {
                console.info("  why: \(row.reasons)")
            }
            console.info(row.readsScreenshots
                ? "  screenshots: \(row.screenshotsRead) of \(row.screenshots) read, \(row.screenshotsFailed) failed"
                : "  screenshots: not read by the NAS (\(row.screenshots) in their library)")
        }
    }
}
