import Foundation
import FrameStationAPI
import SQLKit
import Vapor

/// Feeds the analyzer container one file at a time and stores its answers.
/// See NAS-ANALYSIS.md, and CURATED-ALBUMS.md §12 for why it reads more than
/// a person's own library.
///
/// The server is the only writer. For each person enrolled
/// (`users.nas_analysis`) who has curation on, the worker picks files from
/// every library they belong to: their own, the shared libraries they're in
/// (Family Shared) and the shared albums they're in. So a family vacation's
/// photos are read for everyone who can see them, not only for whoever took
/// them. New arrivals first, then the person's own library before the shared
/// ones, newest to oldest. A file waits until its thumbnails are made, which
/// is also what keeps this behind the derivation queue. The analyzer runs one
/// request at a time, at the lowest CPU priority, in a container of its own,
/// so this loop never needs to pace itself: the app's requests always come
/// first. When no photo or video is waiting, it reads screenshots for the
/// Social Media album (`ScreenshotReading.swift`).
///
/// Results stay per person, but a file is read once for the household. When
/// someone else already has it analyzed by this analyzer and these models,
/// their answer is copied rather than asked for again (`copy`): the scene as
/// it is, and each face template opened in memory and sealed afresh for the
/// new person. Only where that copy lacks templates the person needs, because
/// the other person has People off, is the file read again.
///
/// When the analyzer is missing, stopped or crashing, the server is
/// unaffected. This logs once, backs off, and carries on when it's back.
///
/// Logs carry counts, timings and a hash prefix, never a path or anything
/// about what a file shows.
actor AnalysisWorker {
    static let batchSize = 50
    /// A file that fails is tried this many times, six hours apart.
    static let maxAttempts = 3

    // Not private, like a few below: `ScreenshotReading.swift` uses them too.
    let app: Application
    let client: AnalyzerClient
    private let seal: FaceSeal
    /// Turns each file's scene into labels and tags as soon as it's stored.
    private let scorer: NASScorer?
    private let startDelay: Duration
    private let idle: Duration
    private var task: Task<Void, Never>?

    /// What the analyzer last said it was, for telling a current reading from
    /// one that's due again. Nil until it has answered since the server started.
    struct Versions {
        let analyzer: Int
        /// Nil from an analyzer that can't read a screenshot's text.
        let reader: Int?
    }
    private(set) var versions: Versions?

    /// What was last said in the log about the analyzer, so a state is
    /// announced once rather than on every retry.
    private var announced: String?
    private var window = Window()
    /// Files in a row the analyzer couldn't find or read. One is that file;
    /// ten in a row is a mount, and analysis pauses rather than marking the
    /// whole library failed.
    var missesInARow = 0
    static let missesBeforePausing = 10
    /// What the analyzer says when it can't get at a file, whatever's in it.
    static let mountCodes: Set<String> = ["outside-roots", "unreadable", "not-found"]
    /// The file the analyzer last went quiet on, and how many times in a row.
    private var strikes: (key: String, count: Int)?
    static let crashesBeforeSettingAside = 3

    private struct Window {
        var analyzed = 0
        /// Taken from another person's analysis of the same file.
        var copied = 0
        var skipped = 0
        var failed = 0
        var started = ContinuousClock.now
    }

    var screenshots = Screenshots()

    struct Screenshots {
        var read = 0
        var failed = 0
        var started = ContinuousClock.now
    }

    /// `startDelay` lets a booting server settle first; `idle` is how often
    /// it looks again when there's nothing to do. The smoke tests shorten both.
    init(
        app: Application, client: AnalyzerClient, seal: FaceSeal, scorer: NASScorer? = nil,
        startDelay: Duration = .seconds(30), idle: Duration = .seconds(30)
    ) {
        self.app = app
        self.client = client
        self.seal = seal
        self.scorer = scorer
        self.startDelay = startDelay
        self.idle = idle
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    // MARK: - The loop

    /// The analyzer can't read file after file where the server keeps them.
    /// A mount is wrong, not the files, so nothing more is recorded.
    struct Paused: Error {
        let code: String
    }

    private func run() async {
        try? await Task.sleep(for: startDelay)
        var backoff: Duration = .seconds(10)
        while !Task.isCancelled {
            do {
                let health = try await client.health()
                guard health.status == "ok", health.protocol == AnalyzerClient.protocolVersion else {
                    announce("analysis: the analyzer speaks protocol \(health.protocol), this server \(AnalyzerClient.protocolVersion); waiting for matching versions")
                    try? await Task.sleep(for: .seconds(600))
                    continue
                }
                versions = Versions(analyzer: health.analyzer, reader: health.reader?.version)
                announce("analysis: analyzer ready, version \(health.analyzer), \(health.threads) threads, \(health.modelSummary)")
                backoff = .seconds(10)

                let batch = try await candidates(version: health.analyzer)
                if batch.isEmpty {
                    await report(version: health.analyzer, force: true)
                    // Every photo is done, so screenshots get a turn. A few,
                    // then a look for new photos.
                    if try await readScreenshots(health: health) { continue }
                    try? await Task.sleep(for: idle)
                    continue
                }
                for item in batch {
                    if Task.isCancelled { return }
                    try await process(item, health: health)
                }
                await report(version: health.analyzer, force: false)
            } catch is CancellationError {
                return
            } catch let paused as Paused {
                announce("analysis paused: the analyzer can't read the files where the server keeps them (\(paused.code)). Check its read-only mounts in docker-compose.yml.")
                try? await Task.sleep(for: .seconds(600))
            } catch AnalyzerClient.Failure.unreachable(let why) {
                announce("analysis: the analyzer isn't answering (\(why)); trying again with backoff")
                try? await Task.sleep(for: backoff)
                backoff = min(backoff * 2, .seconds(300))
            } catch {
                app.logger.error("analysis: \(String(reflecting: error))")
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func announce(_ line: String) {
        guard line != announced else { return }
        announced = line
        app.logger.notice("\(line)")
    }

    // MARK: - One file

    private struct Candidate: Decodable {
        let userID: UUID
        let sha256: String
        let mediaType: String
        let blobExt: String
        let storagePath: String?
        /// People on: faces are kept with their templates. Off, only where
        /// they are. See `CurationController.setPeople`.
        let peopleEnabled: Bool
    }

    private func process(_ item: Candidate, health: AnalyzerClient.Health) async throws {
        // Someone else's answer for these bytes first: no file to open, and
        // the analyzer is spared a read it has already made.
        if try await copy(item, health: health) { return }

        let kind = MediaType(rawValue: item.mediaType) ?? .photo
        guard let path = storedFile(sha256: item.sha256, blobExt: item.blobExt, storagePath: item.storagePath) else {
            try await record(item, status: "failed", code: "missing-file", health: health)
            return
        }

        let key = "\(item.userID)|\(item.sha256)"
        do {
            let analysis: AnalyzerClient.Analysis
            do {
                analysis = try await client.analyze(path: path, kind: kind, faces: true)
            } catch AnalyzerClient.Failure.unreachable(let why) {
                // The analyzer answered its health check as this batch began,
                // so going quiet on this file may mean the file took it down:
                // a decoder crash, or more memory than its cap. Asked for again
                // after every restart, such a file would come first forever.
                // Three times in a row and it's set aside.
                let count = (strikes?.key == key ? strikes?.count ?? 0 : 0) + 1
                strikes = (key, count)
                guard count >= Self.crashesBeforeSettingAside else {
                    throw AnalyzerClient.Failure.unreachable(why)
                }
                strikes = nil
                app.logger.notice("analysis: set aside \(item.sha256.prefix(8)), which the analyzer stopped on \(count) times in a row")
                try await record(item, status: "failed", code: "analyzer-stopped", health: health)
                return
            }
            if strikes?.key == key { strikes = nil }
            // A long analysis can outlast the server: once it's shutting down,
            // the database is no longer there to write to.
            try Task.checkCancellation()
            do {
                try await save(item, analysis)
            } catch {
                // Recorded, so one file the database won't take can't hold up
                // every file after it.
                app.logger.error("analysis: couldn't store \(item.sha256.prefix(8)): \(String(reflecting: error))")
                try await record(item, status: "failed", code: "store", health: health)
                return
            }
            missesInARow = 0
            window.analyzed += 1
            await scorer?.score(userID: item.userID, sha256: item.sha256)
            app.logger.debug("analysis: \(item.sha256.prefix(8)) \(kind.rawValue), \(analysis.frames) frame(s), \(analysis.durationMS) ms")
        } catch AnalyzerClient.Failure.rejected(let code) {
            switch code {
            case _ where Self.mountCodes.contains(code):
                missesInARow += 1
                if missesInARow >= Self.missesBeforePausing {
                    missesInARow = 0
                    throw Paused(code: code)
                }
                try await record(item, status: "failed", code: code, health: health)
            case "unsupported", "too-large", "not-a-file":
                try await record(item, status: "skipped", code: code, health: health)
            default:
                try await record(item, status: "failed", code: code, health: health)
            }
        } catch AnalyzerClient.Failure.status(let status) {
            try await record(item, status: "failed", code: "status-\(status)", health: health)
        } catch AnalyzerClient.Failure.malformed {
            try await record(item, status: "failed", code: "malformed", health: health)
        }
    }

    /// Where a file is on disk: the library copy when there is one, the blob
    /// otherwise, as every other reader does. See ARCHITECTURE.md §3a. Nil
    /// when neither is there.
    func storedFile(sha256: String, blobExt: String, storagePath: String?) -> String? {
        if let storagePath, FileManager.default.fileExists(atPath: storagePath) { return storagePath }
        let blob = app.blobStore.blobPath(sha256: sha256, fileExtension: blobExt).path
        return FileManager.default.fileExists(atPath: blob) ? blob : nil
    }

    private func save(_ item: Candidate, _ analysis: AnalyzerClient.Analysis) async throws {
        // Sealed before the transaction, so nothing slow happens inside it.
        // With People off, no template is kept: only where each face is.
        var faces: [StoredFace] = []
        for (ordinal, face) in analysis.faces.enumerated() {
            let sealed = item.peopleEnabled
                ? try seal.seal(face.embedding, userID: item.userID, sha256: item.sha256, ordinal: ordinal)
                : nil
            faces.append(StoredFace(
                ordinal: ordinal, frame: face.frame, frameMS: face.frameMS, box: face.box,
                landmarks: face.landmarks, score: face.score, size: face.size,
                sharpness: face.sharpness, sealed: sealed
            ))
        }
        try await store(item, StoredAnalysis(
            analyzer: analysis.analyzer, models: analysis.models, frames: analysis.frames,
            scene: analysis.scene, durationMS: analysis.durationMS
        ), faces: faces)
    }

    /// What `store` writes for one file, whether the analyzer just answered
    /// or another person's answer is being copied.
    private struct StoredAnalysis {
        let analyzer: Int
        let models: String
        let frames: Int
        let scene: Data?
        let durationMS: Int?
    }

    /// One face as `store` writes it: its template already sealed for the
    /// person it's stored for, or nil with their People off.
    private struct StoredFace {
        let ordinal: Int
        let frame: Int
        let frameMS: Int?
        let box: [Float]
        let landmarks: [Float]
        let score: Float
        let size: Int
        let sharpness: Float
        let sealed: Data?
    }

    /// One file's analysis and faces for one person, in place of whatever
    /// was stored for them before, in one transaction.
    private func store(_ item: Candidate, _ analysis: StoredAnalysis, faces: [StoredFace]) async throws {
        let userID = item.userID, sha256 = item.sha256
        try await app.withPinnedConnection { sql in
            try await sql.raw("BEGIN").run()
            do {
                try await sql.raw("""
                    INSERT INTO nas_analysis
                        (user_id, sha256, analyzer_version, models, status, error, attempts,
                         frames, scene, face_count, duration_ms, analyzed_at)
                    VALUES (\(bind: userID), \(bind: sha256), \(bind: analysis.analyzer),
                            \(bind: analysis.models), 'done', NULL, 1,
                            \(bind: analysis.frames), \(bind: analysis.scene),
                            \(bind: faces.count), \(bind: analysis.durationMS), now())
                    ON CONFLICT (user_id, sha256) DO UPDATE SET
                        analyzer_version = EXCLUDED.analyzer_version, models = EXCLUDED.models,
                        status = 'done', error = NULL, attempts = 1, frames = EXCLUDED.frames,
                        scene = EXCLUDED.scene, face_count = EXCLUDED.face_count,
                        duration_ms = EXCLUDED.duration_ms, analyzed_at = now()
                    """).run()
                try await sql.raw("""
                    DELETE FROM nas_faces WHERE user_id = \(bind: userID) AND sha256 = \(bind: sha256)
                    """).run()
                for face in faces {
                    try await sql.raw("""
                        INSERT INTO nas_faces
                            (user_id, sha256, ordinal, frame, frame_ms, box, landmarks,
                             score, size_px, sharpness, embedding)
                        VALUES (\(bind: userID), \(bind: sha256), \(bind: face.ordinal),
                                \(bind: face.frame), \(bind: face.frameMS),
                                \(bind: Self.realArray(face.box))::real[],
                                \(bind: Self.realArray(face.landmarks))::real[],
                                \(bind: face.score), \(bind: face.size),
                                \(bind: face.sharpness), \(bind: face.sealed))
                        """).run()
                }
                try await sql.raw("COMMIT").run()
            } catch {
                try? await sql.raw("ROLLBACK").run()
                throw error
            }
        }
    }

    // MARK: - Once per file

    /// Another person's analysis of the same bytes, by this analyzer version
    /// and these models, copied in place of asking the analyzer again.
    /// Returns whether it was: false sends the file to the analyzer.
    ///
    /// The analyzer is deterministic: the same bytes give the same answer
    /// bit for bit, run after run and at any thread count (NAS-ANALYSIS.md
    /// §2). So a copy is the very answer this person's own read would get,
    /// and a family vacation in Family Shared is read once rather than once
    /// for each of the four people who can see it. Analyses stay per person
    /// all the same (`nas_analysis` is keyed by person and file), so each
    /// person's "Delete AI data", People switch and retention act on their
    /// own copy alone.
    ///
    /// Face templates are biometric data (NAS-ANALYSIS.md §6). Each is opened
    /// with the other person's binding and sealed with this person's, in
    /// memory, and never logged. With this person's People off, nothing is
    /// opened and none is kept, exactly as `save` does. With it on, only an
    /// analysis whose every face kept its template will do: one made under
    /// People off has none to give, and then the file is read again. So is
    /// any copy that doesn't add up or won't open, rather than storing less
    /// than a read would.
    private func copy(_ item: Candidate, health: AnalyzerClient.Health) async throws -> Bool {
        struct Donor: Decodable {
            let userID: UUID
            let frames: Int
            let scene: Data?
            let faceCount: Int
            let durationMS: Int?
        }
        // Through `users`, a handful of rows, so each person's row is found
        // by its primary key: `nas_analysis` has no index on the hash alone.
        // The oldest of those that will do, for a fixed choice.
        let models = String(health.modelSummary.prefix(400))
        guard let donor = try await app.sql.raw("""
            SELECT n.user_id AS "userID", n.frames::int AS frames, n.scene,
                   n.face_count::int AS "faceCount", n.duration_ms AS "durationMS"
            FROM users u
            JOIN nas_analysis n ON n.user_id = u.id AND n.sha256 = \(bind: item.sha256)
            WHERE u.id <> \(bind: item.userID)
              AND n.status = 'done'
              AND n.analyzer_version = \(bind: health.analyzer)
              AND n.models = \(bind: models)
              AND (\(bind: !item.peopleEnabled)
                   OR NOT EXISTS (SELECT 1 FROM nas_faces f
                                  WHERE f.user_id = n.user_id AND f.sha256 = n.sha256
                                    AND f.embedding IS NULL))
            ORDER BY n.analyzed_at, n.user_id
            LIMIT 1
            """).first(decoding: Donor.self)
        else { return false }

        struct Row: Decodable {
            let ordinal: Int
            let frame: Int
            let frameMS: Int?
            let box: [Float]
            let landmarks: [Float]
            let score: Float
            let size: Int
            let sharpness: Float
            let embedding: Data?
        }
        let rows = try await app.sql.raw("""
            SELECT ordinal::int AS ordinal, frame::int AS frame, frame_ms AS "frameMS", box, landmarks,
                   score, size_px::int AS size, sharpness, embedding
            FROM nas_faces
            WHERE user_id = \(bind: donor.userID) AND sha256 = \(bind: item.sha256)
            ORDER BY ordinal
            """).all(decoding: Row.self)
        // Every face the row counts, in order. Anything else is an analysis
        // that changed while this read it: the analyzer's own answer is safer.
        guard rows.count == donor.faceCount,
              rows.enumerated().allSatisfy({ $0.offset == $0.element.ordinal })
        else { return false }

        var faces: [StoredFace] = []
        faces.reserveCapacity(rows.count)
        for row in rows {
            var sealed: Data?
            if item.peopleEnabled {
                guard let theirs = row.embedding,
                      let template = try? seal.open(
                          theirs, userID: donor.userID, sha256: item.sha256, ordinal: row.ordinal),
                      template.count == AnalyzerClient.faceDimensions * 4
                else { return false }
                guard let mine = try? seal.seal(
                    template, userID: item.userID, sha256: item.sha256, ordinal: row.ordinal)
                else { return false }
                sealed = mine
            }
            faces.append(StoredFace(
                ordinal: row.ordinal, frame: row.frame, frameMS: row.frameMS, box: row.box,
                landmarks: row.landmarks, score: row.score, size: row.size,
                sharpness: row.sharpness, sealed: sealed
            ))
        }
        try Task.checkCancellation()
        do {
            try await store(item, StoredAnalysis(
                analyzer: health.analyzer, models: models, frames: donor.frames,
                scene: donor.scene, durationMS: donor.durationMS
            ), faces: faces)
        } catch {
            // The analyzer can still give this person their own answer.
            app.logger.error("analysis: couldn't copy \(item.sha256.prefix(8)): \(String(reflecting: error))")
            return false
        }
        window.copied += 1
        await scorer?.score(userID: item.userID, sha256: item.sha256)
        app.logger.debug("analysis: \(item.sha256.prefix(8)) copied, \(faces.count) face(s)")
        return true
    }

    /// A file the analyzer declined or couldn't finish. Whatever an earlier
    /// analysis stored for it goes, faces included.
    private func record(
        _ item: Candidate, status: String, code: String, health: AnalyzerClient.Health
    ) async throws {
        let userID = item.userID, sha256 = item.sha256
        try await app.withPinnedConnection { sql in
            try await sql.raw("BEGIN").run()
            do {
                try await sql.raw("""
                    INSERT INTO nas_analysis
                        (user_id, sha256, analyzer_version, models, status, error, attempts,
                         frames, scene, face_count, analyzed_at)
                    VALUES (\(bind: userID), \(bind: sha256), \(bind: health.analyzer),
                            \(bind: health.modelSummary), \(bind: status), \(bind: code), 1,
                            0, NULL, 0, now())
                    ON CONFLICT (user_id, sha256) DO UPDATE SET
                        attempts = CASE WHEN nas_analysis.status = 'failed'
                                         AND nas_analysis.analyzer_version = EXCLUDED.analyzer_version
                                        THEN nas_analysis.attempts + 1 ELSE 1 END,
                        analyzer_version = EXCLUDED.analyzer_version, models = EXCLUDED.models,
                        status = EXCLUDED.status, error = EXCLUDED.error, frames = 0, scene = NULL,
                        face_count = 0, duration_ms = NULL, analyzed_at = now()
                    """).run()
                try await sql.raw("""
                    DELETE FROM nas_faces WHERE user_id = \(bind: userID) AND sha256 = \(bind: sha256)
                    """).run()
                try await sql.raw("COMMIT").run()
            } catch {
                try? await sql.raw("ROLLBACK").run()
                throw error
            }
        }
        if status == "failed" { window.failed += 1 } else { window.skipped += 1 }
    }

    /// `{0.1,0.2,…}`, for a `real[]` column. Float's description round-trips.
    static func realArray(_ values: [Float]) -> String {
        "{" + values.map { "\($0)" }.joined(separator: ",") + "}"
    }

    // MARK: - What's owed

    /// What's owed, one row per person and file: a file in several of a
    /// person's libraries (their own copy and Family Shared's, say) is one
    /// analysis for them. Membership is read afresh every batch, so a library
    /// someone left adds nothing more.
    ///
    /// The inner query keeps, for each person and file, the copy in their own
    /// library when there is one; the outer one puts the batch in order. Both
    /// sort only what's owed, which is nothing for a library already read: the
    /// joins are the same index lookups as ever (members by person, placements
    /// by library, each person's analysis by its key).
    private func candidates(version: Int) async throws -> [Candidate] {
        try await app.sql.raw("""
            SELECT c."userID", c.sha256, c."mediaType", c."blobExt", c."storagePath", c."peopleEnabled"
            FROM (
                SELECT DISTINCT ON (m.user_id, a.sha256)
                       m.user_id AS "userID", a.sha256, a.media_type AS "mediaType",
                       a.blob_ext AS "blobExt", a.storage_path AS "storagePath",
                       u.people_enabled AS "peopleEnabled",
                       (n.sha256 IS NULL) AS unseen,
                       (a.created_at > now() - interval '2 days') AS recent,
                       (s.kind = 'personal') AS own,
                       COALESCE(a.local_captured_at, a.created_at AT TIME ZONE 'UTC') AS taken
                FROM users u
                JOIN space_members m ON m.user_id = u.id
                JOIN spaces s ON s.id = m.space_id AND s.kind IN ('personal', 'shared', 'album')
                JOIN space_assets sa ON sa.space_id = s.id AND sa.deleted_at IS NULL
                JOIN assets a ON a.id = sa.asset_id
                LEFT JOIN nas_analysis n ON n.user_id = u.id AND n.sha256 = a.sha256
                WHERE u.nas_analysis <> 'off'
                  AND u.curation_enabled
                  AND u.deleted_at IS NULL
                  AND a.derived_at IS NOT NULL
                  AND \(unsafeRaw: TimelineController.visible)
                  AND (n.sha256 IS NULL
                       OR n.analyzer_version < \(bind: version)
                       OR (n.status = 'failed' AND n.attempts < \(bind: Self.maxAttempts)
                           AND n.analyzed_at < now() - interval '6 hours'))
                ORDER BY m.user_id, a.sha256, (s.kind = 'personal') DESC,
                         (a.created_at > now() - interval '2 days') DESC, a.id
            ) c
            -- Never seen before first, then what arrived in the last two days,
            -- then the person's own library before the family's, each from
            -- newest to oldest: what people are looking at this week is ready
            -- first, and their own photos before the rest.
            --
            -- Everyone's row for one file sorts together, so the copies follow
            -- straight after the one read (`copy`). People on first among
            -- them: an analysis made with People off has no templates to give
            -- someone with it on, who would have the file read again.
            ORDER BY c.unseen DESC, c.recent DESC, c.own DESC, c.taken DESC NULLS LAST,
                     c.sha256, c."peopleEnabled" DESC, c."userID"
            LIMIT \(bind: Self.batchSize)
            """).all(decoding: Candidate.self)
    }

    private func waiting(version: Int) async throws -> Int {
        struct Count: Decodable { let count: Int }
        return try await app.sql.raw("""
            SELECT count(DISTINCT (m.user_id, a.sha256))::int AS count
            FROM users u
            JOIN space_members m ON m.user_id = u.id
            JOIN spaces s ON s.id = m.space_id AND s.kind IN ('personal', 'shared', 'album')
            JOIN space_assets sa ON sa.space_id = s.id AND sa.deleted_at IS NULL
            JOIN assets a ON a.id = sa.asset_id
            LEFT JOIN nas_analysis n ON n.user_id = u.id AND n.sha256 = a.sha256
            WHERE u.nas_analysis <> 'off'
              AND u.curation_enabled
              AND u.deleted_at IS NULL
              AND a.derived_at IS NOT NULL
              AND \(unsafeRaw: TimelineController.visible)
              AND \(Self.unread(version: version))
            """).first(decoding: Count.self)?.count ?? 0
    }

    /// A file still to be read, or read again: never looked at, looked at by an
    /// older analyzer (or before People was turned back on), or failed with
    /// tries left. `n` is the person's `nas_analysis`, left-joined.
    static func unread(version: Int) -> SQLQueryString {
        """
        (n.sha256 IS NULL
         OR n.analyzer_version < \(bind: version)
         OR (n.status = 'failed' AND n.attempts < \(bind: maxAttempts)))
        """
    }

    /// A line every ten minutes while there's work, and one when it runs out.
    private func report(version: Int, force: Bool) async {
        let total = window.analyzed + window.copied + window.skipped + window.failed
        let elapsed = ContinuousClock.now - window.started
        guard total > 0, force || elapsed >= .seconds(600) else { return }
        let left = (try? await waiting(version: version)).map(String.init) ?? "unknown"
        let minutes = max(1, Int(elapsed.components.seconds / 60))
        app.logger.info("analysis: \(window.analyzed) analyzed, \(window.copied) copied, \(window.skipped) skipped, \(window.failed) failed in \(minutes) min; \(left) waiting")
        window = Window()
    }

    // What was analyzed for a file no library its person belongs to holds
    // any more goes in `RetentionWorker`'s hourly pass, faces and their names
    // included: deleted for good, or in a shared library they left. It used
    // to go from here, which meant only while the analyzer answered.
}

struct AnalysisWorkerKey: StorageKey {
    typealias Value = AnalysisWorker
}

/// Stops the worker as the server shuts down, before the database pool goes:
/// unlike the hourly sweepers, it reaches for the database every few seconds.
struct AnalysisWorkerLifecycle: LifecycleHandler {
    func shutdownAsync(_ application: Application) async {
        await application.storage[AnalysisWorkerKey.self]?.stop()
        await application.storage[NASScorerKey.self]?.stop()
        await application.storage[PeopleClustererKey.self]?.stop()
        await application.storage[SelfCheckerKey.self]?.stop()
    }
}
