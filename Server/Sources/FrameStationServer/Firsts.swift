import FrameStationAPI
import Foundation

// MARK: - The first time
//
// A baby's first Christmas is the one Christmas nobody files under
// "Christmas". The page knows it when it knows when they were born: by the
// cakes of later years (`Births`), or because they turned up in the photos the
// week the photos show a new baby. Never by turning up alone. A child who
// joined the family at six, or a niece first photographed at three, had her
// first Christmas somewhere else.

/// What the children of the family did for the first time.
struct Firsts: Sendable {
    /// When each was born, by day number, where that's known.
    private(set) var born: [UUID: Int] = [:]
    /// The first day each was photographed.
    private var arrived: [UUID: Int] = [:]
    /// The first day each was at each kind of outing, trips counted.
    private var earliest: [String: [UUID: Int]] = [:]

    /// The holidays whose first is worth saying.
    static let holidays: Set<String> = [
        "Christmas", "Christmas Eve", "Christmas Day", "Thanksgiving", "Easter", "Halloween", "Fourth of July",
    ]
    /// And the outings, as a title says each.
    static let outings: [String: String] = [
        "beach": "Beach Day", "snow": "Snow Day", "pool": "Pool Day", "zoo": "Trip to the Zoo",
        "aquarium": "Trip to the Aquarium", "pumpkin_patch": "Pumpkin Patch", "egg_hunt": "Egg Hunt",
        "camping": "Camping Trip", "amusement_park": "Theme Park", "county_fair": "County Fair",
        "parade": "Parade", "ice_skating": "Time Ice Skating",
    ]
    /// How old a child can be for one of those to be a milestone rather than
    /// the first time anyone photographed it.
    static let outingAge = 2 * 365 + 60
    /// A new baby photographed this soon after the photos first have them.
    static let newborn = 30

    init() {}

    init(
        people: CollectionsController.NamedPeople, events: [String: CurationVocabulary.Event],
        evidence: [String: CollectionsController.DayEvidence]
    ) {
        for (id, first) in people.firstDay { arrived[id] = CivilDay.number(first) }
        for (id, birth) in people.births.known { born[id] = birth.number }
        let babies = events.filter { $0.value.tag == "new_baby" }.keys.compactMap(CivilDay.number)
        if !babies.isEmpty {
            var relations: [UUID: String?] = [:]
            for seen in people.byDay.values { for person in seen { relations[person.personID] = person.relation } }
            for (id, relation) in relations where born[id] == nil {
                let kind = relation.flatMap(Relationship.init(rawValue:))?.kind
                guard kind == .child || kind == .grandchild,
                      let first = CollectionsController.arrival(of: id, people: people),
                      babies.contains(where: { day in
                          (0...Self.newborn).contains(day - first)
                              && people.byDay[CivilDay.stamp(day)]?.contains { $0.personID == id } == true
                      }) else { continue }
                born[id] = first
            }
        }
        guard !born.isEmpty else { return }
        for (day, seen) in people.byDay {
            guard let number = CivilDay.number(day), let shown = evidence[day] else { continue }
            let children = seen.filter { born[$0.personID] != nil }
            guard !children.isEmpty else { continue }
            for tag in Self.outings.keys where shown.count(tag) >= 2 {
                for child in children {
                    earliest[tag, default: [:]][child.personID] = min(earliest[tag]?[child.personID] ?? Int.max, number)
                }
            }
        }
    }

    typealias Found = (title: String, whose: [UUID])

    /// "Emma's First Christmas": the first to come round after she was born,
    /// with her in it.
    func holiday(
        _ name: String, on days: [String], there: CollectionsController.Presences, of count: Int,
        people: CollectionsController.NamedPeople
    ) -> Found? {
        guard !born.isEmpty, Self.holidays.contains(name), let day = days.last.flatMap(CivilDay.number) else { return nil }
        // A run of Christmas Eve and Christmas is Christmas, whichever was
        // the busier.
        let name = name == "Christmas Eve" && days.contains { $0.hasSuffix("-12-25") } ? "Christmas" : name
        return title(name, there.ranked.filter { person in
            guard let birth = born[person.personID], (0...366).contains(day - birth) else { return false }
            // A birthday worked out from cakes is a few weeks either way, so
            // not one they were already in the photos for the year before.
            return arrived[person.personID].map { $0 > day - 360 } == true
                && person.photos >= 2 && person.photos * 6 >= count
        })
    }

    /// "Emma's First Beach Day".
    func outing(
        _ tag: String, on days: [String], there: CollectionsController.Presences, of count: Int
    ) -> Found? {
        guard !born.isEmpty, let what = Self.outings[tag] else { return nil }
        let numbers = days.compactMap(CivilDay.number)
        guard let day = numbers.last else { return nil }
        return title(what, there.ranked.filter { person in
            guard let birth = born[person.personID], (0...Self.outingAge).contains(day - birth) else { return false }
            return earliest[tag]?[person.personID].map(numbers.contains) == true
                && person.photos >= 3 && person.photos * 4 >= count
        })
    }

    /// One child's, or twins'. Two of different ages each having a first that
    /// day is nobody's in particular.
    private func title(_ what: String, _ children: [CollectionsController.Presence]) -> Found? {
        guard let one = children.first else { return nil }
        let births = children.compactMap { born[$0.personID] }
        guard children.count <= 2, let first = births.min(), let last = births.max(), last - first <= Births.together
        else { return nil }
        let names = children.map { CollectionsController.firstName($0.name) }.sorted()
        guard Set(names).count == names.count else { return nil }
        let whose = names.count == 1 ? "\(CollectionsController.firstName(one.name))'s" : "\(names.joined(separator: " & "))'s"
        return ("\(whose) First \(what)", children.map(\.personID))
    }
}
