import FrameStationAPI
import Foundation
import SQLKit
import Vapor

/// Which of Vision's labels count as evidence for what, and what an occasion
/// built from that evidence is called.
///
/// Devices send what Vision saw, in Vision's own words ("birthday_cake",
/// "christmas_tree") with a confidence for each, and nothing about what any of
/// it means. Meaning is decided here, in one place, for two reasons:
/// - tuning it after feedback is a server update rather than an app update;
/// - a photo analyzed once never has to be analyzed again because a rule
///   changed.
///
/// `version` goes up whenever a rule does. Each stored photo records the
/// version its tags were derived under, and `retag` re-derives the stale ones
/// when the server boots.
///
/// Every threshold here is a starting point, to be tuned against how it does
/// on the family's own photographs. The label names are Vision's revision 2
/// taxonomy (1,303 identifiers).
enum CurationVocabulary {
    /// 2: search terms (`terms`) are derived and stored beside the tags.
    /// 3: and the single words inside them (`words`).
    /// 4: a gown and a ceremony no longer make a wedding, since a graduation
    ///    has both, and nor does anything short of a wedding's own labels in a
    ///    photo Vision also called a graduation.
    /// 5: an outing is what Vision saw it was: bowling, skating, go-karts,
    ///    climbing, fishing. A family's bowling night was "Game day in West
    ///    Gate" (his library, 2026-11-10), because bowling is a sport and has
    ///    balls; "Game day" is now only for a game.
    /// 6: a lake day is a lake day. Vision calls life jackets "sport" and
    ///    "sports equipment", and Memorial Day on a pontoon boat was "Game
    ///    day" (his library, 2026-11-11). "Sport" alone no longer makes a
    ///    game, nothing on or by the water is one, lakes have their own days
    ///    and stays, and "On the water" is "Boating".
    /// 7: the moment itself. Someone blowing out the candles, sitting behind
    ///    the cake or opening their presents, a graduate in the cap and gown,
    ///    a bride and groom: what says whose day it was (his ask,
    ///    2026-12-30). See `moments`.
    /// 8: occasions Vision has no word for, which only the NAS reads: a
    ///    recital, a baby shower, the first day of school, a pumpkin patch.
    ///    See `occasions`.
    static let version = 8

    // MARK: - Labels to tags

    /// One tag, and what earns it.
    struct Rule: Sendable {
        let tag: String
        /// Any one of these, at or above its confidence, is enough.
        let strong: [String: Float]
        /// Otherwise two of these together are.
        let supporting: [String: Float]
        /// Unless the photo shows one of these, which explains the supporting
        /// labels better: a cap and gown in a graduation photo is not a
        /// wedding's gown.
        let unless: [String: Float]

        init(
            _ tag: String, strong: [String: Float], supporting: [String: Float] = [:],
            unless: [String: Float] = [:]
        ) {
            self.tag = tag
            self.strong = strong
            self.supporting = supporting
            self.unless = unless
        }
    }

    static let rules: [Rule] = [
        // Occasions.
        Rule("birthday",
             strong: ["birthday_cake": 0.3],
             supporting: ["candle": 0.3, "balloon": 0.3, "cake": 0.4, "cupcake": 0.4,
                          "gift": 0.4, "celebration": 0.3]),
        // Not "gown" or "ceremony": a graduation is both, and a cap-and-gown
        // afternoon came out as "Wedding in Linton Hall".
        Rule("wedding",
             strong: ["wedding": 0.3, "wedding_dress": 0.3, "bride": 0.3, "wedding_cake": 0.3],
             supporting: ["groom": 0.3, "bridesmaid": 0.3, "bouquet": 0.3, "tuxedo": 0.3],
             unless: ["graduation": 0.3]),
        Rule("graduation", strong: ["graduation": 0.3]),
        Rule("concert",
             strong: ["concert": 0.3, "performance": 0.4],
             supporting: ["crowd": 0.3, "musical_instrument": 0.3, "guitar": 0.3,
                          "microphone": 0.3, "drum": 0.3, "music": 0.3, "piano": 0.3,
                          "violin": 0.3, "theater": 0.3, "speakers_music": 0.3]),

        // Sports, one tag each so a card can say which, and a general one for
        // when it can't.
        Rule("soccer", strong: ["soccer": 0.3]),
        Rule("baseball", strong: ["baseball": 0.3, "baseball_bat": 0.3]),
        Rule("softball", strong: ["softball": 0.3]),
        Rule("basketball", strong: ["basketball": 0.3]),
        Rule("football", strong: ["football": 0.3]),
        Rule("volleyball", strong: ["volleyball": 0.3]),
        Rule("hockey", strong: ["hockey": 0.3]),
        Rule("tennis", strong: ["tennis": 0.3]),
        Rule("golf", strong: ["golf": 0.3, "golf_course": 0.3]),
        Rule("gymnastics", strong: ["gymnastics": 0.3]),
        // What a family goes out to do, by Vision's own word for it.
        Rule("bowling", strong: ["bowling": 0.3]),
        Rule("ice_skating", strong: ["ice_skating": 0.3, "ice_skates": 0.3]),
        Rule("roller_skating", strong: ["rollerskating": 0.3, "rollerskates": 0.3]),
        Rule("go_karts", strong: ["go_kart": 0.3]),
        Rule("climbing", strong: ["rock_climbing": 0.3]),
        Rule("fishing", strong: ["fishing": 0.3]),
        // A game nobody can say more of: a stadium, a scoreboard, a meet, or
        // a sport with a ball in it. Never "sport" on its own, which Vision
        // says of anything active, life jackets included. Not an outing with
        // a ball in it, nor anything on or by the water.
        Rule("sports",
             strong: ["stadium": 0.3, "athletics": 0.3, "scoreboard": 0.3],
             supporting: ["sport": 0.4, "ball": 0.3, "ballgames": 0.3, "sports_equipment": 0.3],
             unless: ["bowling": 0.3, "billiards": 0.3, "ice_skating": 0.3, "rollerskating": 0.3,
                      "go_kart": 0.3, "rock_climbing": 0.3, "fishing": 0.3, "skateboarding": 0.3,
                      "skiing": 0.3, "snowboarding": 0.3,
                      "lifejacket": 0.3, "lake": 0.3, "water_body": 0.3, "boat": 0.3,
                      "watercraft": 0.3, "swimsuit": 0.3, "swimming": 0.3, "pool": 0.3,
                      "beach": 0.3, "watersport": 0.3, "wakeboarding": 0.3, "jetski": 0.3,
                      "surfing": 0.3, "kayak": 0.3, "canoe": 0.3]),

        // Outings.
        Rule("amusement_park",
             strong: ["amusement_park": 0.3, "rollercoaster": 0.3, "ferris_wheel": 0.3,
                      "carousel": 0.3, "carnival": 0.3, "fairground": 0.3, "circus": 0.3]),
        Rule("zoo", strong: ["zoo": 0.3]),
        Rule("aquarium", strong: ["aquarium": 0.3]),
        Rule("museum", strong: ["museum": 0.3]),
        Rule("parade", strong: ["parade": 0.3]),
        Rule("camping",
             strong: ["camping": 0.3, "tent": 0.4],
             supporting: ["fire": 0.3, "forest": 0.3, "lantern": 0.3, "backpack": 0.3,
                          "hiking": 0.3]),
        Rule("hiking",
             strong: ["hiking": 0.3, "trail": 0.4, "waterfall": 0.4, "canyon": 0.4],
             supporting: ["mountain": 0.3, "forest": 0.3, "backpack": 0.3]),
        // Not ice skating, which is mostly a rink indoors: see above.
        Rule("snow",
             strong: ["skiing": 0.3, "snowboarding": 0.3, "sledding": 0.3, "snowman": 0.3,
                      "winter_sport": 0.3],
             supporting: ["snow": 0.3, "ski_equipment": 0.3, "sled": 0.3, "snowball": 0.3,
                          "snowboard": 0.3]),
        Rule("beach",
             strong: ["beach": 0.3, "sandcastle": 0.3, "surfing": 0.3],
             supporting: ["shore": 0.3, "sand": 0.3, "ocean": 0.3, "surfboard": 0.3,
                          "swimsuit": 0.3, "seashell": 0.3, "windsurfing": 0.3,
                          "parasailing": 0.3, "palm_tree": 0.3]),
        Rule("pool",
             strong: ["pool": 0.4],
             supporting: ["swimming": 0.3, "swimsuit": 0.3]),
        // A day at a lake: on the boat, off the dock, behind the boat. Vision
        // has no word for water skiing or tubing; it says "watersport",
        // "wakeboarding" or "jetski", or only life jackets and water. Not the
        // ocean, a pool or a river: those are the beach, the pool and boating.
        Rule("lake",
             strong: ["lake": 0.5, "boathouse": 0.4],
             supporting: ["lake": 0.3, "dock": 0.3, "lifejacket": 0.3, "swimsuit": 0.3,
                          "swimming": 0.3, "water_body": 0.3, "boat": 0.3, "watercraft": 0.3,
                          "watersport": 0.3, "wakeboarding": 0.3, "jetski": 0.3],
             unless: ["ocean": 0.3, "beach": 0.3, "shore": 0.3, "sand": 0.3, "pool": 0.4,
                      "river": 0.4]),
        // Out on a boat. At a lake the day is a lake day, which takes in the
        // boat; see `events`.
        Rule("boating",
             strong: ["sailboat": 0.3, "kayak": 0.3, "canoe": 0.3, "speedboat": 0.3,
                      "rowboat": 0.3, "cruise_ship": 0.3, "yacht": 0.3, "houseboat": 0.3,
                      "jetski": 0.3, "rafting": 0.3],
             supporting: ["boat": 0.3, "watercraft": 0.3, "lake": 0.3, "river": 0.3, "dock": 0.3,
                          "pier": 0.3, "harbour": 0.3, "lifejacket": 0.3, "water_body": 0.3]),

        // Holiday evidence. Never a card on their own; see `holidayEvidence`.
        Rule("christmas",
             strong: ["christmas_tree": 0.3, "christmas_decoration": 0.3,
                      "santa_claus": 0.3, "wreath": 0.3, "gingerbread": 0.3],
             supporting: ["gift": 0.3, "candle": 0.3, "fireplace": 0.3, "snow": 0.3]),
        Rule("halloween",
             strong: ["jack_o_lantern": 0.3, "costume": 0.3],
             supporting: ["pumpkin": 0.3, "skeleton": 0.3, "mask": 0.3]),
        Rule("fireworks", strong: ["fireworks": 0.3, "sparkler": 0.3, "firecracker": 0.3]),
        Rule("flag", strong: ["flag": 0.4]),
        Rule("easter", strong: ["easter_egg": 0.3], supporting: ["egg": 0.4]),
        Rule("celebration",
             strong: ["celebration": 0.3],
             supporting: ["balloon": 0.3, "sparkler": 0.3, "cake": 0.4]),
        Rule("flowers", strong: ["rose": 0.4, "bouquet": 0.4]),
        Rule("meal",
             strong: ["dining_room": 0.4],
             supporting: ["food": 0.3, "table": 0.3, "tableware": 0.3, "pie": 0.3,
                          "restaurant": 0.3]),
    ]

    /// The moment a life event is about, in one photo. It says whose day it
    /// was rather than what the day was: a guest with a slice of cake is at
    /// the party, and whoever is behind the candles is who it's for. See
    /// `CollectionsController.whoseBirthday`.
    ///
    /// The labels only the NAS reads (`momentLabels`) are whole phrases,
    /// "someone blowing out the candles on a birthday cake", and a photo of
    /// the cake alone is most of the way to one, so they're held to a higher
    /// bar than a thing is.
    static let moments: [Rule] = [
        Rule(momentTag("birthday"),
             strong: ["blowing_candles": 0.8, "birthday_person": 0.8, "opening_presents": 0.8],
             supporting: ["birthday_cake": 0.5, "candle": 0.3]),
        Rule(momentTag("graduation"), strong: ["graduate": 0.8, "graduation": 0.6]),
        Rule(momentTag("wedding"),
             strong: ["bride_and_groom": 0.8, "wedding_dress": 0.5, "bride": 0.5]),
    ]

    /// What a photo of an event's moment is tagged besides the event.
    static func momentTag(_ event: String) -> String { event + "_moment" }

    /// Labels that are only ever a moment. The NAS reads them; Vision has no
    /// word for any. Not something a person would look for, or by a name
    /// they'd type.
    static let momentLabels: Set<String> = [
        "blowing_candles", "birthday_person", "opening_presents", "graduate", "bride_and_groom",
    ]

    /// Whole occasions, each read as one. Vision has no word for any of them,
    /// so they come from the NAS's labels alone (`occasionLabels`), and the
    /// phone's reading of a day neither finds one nor rules it out. See
    /// `CollectionsController.DayEvidence.count`.
    ///
    /// The bars were set on 8,190 public photographs (Open Images), labeled by
    /// people: each is where the occasion was found and what looks most like
    /// it wasn't, a wedding for a baptism or a concert for a recital.
    static let occasions: [Rule] = [
        Rule("baptism", strong: ["church_baptism": 0.9]),
        Rule("communion", strong: ["first_communion": 0.9]),
        Rule("quinceanera", strong: ["quinceanera_party": 0.9]),
        Rule("prom", strong: ["school_prom": 0.9]),
        Rule("baby_shower", strong: ["baby_shower_party": 0.7]),
        Rule("new_baby", strong: ["newborn_in_hospital": 0.8]),
        Rule("recital", strong: ["music_recital": 0.9, "dance_recital": 0.8]),
        Rule("first_day_of_school", strong: ["child_first_day_of_school": 0.9]),
        Rule("science_fair", strong: ["school_science_fair": 0.7]),
        Rule("pumpkin_patch", strong: ["pumpkin_patch_visit": 0.6]),
        Rule("egg_hunt", strong: ["easter_egg_hunt": 0.9]),
        Rule("county_fair", strong: ["county_fairgrounds": 0.8]),
        Rule("cookout", strong: ["backyard_barbecue": 0.8]),
        Rule("picnic", strong: ["family_picnic": 0.7]),
    ]

    /// The tags only the NAS's reading can give.
    static let occasionTags: Set<String> = Set(occasions.map(\.tag))

    /// The labels they come from. A photo is found in search by the occasion
    /// it earned, never by a label that fell short of one.
    static let occasionLabels: Set<String> = Set(occasions.flatMap(\.strong.keys))

    /// Labels that mark a photo as a record rather than a picture, tagged
    /// `utility`.
    ///
    /// The device also sends Vision's own `isUtility` from the aesthetics
    /// request, stored as sent. These catch what that misses. They're a tag
    /// rather than folded into the device's flag so that a rules change can
    /// take one back.
    static let utility: [String: Float] = [
        "screenshot": 0.3, "document": 0.4, "receipt": 0.3, "printed_page": 0.4,
        "handwriting": 0.5, "whiteboard": 0.5, "newspaper": 0.5,
    ]

    /// How many people make a gathering: enough that it isn't a portrait.
    static let gatheringPeople = 3

    static func tags(for labels: [ObservedLabel], peopleCount: Int) -> [String] {
        let confidence = Dictionary(
            labels.map { ($0.id, $0.confidence) }, uniquingKeysWith: max
        )
        func meets(_ thresholds: [String: Float]) -> [String] {
            thresholds.filter { confidence[$0.key, default: 0] >= $0.value }.map(\.key)
        }
        var tags: [String] = []
        for rule in rules + moments + occasions where !meets(rule.strong).isEmpty
            || (meets(rule.supporting).count >= 2 && meets(rule.unless).isEmpty) {
            tags.append(rule.tag)
        }
        if peopleCount >= gatheringPeople { tags.append("gathering") }
        if !meets(utility).isEmpty { tags.append("utility") }
        return tags
    }

    // MARK: - Search

    /// How sure Vision has to have been of a label before a photo can be found
    /// by it. Lower than that and searching "dog" turns up every brown blur.
    static let searchConfidence: Float = 0.4

    /// Tags that are the server's bookkeeping rather than something a person
    /// would look for.
    static let unsearchable: Set<String> = Set(["utility", "gathering"] + moments.map(\.tag))

    /// What a photo can be found by: its tags, and the labels Vision was fairly
    /// sure of. Stored as `media_observations.terms`, indexed.
    static func terms(labels: [ObservedLabel], tags: [String]) -> [String] {
        var terms = Set(tags.filter { !unsearchable.contains($0) })
        for label in labels where label.confidence >= searchConfidence
            && !momentLabels.contains(label.id) && !occasionLabels.contains(label.id) {
            terms.insert(label.id)
        }
        return terms.sorted()
    }

    /// The single words a typed search can match: each term whole, and the
    /// words inside a compound one, so "cake" finds `birthday_cake` and "tree"
    /// finds `christmas_tree`. Fragments shorter than three letters are left
    /// out; the "o" in `jack_o_lantern` finds nothing anyone wants. Stored as
    /// `media_observations.words`, indexed.
    static func words(of terms: [String]) -> [String] {
        var words = Set<String>()
        for term in terms {
            words.insert(term)
            for part in term.split(separator: "_") where part.count >= 3 {
                words.insert(String(part))
            }
        }
        return words.sorted()
    }

    /// What search offers before anything is typed: things people look for in
    /// a family's photos, in groups so the offer can be varied — a pet, a
    /// trip, an occasion, rather than three kinds of dessert.
    ///
    /// A list of what to offer rather than of what not to. Ordered by how
    /// often they appear, Vision's labels for a family's photographs open on
    /// what's in every room: "conveyance" (its word for a vehicle), "portal"
    /// (a door), furniture, windows, curtains and cabinets, which is what the
    /// search screen used to list. Of 1,303 labels, these are the ones worth
    /// suggesting. Typing any label still finds it.
    ///
    /// Tags where a tag exists ("birthday", "beach"), since one takes more
    /// than a single label to earn. People are left out: they're in nearly
    /// every photo, and who someone is isn't what Vision says.
    static let suggestionGroups: [[String]] = [
        // Occasions.
        ["birthday", "christmas", "halloween", "easter", "wedding", "graduation",
         "fireworks", "concert", "parade", "recital", "baby_shower", "first_day_of_school",
         "egg_hunt"],
        // Days out.
        ["beach", "pool", "snow", "hiking", "camping", "boating", "amusement_park",
         "zoo", "aquarium", "museum", "playground", "park", "farm", "fishing",
         "skiing", "sledding", "pumpkin_patch", "county_fair", "picnic", "cookout"],
        // Sports and the like.
        ["sports", "soccer", "baseball", "softball", "basketball", "football",
         "volleyball", "hockey", "tennis", "golf", "gymnastics", "dancing", "ballet",
         "swimming", "cycling", "surfing", "skateboarding", "martial_arts", "bowling",
         "ice_skating", "roller_skating", "go_karts", "climbing"],
        // Animals.
        ["dog", "cat", "horse", "bird", "fish", "cow", "sheep", "goat", "pig", "deer",
         "rabbit", "squirrel", "butterfly", "turtle", "dolphin", "whale", "elephant",
         "giraffe", "zebra", "lion", "tiger", "bear", "penguin", "flamingo", "owl",
         "eagle", "frog", "snake", "lizard", "llama"],
        // Outdoors.
        ["sunset_sunrise", "mountain", "ocean", "lake", "river", "waterfall", "forest",
         "flower", "garden", "rainbow", "night_sky", "moon", "desert", "canyon",
         "island", "volcano", "glacier", "cliff", "cave", "aurora"],
        // Food and drink.
        ["meal", "food", "cake", "pizza", "ice_cream", "dessert", "cookie", "cupcake",
         "pancake", "sushi", "hamburger", "pasta", "salad", "fruit", "bread",
         "seafood", "taco", "donut", "pie", "coffee", "wine", "cocktail", "beer"],
        // Getting around.
        ["car", "boat", "airplane", "train", "bicycle", "motorcycle", "sailboat",
         "cruise_ship", "helicopter", "tractor", "firetruck", "bus"],
        // Sights.
        ["castle", "lighthouse", "bridge", "monument", "statue", "fountain",
         "ferris_wheel", "rollercoaster", "carousel", "stadium", "cityscape",
         "skyscraper", "pier", "ruins"],
    ]

    static let suggestable: Set<String> = Set(suggestionGroups.joined())

    /// The commonest suggestable term of each group, the commonest groups
    /// first, at most `limit` of them. `counts` is photos per term.
    static func suggestions(from counts: [String: Int], limit: Int) -> [String] {
        let best = suggestionGroups.compactMap { group in
            group.compactMap { term in counts[term].map { (term: term, count: $0) } }
                // Fewest photos is least; on a tie, the later name.
                .max { $0.count != $1.count ? $0.count < $1.count : $0.term > $1.term }
        }
        return best
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.term < $1.term }
            .prefix(limit)
            .map(\.term)
    }

    /// Words people type for a term that Vision or the vocabulary spells
    /// another way.
    static let synonyms: [String: String] = [
        "xmas": "christmas", "bday": "birthday", "puppy": "dog", "puppies": "dog",
        "kitty": "cat", "seaside": "beach", "sunset": "sunset_sunrise",
        "sunrise": "sunset_sunrise", "ski": "skiing",
    ]

    /// Names that Vision's own spelling of a term doesn't give.
    static let displayNames: [String: String] = [
        "sunset_sunrise": "Sunset", "quinceanera": "Quinceañera",
    ]

    /// `birthday_cake` → "Birthday cake".
    static func spoken(_ term: String) -> String {
        if let name = displayNames[term] { return name }
        let words = term.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    // MARK: - Tags to occasions

    /// Something a day, or a trip, can turn out to have been.
    struct Event: Sendable {
        /// The tag that is its evidence.
        let tag: String
        /// What a day of it is called, sentence case like every other title on
        /// the page. The place follows: "Birthday party in Culpeper".
        let title: String
        /// What a trip of it is called, or nil when it doesn't name a trip. A
        /// birthday on vacation was still the vacation.
        let tripTitle: String?
        /// The share of a day's usable photos that must show it, and the
        /// fewest photos that will do. A birthday is a few minutes of candles
        /// in an afternoon of photographs; a beach day is the beach all day.
        let minShare: Double
        let minPhotos: Int
        /// The part of the year it happens in, or nil for any day: a field of
        /// pumpkins in April is a field.
        let season: Season?

        init(
            _ tag: String, _ title: String, trip: String? = nil,
            share: Double, photos: Int = 3, in season: Season? = nil
        ) {
            self.tag = tag
            self.title = title
            self.tripTitle = trip
            self.minShare = share
            self.minPhotos = photos
            self.season = season
        }
    }

    /// A part of the year, as the month and day (`MM-dd`) it runs from and to,
    /// on each side of the equator: school starts in August in Ohio and in
    /// January in Sydney. Wide enough for the countries on each side, since
    /// it's there to rule out a mistake and not to find anything.
    struct Season: Sendable {
        let north: ClosedRange<String>
        let south: ClosedRange<String>

        init(_ north: ClosedRange<String>, south: ClosedRange<String>? = nil) {
            self.north = north
            self.south = south ?? north
        }

        /// How much of the year it is.
        var share: Double {
            let day = { (stamp: String) -> Double in
                (Double(stamp.prefix(2)) ?? 1) * 30.44 + (Double(stamp.suffix(2)) ?? 1)
            }
            return min(1, (day(north.upperBound) - day(north.lowerBound) + 1) / 365.25)
        }

        /// Whether a day (`yyyy-MM-dd`) falls in it.
        func contains(_ day: String, isSouth: Bool) -> Bool {
            (isSouth ? south : north).contains(String(day.dropFirst(5)))
        }
    }

    /// In priority order. Where a day qualifies as several, the first wins:
    /// the wedding over the beach it was held on.
    static let events: [Event] = [
        Event("wedding", "Wedding", trip: "Wedding", share: 0.15),
        Event("graduation", "Graduation", trip: "Graduation", share: 0.1, photos: 2),
        Event("birthday", "Birthday party", share: 0.1, photos: 2),
        // See `milestones`.
        Event("baptism", "Baptism", share: 0.2),
        Event("communion", "First Communion", share: 0.2),
        Event("quinceanera", "Quinceañera", share: 0.2),
        Event("prom", "Prom", share: 0.25, in: Season("03-15"..."06-30", south: "09-01"..."12-20")),
        Event("baby_shower", "Baby shower", share: 0.15),
        Event("new_baby", "New baby", share: 0.2),
        Event("recital", "Recital", share: 0.2),
        Event("first_day_of_school", "First day of school", share: 0.2,
              in: Season("07-15"..."09-30", south: "01-10"..."03-10")),
        Event("concert", "Concert", share: 0.25),
        Event("soccer", "Soccer game", share: 0.25),
        Event("baseball", "Baseball game", share: 0.25),
        Event("softball", "Softball game", share: 0.25),
        Event("basketball", "Basketball game", share: 0.25),
        Event("football", "Football game", share: 0.25),
        Event("volleyball", "Volleyball game", share: 0.25),
        Event("hockey", "Hockey game", share: 0.25),
        Event("tennis", "Tennis", share: 0.25),
        Event("golf", "Golf", trip: "Golf trip", share: 0.25),
        Event("gymnastics", "Gymnastics meet", share: 0.25),
        Event("bowling", "Bowling", share: 0.25),
        Event("ice_skating", "Ice skating", share: 0.25),
        Event("roller_skating", "Roller skating", share: 0.25),
        Event("go_karts", "Go-karts", share: 0.25),
        Event("climbing", "Climbing", share: 0.25),
        Event("fishing", "Fishing", trip: "Fishing trip", share: 0.25),
        Event("sports", "Game day", share: 0.3, photos: 4),
        Event("science_fair", "Science fair", share: 0.25),
        Event("pumpkin_patch", "Pumpkin patch", share: 0.2,
              in: Season("09-01"..."11-15", south: "03-01"..."11-15")),
        Event("egg_hunt", "Egg hunt", share: 0.2, in: Season("03-01"..."05-15")),
        // The days before the night itself, and the party the weekend after.
        // Halloween is a holiday.
        Event("halloween", "Halloween fun", share: 0.3, photos: 4, in: Season("10-10"..."11-05")),
        Event("county_fair", "County fair", share: 0.2),
        Event("amusement_park", "Amusement park", trip: "Theme park trip", share: 0.2),
        Event("zoo", "A day at the zoo", share: 0.2),
        Event("aquarium", "The aquarium", share: 0.2),
        Event("parade", "Parade", share: 0.2),
        Event("museum", "Museum visit", share: 0.25),
        Event("camping", "Camping", trip: "Camping trip", share: 0.2),
        Event("snow", "Snow day", trip: "Snow trip", share: 0.3),
        Event("hiking", "A hike", trip: "Hiking trip", share: 0.3),
        Event("beach", "Beach day", trip: "Beach trip", share: 0.3),
        Event("lake", "Lake day", trip: "Lake trip", share: 0.3),
        Event("pool", "Pool day", share: 0.3),
        Event("boating", "Boating", trip: "Boating trip", share: 0.3),
        Event("cookout", "Cookout", share: 0.25),
        Event("picnic", "Picnic", share: 0.25),
    ]

    /// What makes a day what it was however little of it it took: a
    /// birthday is a few minutes of candles in an afternoon.
    static let lifeEvents: Set<String> = ["wedding", "graduation", "birthday"]

    /// What a day is remembered for next after those, so ahead of anything it
    /// was besides: the recital rather than the concert the phone's one word
    /// for a stage made of it, and the first day of school rather than the
    /// game that evening.
    static let milestones: Set<String> = [
        "baptism", "communion", "quinceanera", "prom", "baby_shower", "new_baby", "recital",
        "first_day_of_school",
    ]

    /// What a wedding's own signs are also true of: a gown, a church, a cake
    /// and everyone in their best clothes. Where a day clears both, the one
    /// more of its photos show is the one it was.
    static let likeAWedding: Set<String> = [
        "graduation", "baptism", "communion", "quinceanera", "prom",
    ]

    /// Says only that a game was played, so it names a day only when
    /// nothing else can.
    static let anyGame = "sports"

    /// What goes on beside most days out, so it names a day only when
    /// nothing else can: lunch on the beach is a beach day.
    static let besides: Set<String> = ["cookout", "picnic", anyGame]

    /// The events the family's photos in a shared library can make an album
    /// of on your page, about someone else's day: what people come together
    /// for, and would want to see even if they missed it. "It could be a
    /// celebration, or a wedding, or sporting event" (his word, 2026-12-16).
    /// See `FamilyAlbums`.
    static let familyEvents: Set<String> = [
        "wedding", "graduation", "birthday", "concert", "parade",
        "soccer", "baseball", "softball", "basketball", "football", "volleyball",
        "hockey", "gymnastics", anyGame,
        "baptism", "communion", "quinceanera", "prom", "baby_shower", "new_baby", "recital",
        "egg_hunt",
    ]

    /// Everyday outings. A day at the pool is worth an album of your own, and
    /// nobody's page needs one of an aunt's: "Leave them out" (his word,
    /// 2026-12-16). Never an album from the family's photos, only from yours.
    /// Every event in `events` is in this list or `familyEvents`, so the next
    /// one added there is decided on, not left out by default.
    static let everydayOutings: Set<String> = [
        "beach", "lake", "pool", "bowling", "hiking", "museum", "aquarium", "zoo",
        "fishing", "golf", "tennis", "camping", "snow", "boating",
        "ice_skating", "roller_skating", "go_karts", "climbing", "amusement_park",
        "first_day_of_school", "science_fair", "pumpkin_patch", "halloween", "county_fair",
        "cookout", "picnic",
    ]

    /// What a day, or a trip, was.
    ///
    /// A wedding, a graduation or a birthday first, in that order, however
    /// little of the day it took, with one exception: a graduation and a
    /// wedding both run to gowns, ceremonies and people in their best
    /// clothes, as a baptism or a prom does, so where both clear, the one more
    /// of the photos show is the one it was. Then `milestones`.
    ///
    /// Otherwise what most of the photos show, of everything that cleared its
    /// bar: the theme is what the day was about, not whichever rule came
    /// first. A lake day whose life jackets looked sporty was "Game day" when
    /// the first rule won (his library, 2026-11-11). Ties go to the earlier
    /// in `events`, and what goes on beside anything (`besides`) only names a
    /// day nothing else does, "Game day" last of all.
    static func event(clearing: (Event) -> Bool, count: (String) -> Int) -> Event? {
        let cleared = events.filter(clearing)
        // `max` keeps the first of equals, so a tie goes to the earlier.
        func most(_ isOne: (String) -> Bool) -> Event? {
            cleared.filter { isOne($0.tag) }.max { count($0.tag) < count($1.tag) }
        }
        if let first = cleared.first(where: { lifeEvents.contains($0.tag) }) {
            if first.tag == "wedding", let other = most(likeAWedding.contains),
               count(other.tag) >= count("wedding") {
                return other
            }
            return first
        }
        return most(milestones.contains)
            ?? most { !besides.contains($0) }
            ?? most { besides.contains($0) && $0 != anyGame }
            ?? cleared.first { $0.tag == anyGame }
    }

    /// A trip takes a kind on a smaller share than a day: a week away is
    /// several things, and a beach trip still has its drives and dinners.
    static let tripShare = 0.2

    /// What a holiday needs to have looked like before it gets an album.
    ///
    /// The date alone used to be enough: any Christmas Day with a few photos
    /// became "Christmas". Not every family celebrates every holiday, and an
    /// album that assumes they do says something about them it has no right
    /// to. So a holiday now needs to look like itself (a tree, a costume,
    /// fireworks). Family holidays with no symbol of their own need a
    /// gathering. Easter and Christmas are held to their own symbols, never to
    /// a crowd, because a family lunch says nothing about faith.
    ///
    /// A holiday missing from this table keeps the old rule: the date is
    /// enough.
    struct Evidence: Sendable {
        let tag: String
        let minPhotos: Int
        let minShare: Double
    }

    static let holidayEvidence: [String: [Evidence]] = {
        let christmas = [Evidence(tag: "christmas", minPhotos: 2, minShare: 0.05)]
        let gathering = Evidence(tag: "gathering", minPhotos: 3, minShare: 0.2)
        let fireworks = Evidence(tag: "fireworks", minPhotos: 2, minShare: 0.05)
        let flag = Evidence(tag: "flag", minPhotos: 2, minShare: 0.05)
        let celebration = Evidence(tag: "celebration", minPhotos: 2, minShare: 0.05)
        let flowers = Evidence(tag: "flowers", minPhotos: 2, minShare: 0.05)
        return [
            "Christmas Eve": christmas,
            "Christmas": christmas,
            "Halloween": [Evidence(tag: "halloween", minPhotos: 2, minShare: 0.05)],
            "Easter": [Evidence(tag: "easter", minPhotos: 2, minShare: 0.05)],
            "Fourth of July": [fireworks, flag, gathering],
            "New Year's Eve": [fireworks, celebration, gathering],
            "New Year's Day": [fireworks, celebration, gathering],
            "Thanksgiving": [gathering, Evidence(tag: "meal", minPhotos: 3, minShare: 0.15)],
            "Mother's Day": [gathering, flowers],
            "Father's Day": [gathering],
            "Memorial Day": [gathering, flag],
            "Labor Day": [gathering, flag],
            "Valentine's Day": [flowers, celebration],
        ]
    }()

    /// What makes an existing tradition recognizable, in preference order.
    /// Holiday families keep their identity even when the owner renames them.
    static func coverSigns(for pattern: YearlyPatterns.Pattern, birthdayEvent: Bool) -> [String] {
        switch pattern.source {
        case .event(let tag): return [tag]
        case .date, .named:
            let birthdayTitle = pattern.title.lowercased().split { !$0.isLetter }.contains("birthday")
            return birthdayEvent || birthdayTitle ? ["birthday"] : []
        case .holiday(let family): return coverSigns(ofHoliday: family)
        }
    }

    /// The same for a holiday by name, or its family's.
    static func coverSigns(ofHoliday name: String) -> [String] {
        switch name {
        case "Christmas", "Christmas Eve": return ["christmas"]
        case "New Year's", "New Year's Eve", "New Year's Day": return ["fireworks", "celebration"]
        case "Halloween": return ["halloween"]
        case "Easter": return ["easter"]
        case "Fourth of July": return ["fireworks", "flag"]
        case "Thanksgiving": return ["meal", "gathering"]
        case "Mother's Day": return ["flowers", "gathering"]
        case "Father's Day": return ["gathering"]
        case "Valentine's Day": return ["flowers", "celebration"]
        case "Memorial Day", "Labor Day": return ["flag", "gathering"]
        default: return []
        }
    }

    /// Only these signs can establish a holiday the devices ruled out.
    static let clearHolidayEvidence = holidayEvidence.compactMapValues { rules in
        let clear = rules.filter { $0.tag != "gathering" && $0.tag != "meal" }
        return clear.isEmpty ? nil : clear
    }

    // MARK: - Keeping stored tags current

    /// Photos re-derived per statement, and so per commit.
    static let retagPage = 500

    /// One photo's tags as `retag` writes them back, named as its statement
    /// reads them.
    struct Retagged: Encodable {
        let user_id: UUID
        let sha256: String
        let tags: [String]
        let terms: [String]
        let words: [String]
    }

    /// Re-derives the tags of every photo stored under an older vocabulary.
    ///
    /// Runs once at boot, in the background, so a rules change reaches the
    /// whole library without anyone re-analyzing a photograph. A page at a
    /// time, along the primary key, so each page moves on whatever the one
    /// before it wrote, and written back in one statement per page. One
    /// statement per photo was one commit, and so one wait on the NAS's
    /// disks, per photo: vocabulary 6 was still going after fifteen minutes
    /// there (2026-11-11), the Albums page half old rules and half new
    /// meanwhile. On this Mac, 20,000 photos took 9.3 s that way.
    static func retag(on sql: any SQLDatabase, logger: Logger) async {
        struct Row: Decodable {
            let userID: UUID
            let sha256: String
            let labels: String
            let peopleCount: Int
        }
        let started = ContinuousClock.now
        var after = (userID: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)), sha256: "")
        var updated = 0
        do {
            while true {
                let rows = try await sql.raw("""
                    SELECT user_id AS "userID", sha256, labels::text AS labels,
                           people_count AS "peopleCount"
                    FROM media_observations
                    WHERE (user_id, sha256) > (\(bind: after.userID), \(bind: after.sha256))
                      AND vocabulary_version < \(bind: version)
                    ORDER BY user_id, sha256
                    LIMIT \(bind: retagPage)
                    """).all(decoding: Row.self)
                guard let last = rows.last else { break }
                after = (last.userID, last.sha256)
                let page = rows.map { row in
                    let labels = (try? JSONDecoder().decode(
                        [ObservedLabel].self, from: Data(row.labels.utf8)
                    )) ?? []
                    let tags = tags(for: labels, peopleCount: row.peopleCount)
                    let terms = terms(labels: labels, tags: tags)
                    return Retagged(
                        user_id: row.userID, sha256: row.sha256, tags: tags, terms: terms, words: words(of: terms)
                    )
                }
                let json = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
                try await sql.raw("""
                    UPDATE media_observations AS o
                    SET tags = v.tags, terms = v.terms, words = v.words,
                        vocabulary_version = \(bind: version)
                    FROM jsonb_to_recordset(\(bind: json)::jsonb)
                         AS v(user_id uuid, sha256 text, tags text[], terms text[], words text[])
                    WHERE o.user_id = v.user_id AND o.sha256 = v.sha256
                    """).run()
                updated += rows.count
                // A breath between pages, so the app's own requests come first.
                try? await Task.sleep(for: .milliseconds(20))
            }
            if updated > 0 {
                let elapsed = ContinuousClock.now - started
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                logger.info("curation: retagged \(updated) photos for vocabulary \(version) in \(String(format: "%.1f", seconds)) s")
            }
        } catch {
            logger.error("curation: retagging stopped: \(error)")
        }
    }
}
