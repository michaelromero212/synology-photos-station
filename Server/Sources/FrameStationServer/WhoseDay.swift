import FrameStationAPI
import Foundation
import SQLKit

// MARK: - Whose day it was
//
// A birthday party is somebody's, and the photos usually say whose: whoever
// blew the candles out, or sat behind the cake. So is a graduation, by who
// wore the cap and gown, and a wedding.
//
// Read from what the NAS already keeps: everyone's face in each photo, how
// much of the photo it takes up, and what the photo shows. Being in the photo
// says someone was there. Being who the photo is *of*, alone in it or plainly
// the nearest to the camera, says more, and more again in a photo of the
// moment itself. A birthday comes round, so the parties of other years back
// one up, or rule it out.
//
// Nothing rather than wrong, always. Twins, a friend the owner hasn't named
// sitting behind the cake, a parent as near the camera as the child: each
// leaves the title as it was.

/// Someone in an event's photos, as the owner named them or didn't.
struct Someone: Sendable, Equatable {
    let id: UUID
    /// What the owner calls them. Nil for a face the NAS has seen often enough
    /// to know again that has no name, or that the owner took off People. They
    /// are never named, and they do count as who a photo is of.
    let name: String?
    let relation: String?
    let isMe: Bool

    var isChild: Bool { CollectionsController.isChildLike(relation) }
}

/// One photo that shows an event, and who's in it.
struct EventShot: Sendable {
    let sha256: String
    /// The moment itself rather than the afternoon around it: the candles
    /// lit, the cap and gown. See `CurationVocabulary.momentTag`.
    let isMoment: Bool
    /// Everyone in it the NAS knows, by the share of the photo their face
    /// takes up.
    var faces: [UUID: Double] = [:]
    /// The biggest face in it that isn't surely one of them.
    var other = 0.0
    /// The biggest that isn't even a maybe: nobody the NAS knows. A face
    /// looking down at the candles is often only a maybe, and that's no
    /// stranger.
    var stranger = 0.0
    /// The most faces in it at once. A video has several frames.
    var crowd = 0

    /// A face taking up this much more of the photo than any other is who the
    /// photo is of. At the same distance a parent's takes up about twice a
    /// small child's, and that says nothing about whose day it is.
    static let nearest = 2.5

    /// Who the photo is of: alone in it, or plainly the nearest.
    var subject: UUID? {
        let ranked = faces.sorted { ($0.value, $0.key.uuidString) > ($1.value, $1.key.uuidString) }
        guard let first = ranked.first else { return nil }
        if crowd <= 1, faces.count == 1 { return first.key }
        let next = max(ranked.dropFirst().first?.value ?? 0, other)
        return next > 0 && first.value >= next * Self.nearest ? first.key : nil
    }

    /// Of someone the NAS doesn't know, by the same rule.
    var isOfStranger: Bool {
        guard stranger > 0 else { return false }
        guard let biggest = faces.values.max() else { return crowd <= 1 }
        return stranger >= biggest * Self.nearest
    }
}

/// How much of an event's photos are someone's.
struct EventSeat: Sendable {
    let person: Someone
    /// Photos they're in.
    var photos = 0
    /// Photos that are of them, and how many of those are of the moment.
    var ofThem = 0
    var moments = 0
    /// Their share of the faces in those photos, by area, added up: the one
    /// the photos are taken of is nearest the camera.
    var prominence = 0.0

    /// One for being there, another for being who the photo is of, and two
    /// more for the moment itself.
    var score: Int { photos + ofThem + 2 * moments }

    static func seats(at shots: [EventShot], people: [UUID: Someone]) -> [EventSeat] {
        var seats: [UUID: EventSeat] = [:]
        for shot in shots {
            let total = shot.faces.values.reduce(0, +)
            for (id, area) in shot.faces {
                guard let person = people[id] else { continue }
                var seat = seats[id] ?? EventSeat(person: person)
                seat.photos += 1
                seat.prominence += total > 0 ? area / total : 1 / Double(shot.faces.count)
                if shot.subject == id {
                    seat.ofThem += 1
                    if shot.isMoment { seat.moments += 1 }
                }
                seats[id] = seat
            }
        }
        return seats.values.sorted {
            ($0.score, $0.photos, $0.prominence, $1.person.id.uuidString)
                > ($1.score, $1.photos, $1.prominence, $0.person.id.uuidString)
        }
    }
}

/// When each person's birthday comes round, by the parties that were plainly
/// theirs.
struct Birthdays: Sendable {
    /// The middle of their parties, as a place in the year, and the years
    /// they were in.
    private var usual: [UUID: (position: Int, years: Set<Int>)] = [:]

    /// Parties this close together, one year to another, are one birthday's:
    /// the weekends either side of it.
    static let together = 7
    /// And a party this close to it is that birthday's.
    static let reach = 10
    /// One this far from it isn't: nobody's birthday moves by six weeks.
    static let elsewhere = 45

    init() {}

    /// `parties` is whose each party plainly was, by day.
    init(parties: [String: UUID]) {
        var held: [UUID: [(year: Int, position: Int)]] = [:]
        for (day, person) in parties {
            guard let place = Self.place(of: day) else { continue }
            held[person, default: []].append(place)
        }
        for (person, parties) in held {
            // The date the most years gather round. Two that gather as many
            // say nothing: one of them is somebody else's.
            let groups = parties.map { middle in
                (at: middle.position, near: parties.filter { CivilDay.distance($0.position, middle.position) <= Self.together })
            }
            func years(_ group: [(year: Int, position: Int)]) -> Set<Int> { Set(group.map(\.year)) }
            guard let best = groups.max(by: {
                (years($0.near).count, $1.at) < (years($1.near).count, $0.at)
            }), years(best.near).count >= 2,
                !groups.contains(where: {
                    CivilDay.distance($0.at, best.at) > Self.reach && years($0.near).count >= years(best.near).count
                })
            else { continue }
            usual[person] = (CivilDay.middle(of: best.near.map(\.position)), years(best.near))
        }
    }

    private static func place(of day: String) -> (year: Int, position: Int)? {
        guard let number = CivilDay.number(day) else { return nil }
        let (year, month, date) = CivilDay.civil(number)
        return (year, CivilDay.position(month: month, day: date))
    }

    /// Whether another year's parties say it's their birthday about now.
    func isDue(_ person: UUID, on day: String) -> Bool {
        guard let known = usual[person], let place = Self.place(of: day) else { return false }
        return CivilDay.distance(known.position, place.position) <= Self.reach
            && known.years.contains { $0 != place.year }
    }

    /// Whether their birthday is known to be at another time of the year.
    func isElsewhere(_ person: UUID, on day: String) -> Bool {
        guard let known = usual[person], let place = Self.place(of: day) else { return false }
        return CivilDay.distance(known.position, place.position) > Self.elsewhere
    }
}

extension CollectionsController {
    /// Whose birthday it was, from the photos of the cake, or nil where it
    /// isn't plain.
    ///
    /// - Someone whose birthday it is about now, by other years, and who the
    ///   cake's photos show about as much as anyone.
    /// - Otherwise whoever those photos are most of: in two of them at least
    ///   and half of those with anyone named, or two that are of them alone.
    ///   A child of the family in nearly as many wins over an adult, since a
    ///   child's parents are at their cake too. Never someone whose birthday
    ///   is another time of year: that's a sister beside her brother at his,
    ///   or a grandchild helping their grandmother with her candles.
    /// - `cakes` with one photo of anybody: whoever it's of, at the candles,
    ///   where nobody is in more of the day (`mostSeen`).
    ///
    /// Nil for a tie, for someone the owner hasn't named, and for the owner
    /// where no photo at the cake is of them: they're a parent leaning in. And
    /// where more of its photos are of `strangers`, faces the NAS doesn't
    /// know: that's a friend's party, however many of the rest are of the
    /// owner's own children.
    static func whoseBirthday(
        _ seats: [EventSeat], photos: Int, strangers: Int, on day: String, birthdays: Birthdays,
        mostSeen: UUID?
    ) -> Someone? {
        let able = seats.filter { !birthdays.isElsewhere($0.person.id, on: day) }
        // Ruling someone out leaves whoever was at the cake with them, not
        // somebody at the edge of the photos of them.
        guard let most = able.first, let anyone = seats.first, most.score * 2 >= anyone.score else { return nil }

        let due = able.filter { $0.person.name != nil && birthdays.isDue($0.person.id, on: day) }
        if due.count == 1, due[0].score * 2 >= most.score { return due[0].person }

        let regulars = able.filter { ($0.photos >= 2 && $0.photos * 2 >= photos) || $0.ofThem >= 2 }
        guard let top = regulars.first else {
            guard photos == 1, strangers == 0, most.moments == 1, most.person.name != nil, most.person.id == mostSeen,
                  !able.dropFirst().contains(where: { $0.score >= most.score })
            else { return nil }
            return most.person
        }
        var pick = top
        if !top.person.isChild, let child = regulars.first(where: {
            $0.person.isChild && ($0.photos + 1 >= top.photos || $0.photos * 5 >= top.photos * 4)
        }) {
            // Photos of the adult, with the child looking on: whose it was
            // isn't plain.
            if top.ofThem >= child.ofThem + 2 { return nil }
            pick = child
        }
        for rival in regulars where rival.person.id != pick.person.id {
            let asNear = rival.prominence * 1.25 > pick.prominence
            if rival.person.name == nil {
                if rival.score >= pick.score, asNear { return nil }
            } else if rival.person.isChild == pick.person.isChild {
                if !isPlainer(pick, than: rival, asNear: asNear) { return nil }
            }
        }
        guard pick.person.name != nil, !pick.person.isMe || pick.ofThem >= 1,
              strangers < strangersDay || strangers <= pick.ofThem
        else { return nil }
        return pick.person
    }

    /// This many of an event's photos being of someone the NAS doesn't know
    /// says it may be theirs.
    static let strangersDay = 2

    /// Whether the cake was one person's rather than another's of their kind,
    /// both of them in the photos of it. Where neither has a photo of their
    /// own there, by who is in more of them, or nearer. Where either does, it
    /// has to be more than twice as many: twins each get theirs.
    static func isPlainer(_ pick: EventSeat, than rival: EventSeat, asNear: Bool) -> Bool {
        let close = rival.photos + 1 >= pick.photos || rival.photos * 5 >= pick.photos * 4
        guard close else { return true }
        if rival.ofThem == 0 {
            return pick.moments >= 1 || pick.ofThem >= 2 || rival.photos < pick.photos || !asNear
        }
        return pick.ofThem > rival.ofThem * 2
    }

    /// Who graduated: whoever the photos of the caps and gowns are most of,
    /// by half as much again as anyone else, named or not. Nil for a tie, for
    /// a stranger's, and for the owner where none of them is of the owner.
    static func whoGraduated(_ seats: [EventSeat], photos: Int, strangers: Int) -> Someone? {
        guard let top = seats.first, top.person.name != nil,
              (top.photos >= 2 && top.photos * 2 >= photos) || top.ofThem >= 2,
              !top.person.isMe || top.ofThem >= 1,
              strangers < strangersDay || strangers <= top.ofThem
        else { return nil }
        if let next = seats.dropFirst().first, Double(top.score) < Double(next.score) * 1.5 { return nil }
        return top.person
    }

    /// Who got married: the two people alone together in the photos of the
    /// dress, or the one alone in them. Only photos of the moment count,
    /// since everyone at a wedding is photographed at it. Empty where it isn't
    /// plain: another pair in half as many is a wedding party's, and more
    /// photos of the dress with nobody the NAS knows say the owner's people
    /// were guests.
    static func whoMarried(_ shots: [EventShot], people: [UUID: Someone]) -> [Someone] {
        let dressed = shots.filter(\.isMoment)
        func able(_ id: UUID) -> Someone? {
            people[id].flatMap { $0.name != nil && !$0.isChild ? $0 : nil }
        }
        var alone: [UUID: Int] = [:]
        var pairs: [Set<UUID>: Int] = [:]
        for shot in dressed {
            if shot.crowd <= 1, let one = shot.faces.keys.first { alone[one, default: 0] += 1 }
            if shot.crowd == 2, shot.faces.count == 2 { pairs[Set(shot.faces.keys), default: 0] += 1 }
        }
        let strangers = dressed.count { $0.faces.isEmpty && $0.stranger > 0 }
        let couples = pairs.sorted { $0.value > $1.value }
        if let first = couples.first, first.value >= 2, strangers <= first.value, (couples.dropFirst().first?.value ?? 0) * 2 <= first.value {
            let two = first.key.compactMap(able)
            guard two.count == 2 else { return [] }
            // Whoever wore it first, by the photos of one of them alone.
            return two.sorted {
                (alone[$0.id] ?? 0, $1.name ?? "") > (alone[$1.id] ?? 0, $0.name ?? "")
            }
        }
        let singles = alone.sorted { $0.value > $1.value }
        guard couples.isEmpty, let first = singles.first, first.value >= 3, strangers <= first.value,
              (singles.dropFirst().first?.value ?? 0) * 3 <= first.value, let one = able(first.key)
        else { return [] }
        return [one]
    }

    /// Whose game it was, by the photos that show it: in three and half of
    /// them, and twice as many as anyone else. Never the owner, whose photos
    /// are of everyone else.
    static func whoPlayed(_ seats: [EventSeat], photos: Int) -> Someone? {
        let others = seats.filter { !$0.person.isMe }.sorted { $0.photos > $1.photos }
        guard let top = others.first, top.person.name != nil, top.photos >= 3, top.photos * 2 >= photos,
              top.photos >= 2 * (others.dropFirst().first?.photos ?? 0)
        else { return nil }
        return top.person
    }

    /// Everyone in some photos, whoever they are to the owner.
    static func eventShots(
        _ files: [String], moments: Set<String>, userID: UUID, on sql: any SQLDatabase
    ) async throws -> (shots: [String: EventShot], people: [UUID: Someone]) {
        guard !files.isEmpty else { return ([:], [:]) }
        struct Row: Decodable {
            let sha256: String
            let personID: UUID?
            let name: String?
            let relation: String?
            let isMe: Bool
            /// No one for sure, though the NAS would ask about someone.
            let isMaybe: Bool
            let box: [Float]
            let frame: Int
        }
        let rows = try await sql.raw("""
            SELECT pf.sha256, p.id AS "personID", CASE WHEN p.hidden THEN NULL ELSE p.name END AS name,
                   p.relation, p.is_me AS "isMe", false AS "isMaybe", pf.box,
                   COALESCE(f.frame, 0)::int AS frame
            FROM person_faces pf
            JOIN people p ON p.id = pf.person_id
            LEFT JOIN nas_faces f ON f.user_id = pf.user_id AND f.sha256 = pf.sha256 AND f.ordinal = pf.ordinal
            WHERE pf.user_id = \(bind: userID) AND pf.state IN ('auto', 'confirmed')
              AND pf.sha256 = ANY(\(bind: files)::text[])
            UNION ALL
            SELECT f.sha256, NULL, NULL, NULL, false,
                   EXISTS (SELECT 1 FROM person_faces s
                           WHERE s.user_id = f.user_id AND s.sha256 = f.sha256 AND s.ordinal = f.ordinal
                             AND s.state = 'suggested'),
                   f.box, f.frame::int
            FROM nas_faces f
            WHERE f.user_id = \(bind: userID) AND f.sha256 = ANY(\(bind: files)::text[])
              AND f.score >= \(bind: PeopleClusterer.minScore)
              AND f.size_px >= \(bind: NASScoring.gatheringFacePixels)
              AND NOT EXISTS (
                  SELECT 1 FROM person_faces pf
                  WHERE pf.user_id = f.user_id AND pf.sha256 = f.sha256 AND pf.ordinal = f.ordinal
                    AND pf.state IN ('auto', 'confirmed'))
            """).all(decoding: Row.self)
        var people: [UUID: Someone] = [:]
        var shots: [String: EventShot] = [:]
        for (file, faces) in Dictionary(grouping: rows, by: \.sha256) {
            var shot = EventShot(sha256: file, isMoment: moments.contains(file))
            for face in faces {
                let area = face.box.count == 4 ? Double(max(0, face.box[2]) * max(0, face.box[3])) : 0
                if let id = face.personID {
                    people[id] = Someone(id: id, name: face.name, relation: face.relation, isMe: face.isMe)
                    // Each person once a photo, by their largest face in it.
                    shot.faces[id] = max(shot.faces[id] ?? 0, area)
                } else {
                    shot.other = max(shot.other, area)
                    if !face.isMaybe { shot.stranger = max(shot.stranger, area) }
                }
            }
            shot.crowd = Dictionary(grouping: faces, by: \.frame).values.map(\.count).max() ?? 0
            shots[file] = shot
        }
        return (shots, people)
    }
}
