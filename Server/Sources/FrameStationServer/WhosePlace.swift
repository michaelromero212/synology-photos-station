import FrameStationAPI
import Foundation
import SQLKit

// MARK: - At Grandma's
//
// A family says where Thanksgiving was by whose house it was, not by the
// town. The photos know which house: the same spot, visit after visit, with
// the same person in them, who is seldom photographed anywhere else but at
// your own. So "Thanksgiving 2023" is "Thanksgiving at Grandma's 2023", by
// the name the owner gave her in People and nothing else.
//
// Worked out as the page is drawn and never saved or sent: no address, no
// point on a map, only the words in a title. Quiet unless it's plain, since a
// restaurant she likes or a beach house everyone rents isn't hers.

/// The places that are plainly somebody's, and which days were spent there.
struct PeoplesPlaces: Sendable {
    /// One person's home, or a couple's.
    struct Home: Sendable, Equatable {
        /// "Grandma's", "Grandma and Grandpa's", "the Daltons'".
        let phrase: String
        let people: [UUID]
        let lat: Double
        let lon: Double
    }

    private(set) var homes: [Home] = []
    /// The days most of whose photos were taken at one of them.
    private(set) var mostly: [String: Int] = [:]
    /// The days any of whose were: a day of a visit spent partly out.
    private(set) var partly: [String: Int] = [:]

    var isEmpty: Bool { homes.isEmpty }

    /// Whose place a card was at: where most of a day's photos were, or, on
    /// a trip, where some of them were on half of its days.
    func home(on days: [String], trip: Bool) -> Home? {
        guard !isEmpty, !days.isEmpty else { return nil }
        let there = Dictionary(grouping: days.compactMap { (trip ? partly : mostly)[$0] }, by: { $0 })
        guard let best = there.max(by: { ($0.value.count, $1.key) < ($1.value.count, $0.key) }),
              best.value.count * 2 >= days.count else { return nil }
        return homes[best.key]
    }

    // MARK: Bars

    /// Photos this close together, in meters, are at the same house: a yard
    /// and what a phone gets wrong indoors.
    static let reach = 150.0
    /// Visits enough to know a place by, over at least two years.
    static let fewestVisits = 3
    static let fewestDays = 4
    /// Someone in the photos of this share of the days at the owner's own
    /// home lives there.
    static let household = 1.0 / 3
    /// Visits that all come at one time of the year, within this many days of
    /// each other, could be a rental, so they have to be the holidays a family
    /// goes home for.
    static let oneTime = 45
    /// A stay, not a meal: this many hours from the first photo to the last,
    /// on two of its days at least.
    static let stay = 2.5
    static let homecomings: Set<String> = ["Christmas", "Christmas Eve", "Christmas Day", "Thanksgiving", "Easter"]

    /// Events that say a place is somewhere people go rather than somebody's
    /// house.
    static let outings: Set<String> = Set(CurationVocabulary.events.map(\.tag)).subtracting([
        "birthday", "new_baby", "baby_shower", "cookout", "picnic", "egg_hunt", "halloween", "graduation",
        "pool", "lake", "snow", "boating", "fishing",
    ])

    // MARK: Finding them

    /// The photos of one day in one small square.
    struct Square: Sendable {
        let day: String
        let lat: Double
        let lon: Double
        let photos: Int
        /// Hours from its first photo to its last.
        let hours: Double
        let people: Set<UUID>
    }

    init() {}

    init(
        _ squares: [Square], people: [UUID: CollectionsController.Presence],
        events: [String: CurationVocabulary.Event], holidays: [String: String]
    ) {
        // Spots, the most visited first, each taking in the squares around it.
        struct Spot {
            let lat: Double
            let lon: Double
            var days: [String: (photos: Int, hours: Double, people: Set<UUID>)] = [:]
        }
        let grid = Dictionary(grouping: squares, by: { Cell(lat: $0.lat, lon: $0.lon) })
        let busiest = grid.map { cell, all in
            (cell: cell, days: Set(all.map(\.day)).count, lat: all.reduce(0) { $0 + $1.lat } / Double(all.count),
             lon: all.reduce(0) { $0 + $1.lon } / Double(all.count))
        }.sorted { ($1.days, $0.cell.y, $0.cell.x) < ($0.days, $1.cell.y, $1.cell.x) }
        var taken = Set<Cell>()
        var spots: [Spot] = []
        for start in busiest where !taken.contains(start.cell) {
            // Nobody's by the bars below, and nor is anywhere quieter.
            guard start.days >= 2 else { break }
            var spot = Spot(lat: start.lat, lon: start.lon)
            for cell in start.cell.around where !taken.contains(cell) {
                guard let near = grid[cell]?.filter({
                    EventScope.meters((spot.lat, spot.lon), ($0.lat, $0.lon)) <= Self.reach
                }), !near.isEmpty else { continue }
                // A square is one spot's: the one it's nearest the middle of,
                // which the busiest has first claim on.
                if near.count * 2 >= grid[cell]?.count ?? 0 { taken.insert(cell) }
                for square in near {
                    var day = spot.days[square.day] ?? (0, 0, [])
                    day.photos += square.photos
                    day.hours = max(day.hours, square.hours)
                    day.people.formUnion(square.people)
                    spot.days[square.day] = day
                }
            }
            taken.insert(start.cell)
            spots.append(spot)
        }
        guard let own = spots.max(by: { $0.days.count < $1.days.count }), spots.count > 1 else { return }

        // Who lives with the owner: a partner or a child, and whoever is in
        // the photos of so many of the days at home that they must.
        func kind(_ id: UUID) -> Relationship.Kind? { people[id]?.relation.flatMap(Relationship.init(rawValue:))?.kind }
        var atHome: [UUID: Int] = [:]
        for day in own.days.values { for id in day.people { atHome[id, default: 0] += 1 } }
        func livesHere(_ id: UUID) -> Bool {
            kind(id) == .partner || kind(id) == .child
                || (own.days.count >= 10 && Double(atHome[id] ?? 0) >= Self.household * Double(own.days.count))
        }

        // Where each of them has been photographed, away from the owner's.
        var everywhere: [UUID: Set<Int>] = [:]
        for square in squares
        where EventScope.meters((own.lat, own.lon), (square.lat, square.lon)) > Self.reach * 2 {
            guard let number = CivilDay.number(square.day) else { continue }
            for id in square.people { everywhere[id, default: []].insert(number) }
        }
        var located: [String: Int] = [:]
        for square in squares { located[square.day, default: 0] += square.photos }
        /// Days in a row are one visit.
        func visits(_ days: some Sequence<Int>) -> Int { CivilDay.consecutive(days.sorted()).count }

        for spot in spots
        where EventScope.meters((own.lat, own.lon), (spot.lat, spot.lon)) > Self.reach * 2 {
            let numbers = spot.days.keys.compactMap(CivilDay.number)
            guard numbers.count >= Self.fewestDays, visits(numbers) >= Self.fewestVisits,
                  spot.days.values.count(where: { $0.hours >= Self.stay }) >= 2,
                  spot.days.keys.count(where: { events[$0].map { Self.outings.contains($0.tag) } ?? false }) * 3 < numbers.count
            else { continue }
            let positions = numbers.map { number -> Int in
                let (_, month, day) = CivilDay.civil(number)
                return CivilDay.position(month: month, day: day)
            }
            let middle = CivilDay.middle(of: positions)
            if positions.allSatisfy({ CivilDay.distance($0, middle) <= Self.oneTime }) {
                let years = Set(spot.days.keys.filter { holidays[$0].map(Self.homecomings.contains) ?? false }.map { $0.prefix(4) })
                guard years.count >= 2 else { continue }
            }

            let all = visits(numbers)
            var hosts: [(person: CollectionsController.Presence, days: Int)] = []
            for (id, person) in people where !person.isMe && !livesHere(id) {
                // A child is a guest there like anyone else's.
                guard !CollectionsController.isChildLike(person.relation) else { continue }
                let there = spot.days.filter { $0.value.people.contains(id) }.keys.compactMap(CivilDay.number)
                guard there.count >= Self.fewestDays, let first = there.min(), let last = there.max(),
                      CivilDay.civil(first).year != CivilDay.civil(last).year else { continue }
                let theirs = visits(there)
                // And of everywhere they were photographed in those years,
                // mostly here: people move.
                let out = visits((everywhere[id] ?? []).filter { (first - 60...last + 60).contains($0) })
                guard theirs >= Self.fewestVisits, theirs * 2 >= all, theirs * 2 >= out else { continue }
                hosts.append((person, there.count))
            }
            hosts.sort { ($1.days, $0.person.name) < ($0.days, $1.person.name) }
            guard let phrase = Self.phrase(hosts.map(\.person), mine: Self.surnames(people.values.filter {
                $0.isMe || kind($0.personID) == .partner || kind($0.personID) == .child
            })) else { continue }
            let index = homes.count
            homes.append(Home(phrase: phrase, people: hosts.map(\.person.personID), lat: spot.lat, lon: spot.lon))
            for (day, there) in spot.days {
                if there.photos >= 2 { partly[day] = partly[day] ?? index }
                if there.photos * 2 >= located[day, default: 0] { mostly[day] = index }
            }
        }
    }

    /// Whose it is, as the family says it: one or two by name, and more than
    /// that by the last name they share. Nil where neither is plain.
    static func phrase(_ hosts: [CollectionsController.Presence], mine: Set<String>) -> String? {
        let names = hosts.map { CollectionsController.firstName($0.name) }
        switch hosts.count {
        case 1: return "\(names[0])'s"
        case 2: return names[0] == names[1] ? nil : "\(names[0]) and \(names[1])'s"
        case 3...:
            let surnames = hosts.compactMap { CollectionsController.surname($0.name) }
            guard surnames.count == hosts.count, Set(surnames).count == 1, let one = surnames.first, !mine.contains(one)
            else { return nil }
            return "the \(CollectionsController.plural(one))'"
        default: return nil
        }
    }

    private static func surnames(_ people: some Sequence<CollectionsController.Presence>) -> Set<String> {
        Set(people.compactMap { CollectionsController.surname($0.name) })
    }

    /// A square of about a tenth of a kilometer.
    private struct Cell: Hashable {
        let y: Int
        let x: Int

        init(lat: Double, lon: Double) {
            y = Int((lat * 1000).rounded())
            x = Int((lon * 1000).rounded())
        }

        init(y: Int, x: Int) {
            self.y = y
            self.x = x
        }

        /// Itself and its neighbors, out past `reach` as far north as people
        /// live, where a degree of longitude is less than half as long.
        var around: [Cell] {
            (-2...2).flatMap { dy in (-4...4).map { Cell(y: y + dy, x: x + $0) } }
        }
    }
}

extension CollectionsController {
    /// Where each day's photos were, and who the owner named in them, for
    /// `PeoplesPlaces`.
    ///
    /// Each file once: a photo in two libraries has a row in each, and the
    /// one in this library is the only one asked about.
    static func squares(
        spaceID: UUID, userID: UUID, on sql: any SQLDatabase
    ) async throws -> [PeoplesPlaces.Square] {
        struct Row: Decodable {
            let day: String
            let lat: Double
            let lon: Double
            let photos: Int
            let hours: Double
            let people: [UUID]
        }
        let local = TimelineController.localTime
        let rows = try await sql.raw("""
            WITH here AS (
                SELECT DISTINCT ON (a.sha256) a.sha256, a.lat, a.lon, \(unsafeRaw: local) AS at
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                WHERE sa.space_id = \(bind: spaceID) AND sa.deleted_at IS NULL
                  AND a.lat BETWEEN -90 AND 90 AND a.lon BETWEEN -180 AND 180
                  AND \(unsafeRaw: TimelineController.visible)
                ORDER BY a.sha256, a.id
            ),
            squares AS (
                SELECT to_char(at, 'YYYY-MM-DD') AS day, round(lat::numeric, 3) AS y, round(lon::numeric, 3) AS x,
                       avg(lat)::float8 AS lat, avg(lon)::float8 AS lon, count(*)::int AS photos,
                       (extract(epoch FROM max(at) - min(at)) / 3600)::float8 AS hours
                FROM here GROUP BY 1, 2, 3
            ),
            who AS (
                SELECT to_char(h.at, 'YYYY-MM-DD') AS day, round(h.lat::numeric, 3) AS y, round(h.lon::numeric, 3) AS x,
                       array_agg(DISTINCT p.id) AS people
                FROM here h
                JOIN person_faces pf ON pf.sha256 = h.sha256 AND pf.user_id = \(bind: userID)
                                    AND pf.state IN ('auto', 'confirmed')
                JOIN people p ON p.id = pf.person_id AND p.name IS NOT NULL AND NOT p.hidden
                GROUP BY 1, 2, 3
            )
            SELECT s.day, s.lat, s.lon, s.photos, s.hours, COALESCE(w.people, '{}') AS people
            FROM squares s LEFT JOIN who w USING (day, y, x)
            """).all(decoding: Row.self)
        return rows.map {
            PeoplesPlaces.Square(
                day: $0.day, lat: $0.lat, lon: $0.lon, photos: $0.photos, hours: $0.hours, people: Set($0.people)
            )
        }
    }
}
