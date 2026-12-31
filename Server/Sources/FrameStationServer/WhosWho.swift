import FrameStationAPI
import Foundation

// MARK: - What People teaches the page
//
// Every name the owner gives in People says something about years of photos
// at once, and nobody should have to say it twice. Whose cakes have a 4, a 5
// and a 6 on them, one year after another, says when they were born. Who
// turns up on two hundred days says who's close. Three cousins at the lake
// say who the week was with.
//
// Worked out afresh with every page, from the names and the photos as they
// are, and never saved: a name taken back, or a face said to be someone else,
// changes what follows from it on the next visit. Relationships are the
// owner's to say, and none is ever worked out.

/// When people were born, where their birthday cakes say so.
///
/// One party's cake is `writtenAge`, and needs two photos of its number. This
/// is the pattern over the years: a number that goes up by one each year,
/// at the same time of year, is an age, and a price tag, a street number or a
/// sibling's candle isn't. It says how old they turned in the years nobody
/// photographed the number, and it doesn't need a relationship: a nephew the
/// owner only named is turning 6 all the same.
struct Births: Sendable {
    /// One person's, and what says so.
    struct Birth: Sendable {
        /// The day, by the middle of what the parties imply. Parties fall on
        /// weekends, so it's near the date rather than the date.
        let number: Int
        /// The years whose cakes agree on it.
        let years: Set<Int>
    }

    private(set) var known: [UUID: Birth] = [:]

    /// Two cakes agree when the days they imply are this close, which is as
    /// far as a party wanders from one year to the next.
    static let together = 45
    /// An age nobody minds having written over an album.
    static let ages = 1...21

    init() {}

    /// `writing` is what each party's photos had written in them, by day, for
    /// the person whose party it was.
    init(
        parties: [String: CollectionsController.Presence], people: CollectionsController.NamedPeople
    ) {
        struct Said {
            let birth: Int
            let year: Int
            let photos: Int
        }
        var said: [UUID: [Said]] = [:]
        var who: [UUID: CollectionsController.Presence] = [:]
        for (day, person) in parties where CollectionsController.mayHaveAge(person) {
            who[person.personID] = person
            guard let party = CivilDay.number(day) else { continue }
            let numbers = CollectionsController.numbers(writtenFor: person, on: [day], people: people)
            for (number, photos) in numbers
            where !CollectionsController.isTooYoung(number, for: person, on: day, people: people) {
                said[person.personID, default: []].append(Said(
                    birth: party - Int((Double(number) * 365.2425).rounded()),
                    year: CivilDay.civil(party).year, photos: photos
                ))
            }
        }
        for (id, all) in said {
            guard let person = who[id] else { continue }
            let isChild = CollectionsController.isChildLike(person.relation)
            // A baby who arrived in the photos says it once more.
            let arrived = isChild ? CollectionsController.arrival(of: id, people: people) : nil
            func agreeing(with middle: Int) -> [Said] { all.filter { abs($0.birth - middle) <= Self.together } }
            func witnesses(_ said: [Said], near middle: Int) -> Int {
                Set(said.map(\.year)).count
                    + (arrived.map { abs($0 - middle) <= Self.together } == true ? 1 : 0)
            }
            let groups = all.map { (middle: $0.birth, said: agreeing(with: $0.birth)) }
                .sorted { a, b in
                    let (left, right) = (witnesses(a.said, near: a.middle), witnesses(b.said, near: b.middle))
                    return left != right ? left > right : a.middle < b.middle
                }
            guard let best = groups.first else { continue }
            let count = witnesses(best.said, near: best.middle)
            // Two answers as good as each other are no answer.
            guard !groups.contains(where: {
                abs($0.middle - best.middle) > 2 * Self.together && witnesses($0.said, near: $0.middle) >= count
            }) else { continue }
            let years = Dictionary(grouping: best.said, by: \.year)
            // Someone the owner hasn't said is a child could be forty, with
            // whatever a phone made of the candles: it takes more.
            let plain = years.values.count { $0.contains { $0.photos >= 2 } }
            guard isChild ? count >= 2 : years.count >= 3 || plain >= 2 else { continue }
            let births = best.said.map(\.birth).sorted()
            known[id] = Birth(number: births[births.count / 2], years: Set(years.keys))
        }
    }

    /// How old they turned at a party on `day`. Nil where the day isn't near
    /// their birthday.
    func age(of person: UUID, on day: String) -> Int? {
        guard let birth = known[person], let party = CivilDay.number(day) else { return nil }
        let days = Double(party - birth.number)
        let years = (days / 365.2425).rounded()
        guard Self.ages.contains(Int(years)), abs(days - years * 365.2425) <= Double(Self.together) else { return nil }
        return Int(years)
    }

    /// Whether the cakes of at least two other years say how old they were on
    /// `day`: more than any one cake can.
    func isSure(of person: UUID, on day: String) -> Bool {
        guard let birth = known[person], let year = Int(day.prefix(4)) else { return false }
        return birth.years.subtracting([year]).count >= 2
    }
}

extension CollectionsController {
    /// Someone whose age belongs in a title: a child of the family, or a
    /// person the owner has only named, called family or called a friend,
    /// where the cakes themselves say they're young (`Births`). Never the
    /// owner, a partner, a parent or anyone else who is grown by what the
    /// owner said they are.
    static func mayHaveAge(_ person: Presence) -> Bool {
        guard !person.isMe else { return false }
        guard let kind = person.relation.flatMap(Relationship.init(rawValue:))?.kind else { return true }
        return isChildLike(person.relation) || kind == .family || kind == .friend
    }

    /// The day a child of the family arrived: the first day they were
    /// photographed, where the library had been going at least two months by
    /// then and so would have shown them sooner.
    static func arrival(of person: UUID, people: NamedPeople) -> Int? {
        guard let first = people.firstDay[person].flatMap(CivilDay.number),
              let start = people.libraryFirstDay.flatMap(CivilDay.number), first - start >= 60
        else { return nil }
        return first
    }

    /// The numbers written in a party's photos of the cake, and how many
    /// photos show each: over the photos of whoever's party it was, or of no
    /// one the owner named, so a sibling's cake at the same party doesn't
    /// count. Never a 4 on the Fourth of July, the day's own "Happy 4th".
    static func numbers(writtenFor person: Presence, on days: [String], people: NamedPeople) -> [Int: Int] {
        var photos: [Int: Int] = [:]
        for day in days {
            for photo in people.writing[day] ?? []
            where photo.people.isEmpty || photo.people.contains(person.personID) {
                for number in photo.numbers where !(number == 4 && day.hasSuffix("-07-04")) {
                    photos[number, default: 0] += 1
                }
            }
        }
        return photos
    }

    /// Whether they'd been in the library longer than that: a cousin in the
    /// photos since 2019 isn't turning 1 in 2026, whatever a candle looked
    /// like.
    static func isTooYoung(_ age: Int, for person: Presence, on day: String, people: NamedPeople) -> Bool {
        guard let first = people.firstDay[person.personID].flatMap(CivilDay.number),
              let party = CivilDay.number(day) else { return false }
        return Double(age) < (Double(party - first) / 365.2425).rounded(.down)
    }

    // MARK: - Who's close

    /// The owner's own people, by what they said and by how often they're
    /// photographed: whoever is in the photos of at least this many days, and
    /// of a fifth as many as whoever is in the most.
    static let closeDays = 5

    static func closest(byDay: [String: [Presence]]) -> Set<UUID> {
        var days: [UUID: Int] = [:]
        var near = Set<UUID>()
        for seen in byDay.values {
            for person in seen {
                days[person.personID, default: 0] += 1
                let kind = person.relation.flatMap(Relationship.init(rawValue:))?.kind
                if person.isMe || kind.map(nearest.contains) == true { near.insert(person.personID) }
            }
        }
        let most = days.values.max() ?? 0
        return near.union(days.filter { $0.value >= closeDays && $0.value * 5 >= most }.keys)
    }

    private static let nearest: Set<Relationship.Kind> = [
        .partner, .child, .parent, .sibling, .grandparent, .grandchild,
    ]

    // MARK: - Who it was with

    /// Who a card was with, for three people or more, as the family would say
    /// it: "the Cousins", "the Daltons", "the Grandparents". Never a list
    /// of everyone.
    ///
    /// The owner's partner and children are at most things, so where anyone
    /// else was there it's them it was with. Where nobody was, three children
    /// without their other parent are "the Kids", and the whole household
    /// together is every weekend and says nothing.
    ///
    /// By what the owner said people are, and otherwise by the last name most
    /// of them share, where that isn't the owner's own. Nil where neither is
    /// plain.
    static func company(_ there: Presences, of count: Int) -> (phrase: String, people: [Presence])? {
        let regulars = there.ranked.filter { !$0.isMe && $0.photos >= 2 && $0.photos * 5 >= count }
        guard regulars.count >= 3 else { return nil }
        func kind(_ person: Presence) -> Relationship.Kind? {
            person.relation.flatMap(Relationship.init(rawValue:))?.kind
        }
        let household = regulars.filter { kind($0) == .partner || kind($0) == .child }
        let others = regulars.filter { kind($0) != .partner && kind($0) != .child }

        if others.isEmpty {
            return household.allSatisfy { kind($0) == .child } ? ("the Kids", household) : nil
        }
        if others.count <= 2 {
            // Someone's guests, named: in a third of the photos, as one or
            // two people on their own are.
            guard !household.isEmpty, others.allSatisfy({ $0.photos * 3 >= count }) else { return nil }
            let names = others.map { firstName($0.name) }
            return Set(names).count == names.count ? (names.joined(separator: " and "), others) : nil
        }
        let kinds = Set(others.map(kind))
        if kinds.count == 1, let one = kinds.first.flatMap({ $0 }), let word = together[one] { return (word, others) }

        let mine = Set((there.ranked.filter(\.isMe) + household).compactMap { surname($0.name) })
        let surnames = Dictionary(grouping: others.compactMap { surname($0.name) }, by: { $0 })
        if let shared = surnames.max(by: { ($0.value.count, $1.key) < ($1.value.count, $0.key) }),
           shared.value.count >= 3 || shared.value.count == others.count,
           shared.value.count * 3 >= others.count * 2, !mine.contains(shared.key) {
            return ("the \(plural(shared.key))", others.filter { surname($0.name) == shared.key })
        }
        return others.allSatisfy { kind($0).map { $0 != .friend } ?? false } ? ("the Family", others) : nil
    }

    private static let together: [Relationship.Kind: String] = [
        .cousin: "the Cousins", .nieceOrNephew: "the Nieces and Nephews", .grandchild: "the Grandkids",
        .grandparent: "the Grandparents", .friend: "Friends", .inLaw: "the In-Laws",
    ]

    /// "the Daltons", "the Joneses".
    static func plural(_ surname: String) -> String {
        let lower = surname.lowercased()
        return ["s", "x", "z", "ch", "sh"].contains(where: lower.hasSuffix) ? surname + "es" : surname + "s"
    }
}
