import FrameStationAPI
import Foundation
import SQLKit

// MARK: - The same people, every year
//
// The cousins come every August. Some years it's a week at the lake and some
// years it's an afternoon in the yard, so there's no holiday, no event and no
// one place to find it by, only who was there. This finds it by them: the same
// company (`CollectionsController.company`), at about the same time of year,
// in three years at least.

/// One of the owner's yearly get-togethers.
struct GetTogether {
    /// "the Cousins", "the Daltons".
    let phrase: String
    /// Each time, newest first: its days, and the trip it was, if it was one.
    let members: [(days: [String], trip: CollectionSummary?)]
    var people: Set<UUID>

    /// How far either side of the middle of them one can fall.
    static let spread = 21
    /// Oftener than this in a year, they're people the owner sees, not an
    /// occasion.
    static let mostAYear = 1.5
    /// Says who it was with too loosely to be the same people twice.
    static let loose: Set<String> = ["the Family", "the Kids"]

    static func find(
        people: CollectionsController.NamedPeople, counts: [String: Int], trips: [CollectionSummary],
        events: [String: CurationVocabulary.Event], holidays: Set<String>, claimed: Set<String>
    ) -> [GetTogether] {
        struct Time {
            var days: [String]
            let trip: CollectionSummary?
            var people: Set<UUID>
            var start: Int { CivilDay.number(days[0]) ?? 0 }
            var position: Int {
                let (_, month, day) = CivilDay.civil(start)
                return CivilDay.position(month: month, day: day)
            }
        }
        var times: [String: [Time]] = [:]
        func with(_ days: [String], of count: Int) -> (phrase: String, people: Set<UUID>)? {
            guard let found = CollectionsController.company(.init(people, days: days), of: count),
                  found.people.count >= 3, !loose.contains(found.phrase) else { return nil }
            return (found.phrase, Set(found.people.map(\.personID)))
        }
        // A trip over a holiday is that holiday's, and a holiday has a card.
        for trip in trips where trip.kind == .trip && !CollectionsController.isHolidayTrip(trip.title) {
            let days = CollectionsController.days(inKey: trip.key)
            guard !days.isEmpty, let found = with(days, of: trip.count) else { continue }
            times[found.phrase, default: []].append(Time(days: days, trip: trip, people: found.people))
        }
        for day in people.byDay.keys.sorted() where !claimed.contains(day) && !holidays.contains(day) {
            // Whose birthday or wedding it was is what that day was.
            if let event = events[day], CurationVocabulary.lifeEvents.contains(event.tag) { continue }
            guard let count = counts[day], count >= CollectionsController.minimumItems,
                  let found = with([day], of: count), let number = CivilDay.number(day) else { continue }
            if let last = times[found.phrase]?.last, last.trip == nil,
               last.days.last.flatMap(CivilDay.number) == number - 1 {
                let index = times[found.phrase]!.count - 1
                times[found.phrase]![index].days.append(day)
                times[found.phrase]![index].people.formUnion(found.people)
            } else {
                times[found.phrase, default: []].append(Time(days: [day], trip: nil, people: found.people))
            }
        }

        func year(_ time: Time) -> Int { CivilDay.civil(time.start).year }
        return times.compactMap { phrase, all -> GetTogether? in
            let years = Set(all.map(year))
            guard years.count >= 3, let first = years.min(), let last = years.max(),
                  Double(all.count) <= mostAYear * Double(last - first + 1) else { return nil }
            // The time of year most of them fall in, one a year: the closest
            // to its middle.
            func near(_ center: Int) -> [Time] { all.filter { CivilDay.distance($0.position, center) <= spread } }
            guard let center = all.map(\.position).max(by: { a, b in
                (Set(near(a).map(year)).count, b) < (Set(near(b).map(year)).count, a)
            }) else { return nil }
            var one: [Int: Time] = [:]
            for time in near(center).sorted(by: { CivilDay.distance($0.position, center) < CivilDay.distance($1.position, center) })
            where one[year(time)] == nil { one[year(time)] = time }
            guard one.count >= 3, let from = one.keys.min(), let to = one.keys.max(),
                  one.count * 5 >= (to - from + 1) * 3 else { return nil }
            return GetTogether(
                phrase: phrase,
                members: one.values.sorted { $0.start > $1.start }.map { ($0.days, $0.trip) },
                people: one.values.reduce(into: Set()) { $0.formUnion($1.people) }
            )
        }.sorted { $0.phrase < $1.phrase }
    }

    /// Whether most of these were the same trip taken every year, which has a
    /// card already: "OBX Beach Week", with the Cousins.
    var isATrip: Bool {
        let names = members.compactMap { $0.trip.flatMap { CollectionsController.yearless($0.title)?.name } }
        let usual = Dictionary(grouping: names, by: { $0 }).values.map(\.count).max() ?? 0
        return usual >= 3 && usual * 3 >= members.count * 2
    }

    /// The days that have no trip's card to show, for the page to read.
    var openDays: [String] { members.filter { $0.trip == nil }.flatMap(\.days) }

    func tradition(rows: [String: CollectionsController.DayRow], today: Int, ended: (Int) -> Bool) -> Tradition? {
        let cards = members.compactMap { days, trip -> CollectionSummary? in
            if let trip { return trip }
            let run = CollectionsController.Run(days: days.reversed().compactMap { rows[$0] })
            guard !run.days.isEmpty, run.moments >= CollectionsController.minimumMoments,
                  let first = CivilDay.number(run.first.day), let last = CivilDay.number(run.last.day) else { return nil }
            return CollectionSummary(
                kind: .day, key: run.days.map(\.day).reversed().joined(separator: ".."),
                title: CivilDay.range(first, last),
                subtitle: [first == last ? CivilDay.weekday(first) : nil, run.place].compactMap { $0 }.joined(separator: " · "),
                count: run.count, coverAssetIDs: Array(run.days.flatMap(\.coverAssetIDs).prefix(2))
            )
        }
        let starts = cards.compactMap { CivilDay.number(String($0.key.prefix(10))) }
        let years = Set(starts.map { CivilDay.civil($0).year })
        guard years.count >= 3, let first = years.min(), let last = years.max(), let latest = starts.first else { return nil }
        let isOver = ended(latest)
        return Tradition(
            id: "with:\(phrase.lowercased())", title: "With \(phrase)",
            subtitle: [isOver ? nil : YearlyPatterns.every(starts), "\(years.count) years · \(first)–\(last)"]
                .compactMap { $0 }.joined(separator: " · "),
            count: cards.reduce(0) { $0 + $1.count },
            coverAssetIDs: CollectionsController.rotated(cards, by: CollectionsController.coverTurn)
                .compactMap(\.coverAssetIDs.first),
            years: Array(cards.prefix(YearlyPatterns.yearLimit).reversed()),
            next: isOver ? nil : Seasons.next(latest, after: today).map(CivilDay.stamp), naming: nil
        )
    }
}

extension YearlyPatterns {
    /// "Every July", where two in three of them start in it.
    static func every(_ starts: [Int]) -> String? {
        let months = Dictionary(grouping: starts.map { CivilDay.civil($0).month }, by: { $0 })
        return months.max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }
            .flatMap { $0.value.count * 3 >= starts.count * 2 ? "Every \(CivilDay.months[$0.key - 1])" : nil }
    }

    /// Whether something that came round every year has stopped: two of its
    /// dates have gone by without it since the last one, in a library that was
    /// still being added to. It keeps its card, and its years, and no longer
    /// says "Every July" or waits its turn at the front of the row.
    static func hasEnded(_ last: Int, today: Int, photographedUntil: Int) -> Bool {
        let now = min(today, photographedUntil)
        return now - last > 2 * 365 + 45
    }
}

extension CollectionsController {
    /// Some days of a library as the occasions query reads them, for days it
    /// had no reason to.
    func dayRows(
        of days: [String], spaceID: UUID, userID: UUID, on sql: any SQLDatabase
    ) async throws -> [DayRow] {
        guard !days.isEmpty else { return [] }
        let local = TimelineController.localTime
        return try await sql.raw("""
            SELECT to_char(\(unsafeRaw: local), 'YYYY-MM-DD') AS day,
                   count(*)::int AS count,
                   mode() WITHIN GROUP (ORDER BY \(unsafeRaw: TimelineController.placeName)) AS place,
                   count(DISTINCT \(unsafeRaw: TimelineController.placeName))::int AS "placeCount",
                   count(*) FILTER (WHERE a.media_type = 'video')::int AS "videoCount",
                   min(EXTRACT(HOUR FROM \(unsafeRaw: local)))::int AS "firstHour",
                   max(EXTRACT(HOUR FROM \(unsafeRaw: local)))::int AS "lastHour",
                   count(DISTINCT COALESCE(sa.credited_to_user_id, sa.uploaded_by_user_id))::int AS "peopleCount",
                   count(DISTINCT date_trunc('minute', \(unsafeRaw: local)))::int AS moments,
                   (ARRAY_AGG(a.id ORDER BY \(unsafeRaw: Self.coverOrder)))
                       [1:\(unsafeRaw: String(Self.coverDepth))] AS "coverAssetIDs"
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            \(Self.observed(by: userID))
            WHERE sa.space_id = \(bind: spaceID) AND sa.deleted_at IS NULL
              AND to_char(\(unsafeRaw: local), 'YYYY-MM-DD') = ANY(\(bind: days)::text[])
            GROUP BY 1
            ORDER BY 1 DESC
            """).all(decoding: DayRow.self)
    }
}
