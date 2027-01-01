import Foundation
import FrameStationAPI
import Vapor

enum Build {
    /// Bumped by hand per milestone. Surfaced by /health, but a label rather
    /// than an identity — see `revision` for which build is actually running.
    static let version = "1.1.0-M9"

    /// The git commit this image was built from, stamped into the image by CI
    /// (`FRAMESTATION_REVISION`, see Server/Dockerfile). Nil for a local build.
    ///
    /// The answer to "is the NAS running what I pushed?" in one request, where
    /// it used to take `docker inspect` over SSH with sudo.
    static let revision: String? = {
        guard let value = ProcessInfo.processInfo.environment["FRAMESTATION_REVISION"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value != "unknown"
        else { return nil }
        return value
    }()
}

func configure(_ app: Application) async throws {
    guard let databaseURL = Environment.get("FRAMESTATION_DATABASE_URL") else {
        app.logger.critical("FRAMESTATION_DATABASE_URL is not set")
        throw ConfigurationError.missingDatabaseURL
    }

    try app.configurePostgres(url: databaseURL)

    // Blob root isn't written to until M1, but failing here beats discovering a
    // missing bind mount halfway through an 800 GB import.
    let blobRoot = Environment.get("FRAMESTATION_BLOB_ROOT") ?? "/data"
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: blobRoot, isDirectory: &isDirectory),
          isDirectory.boolValue else {
        app.logger.critical("FRAMESTATION_BLOB_ROOT '\(blobRoot)' does not exist or is not a directory")
        throw ConfigurationError.blobRootUnavailable(blobRoot)
    }
    app.blobStore = BlobStore(root: blobRoot)
    app.logger.info("blob root: \(blobRoot)")

    // Pinned explicitly rather than left to Vapor's defaults, so the server and
    // the Swift clients cannot drift on date representation. See
    // FrameStationCoding for why that drift is otherwise silent.
    ContentConfiguration.global.use(encoder: FrameStationCoding.encoder, for: .json)
    ContentConfiguration.global.use(decoder: FrameStationCoding.decoder, for: .json)

    // Sized for M1's chunked uploads; a 16 MB chunk plus multipart overhead.
    app.routes.defaultMaxBodySize = "24mb"
    app.configureSignInThrottles()

    if isReportCommand(app) {
        // A version that isn't live yet, asked what it would show: it must
        // not bring the live database forward to do it.
        let pending = try await Migrator(logger: app.logger).standing(on: app.sql).pending
        if !pending.isEmpty {
            app.logger.warning("\(pending.count) migration(s) not applied, since this only reports")
        }
    } else {
        let applied = try await app.withPinnedConnection { sql in
            try await Migrator(logger: app.logger).migrate(on: sql)
        }
        app.logger.info("schema at \(applied) migration(s)")
    }

    // Optional: absent dataset just means place_name stays null, which the
    // clients already handle by showing raw coordinates.
    let geonames = Environment.get("FRAMESTATION_GEONAMES_DIR") ?? "/opt/geonames"
    let geocoder = Geocoder(logger: app.logger)
    if geocoder.load(directory: geonames) { app.geocoder = geocoder }

    app.asyncCommands.use(InviteCommand(), as: "invite")
    app.asyncCommands.use(SpacesCommand(), as: "spaces")
    app.asyncCommands.use(ImportCommand(), as: "import")
    app.asyncCommands.use(CompareDatesCommand(), as: "compare-dates")
    app.asyncCommands.use(RedateCommand(), as: "redate")
    app.asyncCommands.use(RegroupCommand(), as: "regroup")
    app.asyncCommands.use(ImportAlbumsCommand(), as: "import-albums")
    app.asyncCommands.use(GeocodeCommand(), as: "geocode")
    app.asyncCommands.use(CreditUploadersCommand(), as: "credit-uploaders")
    app.asyncCommands.use(RebuildCommand(), as: "rebuild")
    app.asyncCommands.use(AnalysisCommand(), as: "analysis")

    try app.register(collection: HealthController())
    try app.grouped("v1").register(collection: AuthController())
    try app.grouped("v1").register(collection: DSMAuthController())
    try app.grouped("v1").register(collection: SessionController())
    try app.grouped("v1").register(collection: DeviceController())
    try app.grouped("v1").register(collection: UploadController())
    try app.grouped("v1").register(collection: BackgroundUploadController())
    try app.grouped("v1").register(collection: AssetController())
    try app.grouped("v1").register(collection: TimelineController())
    try app.grouped("v1").register(collection: LibraryTimelineController())
    try app.grouped("v1").register(collection: SearchController())
    try app.grouped("v1").register(collection: FavoriteController())
    try app.grouped("v1").register(collection: MetadataController())
    try app.grouped("v1").register(collection: MediaEditController())
    try app.grouped("v1").register(collection: SpaceController())
    try app.grouped("v1").register(collection: PushController())
    try app.grouped("v1").register(collection: ActivityController())
    try app.grouped("v1").register(collection: AlbumController())
    try app.grouped("v1").register(collection: CollectionsController())
    try app.grouped("v1").register(collection: CurationController())
    try app.grouped("v1").register(collection: PeopleController())

    // What only the long-running server needs. Built here, before anything is
    // served, since requests find some of it in `app.storage`, and started by
    // `startBackgroundWork(_:)` once the server is listening.
    if isServeCommand(app) {
        // One lane per core, capped: the J4125 has four, and thumbnailing is
        // CPU-bound, so oversubscribing just adds context switching.
        let lanes = Environment.get("FRAMESTATION_DERIVATION_LANES").flatMap(Int.init)
            ?? min(4, ProcessInfo.processInfo.activeProcessorCount)
        let worker = DerivationWorker(app: app, concurrency: lanes)
        app.storage[DerivationWorkerKey.self] = worker

        // APNs speaks HTTP/2 only; without this the client offers 1.1 and the
        // connection is refused before any push is attempted.
        app.http.client.configuration.httpVersion = .automatic

        // A key that can't be read turns push off rather than the server:
        // notifications are the one thing here that can go missing without
        // anybody's photographs being at risk.
        let secrets = (blobRoot as NSString).appendingPathComponent("secrets")
        let apnsConfiguration: APNsClient.Configuration?
        do {
            apnsConfiguration = try APNsClient.Configuration.fromEnvironment(
                secretsDirectory: secrets
            )
        } catch {
            app.logger.error("push disabled — the APNs key could not be read: \(error)")
            apnsConfiguration = nil
        }
        if let apnsConfiguration {
            app.logger.info(
                "push enabled — key \(apnsConfiguration.keyID), topic \(apnsConfiguration.topic)"
            )
        } else {
            app.logger.notice(
                "push disabled — put AuthKey_<KEY ID>.p8 in \(secrets) to turn it on"
            )
        }
        let apns = APNsClient(
            configuration: apnsConfiguration, client: app.client, logger: app.logger
        )
        let browse = BrowseTreeWorker(
            app: app, configuration: BrowseTree.Configuration.fromEnvironment()
        )
        app.storage[BrowseTreeWorkerKey.self] = browse

        let sweeper = ActivitySweeper(app: app, apns: apns)
        app.storage[ActivitySweeperKey.self] = sweeper

        // The other half of what push is for: telling people what arrived, and
        // getting a phone that stalled overnight moving again.
        let nudger = BackupNudger(app: app, apns: apns)
        app.storage[BackupNudgerKey.self] = nudger

        let retention = RetentionWorker(app: app)
        app.storage[RetentionWorkerKey.self] = retention

        // What the NAS sees in photos and videos, from the analyzer container
        // beside this one (NAS-ANALYSIS.md). Off unless its socket is named,
        // and a missing or broken analyzer never stops the server: the worker
        // logs once and waits for it.
        if let socket = Environment.get("FRAMESTATION_ANALYZER_SOCKET"), !socket.isEmpty {
            do {
                let seal = try FaceSeal.load(secretsDirectory: secrets)
                let client = AnalyzerClient(socketPath: socket, http: app.http.client.shared)
                // What the scenes mean, in the phones' words. Without the
                // concept file the NAS still analyzes; nothing is scored.
                var scorer: NASScorer?
                do {
                    scorer = NASScorer(app: app, concepts: try SceneConcepts.load())
                    app.storage[NASScorerKey.self] = scorer
                } catch {
                    app.logger.error("analysis: scenes won't be scored: \(error)")
                }
                let seconds = { (name: String, fallback: Int) -> Duration in
                    .seconds(Environment.get(name).flatMap(Int.init) ?? fallback)
                }
                app.storage[AnalysisWorkerKey.self] = AnalysisWorker(
                    app: app, client: client, seal: seal, scorer: scorer,
                    startDelay: seconds("FRAMESTATION_ANALYSIS_START_DELAY", 30),
                    idle: seconds("FRAMESTATION_ANALYSIS_IDLE", 30)
                )
                // Who is who, in each enrolled library. See PeopleClusterer.
                app.storage[PeopleClustererKey.self] = PeopleClusterer(
                    app: app, seal: seal,
                    startDelay: seconds("FRAMESTATION_PEOPLE_START_DELAY", 45),
                    interval: seconds("FRAMESTATION_PEOPLE_INTERVAL", 60),
                    settle: seconds("FRAMESTATION_PEOPLE_SETTLE", 900),
                    // Several looks per person, and unnamed groups folded
                    // into named people. Off unless switched on.
                    looks: ["1", "true", "on"].contains(
                        Environment.get("FRAMESTATION_PEOPLE_LOOKS")?.lowercased() ?? ""
                    )
                )
                // Whether what the NAS finds by itself is right in each
                // library. See SelfCheck.swift.
                app.storage[SelfCheckerKey.self] = SelfChecker(
                    app: app, startDelay: seconds("FRAMESTATION_SELF_CHECK_DELAY", 900),
                    interval: seconds("FRAMESTATION_SELF_CHECK_INTERVAL", 3600)
                )
                app.lifecycle.use(AnalysisWorkerLifecycle())
                app.logger.info("analysis: expecting the analyzer at \(socket)")
            } catch {
                app.logger.error("analysis disabled — the face key in \(secrets) could not be read or made: \(error)")
            }
        }
    }

    app.logger.info("framestation \(Build.version) configured")
}

/// Starts the server's background work: the derivation lanes, the sweepers
/// and the nudger, and the passes each boot makes over the library.
///
/// Once `serve` is listening, not from `configure(_:)`, which runs before the
/// port is bound. Started there, all of it was already at work when a server
/// that couldn't bind its port shut down under it, and whatever reached for
/// the pool or the blob store after the shutdown had emptied `app.storage`
/// ended the process in `fatalError` rather than the exit 1 main.swift means:
/// a lane's first claim, the requeue of abandoned jobs, the ladder passes.
/// When the dev agent restarted 2,066 times against a server already on 8099
/// (2026-10-29 and 10-30), it logged 2,575 "Postgres pool" and 490 "Blob
/// store" fatal errors, and 15 of those starts left crash reports. A server
/// that can't listen now starts none of it, nor requeues as abandoned the
/// jobs the server on its port is running.
func startBackgroundWork(_ app: Application) async {
    // Only the long-running server drains the queue: `running` is set once
    // `serve` has bound its port, and never by a command.
    //
    // main.swift calls this after a command has run as well, so without this
    // check every CLI invocation — `import`, `invite`, `spaces` — would also
    // spin up worker lanes. Those processes claim jobs and then exit seconds
    // later, leaving the rows stranded in 'running' with no error and no
    // process behind them. A single `docker compose exec server
    // ./FrameStationServer invite` is enough to strand a job on a live system.
    guard app.running != nil else { return }

    // Claims to finish an upload (`UploadController.claimFinish`) left by a
    // server that stopped partway through one. This is the only server, so
    // any claim it finds at start is a dead one, and leaving it would turn
    // away the phone's commits of that file for ten minutes. Here and not in
    // `configure`, which runs for one-off commands too: an `invite` run beside
    // a live server must not let go of a finish that server has under way.
    do {
        try await app.withPinnedConnection { sql in
            try await sql.raw("""
                UPDATE upload_sessions SET commit_claimed_at = NULL
                WHERE commit_claimed_at IS NOT NULL AND committed_at IS NULL
                """).run()
        }
    } catch {
        app.logger.error("uploads: couldn't clear unfinished commit claims: \(String(reflecting: error))")
    }

    // Heal any live asset that reached the grid without a thumbnail, or
    // whose thumbnail job ran out of tries, and only then start the lanes.
    // Thumbnails outrank everything else in the queue, but only the ones
    // that are in it: started side by side, the lanes made their first
    // claims before the heal had run, and a restart began with lanes on
    // long video transcodes while photos waited gray behind them.
    if let worker = app.storage[DerivationWorkerKey.self] {
        Task {
            await MetadataBackfill.enqueueMissingThumbnails(on: app)
            await worker.start()
        }
    }

    await app.storage[BrowseTreeWorkerKey.self]?.start()
    await app.storage[ActivitySweeperKey.self]?.start()
    await app.storage[BackupNudgerKey.self]?.start()
    await app.storage[RetentionWorkerKey.self]?.start()
    await app.storage[AnalysisWorkerKey.self]?.start()
    await app.storage[NASScorerKey.self]?.start()
    await app.storage[PeopleClustererKey.self]?.start()
    await app.storage[SelfCheckerKey.self]?.start()

    // Ready before the first upload rather than started by it. See
    // `ExifToolDaemon.warm`.
    Task { await ExifToolDaemon.shared.warm() }

    // Photos analyzed under older curation rules get the current ones,
    // with no device involved. See `CurationVocabulary.retag`.
    Task { await CurationVocabulary.retag(on: app.sql, logger: app.logger) }

    // Every stored photo's place named again when the rules for naming
    // one change: Paris for its arrondissements, Walt Disney World for its
    // parks. See `PlaceFiling`.
    Task { await PlaceFiling.refile(on: app) }

    // Fill dates and the screenshot kind into already-stored assets from
    // their filenames, so the library that predates this reading gains the
    // metadata without a re-upload. One pass, in the background, off the
    // boot path.
    Task { await MetadataBackfill.run(on: app) }
    // And re-probe already-stored files for the full technical dump the
    // Information panel now shows — same "no re-upload" idea, but the work
    // goes on the derivation queue rather than running inline.
    Task { await MetadataBackfill.enqueueMissingExif(on: app) }
    // Every video that should have a stream ladder and hasn't. Last: it is
    // the only job here that occupies a worker for minutes at a time, and
    // the worker takes it after everything else anyway.
    Task { await MetadataBackfill.enqueueMissingLadders(on: app) }
    // And rebuild any whose folder has since vanished.
    Task { await MetadataBackfill.requeueVanishedLadders(on: app) }
    // And give HDR clips their 10-bit ladder, where there's an encoder for it.
    Task { await MetadataBackfill.requeueHDRLadders(on: app) }
}

enum ConfigurationError: Error, CustomStringConvertible {
    case missingDatabaseURL
    case blobRootUnavailable(String)

    var description: String {
        switch self {
        case .missingDatabaseURL:
            return "FRAMESTATION_DATABASE_URL is required (postgres://user:pass@host:5432/db)."
        case .blobRootUnavailable(let path):
            return "FRAMESTATION_BLOB_ROOT '\(path)' is missing or not a directory."
        }
    }
}

/// True when this process is running the HTTP server rather than a one-shot
/// CLI command. `serve` is also Vapor's default when no command is given.
func isServeCommand(_ app: Application) -> Bool {
    let arguments = app.environment.arguments
    guard arguments.count > 1 else { return true }
    let command = arguments[1]
    if command.hasPrefix("-") { return true }
    return command == "serve"
}

/// True for a command that only reports, and so may be run by a version that
/// isn't live yet against the live database. See `AlbumTitlesCommand`.
func isReportCommand(_ app: Application) -> Bool {
    app.environment.arguments.dropFirst().prefix(2) == ["analysis", "album-titles"]
}
