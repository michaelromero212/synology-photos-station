import FrameStationAPI
import Foundation
import SQLKit
import Vapor

// MARK: - Checking its own work
//
// Nobody tends the Albums page, so it has to notice for itself when a rule
// that works for most families doesn't work for this one. Every night, for
// each person, it asks again about things whose answer is already known: the
// faces somebody confirmed, and the days both the phone and the NAS have
// looked at. A rule that gets those wrong is held to more, or left out, until
// a later night finds it right again.
//
// It only ever takes away. Nothing here names, hides or asks anything, and
// what it finds is kept with the person as counts, never as photos or faces.

/// How one rule did in one person's library.
struct SelfCheck: Codable, Sendable, Equatable {
    enum State: String, Codable, Sendable {
        case on
        /// Asked for twice as much before it counts.
        case strict
        case off
    }

    var state: State
    var checked: Int
    var wrong: Int
    var at: Date = Date()
    /// What it was worked out from, for one that's looked at again as soon as
    /// that changes. See `OwnWords.isDue`.
    var of: String?

    /// Matching faces by age. See `PeopleClusterer.checkAges`.
    static let ages = "ages"

    /// Naming days by the names typed on days like them. See `OwnWords`.
    static let words = "words"

    /// The NAS finding one kind of event on its own.
    static func event(_ tag: String) -> String { "event:\(tag)" }

    /// Under a day old.
    var isFresh: Bool { Date().timeIntervalSince(at) < 20 * 3600 }

    // MARK: Kept

    /// Everything found for one person, by rule. By way of the row, so a
    /// command from a newer version can read a database that hasn't got the
    /// column yet.
    static func load(_ userID: UUID, on sql: any SQLDatabase) async throws -> [String: SelfCheck] {
        struct Row: Decodable { let checks: String }
        let row = try await sql.raw("""
            SELECT COALESCE(to_jsonb(u)->'self_checks', '{}')::text AS checks FROM users u WHERE u.id = \(bind: userID)
            """).first(decoding: Row.self)
        return decode(row?.checks)
    }

    static func decode(_ text: String?) -> [String: SelfCheck] {
        guard let text else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: SelfCheck].self, from: Data(text.utf8))) ?? [:]
    }

    /// Adds to what's kept, so the two that write here don't undo each other.
    static func save(_ checks: [String: SelfCheck], for userID: UUID, on sql: any SQLDatabase) async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let json = String(decoding: try encoder.encode(checks), as: UTF8.self)
        try await sql.raw("""
            UPDATE users SET self_checks = self_checks || \(bind: json)::jsonb WHERE id = \(bind: userID)
            """).run()
    }

    /// Forgets what was worked out about who's who: whose event each album
    /// was, how matching faces by age did, and the names learned for days,
    /// some by who's in them. For when People is turned off
    /// or what was read is deleted; the birthdays, ages and who's close are
    /// never kept anywhere, so they go with the people.
    ///
    /// With `everything`, how the NAS did at each event as well.
    static func forget(_ userID: UUID, everything: Bool, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            UPDATE curated_albums SET whose = '{}', whose_version = NULL
            WHERE user_id = \(bind: userID) AND whose <> '{}'
            """).run()
        try await sql.raw("""
            UPDATE users SET self_checks = CASE WHEN \(bind: everything) THEN '{}'::jsonb
                                    ELSE self_checks - \(bind: ages)::text - \(bind: words)::text END
            WHERE id = \(bind: userID)
            """).run()
        // Learned again within the hour from whatever there still is.
        try await sql.raw("DELETE FROM learned_names WHERE user_id = \(bind: userID)").run()
    }

    // MARK: The events the NAS finds

    /// Fewer than this many days to go by say nothing either way.
    static let fewest = 6
    /// Occasions that come once in a while, which a library finding them more
    /// often than this isn't really finding: a recital a month is somebody's
    /// living room.
    static let mostAYear = 8.0

    /// How the NAS does at each event, from the days it has read.
    ///
    /// An event the phone knows too, by the days both have looked at: of the
    /// days the NAS alone would have called a soccer game, how many the
    /// phone's reading says were one. An occasion only the NAS reads has
    /// nothing to be held against, so by how often it comes up: far more
    /// often than anybody has one, or as often out of season as in it.
    static func events(
        devices: [String: CollectionsController.DayEvidence], nas: [String: CollectionsController.DayEvidence]
    ) -> [String: SelfCheck] {
        var checks: [String: SelfCheck] = [:]
        let read = nas.filter(\.value.isAnalyzed)
        let years = Double(max(1, Set(read.keys.map { $0.prefix(4) }).count))
        for event in CurationVocabulary.events where !CurationVocabulary.lifeEvents.contains(event.tag) {
            if CurationVocabulary.occasionTags.contains(event.tag) {
                let found = read.filter { $0.value.clears(event) }
                var state = State.on
                var wrong = 0
                if found.count >= fewest {
                    let limit = CurationVocabulary.besides.contains(event.tag) ? mostAYear * 3 : mostAYear
                    if let season = event.season {
                        wrong = found.count { !season.contains($0.key, isSouth: $0.value.isSouth) }
                        // By the share of the year each is, so an occasion
                        // found evenly all year long is off however short
                        // its season.
                        let inside = found.count - wrong
                        let share = season.share
                        if Double(wrong) * share >= Double(inside) * (1 - share) { state = .off }
                    }
                    if state == .on, Double(found.count) / years > limit { state = .strict }
                }
                checks[SelfCheck.event(event.tag)] = SelfCheck(state: state, checked: found.count, wrong: wrong)
                continue
            }
            var checked = 0
            var wrong = 0
            for (day, seen) in read {
                guard let looked = devices[day], looked.isAnalyzed, seen.clears(event),
                      event.season?.contains(day, isSouth: seen.isSouth) != false else { continue }
                checked += 1
                // Any of it by the phone will do: a day it saw a little of the
                // same thing in is a day the two agree about.
                if looked.count(event.tag) == 0 { wrong += 1 }
            }
            var state = State.on
            if checked >= fewest {
                if wrong * 4 >= checked * 3 { state = .off } else if wrong * 2 >= checked { state = .strict }
            }
            checks[SelfCheck.event(event.tag)] = SelfCheck(state: state, checked: checked, wrong: wrong)
        }
        return checks
    }
}

/// Checks everyone's events once a night. Faces are checked by the pass that
/// groups them (`PeopleClusterer.refresh`), which has them open already.
actor SelfChecker {
    private let app: Application
    private let startDelay: Duration
    private let interval: Duration
    private var task: Task<Void, Never>?

    init(app: Application, startDelay: Duration = .seconds(900), interval: Duration = .seconds(3600)) {
        self.app = app
        self.startDelay = startDelay
        self.interval = interval
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Looks each hour for anyone whose last check is a day old, so a NAS
    /// that was off at night still gets to them, and for names typed since.
    private func run() async {
        try? await Task.sleep(for: startDelay)
        while !Task.isCancelled {
            do {
                for person in try await Self.enrolled(on: app.sql) where !Task.isCancelled {
                    let before = try await SelfCheck.load(person.id, on: app.sql)
                    await learn(person, last: before[SelfCheck.words])
                    let last = before.filter { $0.key.hasPrefix("event:") }.values.map(\.at).min()
                    if let last, Date().timeIntervalSince(last) < 20 * 3600 { continue }
                    let checks = try await Self.check(person, on: app.sql)
                    guard !checks.isEmpty else { continue }
                    try await SelfCheck.save(checks, for: person.id, on: app.sql)
                    let changed = checks.filter { rule, check in (before[rule]?.state ?? .on) != check.state }
                    if !changed.isEmpty {
                        app.logger.info("albums: checked against the photos: \(changed.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.state.rawValue)" }.joined(separator: ", "))")
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                app.logger.error("albums: the nightly check stopped: \(String(reflecting: error))")
            }
            try? await Task.sleep(for: interval)
        }
    }

    /// The names somebody typed, on the days like them. On its own, so that
    /// one library it can't read doesn't stop the checks of the rest.
    private func learn(_ person: Person, last: SelfCheck?) async {
        do {
            guard try await OwnWords.isDue(person, last: last, on: app.sql) else { return }
            let basis = try await OwnWords.Basis.of(person, on: app.sql)
            let learned = try await OwnWords.learn(person, on: app.sql)
            guard try await app.withPinnedConnection({ sql in
                try await OwnWords.save(learned, from: basis, for: person, on: sql)
            }) else { return }
            if !learned.names.isEmpty {
                app.logger.info("albums: \(learned.names.count) days named by days like them")
            }
        } catch is CancellationError {
        } catch {
            app.logger.error("albums: learning from names stopped: \(String(reflecting: error))")
        }
    }

    struct Person: Decodable, Sendable {
        let id: UUID
        let spaceID: UUID
        let name: String
    }

    static func enrolled(on sql: any SQLDatabase) async throws -> [Person] {
        try await sql.raw("""
            SELECT u.id, s.id AS "spaceID", u.display_name AS name
            FROM users u
            JOIN space_members m ON m.user_id = u.id
            JOIN spaces s ON s.id = m.space_id AND s.kind = 'personal'
            WHERE u.nas_analysis <> 'off' AND u.curation_enabled AND u.deleted_at IS NULL
            ORDER BY u.id
            """).all(decoding: Person.self)
    }

    /// Reads only.
    static func check(_ person: Person, on sql: any SQLDatabase) async throws -> [String: SelfCheck] {
        let pages = CollectionsController()
        let nas = try await pages.dayEvidence(spaceID: person.spaceID, userID: person.id, source: .nas, on: sql)
        guard !nas.isEmpty else { return [:] }
        let devices = try await pages.dayEvidence(
            spaceID: person.spaceID, userID: person.id, source: .devices, on: sql
        )
        return SelfCheck.events(devices: devices, nas: nas)
    }
}

struct SelfCheckerKey: StorageKey {
    typealias Value = SelfChecker
}

/// `analysis self-check <person>`: what the nightly check finds in one
/// library as it stands, and what the cakes say about birthdays. Reads only;
/// the server keeps its own.
///
///     sudo docker compose exec server ./FrameStationServer analysis self-check "Liam Rivera"
struct SelfCheckCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "person", help: "Display name, DSM account name or id")
        var person: String
    }
    var help: String { "Show how well the rules that work by themselves do in one library. Changes nothing." }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = context.application
        let sql = app.sql
        let console = context.console
        let found = try await AnalysisCommand.find(signature.person, sql: sql)
        guard let person = try await SelfChecker.enrolled(on: sql).first(where: { $0.id == found.id }) else {
            throw Abort(.notFound, reason: "The NAS doesn't analyze \(found.name)'s library.")
        }

        let blobRoot = Environment.get("FRAMESTATION_BLOB_ROOT") ?? "/data"
        if let seal = try? FaceSeal.existing(secretsDirectory: (blobRoot as NSString).appendingPathComponent("secrets")) {
            let (library, _) = try await PeopleClusterer(app: app, seal: seal).load(person.id)
            let check = PeopleClusterer.checkAges(library, looks: true)
            console.info("Matching faces by age: \(check.helps ? "on" : "off")")
            console.info("  Of \(check.confirmed) faces somebody confirmed: \(check.agedRight) right and \(check.agedWrong) wrong with it, \(check.plainRight) right and \(check.plainWrong) wrong without.")
            console.info("  Of \(check.refused) said to be someone else: \(check.agedRefused) wrong with it, \(check.plainRefused) without.")
            console.info("  Of \(check.placed) the NAS placed: \(check.moved) would go to someone else.")
        }

        let learned = try await OwnWords.learn(person, on: sql)
        console.info("Days like the ones they named:")
        console.info("  Of \(learned.checked) named days asked again: \(learned.wrong) would be called something else.")
        for (day, name) in learned.names.sorted(by: { $0.key > $1.key }) { console.info("  \(day): \(name)") }

        let checks = try await SelfChecker.check(person, on: sql)
        console.info("Events the NAS finds by itself (days found, wrong):")
        for event in CurationVocabulary.events {
            guard let check = checks[SelfCheck.event(event.tag)], check.checked > 0 else { continue }
            console.info("  \(event.title): \(check.checked), \(check.wrong), \(check.state.rawValue)")
        }
    }
}
