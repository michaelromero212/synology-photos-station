import FrameStationAPI
import Foundation

// MARK: - A season is one album
//
// Nine Saturdays of soccer were nine cards called "Jack's Soccer Game", and
// what a family remembers is the season. So games of one sport that are
// plainly the same person's, a few weeks apart at most, become one album,
// "Jack's Soccer Season 2025", which opens on the games and nothing else from
// those weeks. Three years of them are a card in Over the Years.
//
// Worked out as the page is drawn and never saved, since it stands on who
// People says is playing: with People off, or the name taken back, each game
// is its own album again, exactly as it was kept.

/// One person's season of one sport.
struct SportSeason: Sendable {
    let tag: String
    let player: CollectionsController.Presence
    /// The game days, in order.
    let days: [String]

    var key: String { Self.key(of: days) }

    /// The sports that have seasons, as a title says each, and what one time
    /// of it is called.
    static let sports: [String: (name: String, times: String)] = [
        "soccer": ("Soccer", "games"), "baseball": ("Baseball", "games"), "softball": ("Softball", "games"),
        "basketball": ("Basketball", "games"), "football": ("Football", "games"),
        "volleyball": ("Volleyball", "games"), "hockey": ("Hockey", "games"),
        "tennis": ("Tennis", "matches"), "gymnastics": ("Gymnastics", "meets"),
    ]

    // MARK: Bars

    /// This many days of it, and of those this many plainly theirs.
    static let fewest = 3
    static let fewestPlain = 2
    /// Two games farther apart than this are two seasons.
    static let pause = 28
    /// A tournament over a long weekend isn't a season, and nor is a year of
    /// it without a break.
    static let shortest = 14
    static let longest = 215

    // MARK: Its key

    /// "2025-09-06..2025-11-01~0,7,14,56": the days it runs between, and how
    /// far into it each game was. The apps only carry a key back here, and
    /// read its first day, so one that opened albums before there were seasons
    /// opens these too.
    static func key(of days: [String]) -> String {
        guard let first = days.first, let last = days.last, let start = CivilDay.number(first) else {
            return days.first ?? ""
        }
        let offsets = days.compactMap(CivilDay.number).map { String($0 - start) }
        return "\(first)..\(last)~\(offsets.joined(separator: ","))"
    }

    static func isSeason(_ key: String) -> Bool { key.contains("~") }

    /// The days a season's key holds. Nil for any other key.
    static func days(inKey key: String) -> [String]? {
        guard let mark = key.firstIndex(of: "~") else { return nil }
        let ends = String(key[..<mark]).components(separatedBy: "..")
        guard ends.count == 2, let first = CivilDay.number(ends[0]), let last = CivilDay.number(ends[1]) else { return [] }
        let offsets = Set(key[key.index(after: mark)...].split(separator: ",").prefix(400).compactMap { Int($0) })
        // The key comes back from an app, so nothing in it is taken on trust.
        return offsets.filter { $0 >= 0 && $0 <= last - first }.sorted().map { CivilDay.stamp(first + $0) }
    }

    // MARK: Finding them

    /// Every season there is, by the games and whose each plainly was.
    ///
    /// A game nobody plainly played in, the far side of a field all afternoon,
    /// is part of the season it falls in where no one else the owner named
    /// plays that sport around then. `leaving` are days that are something
    /// else already: a trip's, and one the owner named.
    static func find(
        events: [String: CurationVocabulary.Event], people: CollectionsController.NamedPeople,
        photographed: Set<String>, leaving: Set<String>
    ) -> [SportSeason] {
        struct Game {
            let number: Int
            let day: String
            let player: CollectionsController.Presence?
        }
        var games: [String: [Game]] = [:]
        for (day, event) in events
        where (sports[event.tag] != nil || event.tag == CurationVocabulary.anyGame)
            && photographed.contains(day) && !leaving.contains(day) {
            guard let number = CivilDay.number(day) else { continue }
            let whose = people.whose[day] ?? []
            games[event.tag, default: []].append(
                Game(number: number, day: day, player: whose.count == 1 ? whose[0] : nil)
            )
        }
        /// Whether a game with no plain player could be theirs: they were
        /// there, or no other child of the family was.
        func mayBe(_ player: CollectionsController.Presence, at game: Game) -> Bool {
            let there = people.byDay[game.day] ?? []
            return there.contains { $0.personID == player.personID }
                || !there.contains { CollectionsController.isChildLike($0.relation) }
        }

        var seasons: [SportSeason] = []
        let general = games[CurationVocabulary.anyGame] ?? []
        for (tag, all) in games where sports[tag] != nil {
            let byPlayer = Dictionary(grouping: all.filter { $0.player != nil }, by: { $0.player!.personID })
            let unclear = all.filter { $0.player == nil }
            for (id, theirs) in byPlayer where theirs.count >= fewestPlain {
                guard let player = theirs.first?.player else { continue }
                let rivals = byPlayer.filter { $0.key != id }.values.joined().map(\.number)
                let joining = unclear.filter { game in
                    mayBe(player, at: game) && !rivals.contains { abs($0 - game.number) <= pause }
                }
                for var run in runs(of: (theirs + joining).map(\.number)) {
                    guard run.count >= fewest, let first = run.first, let last = run.last,
                          last - first >= shortest,
                          theirs.count(where: { run.contains($0.number) }) >= fewestPlain
                    else { continue }
                    // A day the photos only say was some game or other,
                    // between two of the season's, with them at it.
                    run += general.filter { game in
                        game.number > first && game.number < last && !run.contains(game.number)
                            && (game.player.map { $0.personID == id }
                                ?? (people.byDay[game.day] ?? []).contains { $0.personID == id })
                    }.map(\.number)
                    seasons.append(SportSeason(tag: tag, player: player, days: run.sorted().map(CivilDay.stamp)))
                }
            }
        }
        return seasons.sorted { ($0.key, $0.tag, $0.player.name) < ($1.key, $1.tag, $1.player.name) }
    }

    /// Days in stretches with no long pause in them. One with no break for
    /// most of a year is parted at its longest.
    private static func runs(of numbers: [Int]) -> [[Int]] {
        var runs: [[Int]] = []
        for number in Set(numbers).sorted() {
            if let last = runs.last?.last, number - last <= pause {
                runs[runs.count - 1].append(number)
            } else {
                runs.append([number])
            }
        }
        func parted(_ run: [Int]) -> [[Int]] {
            guard let first = run.first, let last = run.last, last - first > longest else { return [run] }
            let gaps = zip(run, run.dropFirst()).map { $1 - $0 }
            guard let widest = gaps.indices.max(by: { (gaps[$0], $1) < (gaps[$1], $0) }) else { return [run] }
            return parted(Array(run[...widest])) + parted(Array(run[(widest + 1)...]))
        }
        return runs.flatMap(parted)
    }

    // MARK: Naming them

    /// "2025", or "2024–25" for one that runs over New Year.
    var years: String {
        guard let first = days.first, let last = days.last else { return "" }
        let (from, to) = (first.prefix(4), last.prefix(4))
        return from == to ? String(from) : "\(from)–\(to.suffix(2))"
    }

    /// The part of the year its middle is in, south of the equator the other
    /// way around.
    func partOfYear(isSouth: Bool) -> String {
        let numbers = days.compactMap(CivilDay.number)
        guard let first = numbers.first, let last = numbers.last else { return "" }
        let month = CivilDay.civil((first + last) / 2).month
        let parts = ["Winter", "Spring", "Summer", "Fall"]
        return parts[(month % 12 / 3 + (isSouth ? 2 : 0)) % 4]
    }

    /// Each season's title: whose, what and when, and which part of the year
    /// where they played it twice in one.
    static func titles(of seasons: [SportSeason], south: Set<String>) -> [String: String] {
        func plain(_ season: SportSeason, _ part: String = "") -> String {
            let whose = "\(CollectionsController.firstName(season.player.name))'s"
            let sport = sports[season.tag]?.name ?? ""
            return [whose, part, sport, "Season", season.years].filter { !$0.isEmpty }.joined(separator: " ")
        }
        let same = Dictionary(grouping: seasons, by: { plain($0) })
        var titles: [String: String] = [:]
        for (title, seasons) in same {
            for season in seasons {
                titles[season.key] = seasons.count == 1 ? title
                    : plain(season, season.partOfYear(isSouth: season.days.first.map(south.contains) ?? false))
            }
        }
        return titles
    }

    // MARK: Its card

    /// The season as one album: every game's photos, and its own cover from
    /// among them.
    func card(title: String, isNamed: Bool, rows: [String: CollectionsController.DayRow]) -> CollectionSummary {
        let games = days.compactMap { rows[$0] }
        let numbers = days.compactMap(CivilDay.number)
        let when = numbers.first.flatMap { first in numbers.last.map { CivilDay.range(first, $0) } }
        let times = Self.sports[tag]?.times ?? "games"
        // Its best first, a game at a time.
        let covers = (0..<2).flatMap { turn in games.reversed().compactMap { $0.coverAssetIDs.dropFirst(turn).first } }
        return CollectionSummary(
            kind: .day, key: key, title: title,
            subtitle: ["\(days.count) \(times)", when].compactMap { $0 }.joined(separator: " · "),
            count: games.reduce(0) { $0 + $1.count },
            coverAssetIDs: Array(covers.prefix(CollectionsController.coverDepth)), isNamed: isNamed
        )
    }
}

/// The page's seasons: which games each took in, and what each is called.
struct Seasons {
    private(set) var all: [(season: SportSeason, card: CollectionSummary)] = []
    /// The games that are part of one, by day.
    private(set) var games: [String: SportSeason] = [:]

    init() {}

    /// `named` are names typed on the first day of one. See `openers`.
    init(
        _ seasons: [SportSeason], rows: [CollectionsController.DayRow], named: [String: String], south: Set<String>
    ) {
        let byDay = Dictionary(rows.map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
        let titles = SportSeason.titles(of: seasons, south: south)
        for season in seasons {
            let name = season.days.first.flatMap { named[$0] }
            all.append((season, season.card(
                title: name ?? titles[season.key] ?? "", isNamed: name != nil, rows: byDay
            )))
            for day in season.days { games[day] = season }
        }
    }

    var isEmpty: Bool { all.isEmpty }

    /// The names typed on a season's card, by the day they're kept under. The
    /// apps save a name on the first day of whatever it was typed on, so one
    /// typed since there were seasons, on a day that opened one with enough
    /// games by then to be shown, is the season's. One from before is that
    /// game's.
    static func openers(
        _ names: CollectionsController.DayNames, events: [String: CurationVocabulary.Event], leaving: Set<String>
    ) -> [String: String] {
        guard let since = names.seasonsSince else { return [:] }
        return names.once.filter { day, _ in
            guard let tag = events[day]?.tag, SportSeason.sports[tag] != nil, !leaving.contains(day),
                  let typed = names.typed[day], typed > since, let first = CivilDay.number(day) else { return false }
            let ends = first + SportSeason.longest
            let later = events.compactMap { other, event -> Int? in
                guard event.tag == tag, let number = CivilDay.number(other), number > first, number <= ends else { return nil }
                return number
            }.sorted()
            let shown = later.dropFirst(SportSeason.fewest - 2).first
            return shown.map { typed >= Date(timeIntervalSince1970: Double($0) * 86_400) } ?? false
        }
    }

    /// The occasions with each season in place of its games, newest first.
    /// A game somebody named is still its own.
    func folding(_ occasions: [CollectionsController.Occasion], limit: Int) -> [CollectionsController.Occasion] {
        guard !isEmpty else { return Array(occasions.prefix(limit)) }
        let rest = occasions.filter { !holds($0) }
        let cards = all.map { season, card in
            CollectionsController.Occasion(
                summary: card,
                // One season of a sport each on the page, as with Christmases.
                occasion: "\(season.player.personID) \(season.tag)", isEvent: true, season: season
            )
        }
        return Array((rest + cards).sorted { $0.summary.key > $1.summary.key }.prefix(limit))
    }

    /// Whether a card is one of a season's games.
    func holds(_ occasion: CollectionsController.Occasion) -> Bool {
        guard occasion.isEvent, !occasion.summary.isNamed, occasion.season == nil else { return false }
        return CollectionsController.days(inKey: occasion.summary.key).allSatisfy { games[$0] != nil }
    }

    // MARK: Over the Years

    /// A sport somebody plays year after year: three years of it at least.
    func traditions(today: Int, ended: (Int) -> Bool) -> [Tradition] {
        Dictionary(grouping: all, by: { "\($0.season.tag):\($0.season.player.personID.uuidString.lowercased())" })
            .compactMap { id, found -> Tradition? in
                let years = Set(found.compactMap { Int($0.season.days.first?.prefix(4) ?? "") })
                guard years.count >= 3, let first = years.min(), let last = years.max(), let one = found.first?.season,
                      let sport = SportSeason.sports[one.tag]?.name else { return nil }
                let cards = found.map(\.card).sorted { $0.key > $1.key }
                let starts = cards.compactMap { CivilDay.number(String($0.key.prefix(10))) }
                let isOver = starts.first.map(ended) ?? false
                let next = isOver ? nil : starts.prefix(2).compactMap { Self.next($0, after: today) }.min()
                return Tradition(
                    id: "season:\(id)",
                    title: "\(CollectionsController.firstName(one.player.name))'s \(sport) Seasons",
                    subtitle: "\(years.count) years · \(first)–\(last)",
                    count: cards.reduce(0) { $0 + $1.count },
                    coverAssetIDs: CollectionsController.rotated(cards, by: CollectionsController.coverTurn)
                        .compactMap(\.coverAssetIDs.first),
                    years: Array(cards.prefix(YearlyPatterns.yearLimit).reversed()),
                    next: next.map(CivilDay.stamp), naming: nil
                )
            }
    }

    /// Whoever each season's cards are about, for their covers.
    func whose(_ tradition: Tradition) -> [String: [UUID]] {
        var named: [String: [UUID]] = [:]
        for (season, card) in all where tradition.years.contains(where: { $0.key == card.key }) {
            named[card.key] = [season.player.personID]
            named[tradition.id] = [season.player.personID]
        }
        return named
    }

    /// The same date in the year ahead.
    static func next(_ start: Int, after today: Int) -> Int? {
        let (_, month, day) = CivilDay.civil(start)
        let year = CivilDay.civil(today).year
        return (year...year + 1).lazy
            .filter { CivilDay.isValid(year: $0, month: month, day: day) }
            .map { CivilDay.number(year: $0, month: month, day: day) }
            .first { $0 > today }
    }
}

extension YearlyPatterns {
    /// Without the yearly games a season's card now has: "Soccer game · Every
    /// October" was that season, seen a week at a time.
    mutating func leave(_ seasons: Seasons) {
        guard !seasons.isEmpty else { return }
        patterns = patterns.compactMap { pattern in
            guard case .event(let tag) = pattern.source,
                  SportSeason.sports[tag] != nil || tag == CurationVocabulary.anyGame else { return pattern }
            var rest = pattern
            rest.members.removeAll { $0.contains { seasons.games[$0] != nil } }
            return Set(rest.members.compactMap { $0.first?.prefix(4) }).count >= 3 ? rest : nil
        }
    }
}
