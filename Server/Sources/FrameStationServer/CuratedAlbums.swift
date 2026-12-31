import FrameStationAPI
import Foundation
import SQLKit
import Vapor

/// The trips and occasions a person has been shown, kept as the rules improve.
///
/// The Albums page works its trips and occasions out afresh on every visit,
/// from rules that keep getting better: better place names, holidays that have
/// to look like themselves, events the phone has learned to see. Left at that,
/// each improvement could retitle, split or quietly drop an album someone had
/// come to know. Apple's Photos keeps its memories and trips across iOS
/// updates, and this does the same:
///
/// - The first time an album is shown, it's saved under a stable identity.
/// - While the rules still find it, its name and dates follow theirs: a better
///   name is the point of an improvement. A small shift in dates is the same
///   album, matched by the days it shares.
/// - When the rules no longer find it, it stays as last shown, with its photos
///   counted afresh. It goes only when none of its photos are left, when its
///   days have become part of a trip, which still shows them, or when it's too
///   thin to be worth opening: a burst and a stray, kept from before the rules
///   asked for more (his word, 2026-11-10). While its photos are all in
///   Recently Deleted it waits, and putting them back brings it back.
/// - Albums from a feature the person has since turned off (holidays, or what
///   their devices saw) wait hidden until it's back on. A day the person named
///   goes when they take the name back.
/// - A holiday shown on its date alone, before the person's devices looked at
///   the day, is provisional: their analysis can still find it wasn't, and
///   then it goes. Once their analysis has confirmed it, it's kept like any
///   album, and a later reading can't take it away.
///
/// Saved: trips, and occasions that are something, such as a holiday, a name
/// the person gave a day, or an event. Not the prompts to name a date
/// ("Birthday on April 5"), which ask for a name and are offered one year at a
/// time, and which never take a kept album's place.
///
/// Per person and per library, like the page.
struct CuratedAlbums {
    let spaceID: UUID
    let userID: UUID
    let sql: any SQLDatabase
    let logger: Logger
    /// False while the person previews the page built from the NAS's
    /// analysis: kept albums show as usual, but nothing new is saved and
    /// nothing kept is renamed or let go, so turning the preview off leaves
    /// the page exactly as it was.
    var persists = true

    struct Saved: Decodable {
        let id: UUID
        let kind: String
        let key: String
        let title: String
        let subtitle: String?
        let occasion: String?
        let isEvent: Bool
        let isHoliday: Bool
        let isNamed: Bool
        let recursAnnually: Bool
        let provisional: Bool
        let hidden: Bool
        /// Found on the NAS's word, on a day no device had looked at. See
        /// `CollectionsController.held`.
        var byNAS = false
        /// Whose event the page said it was, by the names in People, and the
        /// vocabulary it was worked out under.
        var whose: [UUID] = []
        var whoseVersion: Int?

        var album: Album {
            Album(
                kind: kind, key: key, title: title, subtitle: subtitle, occasion: occasion,
                isEvent: isEvent, isHoliday: isHoliday, isNamed: isNamed,
                recursAnnually: recursAnnually, provisional: provisional, byNAS: byNAS
            )
        }

        /// The same album under another title.
        func renamed(_ title: String) -> Saved {
            Saved(
                id: id, kind: kind, key: key, title: title, subtitle: subtitle, occasion: occasion,
                isEvent: isEvent, isHoliday: isHoliday, isNamed: isNamed, recursAnnually: recursAnnually,
                provisional: provisional, hidden: hidden, byNAS: byNAS,
                whose: whose, whoseVersion: whoseVersion
            )
        }
    }

    /// What today's rules make of a kept trip they no longer find. See
    /// `CollectionsController.judgeKept`.
    enum TripVerdict {
        /// From further back than today's rules read: kept as it was.
        case unknown
        /// Not a trip by today's rules: let go, as "Trip 2022" was.
        case notATrip
        /// Still a trip, under today's name.
        case trip(CollectionSummary)
    }

    /// An album as the rules found it, as it's saved.
    struct Album: Equatable {
        let kind: String
        let key: String
        let title: String
        let subtitle: String?
        let occasion: String?
        let isEvent: Bool
        let isHoliday: Bool
        let isNamed: Bool
        let recursAnnually: Bool
        let provisional: Bool
        let byNAS: Bool

        init(
            kind: String, key: String, title: String, subtitle: String?, occasion: String? = nil,
            isEvent: Bool = false, isHoliday: Bool = false, isNamed: Bool = false,
            recursAnnually: Bool = false, provisional: Bool = false, byNAS: Bool = false
        ) {
            self.kind = kind
            self.key = key
            self.title = title
            // Empty is saved as none, which an array bind can't carry.
            self.subtitle = subtitle?.isEmpty == true ? nil : subtitle
            self.occasion = occasion?.isEmpty == true ? nil : occasion
            self.isEvent = isEvent
            self.isHoliday = isHoliday
            self.isNamed = isNamed
            self.recursAnnually = recursAnnually
            self.provisional = provisional
            self.byNAS = byNAS
        }
    }

    /// What decides a kept occasion's fate besides the rules: the person's own
    /// names, settings and analysis.
    struct Standing {
        /// The names the person gave days, by day.
        var named: [String: String] = [:]
        var showEvents = true
        var showHolidays = true
        /// Holiday days their devices haven't looked at yet.
        var unseen: Set<String> = []
        /// Holiday days their devices looked at and found weren't.
        var unlike: Set<String> = []
        /// Days their devices have looked at and found no event in by
        /// today's rules, holidays aside.
        var noEvent: Set<String> = []
        /// Days whose event is the NAS's word alone.
        var byNAS: Set<String> = []
    }

    /// Nil when they couldn't be read. The page then shows what the rules
    /// found and writes nothing: matched against nothing, every refined album
    /// would be saved a second time.
    func load() async -> [Saved]? {
        do {
            // The newest columns by way of the row, so `analysis
            // album-titles` can show what an update would change before the
            // database has them.
            return try await sql.raw("""
                SELECT id, kind, key, title, subtitle, occasion, is_event AS "isEvent",
                       is_holiday AS "isHoliday", is_named AS "isNamed",
                       recurs_annually AS "recursAnnually", provisional, hidden,
                       COALESCE((to_jsonb(c)->>'by_nas')::boolean, false) AS "byNAS",
                       ARRAY(SELECT jsonb_array_elements_text(
                                 COALESCE(NULLIF(to_jsonb(c)->'whose', 'null'::jsonb), '[]'::jsonb)))::uuid[] AS whose,
                       (to_jsonb(c)->>'whose_version')::int AS "whoseVersion"
                FROM curated_albums c
                WHERE space_id = \(bind: spaceID) AND user_id = \(bind: userID)
                """).all(decoding: Saved.self)
        } catch {
            logger.error("curated albums: couldn't read kept albums: \(error)")
            return nil
        }
    }

    // MARK: - Whose it was

    /// Whose each event was the last time the page said, by day, by the rules
    /// as they are now: a name worked out under older ones is worked out
    /// again. See `CollectionsController.findWhoseDays`.
    static func whose(in saved: [Saved]) -> [String: [UUID]] {
        var shown: [String: [UUID]] = [:]
        for album in saved
        where album.isEvent && !album.whose.isEmpty && album.whoseVersion == CurationVocabulary.version {
            for day in CollectionsController.days(inKey: album.key) { shown[day] = album.whose }
        }
        return shown
    }

    /// Saves whose each event was, by key, where the page's answer isn't the
    /// one saved.
    func remember(_ whose: [String: [UUID]], saved: [Saved]?) async {
        guard persists, let saved else { return }
        let before = Dictionary(
            saved.filter { $0.kind == CollectionKind.day.rawValue }.map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let changed = whose.filter { key, ids in
            guard let row = before[key] else { return !ids.isEmpty }
            return row.whose != ids || (!ids.isEmpty && row.whoseVersion != CurationVocabulary.version)
        }.sorted { $0.key < $1.key }
        guard !changed.isEmpty else { return }
        await run("remember whose day it was", """
            UPDATE curated_albums AS c
            SET whose = string_to_array(v.whose, ',')::uuid[], whose_version = \(bind: CurationVocabulary.version)
            FROM unnest(\(bind: changed.map(\.key))::text[],
                        \(bind: changed.map { $0.value.map(\.uuidString).joined(separator: ",") })::text[]) AS v(key, whose)
            WHERE c.key = v.key AND c.kind = \(bind: CollectionKind.day.rawValue)
              AND c.space_id = \(bind: spaceID) AND c.user_id = \(bind: userID)
            """)
    }

    // MARK: - Trips

    /// The trips to show: today's, each kept as the album it was before, and
    /// those the rules no longer find, as they were. Newest first.
    func keep(
        trips found: [CollectionSummary], saved all: [Saved]?, limit: Int,
        rejudge: (String) -> TripVerdict = { _ in .unknown }
    ) async -> [CollectionSummary] {
        guard let all else { return found }
        let kind = CollectionKind.trip.rawValue
        let saved = all.filter { $0.kind == kind }
        let pairs = Self.pair(found.map(\.key), with: saved)
        var changes = Changes()

        var shown: [CollectionSummary] = []
        for (index, trip) in found.enumerated() {
            let album = Album(kind: kind, key: trip.key, title: trip.title, subtitle: trip.subtitle)
            if let match = pairs[index] {
                guard !match.hidden else { continue }
                changes.update(match, to: album)
            } else {
                changes.inserts.append(album)
            }
            shown.append(trip)
        }

        // What the rules no longer find. A trip whose days today's trips now
        // cover was merged into one of them, which still shows its photos.
        // Any other is judged again by today's rules: one that isn't a trip
        // at all goes, and one that still is takes today's name, so nothing
        // older lingers under a name or a reason the rules have outgrown
        // (his word, 2026-11-10).
        let paired = Set(pairs.values.map(\.id))
        let unpaired = saved.filter { !paired.contains($0.id) && !$0.hidden }
        var waiting: [Saved] = []
        // Not trips by today's rules. Each goes once its photos are counted
        // and some are still in the library; one whose photos are all in
        // Recently Deleted waits for them, as every album does, since today's
        // rules can't see them either.
        var notTrips = Set<UUID>()
        if !unpaired.isEmpty {
            let covered = Set(shown.flatMap { CollectionsController.days(inKey: $0.key) })
            for row in unpaired {
                if covered.isSuperset(of: CollectionsController.days(inKey: row.key)) {
                    changes.deletes.append(row.id)
                    continue
                }
                switch rejudge(row.key) {
                case .unknown:
                    waiting.append(row)
                case .notATrip:
                    notTrips.insert(row.id)
                    waiting.append(row)
                case .trip(let today):
                    changes.update(row, to: Album(kind: kind, key: row.key, title: today.title, subtitle: row.subtitle))
                    waiting.append(row.renamed(today.title))
                }
            }
        }

        let restored = await restore(Self.within(limit, of: shown.map(\.key), waiting))
        changes.deletes += restored.gone
        changes.deletes += restored.kept.map(\.0.id).filter(notTrips.contains)
        await write(changes)
        shown += restored.kept.filter { !notTrips.contains($0.0.id) }.map { row, photos in
            CollectionSummary(
                kind: .trip, key: row.key, title: row.title, subtitle: row.subtitle,
                count: photos.count, coverAssetIDs: photos.coverAssetIDs
            )
        }
        return Array(shown.sorted { $0.key > $1.key }.prefix(limit))
    }

    // MARK: - Occasions

    /// The occasions to show, kept the same way as trips. `claimed` is every
    /// day inside a trip: an occasion those days were has become part of it.
    func keep(
        occasions found: [CollectionsController.Occasion], saved all: [Saved]?, claimed: Set<String>,
        outside: SQLQueryString = "", standing: Standing, limit: Int
    ) async -> [CollectionsController.Occasion] {
        guard let all else { return found }
        let kind = CollectionKind.day.rawValue
        let saved = all.filter { $0.kind == kind }
        let pairs = Self.pair(found.map(\.summary.key), with: saved)
        var changes = Changes()

        var shown: [CollectionsController.Occasion] = []
        var waiting: [Saved] = []
        for (index, candidate) in found.enumerated() {
            let summary = candidate.summary
            let match = pairs[index]
            let album = Album(
                kind: kind, key: summary.key, title: summary.title, subtitle: summary.subtitle,
                occasion: candidate.occasion, isEvent: candidate.isEvent,
                isHoliday: candidate.isHoliday, isNamed: summary.isNamed,
                recursAnnually: summary.recursAnnually,
                // Once their analysis has confirmed it, it stays confirmed.
                provisional: candidate.isHoliday && (match?.provisional ?? true)
                    && CollectionsController.days(inKey: summary.key).contains(where: standing.unseen.contains),
                byNAS: candidate.isEvent && ((match?.isEvent == true && match?.byNAS == true)
                    || CollectionsController.days(inKey: summary.key).contains(where: standing.byNAS.contains))
            )
            guard let match else {
                if candidate.occasion != nil { changes.inserts.append(album) }
                shown.append(candidate)
                continue
            }
            guard !match.hidden else { continue }
            guard candidate.occasion == nil else {
                changes.update(match, to: album)
                shown.append(candidate)
                continue
            }
            // A prompt to name a date where a kept album is. The album
            // stays, unless its feature is off or the person undid it.
            switch Self.fate(of: match, standing: standing) {
            case .shown:
                waiting.append(match)
            case .waits:
                shown.append(candidate)
            case .goes:
                changes.deletes.append(match.id)
                shown.append(candidate)
            }
        }

        let paired = Set(pairs.values.map(\.id))
        let unpaired = saved.filter { !paired.contains($0.id) && !$0.hidden }
        if !unpaired.isEmpty {
            let covered = claimed.union(shown.flatMap { CollectionsController.days(inKey: $0.summary.key) })
            for row in unpaired {
                if covered.isSuperset(of: CollectionsController.days(inKey: row.key)) {
                    changes.deletes.append(row.id)
                    continue
                }
                switch Self.fate(of: row, standing: standing) {
                case .shown: waiting.append(row)
                case .waits: continue
                case .goes: changes.deletes.append(row.id)
                }
            }
        }

        let restored = await restore(
            Self.within(limit, of: shown.map(\.summary.key), waiting), outside: outside
        )
        changes.deletes += restored.gone
        await write(changes)
        shown += restored.kept.map { row, photos in
            // A day the person renamed takes its new name.
            let name = CollectionsController.days(inKey: row.key).lazy.compactMap { standing.named[$0] }.first
            return CollectionsController.Occasion(
                summary: CollectionSummary(
                    kind: .day, key: row.key, title: name ?? row.title,
                    subtitle: Self.recounted(row.subtitle, photos: photos),
                    count: photos.count, coverAssetIDs: photos.coverAssetIDs, isNamed: name != nil,
                    recursAnnually: row.recursAnnually
                ),
                occasion: name ?? row.occasion, isEvent: row.isEvent, isHoliday: row.isHoliday
            )
        }
        return Array(shown.sorted { $0.summary.key > $1.summary.key }.prefix(limit))
    }

    /// What becomes of a kept occasion the rules no longer find.
    enum Fate: Equatable {
        case shown
        /// Until the feature that found it is back on.
        case waits
        case goes
    }

    static func fate(of row: Saved, standing: Standing) -> Fate {
        let days = CollectionsController.days(inKey: row.key)
        // The person's own name, which only they take back.
        if row.isNamed {
            return days.contains { standing.named[$0] != nil } ? .shown : .goes
        }
        // A holiday their own devices have looked at that doesn't look like
        // itself by today's rules, whether it was shown on its date alone or
        // confirmed by an earlier reading. A kept album has to fit the rules
        // as they are now, or it goes (his word, 2026-11-11).
        if row.isHoliday, days.contains(where: standing.unlike.contains) {
            return .goes
        }
        // Kept as an event, and today's rules find none in any of its days:
        // its reason went with the rule that gave it. One that's still an
        // event, by today's rules, is found again and takes today's name
        // instead ("Game day" became "Lake day", his library, 2026-11-11).
        if row.isEvent, !days.isEmpty, days.allSatisfy(standing.noEvent.contains) {
            return .goes
        }
        if (row.isEvent && !standing.showEvents) || (row.isHoliday && !standing.showHolidays) {
            return .waits
        }
        return .shown
    }

    // MARK: - Matching

    /// Pairs today's albums with saved ones: the same days, or failing that,
    /// the saved album sharing the most days with it, which is the same album
    /// with its dates refined. Each pairs once, the closest first, so a
    /// neighbor can't claim an album that's still found as it was, or one
    /// another of today's albums shares more days with.
    static func pair(_ keys: [String], with saved: [Saved]) -> [Int: Saved] {
        var pairs: [Int: Saved] = [:]
        var taken = Set<UUID>()
        let byKey = Dictionary(saved.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        for (index, key) in keys.enumerated() {
            if let match = byKey[key], !taken.contains(match.id) {
                pairs[index] = match
                taken.insert(match.id)
            }
        }
        let open = saved.filter { !taken.contains($0.id) }
        guard !open.isEmpty, pairs.count < keys.count else { return pairs }

        struct Overlap {
            let index: Int
            let row: Saved
            let shared: Int
        }
        let openDays = open.map { Set(CollectionsController.days(inKey: $0.key)) }
        var overlaps: [Overlap] = []
        for (index, key) in keys.enumerated() where pairs[index] == nil {
            let days = CollectionsController.days(inKey: key)
            for (row, rowDays) in zip(open, openDays) {
                let shared = days.reduce(0) { $0 + (rowDays.contains($1) ? 1 : 0) }
                if shared > 0 { overlaps.append(Overlap(index: index, row: row, shared: shared)) }
            }
        }
        // Among equals, the earlier album, so the choice holds still.
        overlaps.sort { a, b in
            if a.shared != b.shared { return a.shared > b.shared }
            if a.row.key != b.row.key { return a.row.key < b.row.key }
            return a.index < b.index
        }
        for overlap in overlaps where pairs[overlap.index] == nil && !taken.contains(overlap.row.id) {
            pairs[overlap.index] = overlap.row
            taken.insert(overlap.row.id)
        }
        return pairs
    }

    /// The saved albums that would make the list's first `limit`, alongside
    /// the ones the rules found. Only those are worth counting photos for.
    static func within(_ limit: Int, of shown: [String], _ waiting: [Saved]) -> [Saved] {
        let cut = (shown + waiting.map(\.key)).sorted(by: >).prefix(limit)
        guard let last = cut.last else { return [] }
        return waiting.filter { $0.key >= last }
    }

    // MARK: - Photos

    /// A kept album's photos as they are today.
    struct Photos: Decodable {
        let id: UUID
        /// Leaving out those in Recently Deleted, as all of these do.
        let count: Int
        let videos: Int
        let coverAssetIDs: [UUID]
        /// Minutes with photos in them, Recently Deleted counted in: what
        /// the album holds until its photos are deleted for good. See
        /// `CollectionsController.DayRow`.
        let moments: Int
    }

    /// A kept occasion's subtitle, with its videos counted as they are today:
    /// the one part of it that can go out of date.
    static func recounted(_ subtitle: String?, photos: Photos) -> String? {
        var parts = subtitle.map { $0.components(separatedBy: " · ") } ?? []
        if let last = parts.last, last.hasSuffix(" video") || last.hasSuffix(" videos"),
           last.first?.isNumber == true {
            parts.removeLast()
        }
        if let videos = CollectionsController.videoNote(videos: photos.videos, of: photos.count) {
            parts.append(videos)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Each album's photos as they are today: how many, and the best covers.
    /// One whose photos are all in Recently Deleted waits for them; one with
    /// none left at all is gone. `outside` leaves out the parts of event days
    /// that weren't the event (`EventScope`).
    private func restore(
        _ rows: [Saved], outside: SQLQueryString = ""
    ) async -> (kept: [(Saved, Photos)], gone: [UUID]) {
        guard !rows.isEmpty else { return ([], []) }
        // Each album as its days, so the library is read once, matched by day.
        let days = rows.flatMap { row in
            CollectionsController.days(inKey: row.key).map { (id: row.id, day: $0) }
        }
        let local = TimelineController.localTime
        let photos: [Photos]
        do {
            photos = try await sql.raw("""
                SELECT d.id,
                       count(*) FILTER (WHERE sa.deleted_at IS NULL)::int AS count,
                       count(*) FILTER (WHERE sa.deleted_at IS NULL AND a.media_type = 'video')::int
                           AS videos,
                       count(DISTINCT date_trunc('minute', \(unsafeRaw: local)))::int AS moments,
                       COALESCE((ARRAY_AGG(a.id ORDER BY \(unsafeRaw: CollectionsController.coverOrder))
                                    FILTER (WHERE sa.deleted_at IS NULL))
                                [1:\(unsafeRaw: String(CollectionsController.coverDepth))], '{}')
                           AS "coverAssetIDs"
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                JOIN unnest(\(bind: days.map(\.id))::uuid[], \(bind: days.map(\.day))::text[]) AS d(id, day)
                  ON d.day = to_char(\(unsafeRaw: local), 'YYYY-MM-DD')
                \(CollectionsController.observed(by: userID))
                WHERE sa.space_id = \(bind: spaceID)
                  AND sa.purged_at IS NULL
                  AND \(unsafeRaw: TimelineController.visible)
                  \(outside)
                GROUP BY d.id
                """).all(decoding: Photos.self)
        } catch {
            logger.error("curated albums: couldn't count kept albums: \(error)")
            return ([], [])
        }
        let byID = Dictionary(uniqueKeysWithValues: photos.map { ($0.id, $0) })
        var kept: [(Saved, Photos)] = []
        var gone: [UUID] = []
        for row in rows {
            guard let found = byID[row.id] else {
                gone.append(row.id)
                continue
            }
            // Kept so an album somebody knows doesn't vanish, but not one too
            // thin to be worth opening, kept from before the rules asked for
            // more: those were never albums (his word, 2026-11-10). A day the
            // person named stays theirs. Counted with Recently Deleted, so
            // putting photos there for a while doesn't let an album go.
            let needed = row.kind == CollectionKind.trip.rawValue ? CollectionsController.tripMoments
                : row.isHoliday ? CollectionsController.holidayMoments : CollectionsController.minimumMoments
            if !row.isNamed, found.moments < needed {
                gone.append(row.id)
                continue
            }
            if found.count > 0 { kept.append((row, found)) }
        }
        return (kept, gone)
    }

    // MARK: - Writing

    /// What one visit changes.
    struct Changes {
        var inserts: [Album] = []
        var updates: [(id: UUID, album: Album)] = []
        var deletes: [UUID] = []

        /// A kept album takes what the rules find now, where that's different.
        mutating func update(_ row: Saved, to album: Album) {
            if row.album != album { updates.append((row.id, album)) }
        }
    }

    /// A statement of each kind, however much a visit changed. Never at the
    /// page's expense: a failed write is logged, the page shows what it found,
    /// and the next visit tries again.
    private func write(_ changes: Changes) async {
        guard persists else { return }
        // Letting go first frees the dates an update may move onto.
        if !changes.deletes.isEmpty {
            await run("let go of albums", """
                DELETE FROM curated_albums
                WHERE id = ANY(\(bind: changes.deletes)::uuid[])
                  AND space_id = \(bind: spaceID) AND user_id = \(bind: userID)
                """)
        }
        if !changes.updates.isEmpty {
            let albums = changes.updates.map(\.album)
            await run("update albums", """
                UPDATE curated_albums AS c
                SET key = v.key, title = v.title, subtitle = NULLIF(v.subtitle, ''),
                    occasion = NULLIF(v.occasion, ''), is_event = v.is_event,
                    is_holiday = v.is_holiday, is_named = v.is_named,
                    recurs_annually = v.recurs_annually, provisional = v.provisional, by_nas = v.by_nas,
                    updated_at = now()
                FROM unnest(\(bind: changes.updates.map(\.id))::uuid[], \(bind: albums.map(\.key))::text[],
                            \(bind: albums.map(\.title))::text[], \(bind: albums.map { $0.subtitle ?? "" })::text[],
                            \(bind: albums.map { $0.occasion ?? "" })::text[], \(bind: albums.map(\.isEvent))::bool[],
                            \(bind: albums.map(\.isHoliday))::bool[], \(bind: albums.map(\.isNamed))::bool[],
                            \(bind: albums.map(\.recursAnnually))::bool[], \(bind: albums.map(\.provisional))::bool[],
                            \(bind: albums.map(\.byNAS))::bool[])
                     AS v(id, key, title, subtitle, occasion, is_event, is_holiday, is_named, recurs_annually,
                          provisional, by_nas)
                WHERE c.id = v.id AND c.space_id = \(bind: spaceID) AND c.user_id = \(bind: userID)
                """)
        }
        if !changes.inserts.isEmpty {
            let albums = changes.inserts
            await run("save albums", """
                INSERT INTO curated_albums
                    (space_id, user_id, kind, key, title, subtitle, occasion, is_event, is_holiday,
                     is_named, recurs_annually, provisional, by_nas)
                SELECT \(bind: spaceID), \(bind: userID), v.kind, v.key, v.title, NULLIF(v.subtitle, ''),
                       NULLIF(v.occasion, ''), v.is_event, v.is_holiday, v.is_named, v.recurs_annually,
                       v.provisional, v.by_nas
                FROM unnest(\(bind: albums.map(\.kind))::text[], \(bind: albums.map(\.key))::text[],
                            \(bind: albums.map(\.title))::text[], \(bind: albums.map { $0.subtitle ?? "" })::text[],
                            \(bind: albums.map { $0.occasion ?? "" })::text[], \(bind: albums.map(\.isEvent))::bool[],
                            \(bind: albums.map(\.isHoliday))::bool[], \(bind: albums.map(\.isNamed))::bool[],
                            \(bind: albums.map(\.recursAnnually))::bool[], \(bind: albums.map(\.provisional))::bool[],
                            \(bind: albums.map(\.byNAS))::bool[])
                     AS v(kind, key, title, subtitle, occasion, is_event, is_holiday, is_named, recurs_annually,
                          provisional, by_nas)
                ON CONFLICT (space_id, user_id, kind, key) DO NOTHING
                """)
        }
    }

    private func run(_ what: String, _ query: SQLQueryString) async {
        do {
            try await sql.raw(query).run()
        } catch {
            logger.error("curated albums: couldn't \(what): \(error)")
        }
    }
}
