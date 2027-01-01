import FrameStationAPI
import Foundation
import SQLKit

// MARK: - The owner's own words
//
// A name somebody types is the best thing the page has: it says what no photo
// can. Typed once, it's that day's. Typed on a third day like the first two,
// it's what the family calls a kind of day, and nobody should have to type it
// a fourth time. So "Swim Meet" on three Saturdays is what the other days like
// them are called, "Beach Week" on two Julys is what that week is called every
// July, and an album somebody made of one day's photos is what that day was.
//
// Only ever words the owner wrote, only on albums they haven't named, and only
// where it's plain: the days have to look alike, and be at one place that
// isn't an everyday one, or have the person in them that the name does. Before
// any of it is used it's asked about the days they did name: hide one, and
// would the rest have called it the same? A name that can't tell isn't used.
// One typed on a day always wins, and the days more like that one than like
// the rest are left alone, so correcting one album teaches the others.
struct OwnWords: Sendable {
    /// Names for days the owner hasn't named, worked out in the background
    /// from days like them. See `learn`.
    var days: [String: String] = [:]
    /// The names of albums the owner made of one day's photos, by day.
    var albums: [String: String] = [:]

    /// What the owner would call a card of these days: an album of their own
    /// made of them first, then what days like them are called. Of a card of
    /// several, half of them at least.
    func name(on days: [String]) -> String? {
        for words in [albums, self.days] {
            let said = days.compactMap { words[$0] }
            if let first = said.first, said.count(where: { Self.key($0) == Self.key(first) }) * 2 >= days.count {
                return first
            }
        }
        return nil
    }

    /// A day's card under the owner's word for it, unless it's named already.
    func named(_ card: CollectionSummary) -> CollectionSummary {
        guard card.kind == .day, !card.isNamed,
              let own = name(on: CollectionsController.days(inKey: card.key)) else { return card }
        return card.withTitle(own)
    }

    /// Only what the names still say. Taking one back off, or correcting it,
    /// takes what followed from it off the page at once, before the next look.
    func standing(on names: CollectionsController.DayNames, people: [String]) -> OwnWords {
        let known = Set(people.map { $0.lowercased() })
        var words = self
        // An album of one person is about them and not the day.
        words.albums = albums.filter { !Set(Self.key($0.value).split(separator: " ").map(String.init)).isSubset(of: known) }
        let said = names.once.merging(albums, uniquingKeysWith: { typed, _ in typed })
        let times = Dictionary(grouping: said.values, by: Self.key).mapValues(\.count)
        words.days = days.filter { (times[Self.key($0.value)] ?? 0) >= 2 }
        return words
    }

    /// Days called the same in three years at least, by the owner or by days
    /// like theirs, as events for Over the Years to look at: a "Fall Festival"
    /// every October. See `YearlyPatterns.plan`.
    func yearly(_ names: CollectionsController.DayNames, leaving: Set<String>) -> [String: CurationVocabulary.Event] {
        let said = days.merging(albums, uniquingKeysWith: { _, own in own })
            .merging(names.once, uniquingKeysWith: { _, typed in typed })
            .filter { !leaving.contains($0.key) && Self.isAKindOfDay($0.value) }
        var events: [String: CurationVocabulary.Event] = [:]
        for same in Dictionary(grouping: said, by: { Self.key($0.value) }).values
        where Set(same.map { $0.key.prefix(4) }).count >= 3 {
            let latest = same.max { $0.key < $1.key }!.value
            for (day, _) in same { events[day] = Self.event(Self.yearless(latest).name) }
        }
        return events
    }

    /// Cards for the days it names that nothing else on the page is about.
    func occasions(rows: [CollectionsController.DayRow], leaving: Set<String>) -> [CollectionsController.Occasion] {
        let open = rows.filter { days[$0.day] != nil && !leaving.contains($0.day) }
        let events = Dictionary(
            open.compactMap { row in days[row.day].map { (row.day, Self.event($0)) } },
            uniquingKeysWith: { first, _ in first }
        )
        return CollectionsController.split(CollectionsController.runs(from: open), by: events).compactMap { run in
            guard run.moments >= CollectionsController.minimumMoments,
                  let name = run.days.lazy.compactMap({ days[$0.day] }).first,
                  let card = CollectionsController.describe(
                      run, holidays: [:], named: [run.days[0].day: name], recurring: []
                  ) else { return nil }
            return CollectionsController.Occasion(
                // Theirs in words, but not typed here: naming it is still offered.
                summary: CollectionSummary(
                    kind: card.kind, key: card.key, title: name, subtitle: card.subtitle, count: card.count,
                    coverAssetIDs: card.coverAssetIDs
                ),
                // Found, as an event is, and like one not something "coming up".
                occasion: name, isEvent: true
            )
        }
    }

    /// The day as an event nothing in the photos found, so it's an album like
    /// any other. See `CollectionsController.page`.
    static func event(_ name: String) -> CurationVocabulary.Event {
        CurationVocabulary.Event("own:\(key(name))", name, share: 0, photos: 0)
    }

    // MARK: Words

    /// A name as it's compared: "Swim meet 2023" and "Swim Meet" are one.
    static func key(_ name: String) -> String {
        yearless(name).name.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    /// A name without the year at the end of it, and whether it had one.
    static func yearless(_ name: String) -> (name: String, hadYear: Bool) {
        let words = name.split(separator: " ")
        guard words.count >= 2, let last = words.last, last.count == 4, let year = Int(last), (1900...2100).contains(year)
        else { return (name.trimmingCharacters(in: .whitespaces), false) }
        return (words.dropLast().joined(separator: " "), true)
    }

    /// Words that name one time and not a kind of day: the next one is
    /// somebody else's, or another number.
    private static let once: Set<String> = [
        "birthday", "bday", "anniversary", "wedding", "engagement", "funeral", "graduation", "first", "last",
        "day", "trip", "vacation", "favorites", "favourites", "best", "print", "prints", "share", "shared",
        "new", "untitled", "misc", "other", "test", "wallpaper", "screenshots", "photos", "pictures", "album",
    ]

    /// Whether a name could be said of another day. "Sarah's Engagement" and
    /// "Jack's 5th Birthday" can't, however often they're typed; "Christmas" is
    /// the calendar's to say; and "Photos" says nothing.
    static func isAKindOfDay(_ name: String) -> Bool {
        let words = key(name).split(separator: " ").map(String.init)
        guard words.contains(where: { $0.count >= 3 && $0.contains(where: \.isLetter) }),
              !words.contains(where: { $0.contains(where: \.isNumber) }),
              !["birthday", "bday", "anniversary", "wedding", "engagement", "funeral", "graduation", "first"]
                  .contains(where: words.contains),
              !words.allSatisfy(once.contains) else { return false }
        return !Holidays.names.contains { name.lowercased().contains($0.lowercased()) }
    }

    // MARK: Trips

    /// Names for trips the owner hasn't named, from the ones they have: the
    /// same words on two trips at least to the same place, for others about as
    /// long, and at the same time of year where theirs all were.
    static func trips(
        _ trips: [CollectionSummary], names: CollectionsController.DayNames
    ) -> [String: String] {
        struct Trip {
            let card: CollectionSummary
            let place: String
            let days: Int
            let position: Int
            let year: String
        }
        let all = trips.compactMap { card -> Trip? in
            guard card.kind == .trip, card.spaceID == nil, !CollectionsController.isHolidayTrip(card.title),
                  let place = CollectionsController.tripPlace(inTitle: card.title),
                  let start = CivilDay.number(String(card.key.prefix(10))) else { return nil }
            let (year, month, day) = CivilDay.civil(start)
            return Trip(
                card: card, place: place, days: CollectionsController.days(inKey: card.key).count,
                position: CivilDay.position(month: month, day: day), year: String(year)
            )
        }
        var found: [String: String] = [:]
        for there in Dictionary(grouping: all, by: \.place).values {
            let typed = there.compactMap { trip in names.ofTrip(trip.card.key).map { (trip, $0) } }
            let kinds = Dictionary(grouping: typed.filter { isAKindOfDay($0.1) }, by: { key($0.1) })
            for same in kinds.values where same.count >= 2 {
                let lengths = same.map(\.0.days)
                let middle = CivilDay.middle(of: same.map(\.0.position))
                let isSeasonal = same.allSatisfy { CivilDay.distance($0.0.position, middle) <= 45 }
                func fits(_ trip: Trip) -> Bool {
                    trip.days * 5 >= (lengths.min() ?? 0) * 3 && trip.days * 3 <= (lengths.max() ?? 0) * 5
                        && (!isSeasonal || CivilDay.distance(trip.position, middle) <= 60)
                }
                // Named something else where this would have said the same:
                // more than one in five, and it isn't what they call it.
                let others = typed.filter { key($0.1) != key(same[0].1) && fits($0.0) }.count
                guard others * 4 <= same.count else { continue }
                let latest = same.max { $0.0.card.key < $1.0.card.key }!.1
                let hasYear = same.filter { yearless($0.1).hadYear }.count * 2 >= same.count
                for trip in there where names.ofTrip(trip.card.key) == nil && fits(trip) {
                    found[trip.card.key] = yearless(latest).name + (hasYear ? " \(trip.year)" : "")
                }
            }
        }
        return found
    }

    /// What comes round every year, each year by its name (`name` is the page's
    /// for one card), and a yearly trip by the owner's word for it where most
    /// of its years go by that: "Beach Week" for the card of them all.
    static func naming(_ tradition: Tradition, by name: (CollectionSummary) -> CollectionSummary) -> Tradition {
        guard tradition.id.hasPrefix("trip:") || tradition.id.hasPrefix("event:") else { return tradition }
        let years = tradition.years.map(name)
        guard years != tradition.years else { return tradition }
        let typed = Dictionary(grouping: years.filter(\.isNamed), by: { key($0.title) })
        var title = tradition.title
        if tradition.id.hasPrefix("trip:"), let same = typed.values.max(by: { ($0.count, $1[0].title) < ($1.count, $0[0].title) }), same.count >= 2,
           years.count(where: { key($0.title) == key(same[0].title) }) * 3 >= years.count * 2,
           let latest = same.max(by: { $0.key < $1.key }) {
            title = yearless(latest.title).name
        }
        return Tradition(
            id: tradition.id, title: title, subtitle: tradition.subtitle, count: tradition.count,
            coverAssetIDs: tradition.coverAssetIDs, years: years, next: tradition.next, naming: tradition.naming
        )
    }

    // MARK: Reading them

    /// What's been worked out for one person's library, and the albums they
    /// made of a day.
    ///
    /// `learned` is whether the NAS looks at their photos at all.
    static func load(
        spaceID: UUID, userID: UUID, learned: Bool, on sql: any SQLDatabase
    ) async throws -> OwnWords {
        struct Row: Decodable { let day: String; let name: String }
        var words = OwnWords()
        words.albums = try await albums(spaceID: spaceID, userID: userID, on: sql)
        guard learned else { return words }
        // `analysis album-titles` reads a database an update hasn't reached.
        struct There: Decodable { let there: Bool }
        guard try await sql.raw("SELECT to_regclass('public.learned_names') IS NOT NULL AS there")
            .first(decoding: There.self)?.there == true else { return words }
        let rows = try await sql.raw("""
            SELECT day, name FROM learned_names
            WHERE user_id = \(bind: userID) AND space_id = \(bind: spaceID)
            """).all(decoding: Row.self)
        words.days = Dictionary(rows.map { ($0.day, $0.name) }, uniquingKeysWith: { first, _ in first })
        return words
    }

    /// An album somebody made whose photos are a day's: five at least, four in
    /// five of them from that day, and two in five of what the day holds. Two
    /// such albums of one day and the fuller names it.
    static func albums(spaceID: UUID, userID: UUID, on sql: any SQLDatabase) async throws -> [String: String] {
        struct Row: Decodable { let name: String; let day: String; let share: Double }
        let local = TimelineController.localTime
        let rows = try await sql.raw("""
            WITH per_day AS (
                SELECT al.id, al.name, to_char(\(unsafeRaw: local), 'YYYY-MM-DD') AS day,
                       count(DISTINCT a.sha256) AS n, sum(count(DISTINCT a.sha256)) OVER (PARTITION BY al.id) AS total
                FROM albums al
                JOIN album_assets aa ON aa.album_id = al.id
                JOIN space_assets sa ON sa.id = aa.space_asset_id AND sa.deleted_at IS NULL
                JOIN assets a ON a.id = sa.asset_id
                WHERE al.owner_user_id = \(bind: userID)
                  AND \(unsafeRaw: TimelineController.visible)
                GROUP BY al.id, al.name, 3
            ),
            best AS (SELECT * FROM per_day WHERE n >= 5 AND n * 5 >= total * 4)
            SELECT b.name, b.day, (b.n::float8 / d.n) AS share
            FROM best b
            CROSS JOIN LATERAL (
                SELECT count(*) AS n FROM assets a
                JOIN space_assets sa ON sa.asset_id = a.id AND sa.space_id = \(bind: spaceID)
                                    AND sa.deleted_at IS NULL
                WHERE a.local_captured_at >= b.day::timestamp
                  AND a.local_captured_at < b.day::timestamp + interval '1 day'
                  AND \(unsafeRaw: TimelineController.visible)
            ) d
            WHERE d.n > 0 AND b.n * 5 >= d.n * 2
            ORDER BY share DESC, b.name
            """).all(decoding: Row.self)
        return Dictionary(
            rows.filter { row in
                let words = key(row.name).split(separator: " ").map(String.init)
                // "For Grandma" and "To print" are what it's for.
                return !words.isEmpty && !["for", "to"].contains(words[0])
                    && !words.allSatisfy { once.contains($0) || $0.allSatisfy(\.isNumber) }
            }.map { ($0.day, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
    }
}

// MARK: - Learning them

extension OwnWords {
    /// One day of a library, as its photos look.
    struct Look: Sendable {
        /// The middle of its photos' scenes, each at unit length.
        var scene: [Float]
        var photos: Int
        /// The middle of where they were taken.
        var place: (lat: Double, lon: Double)?
        /// The first names of whoever is in two of them at least, lowercased.
        var people: Set<String> = []
    }

    struct Example: Sendable {
        let day: String
        let name: String
    }

    /// What the names say about the days without one, and how the same rules
    /// did on the days that have one.
    struct Learned: Sendable {
        var names: [String: String] = [:]
        /// Named days asked again with their name hidden, and how many came
        /// back as something else.
        var checked = 0
        var wrong = 0
        /// What the names and albums were when it looked. See `isDue`.
        var state = ""
    }

    /// How alike two days have to look, from 0 for any two days of this
    /// library to 1, at a place that isn't an everyday one. Measured on six
    /// made-up libraries of 1,400 days, their photos 8,190 real ones with
    /// labels people gave them (2026-12-31): of 211 days named at places of
    /// their own, 202 were what the name said and 2 were nothing like it, and
    /// four in ten of the days there were to find were found. Without a place
    /// to go by, half of what was named at home was only something like it, at
    /// any bar worth having, so looks alone never name a day.
    static let alike: Float = 0.6
    /// The same where all there is to go by is who's in it.
    static let alikeAnywhere: Float = 0.75
    /// Days with fewer photos than this look like whatever is in them.
    static let fewestPhotos = 4
    /// A place says something where no more than this share of the library's
    /// days were there: not the kitchen.
    static let elsewhere = 0.25
    static let samePlace = 400.0

    /// `open` are the days that may take a name. `knows` is everybody's first
    /// name, for a name that has one in it.
    static func learn(
        _ examples: [Example], looks: [String: Look], open: Set<String>, knows: Set<String>
    ) -> Learned {
        var learned = Learned()
        let examples = examples.filter { looks[$0.day] != nil }
        let kinds = Dictionary(grouping: examples.filter { isAKindOfDay($0.name) }, by: { key($0.name) })
            .filter { Set($0.value.map(\.day)).count >= 2 }
        guard !kinds.isEmpty, let size = looks.values.first?.scene.count,
              looks.values.allSatisfy({ $0.scene.count == size }) else { return learned }

        // Every day of one family's looks alike next to a stranger's, so each
        // is measured by how it differs from their ordinary one.
        var middle = [Float](repeating: 0, count: size)
        for look in looks.values { for i in 0..<size { middle[i] += look.scene[i] } }
        for i in 0..<size { middle[i] /= Float(looks.count) }
        func unit(_ vector: [Float]) -> [Float] {
            let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return length > 0 ? vector.map { $0 / length } : vector
        }
        let scenes = looks.mapValues { look in unit(zip(look.scene, middle).map { $0 - $1 }) }
        func center(_ days: [String]) -> [Float] {
            var sum = [Float](repeating: 0, count: size)
            for day in days { if let scene = scenes[day] { for i in 0..<size { sum[i] += scene[i] } } }
            return unit(sum)
        }
        func likeness(_ a: [Float], _ b: [Float]) -> Float {
            var dot: Float = 0
            for i in 0..<size { dot += a[i] * b[i] }
            return dot
        }

        /// What days called this have in common, besides how they look.
        struct Kind {
            var center: [Float]
            var place: (lat: Double, lon: Double)?
            /// How alike a day has to look, or nil where nothing but looks
            /// sets it apart: a "Taco Night" at home looks like every other
            /// supper, however often it's typed.
            var bar: Float?
            /// Days of the week it can be, or nil for any.
            var weekdays: Set<Int>?
            var names: Set<String>
        }
        func weekday(_ day: String) -> Int? { CivilDay.number(day).map { (($0 % 7) + 7) % 7 } }
        let weekend = Set(["2026-12-26", "2026-12-27"].compactMap(weekday))
        func isUsual(_ days: Int, of all: Int) -> Bool { Double(days) > elsewhere * Double(all) }
        func near(_ a: (lat: Double, lon: Double), _ b: (lat: Double, lon: Double)) -> Bool {
            EventScope.meters(a, b) <= samePlace
        }
        // Where the family usually is: home, mostly, where any day could be
        // anything. Counted by squares first, which is quick.
        let located = looks.values.compactMap(\.place)
        var usual: [(lat: Double, lon: Double)] = []
        for (_, here) in Dictionary(grouping: located, by: { "\(Int(($0.lat * 100).rounded())),\(Int(($0.lon * 100).rounded()))" })
        where here.count * 20 >= located.count {
            let spot = here[here.count / 2]
            if isUsual(located.count { near($0, spot) }, of: located.count) { usual.append(spot) }
        }
        func isOut(_ day: String) -> Bool {
            guard let place = looks[day]?.place else { return false }
            return !usual.contains { near($0, place) }
        }
        func kind(_ name: String, _ days: [String]) -> Kind {
            let places = days.compactMap { looks[$0]?.place }
            let spot = places.count == days.count && places.allSatisfy { near($0, places[0]) } ? places.first : nil
            // Three Tuesdays are a Tuesday thing, and three weekend days a
            // weekend one.
            let on = Set(days.compactMap(weekday))
            let weekdays = days.count < 3 ? nil : on.isSubset(of: weekend) ? weekend : on.count == 1 ? on : nil
            // "Emma's Recital" is only ever a day with Emma in it.
            let names = Set(key(name.replacingOccurrences(of: "'s", with: "").replacingOccurrences(of: "’s", with: ""))
                .split(separator: " ").map(String.init)).intersection(knows)
            let isTheirs = !names.isEmpty && !isUsual(looks.values.count { $0.people.isSuperset(of: names) }, of: looks.count)
            return Kind(
                center: center(days), place: spot,
                bar: spot != nil && days.allSatisfy(isOut) ? alike
                    : isTheirs && days.count >= 2 ? alikeAnywhere : nil,
                weekdays: weekdays, names: names
            )
        }
        func fits(_ day: String, _ kind: Kind) -> Float? {
            guard let look = looks[day], let scene = scenes[day], look.photos >= fewestPhotos,
                  look.people.isSuperset(of: kind.names) else { return nil }
            if let place = kind.place {
                guard let there = look.place, near(there, place) else { return nil }
            }
            if let weekdays = kind.weekdays, let on = weekday(day), !weekdays.contains(on) { return nil }
            return likeness(scene, kind.center)
        }

        let named = Dictionary(examples.map { ($0.day, $0.name) }, uniquingKeysWith: { first, _ in first })
        var best: [String: (name: String, likeness: Float)] = [:]
        for (id, same) in kinds.sorted(by: { $0.key < $1.key }) {
            let days = Array(Set(same.map(\.day))).sorted()
            let latest = same.max { $0.day < $1.day }!.name
            let all = kind(latest, days)
            // Two days are a pattern with a place to go by, and three without.
            guard let bar = all.bar, days.count >= (bar > alike ? 3 : 2) else { continue }

            // Would the others have named each of them the same?
            var found = 0
            for day in days {
                guard let score = fits(day, kind(latest, days.filter { $0 != day })) else { continue }
                if score >= bar { found += 1 }
            }
            learned.checked += days.count
            guard found * 2 >= days.count else { continue }
            // And the days they'd have named that the owner calls something
            // else. A day more like one of those is left alone, and so is
            // everything once there are more than a few of them.
            let others = named.filter { day, name in key(name) != id && (fits(day, all) ?? 0) >= bar }.map(\.key)
            learned.checked += others.count
            learned.wrong += others.count
            guard others.count * 2 <= days.count else { continue }
            let unlike = others.compactMap { scenes[$0] }

            let hasYear = same.filter { yearless($0.name).hadYear }.count * 2 >= same.count
            for day in open where named[day] == nil {
                guard let score = fits(day, all), score >= bar, score > (best[day]?.likeness ?? 0),
                      let scene = scenes[day], unlike.allSatisfy({ likeness(scene, $0) < score }) else { continue }
                best[day] = (yearless(latest).name + (hasYear ? " \(day.prefix(4))" : ""), score)
            }
        }
        learned.names = best.mapValues(\.name)
        return learned
    }

    // MARK: Keeping up

    /// Whether anything typed or made since the last look could teach
    /// something, or a day has gone by with more photos in it.
    static func isDue(
        _ person: SelfChecker.Person, last: SelfCheck?, on sql: any SQLDatabase
    ) async throws -> Bool {
        guard let last, last.isFresh else { return true }
        return try await state(of: person, on: sql) != last.of
    }

    /// The names and albums there are, as one short value that any change to
    /// them changes, a name taken back off as much as one typed.
    private static func state(of person: SelfChecker.Person, on sql: any SQLDatabase) async throws -> String {
        struct Row: Decodable { let state: String }
        return try await sql.raw("""
            SELECT md5(concat(
                (SELECT string_agg(concat_ws('|', year, month, day, name), ',' ORDER BY year, month, day, name)
                 FROM occasion_names WHERE user_id = \(bind: person.id) AND space_id = \(bind: person.spaceID)),
                '#',
                (SELECT string_agg(concat_ws('|', id, updated_at, name), ',' ORDER BY id)
                 FROM albums WHERE owner_user_id = \(bind: person.id))
            )) AS state
            """).first(decoding: Row.self)?.state ?? ""
    }

    /// What one person's names say about the rest of their library. Reads only.
    static func learn(_ person: SelfChecker.Person, on sql: any SQLDatabase) async throws -> Learned {
        // Read first, so a name typed while it looks is seen next time.
        let state = try await state(of: person, on: sql)
        var learned = try await look(person, on: sql)
        learned.state = state
        return learned
    }

    private static func look(_ person: SelfChecker.Person, on sql: any SQLDatabase) async throws -> Learned {
        struct NameRow: Decodable { let month: Int; let day: Int; let year: Int; let name: String }
        struct TripRow: Decodable { let kind: String; let key: String; let holiday: Bool }
        let typed = try await sql.raw("""
            SELECT month, day, year, name FROM occasion_names
            WHERE user_id = \(bind: person.id) AND space_id = \(bind: person.spaceID) AND year IS NOT NULL
            """).all(decoding: NameRow.self)
        let made = try await albums(spaceID: person.spaceID, userID: person.id, on: sql)
        // A trip's name is a trip's, and a holiday is the calendar's.
        let kept = try await sql.raw("""
            SELECT kind, key, is_holiday AS holiday FROM curated_albums
            WHERE user_id = \(bind: person.id) AND space_id = \(bind: person.spaceID)
              AND (kind = 'trip' OR is_holiday) AND NOT hidden
            """).all(decoding: TripRow.self)
        let trips = Set(kept.filter { !$0.holiday }.flatMap { CollectionsController.days(inKey: $0.key) })
        let holidays = Set(kept.filter(\.holiday).flatMap { CollectionsController.days(inKey: $0.key) })

        var examples = typed.map {
            Example(day: CollectionsController.key(year: $0.year, month: $0.month, day: $0.day), name: $0.name)
        }
        let already = Set(examples.map(\.day))
        examples += made.filter { !already.contains($0.key) }.map { Example(day: $0.key, name: $0.value) }
        examples.removeAll { trips.contains($0.day) }
        // Nothing said twice, so nothing to learn: the usual case, and it
        // costs three small reads.
        guard Dictionary(grouping: examples.filter { isAKindOfDay($0.name) }, by: { key($0.name) })
            .values.contains(where: { $0.count >= 2 }) else { return Learned() }

        let looks = try await looks(person, on: sql)
        struct Name: Decodable { let name: String }
        let knows = Set(try await sql.raw("""
            SELECT name FROM people WHERE user_id = \(bind: person.id) AND name IS NOT NULL AND NOT hidden
            """).all(decoding: Name.self).map { CollectionsController.firstName($0.name).lowercased() })
        let open = Set(looks.keys).subtracting(trips).subtracting(holidays)
        return learn(examples, looks: looks, open: open, knows: knows)
    }

    /// The most of one day's photos worth reading for how it looked.
    static let mostPhotos = 40

    /// How each day of a library looks. Which photos first, and then their
    /// scenes a few hundred at a time: one is three kilobytes, and a library
    /// has tens of thousands.
    private static func looks(_ person: SelfChecker.Person, on sql: any SQLDatabase) async throws -> [String: Look] {
        struct Photo: Decodable {
            let sha256: String
            let day: String
            let model: String
            let lat: Double?
            let lon: Double?
        }
        struct Scene: Decodable { let sha256: String; let frames: Int; let scene: Data }
        struct Seen: Decodable { let day: String; let name: String }
        let local = TimelineController.localTime
        // Each file once, from this library's own copy of it.
        let photos = try await sql.raw("""
            SELECT DISTINCT ON (a.sha256) a.sha256, to_char(\(unsafeRaw: local), 'YYYY-MM-DD') AS day,
                   COALESCE(substring(n.models from 'scene=([^ ,;]+)'), '') AS model, a.lat, a.lon
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            JOIN nas_analysis n ON n.user_id = \(bind: person.id) AND n.sha256 = a.sha256
                               AND n.status = 'done' AND n.scene IS NOT NULL AND n.frames > 0
            LEFT JOIN nas_observations o ON o.user_id = n.user_id AND o.sha256 = n.sha256
            WHERE sa.space_id = \(bind: person.spaceID) AND sa.deleted_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
              AND NOT COALESCE('utility' = ANY(o.tags), false)
            ORDER BY a.sha256, a.id
            """).all(decoding: Photo.self)

        // While a new model reads the library again there are two kinds of
        // scene in it, which can't be compared: the one most of it has.
        let model = Dictionary(grouping: photos, by: \.model).max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.key
        var dayOf: [String: String] = [:]
        var places: [String: (lat: Double, lon: Double)] = [:]
        for (day, all) in Dictionary(grouping: photos.filter { $0.model == model }, by: \.day) {
            // Hashes come in no order of time, so the first few are any few.
            for photo in all.prefix(mostPhotos) { dayOf[photo.sha256] = day }
            let lats = all.compactMap(\.lat).filter(\.isFinite).sorted(), lons = all.compactMap(\.lon).filter(\.isFinite).sorted()
            if !lats.isEmpty, !lons.isEmpty { places[day] = (lats[lats.count / 2], lons[lons.count / 2]) }
        }

        var looks: [String: Look] = [:]
        var size: Int?
        let wanted = dayOf.keys.sorted()
        for start in stride(from: 0, to: wanted.count, by: 400) {
            let some = Array(wanted[start..<min(start + 400, wanted.count)])
            let scenes = try await sql.raw("""
                SELECT sha256, frames, scene FROM nas_analysis
                WHERE user_id = \(bind: person.id) AND sha256 = ANY(\(bind: some)::text[]) AND scene IS NOT NULL
                """).all(decoding: Scene.self)
            for row in scenes {
                let floats = row.scene.littleEndianFloats()
                guard let day = dayOf[row.sha256], row.frames > 0, !floats.isEmpty, floats.count % row.frames == 0,
                      floats.count / row.frames == size ?? floats.count / row.frames else { continue }
                let length = floats.count / row.frames
                size = length
                var look = looks[day] ?? Look(scene: [Float](repeating: 0, count: length), photos: 0, place: places[day])
                // A video counts once, by all of its frames.
                for frame in 0..<row.frames {
                    let one = floats[(frame * length)..<((frame + 1) * length)]
                    let size = one.reduce(0) { $0 + $1 * $1 }.squareRoot()
                    guard size > 0, size.isFinite else { continue }
                    let scale = 1 / (size * Float(row.frames))
                    for (i, x) in one.enumerated() { look.scene[i] += x * scale }
                }
                look.photos += 1
                looks[day] = look
            }
            // The app's requests come first.
            try await Task.sleep(for: .milliseconds(20))
        }
        for (day, look) in looks {
            let scale = 1 / Float(max(1, look.photos))
            looks[day]?.scene = look.scene.map { $0 * scale }
        }
        let seen = try await sql.raw("""
            SELECT to_char(\(unsafeRaw: local), 'YYYY-MM-DD') AS day, p.name
            FROM person_faces pf
            JOIN people p ON p.id = pf.person_id AND p.name IS NOT NULL AND NOT p.hidden
            JOIN assets a ON a.sha256 = pf.sha256
            JOIN space_assets sa ON sa.asset_id = a.id AND sa.space_id = \(bind: person.spaceID)
                                AND sa.deleted_at IS NULL
            WHERE pf.user_id = \(bind: person.id) AND pf.state IN ('auto', 'confirmed')
            GROUP BY 1, p.id, p.name
            HAVING count(DISTINCT a.sha256) >= 2
            """).all(decoding: Seen.self)
        for row in seen { looks[row.day]?.people.insert(CollectionsController.firstName(row.name).lowercased()) }
        return looks
    }

    /// How much there was to learn from. Less of it by the time the names are
    /// saved means somebody deleted what was read, or turned People off, while
    /// it was looking.
    struct Basis: Decodable, Sendable {
        let read: Int
        let people: Int

        static func of(_ person: SelfChecker.Person, on sql: any SQLDatabase) async throws -> Basis {
            try await sql.raw("""
                SELECT (SELECT count(*) FROM nas_analysis WHERE user_id = \(bind: person.id))::int AS read,
                       (SELECT count(*) FROM people WHERE user_id = \(bind: person.id) AND name IS NOT NULL)::int AS people
                """).first(decoding: Basis.self) ?? Basis(read: 0, people: 0)
        }
    }

    /// Puts what was learned where the page reads it, in place of what was
    /// there. False, and nothing saved, when what it was learned from has been
    /// deleted since: the next look starts over from what's left.
    ///
    /// On one connection, for the transaction. `SelfCheck.forget` writes the
    /// same row of `users` before it deletes the names, so it either finishes
    /// first and is seen here, or waits and deletes what this saved.
    static func save(
        _ learned: Learned, from basis: Basis, for person: SelfChecker.Person, on sql: any SQLDatabase
    ) async throws -> Bool {
        try await sql.raw("BEGIN").run()
        do {
            try await sql.raw("SELECT 1 FROM users WHERE id = \(bind: person.id) FOR UPDATE").run()
            let now = try await Basis.of(person, on: sql)
            guard now.read >= basis.read, now.people >= basis.people else {
                try await sql.raw("ROLLBACK").run()
                return false
            }
            try await write(learned, for: person, on: sql)
            try await sql.raw("COMMIT").run()
            return true
        } catch {
            try? await sql.raw("ROLLBACK").run()
            throw error
        }
    }

    private static func write(_ learned: Learned, for person: SelfChecker.Person, on sql: any SQLDatabase) async throws {
        let names = learned.names.sorted { $0.key < $1.key }
        try await sql.raw("""
            WITH now AS (
                SELECT * FROM unnest(\(bind: names.map(\.key))::text[], \(bind: names.map(\.value))::text[]) AS v(day, name)
            ), gone AS (
                DELETE FROM learned_names l
                WHERE l.user_id = \(bind: person.id) AND l.space_id = \(bind: person.spaceID)
                  AND NOT EXISTS (SELECT 1 FROM now WHERE now.day = l.day)
            )
            INSERT INTO learned_names (user_id, space_id, day, name)
            SELECT \(bind: person.id), \(bind: person.spaceID), day, name FROM now
            ON CONFLICT (user_id, space_id, day) DO UPDATE SET name = EXCLUDED.name, learned_at = now()
            WHERE learned_names.name <> EXCLUDED.name
            """).run()
        var check = SelfCheck(state: .on, checked: learned.checked, wrong: learned.wrong)
        check.of = learned.state
        try await SelfCheck.save([SelfCheck.words: check], for: person.id, on: sql)
    }
}
