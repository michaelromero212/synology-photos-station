import FrameStationAPI
import Foundation
import SQLKit
import Vapor

extension CollectionsResponse: @retroactive Content {}
extension NameOccasionRequest: @retroactive Content {}
extension RestoreAssetsRequest: @retroactive Content {}
extension PurgeAssetsRequest: @retroactive Content {}

extension CollectionSummary {
    /// The same card under the name the person gave it.
    func named(_ name: String) -> CollectionSummary {
        CollectionSummary(
            kind: kind, key: key, title: name, subtitle: subtitle, count: count,
            coverAssetIDs: coverAssetIDs, coverVersions: coverVersions, isNamed: true,
            recursAnnually: recursAnnually, kicker: kicker, tradition: tradition, spaceID: spaceID,
            keptName: keptName
        )
    }
}

/// The Albums page, assembled from what the library already knows.
///
/// Every collection here is arithmetic over columns filled in at import — dates,
/// coordinates, counts. No model, no ML runtime, nothing leaving the NAS. That
/// is not a limitation being worked around; it is why this can run on a J4125
/// and be correct the day a library is imported rather than after an overnight
/// job that may not finish.
///
/// In a person's own library the arithmetic also counts what their own devices
/// saw in the photographs, so a day can turn out to have been a birthday party
/// and a holiday has to look like one. The looking happened on the device; here
/// it is only counted. See "What the photographs showed" and
/// `CurationVocabulary`.
///
/// The page is deliberately *not* a list of everything that could be computed.
/// Apple's Albums tab reaches twenty-five rows before your own albums, most of
/// them media types, and the result reads as a filing cabinet. So sections that
/// would be thin are dropped server-side rather than sent and hidden: the app
/// should not have to know the rule, and a section that never renders should
/// never have cost a query.
struct CollectionsController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let protected = routes
            .grouped(DeviceTokenAuthenticator())
            .grouped(AuthenticatedDevice.guardMiddleware())

        protected.get("spaces", ":spaceID", "collections", use: page)
        protected.get("spaces", ":spaceID", "collections", "items", use: items)
        protected.put("spaces", ":spaceID", "collections", "name", use: name)
        protected.get("spaces", ":spaceID", "collections", "deleted", use: deletedItems)
        protected.post("spaces", ":spaceID", "collections", "deleted", "restore", use: restore)
        protected.post("spaces", ":spaceID", "collections", "deleted", "purge", use: purge)
    }

    /// Below this a collection isn't worth a card. Three photos from one day is
    /// a coincidence, not an occasion.
    static let minimumItems = 4
    /// And it needs this many moments (minutes with photos in them) to be
    /// worth opening: a burst is one, so a burst and a stray isn't an album.
    /// A birthday with a few candle shots still is. A holiday says what it is
    /// with fewer.
    static let minimumMoments = 3
    static let holidayMoments = 2
    /// A trip needs more: being away is its whole reason, and two days with
    /// a burst, a photo saved twice and a candy board in them were "A weekend
    /// in Linton Hall" (his example, 2026-11-10). Half a dozen moments is the
    /// least of a weekend anyone would open.
    static let tripMoments = 6

    /// How many trips, and how many holidays and occasions, the page itself
    /// shows. The rest wait behind See All.
    ///
    /// Three of each, where it used to be up to eight trips, six busy days and
    /// four places you hadn't been — eighteen rows of the library's opinions
    /// before your own albums, and he found it overwhelming. The page's job is
    /// to offer a handful of things worth opening, not to list what it can
    /// compute; See All is there for anyone who wants the list.
    static let pageTrips = 3
    static let pageOccasions = 3
    /// What See All holds. Far more than the page and still bounded — a
    /// response that grows with the library forever is a page that gets slower
    /// every year.
    static let allTripsLimit = 40
    static let allOccasionsLimit = 60
    /// What a page with room for a whole row of cards gets of each, chosen by
    /// the same rules: the Mac's page, which runs six to nine across.
    static let wideLimit = 12

    // MARK: - The page

    @Sendable
    func page(req: Request) async throws -> CollectionsResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)

        try await SpaceAccess.requireMembership(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )
        return try await page(
            PageAsked(
                spaceID: spaceID, userID: device.userID,
                // The phone's date, not the server's. "On this day" means the
                // day the person is having, and a NAS in another timezone — or
                // simply awake at 1am — would otherwise answer for the wrong
                // one.
                today: req.query[String.self, at: "date"].flatMap(Self.parseDate) ?? Date(),
                family: req.query[String.self, at: "family"] == "1",
                albumRows: req.query[String.self, at: "albumRows"] == "1"
            ),
            geocoder: req.application.geocoder, logger: req.logger, on: req.sql
        ).answer
    }

    /// Whose page, of which library, and on what day.
    struct PageAsked: Sendable {
        let spaceID: UUID
        let userID: UUID
        let today: Date
        /// The family's photos too, for an app that asks for them.
        var family = false
        var albumRows = false
        /// Every album there is rather than the newest See All holds, and
        /// nothing saved: for `analysis album-titles`, which lists them.
        var report = false
    }

    /// The page, and for a report also the days too thin for an album of
    /// their own, as a featured photo from one would be titled.
    struct Page {
        let answer: CollectionsResponse
        var thinDays: [CollectionSummary] = []
    }

    func page(
        _ asked: PageAsked, geocoder: Geocoder?, logger: Logger, on sql: any SQLDatabase
    ) async throws -> Page {
        let spaceID = asked.spaceID
        let userID = asked.userID
        let today = asked.today
        let tripsLimit = asked.report ? Int.max : Self.allTripsLimit
        let occasionsLimit = asked.report ? Int.max : Self.allOccasionsLimit
        // What the top row deals from: the same all day, and new tomorrow. The
        // covers don't turn with it; see `coverSeed`.
        let todayStamp = Self.dayStamp(today)

        // What the person's own devices saw, for their own library. Empty
        // anywhere else, or with curation turned off, and then the page is
        // exactly what it was before curation existed. See `CurationVocabulary`.
        let curation = try await CurationController.context(
            userID: userID, spaceID: spaceID, on: sql
        )
        let wantsFamily = asked.family && curation.isPersonal

        // The people in the owner's own library, for someone the NAS
        // analyzes with People on. Nil for anyone else and any other library,
        // so no row. Counted as the People page counts them: with the
        // family's photos when the page asks for those.
        //
        // Nothing below needs it, so it's read alongside all of it. Counting
        // everyone and picking their circles takes longer the more faces
        // there are, and after the rest it held up the whole page.
        async let peopleFound: [PersonSummary]? = curation.showsPeople
            ? PeopleController.summaries(
                userID: userID, spaceID: spaceID,
                libraries: PeopleController.libraries(
                    of: userID, personal: spaceID, family: wantsFamily, on: sql
                ),
                limit: PeopleController.pageLimit, withMore: false, on: sql
            )
            : nil

        // Kept as they were shown, so improving the rules below never makes
        // an album someone knows disappear. See `CuratedAlbums`.
        let keeper = CuratedAlbums(
            spaceID: spaceID, userID: userID, sql: sql, logger: logger,
            persists: curation.persistsAlbums && !asked.report
        )
        let saved = await keeper.load()

        // The holiday table is built for the years the library actually holds
        // and no others. Trips need it too now: a short trip over a holiday is
        // named after the holiday.
        //
        // Turned off, there are no holidays at all, here or in trip names. On,
        // a holiday the devices have looked at has to look like itself.
        let years = try await libraryYears(spaceID: spaceID, on: sql)
        let calendar = curation.holidays ? Holidays.table(forYears: years) : [:]
        let reading = curation.enabled && curation.isPersonal
            ? try await read(
                spaceID: spaceID, userID: userID, curation: curation, calendar: calendar,
                saved: saved ?? [], on: sql
            )
            : Reading(holidays: calendar)
        let evidence = reading.days
        let primaryHolidays = reading.holidays
        let events = reading.events

        let onThisDay = try await onThisDayCollections(
            spaceID: spaceID, today: today, userID: userID, on: sql
        )
        // Every trip the library holds, for the ones a family takes every
        // year (see `tripTraditions`); the page and See All show the latest.
        // A trip over a holiday a family travels for is that holiday's,
        // tree or not: Christmas at the beach has none, and is still what the
        // family calls "Christmas in Clearwater Beach" (his word, 2026-11-10).
        let tripHolidays = primaryHolidays.merging(
            calendar.filter { YearlyPatterns.gatherings.contains(YearlyPatterns.family(of: $0.value)) },
            uniquingKeysWith: { evidenced, _ in evidenced }
        )
        let tripsFound = try await trips(
            spaceID: spaceID, userID: userID,
            holidays: tripHolidays, evidence: evidence, geocoder: geocoder,
            on: sql
        )
        let everyTrip = tripsFound.cards
        let trips = await keeper.keep(
            trips: Array(everyTrip.prefix(tripsLimit)),
            saved: saved, limit: tripsLimit,
            rejudge: { key in
                Self.judgeKept(
                    trip: key, in: tripsFound, holidays: tripHolidays, evidence: evidence,
                    geocoder: geocoder
                )
            }
        )

        // Days already inside a trip are not also occasions of their own. Two
        // weeks on the Outer Banks are one card, not one card plus fourteen,
        // and a Christmas spent away is already in the trip's name.
        let claimed = Set(trips.flatMap { Self.days(inKey: $0.key) })

        let names = try await occasionNames(
            spaceID: spaceID, userID: userID, years: years, on: sql
        )
        // A name typed on a season is kept on its first day, which is a game
        // like the others. See `Seasons.openers`.
        let openers = Seasons.openers(names, events: events, leaving: claimed)
        var named = names.days.filter { openers[$0.key] == nil }
        // What the owner calls days and trips like the ones they've named, and
        // the days they made an album of. See OwnWords.swift.
        let learned = curation.enabled && curation.isPersonal
            ? try await OwnWords.load(spaceID: spaceID, userID: userID, learned: curation.nas != "off", on: sql)
            : OwnWords()
        let tripNames = curation.enabled && curation.isPersonal ? OwnWords.trips(everyTrip, names: names) : [:]
        // A name typed on a trip's card is the trip's from then on. Its own
        // title stays underneath, for what reads the place or the year out of
        // it: an anniversary, or the trip a family takes every July.
        func byName(_ trip: CollectionSummary) -> CollectionSummary {
            guard trip.kind == .trip, trip.spaceID == nil else { return trip }
            return names.ofTrip(trip.key).map(trip.named) ?? tripNames[trip.key].map(trip.withTitle) ?? trip
        }
        // What of each event day was the event, so its album is the party and
        // not the morning at the pool before it. See `EventScope`.
        let scope = curation.enabled && curation.isPersonal
            ? try await Self.eventScope(
                spaceID: spaceID, userID: userID, source: curation.source, both: curation.readsBoth,
                events: events, filled: reading.filled, named: named, on: sql
            )
            : EventScope()
        // Who is in each day's photos, for the names below. Alongside the
        // rest, as `peopleFound` is.
        let whoseShown = CuratedAlbums.whose(in: saved ?? [])
        async let whoFound: NamedPeople = curation.showsPeople
            ? Self.namedPeople(spaceID: spaceID, userID: userID, scope: scope, shown: whoseShown, on: sql)
            : NamedPeople()
        async let squaresFound: [PeoplesPlaces.Square] = curation.showsPeople
            ? Self.squares(spaceID: spaceID, userID: userID, on: sql) : []

        // Events and trips keep the primary reading. For holidays alone, the
        // NAS can independently confirm a date the devices ruled out.
        var holidays = primaryHolidays
        var rescued = Set<String>()
        if curation.holidays, curation.readsBoth {
            let rejected = calendar.filter { day, name in
                primaryHolidays[day] == nil && events[day] == nil &&
                    (evidence[day]?.total ?? 0) > 0 && CurationVocabulary.clearHolidayEvidence[name] != nil
            }
            for (day, name) in rejected {
                guard let rules = CurationVocabulary.clearHolidayEvidence[name],
                      reading.nas[day]?.meets(rules) == true else { continue }
                holidays[day] = name
                rescued.insert(day)
            }
        }

        // What comes round every year, planned from the library's calendar
        // before the occasions query, so that query brings back every year of
        // each. See `YearlyPatterns`.
        let library = try await libraryDays(spaceID: spaceID, on: sql)
        let annual = try await annualNames(spaceID: spaceID, userID: userID, on: sql)
        // What the owner has their own words for comes round like any event.
        let ownYearly = learned.yearly(names, leaving: claimed.union(holidays.keys).union(openers.keys))
        let comesRound = events.merging(ownYearly, uniquingKeysWith: { _, own in own })
        let yearly = YearlyPatterns.plan(
            days: library, years: years, today: today,
            holidays: holidays, rescued: rescued, calendar: calendar, named: named, annual: annual,
            events: comesRound, evidence: evidence, claimed: claimed, personal: curation.isPersonal
        )
        var cardHolidays = holidays
        for day in yearly.companions.values { cardHolidays[day] = calendar[day] }
        // Room for the games a season takes in, so the list is as long as
        // ever once they're one card.
        let games = curation.showsPeople && !asked.report
            ? events.values.count { SportSeason.sports[$0.tag] != nil || $0.tag == CurationVocabulary.anyGame } : 0
        var found = try await occasions(
            spaceID: spaceID, userID: userID, named: named,
            holidays: cardHolidays, events: events, excluding: claimed,
            recurring: library.recurring, yearly: yearly, scope: scope, limit: occasionsLimit + games, on: sql
        )

        // Everyone, and what follows from knowing them: whose house each day
        // was at, and what a child did for the first time.
        var whoIsWho = try await whoFound
        let squares = try await squaresFound
        if !whoIsWho.isEmpty {
            whoIsWho.places = PeoplesPlaces(
                squares, people: whoIsWho.everyone, events: events, holidays: calendar
            )
            whoIsWho.firsts = Firsts(people: whoIsWho, events: events, evidence: evidence)
        }

        // Each season in place of its games. See Seasons.swift.
        func seasons(leaving named: some Collection<String>) -> [SportSeason] {
            SportSeason.find(
                events: events, people: whoIsWho, photographed: Set(found.rows.map(\.day)),
                leaving: claimed.union(named)
            )
        }
        var played = seasons(leaving: Set(named.keys))
        let strays = openers.filter { day, _ in !played.contains { $0.days.first == day } }
        if !strays.isEmpty {
            // Typed on a game after all.
            named.merge(strays, uniquingKeysWith: { _, name in name })
            played = seasons(leaving: Set(named.keys))
            found.occasions = Self.naming(strays, in: found.occasions, rows: found.rows)
        }
        let seasons = Seasons(
            played, rows: found.rows, named: openers,
            south: Set(evidence.filter(\.value.isSouth).keys)
        )
        let each = await keeper.keep(
            occasions: found.occasions,
            saved: saved, claimed: claimed, outside: scope.filter,
            standing: CuratedAlbums.Standing(
                named: named, showEvents: curation.enabled, showHolidays: curation.holidays,
                // A holiday shown on its date alone is the person's analysis
                // still to come, which can withdraw it.
                unseen: Set(calendar.filter { Self.looksLike($1, on: $0, by: reading.evidence) == nil }.keys),
                unlike: Set(calendar.keys).subtracting(cardHolidays.keys),
                // A kept event album on one of these has lost its reason.
                noEvent: reading.noEvent.subtracting(cardHolidays.keys),
                byNAS: reading.filled
            ),
            limit: occasionsLimit + games
        )
        // Days like the ones the owner has named, where nothing else on the
        // page is about them. Not kept with the rest: they're kept as what
        // was learned, and go with it. A season's name is the season's, and
        // says nothing of one game.
        var ofDays = names
        for day in openers.keys { ofDays.once[day] = nil }
        let words = learned.standing(on: ofDays, people: whoIsWho.everyone.values.map { Self.firstName($0.name) })
        let ownRows = try await dayRows(
            of: Array(Set(words.days.keys).union(ownYearly.keys)), spaceID: spaceID, userID: userID, on: sql
        )
        let wordCards = words.occasions(
            rows: ownRows,
            leaving: claimed.union(named.keys).union(calendar.keys)
                .union(each.flatMap { Self.days(inKey: $0.summary.key) })
        )
        let occasions = seasons.folding(each + wordCards, limit: occasionsLimit)
        let order = YearlyPatterns.Order(today: today)
        let until = library.counts.keys.max().flatMap(CivilDay.number) ?? order.today
        func ended(_ last: Int) -> Bool {
            YearlyPatterns.hasEnded(last, today: order.today, photographedUntil: until)
        }
        var comingRound = yearly
        comingRound.leave(seasons)
        let traditions = comingRound.traditions(
            rows: found.rows + ownRows, order: order,
            holidays: cardHolidays, named: named, annual: annual, events: comesRound, ended: ended
        )
        // The same people at the same time every year. See GetTogethers.swift.
        let away = Set(everyTrip.flatMap { Self.days(inKey: $0.key) })
        let gathered = GetTogether.find(
            people: whoIsWho, counts: library.counts, trips: everyTrip, events: events,
            holidays: Self.aroundGatherings(years: years), claimed: away
        )
        let together = gathered.filter { !$0.isATrip }
        let more = try await dayRows(
            of: together.flatMap(\.openDays), spaceID: spaceID, userID: userID, on: sql
        )
        let dayRows = Dictionary((found.rows + ownRows).map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
            .merging(more.map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
        // Which tradition each day is a year of, so Holidays & Occasions can
        // leave Christmas 2023 to the Christmas card above it, in an app that
        // shows one. See `CollectionSummary.tradition`.
        var yearOf: [String: String] = [:]
        for tradition in traditions {
            for year in tradition.years {
                for day in Self.days(inKey: year.key) { yearOf[day] = tradition.id }
            }
        }
        func yearMarked(_ card: CollectionSummary) -> CollectionSummary {
            // A shared library's album is never a year of one of yours.
            guard card.spaceID == nil,
                  let tradition = Self.days(inKey: card.key).lazy.compactMap({ yearOf[$0] }).first
            else { return card }
            return card.inTradition(tradition)
        }

        // Over the Years, each card led by its year with the best photo.
        let signs = curation.enabled && curation.isPersonal
            ? try await Self.signPhotos(
                traditions, patterns: yearly.patterns, events: events, spaceID: spaceID,
                userID: userID, nas: curation.nas != "off", scope: scope, on: sql
            ) : [:]
        let overTheYears = try await Self.coverFirst(
            order.sorted((
                traditions
                    + Self.tripTraditions(everyTrip, today: today, with: gathered, ended: ended)
                    + seasons.traditions(today: order.today, ended: ended)
                    + together.compactMap { $0.tradition(rows: dayRows, today: order.today, ended: ended) }
            ).map { ($0, $0.years.count) }),
            signs: signs,
            dayCovers: dayRows.mapValues(\.coverAssetIDs),
            userID: userID, faces: curation.enabled && curation.showsPeople, on: sql
        )

        // The family's photos, for an app that asks for them (`family=1`) on
        // the person's own page: each album filled from the shared libraries
        // and shared albums they're in, the shared libraries' albums they
        // were at among their own, and the rest in each library's row. See
        // `FamilyAlbums`. Without it the page is exactly what it was.
        //
        // Looked for alongside the reads below, which it doesn't need: on a
        // NAS its tenth of a second or so is then no longer added to every
        // load of the page (2026-12-16).
        async let familyFound: FamilyPage? = wantsFamily
            ? familyPage(
                viewer: userID, personal: spaceID, albumRows: asked.albumRows, curation: curation,
                geocoder: geocoder, trips: trips + everyTrip, occasions: occasions,
                traditions: overTheYears, scope: scope, on: sql
            )
            : nil

        let deleted = try await recentlyDeleted(
            spaceID: spaceID, on: sql
        )
        let arrived = try await recentlyAdded(spaceID: spaceID, on: sql)
        let marked = try await favorites(
            spaceID: spaceID, userID: userID, on: sql
        )
        let revisited = try await revisits(
            spaceID: spaceID, userID: userID, on: sql
        )
        let season = try await lastSeason(
            spaceID: spaceID, today: today, userID: userID, on: sql
        )
        let anniversaries = Self.anniversaries(of: trips, today: today)
        let types = try await mediaTypes(
            spaceID: spaceID, userID: userID, curation: curation, on: sql
        )
        let comingUp = Self.comingUp(occasions, today: today)

        // Anything anchored to *today* outranks everything else: this day in an
        // earlier year, the week you were away in one, or last year's Christmas
        // in the weeks before this one. Those are answers to "why open this
        // now", and the rest are answers to "what else is here".
        let anchored = ([onThisDay.first, comingUp] + anniversaries).compactMap { $0 }

        let family = try await familyFound

        // The rest is a pool, and the pool is the point. A page that always
        // opens on the same card stops being looked at — so on a day with
        // nothing anchored to it, the hero moves. Dealt by the date and the
        // library, so it holds still all day, on every device, and has changed
        // by tomorrow. See `highlights` and `DailyDeal`.
        //
        // Not one of your occasions that's part of a family trip you were on
        // (see `family` above): the trip is listed just below, and the same
        // photographs twice on one screen is one idea said twice.
        var deal = DailyDeal(day: todayStamp, spaceID: spaceID)
        let fondness = Fondness(
            favorites: try await Fondness.favorites(spaceID: spaceID, userID: userID, on: sql),
            close: whoIsWho.daysOfClose
        )
        let pool = Self.highlights(
            trips: trips, revisits: revisited, season: season,
            occasions: occasions.filter {
                $0.occasion != nil && family?.inTrips.contains($0.summary.key) != true
            }.map(\.summary),
            fondness: fondness, deal: &deal
        )

        // The row the page opens on, the way Photos opens on its featured
        // memories and photos: a handful of cards to swipe, each with its own
        // reason to be looked at today. What's tied to today comes first, then
        // the day's highlights with a featured photo or two among them. All
        // dealt by the date, so each day starts somewhere new and the row
        // holds still while you're looking at it. The first card is `hero`,
        // all an older app draws.
        // Every trip, not only the forty the page lists: a photo from
        // Christmas 2012 is from a trip far older than those. And every day
        // named or seen to be an event, for the same reason.
        let featuredDays = FeaturedDays(
            // A game by itself, since the photo opens its own day.
            trips: (trips + everyTrip).map(byName), occasions: each + wordCards, holidays: holidays,
            awayHolidays: tripHolidays, home: tripsFound.away.values.lazy.compactMap(\.home).first,
            named: named, events: events
        )
        let photos = curation.enabled && curation.isPersonal
            ? try await featuredPhotos(
                spaceID: spaceID, userID: userID, today: today, seed: todayStamp,
                close: whoIsWho.close, naming: featuredDays, on: sql
            )
            : []
        let photoDays = Set(photos.map(\.key))
        var featured = Self.featuredRow(
            today: anchored, highlights: pool, photos: photos, deal: &deal
        )

        // Last Christmas on top of the page in December needs saying why, or
        // it reads as the page being a year behind.
        if let comingUp, let name = occasions.first(where: { $0.summary.key == comingUp.key })?.occasion,
           let index = featured.firstIndex(where: { $0.key == comingUp.key }) {
            featured[index] = featured[index].withKicker("\(name.uppercased()) IS COMING UP")
        }
        let hero = featured.first

        // Whatever became the hero is not also listed below it. Matched on the
        // *key* rather than the id: an anniversary is a trip wearing a
        // different sentence, so comparing ids let "Two years ago you were in
        // Nags Head" sit directly above "Six days in Nags Head" — the same
        // photographs, twice, on one screen. Nor is the same place or the same
        // occasion from another year: last Christmas as the hero and the one
        // before it as a row is one idea said twice.
        let heroKey = hero?.key
        let heroOccasion = occasions.first { $0.summary.key == heroKey }?.occasion
        // Every card in the top row, not only the first: one swipe brings any
        // of them up above the sections, and the same trip there and in a row
        // just below it is the same photographs twice on one screen.
        let featuredKeys = Set(featured.map(\.key))

        let unfeaturedTrips = trips.filter { !featuredKeys.contains($0.key) }
        let unfeaturedOccasions = occasions.filter { !featuredKeys.contains($0.summary.key) }

        let people = try await peopleFound

        // Named for the people in them, where it plainly fits: "Celebrating
        // James's 2nd Birthday", "Dalton Christmas 2023", "Jack's Soccer
        // Game". Added as the page is drawn and never kept, so each name the
        // owner gives shows up at once, and goes again with it or with People.
        // A name the owner gave an album is never touched. See `naming`.
        let folded = each.filter(seasons.holds)
        let occasionByKey = Dictionary(
            (occasions + folded).map { ($0.summary.key, $0) }, uniquingKeysWith: { first, _ in first }
        )
        func mark(_ card: CollectionSummary) -> Named {
            // Named for the people in your own photos, so not a shared
            // library's album: who's in it isn't yours to name (yet).
            guard card.spaceID == nil else { return Named(card: card) }
            // A featured photo's day by what Holidays & Occasions would call
            // it, however old it is. See `FeaturedDays`.
            let occasion = occasionByKey[card.key]
                ?? (photoDays.contains(card.key) ? featuredDays.occasion(of: card) : nil)
            // The owner's word for a day like it, ahead of what the photos
            // showed. A holiday is the calendar's, and a season says whose.
            if card.kind == .day, !card.isNamed, occasion?.isHoliday != true, occasion?.season == nil,
               let own = words.name(on: Self.days(inKey: card.key)),
               !Self.days(inKey: card.key).contains(where: { claimed.contains($0) || cardHolidays[$0] != nil }) {
                let titled = card.withTitle(own)
                return Self.naming(titled, people: whoIsWho, occasion: Occasion(summary: titled, occasion: own))
            }
            return Self.naming(byName(card), people: whoIsWho, occasion: occasion)
        }

        // Your own occasions that were part of a trip of theirs you were on
        // are that trip's now, as they are when the trip is yours.
        // A trip worth naming is worth listing; see `weight`.
        let ownTrips = unfeaturedTrips.map { names.ofTrip($0.key) == nil ? $0 : $0.named($0.title) }
        let listedTrips = family.map { ownTrips + $0.trips } ?? ownTrips
        let listedOccasions = family.map { family in
            unfeaturedOccasions.filter { !family.inTrips.contains($0.summary.key) } + family.occasions
        } ?? unfeaturedOccasions

        let heroCard = hero.map(mark)
        let tripCards = Self.featuredTrips(
            listedTrips, today: today, heroPlace: hero.flatMap(Self.place(of:)), fondness: fondness
        ).map(mark)
        let dayCards = Self.featuredOccasions(
            listedOccasions, today: today, comingUp: comingUp, heroOccasion: heroOccasion, fondness: fondness
        ).map(yearMarked).map(mark)
        let allTripCards = family.map { family in
            Array((trips + family.trips).sorted { $0.key > $1.key }.prefix(tripsLimit))
        }.map { $0.map(mark) } ?? trips.map(mark)
        let allOccasionCards = family.map { family in
            Array((occasions.filter { !family.inTrips.contains($0.summary.key) } + family.occasions)
                .sorted { $0.summary.key > $1.summary.key }.prefix(occasionsLimit))
        }.map { $0.map { mark(yearMarked($0.summary)) } } ?? occasions.map { mark(yearMarked($0.summary)) }
        // Whose each was, for the next page to hold to.
        await keeper.remember(
            Dictionary(
                (allOccasionCards + folded.map { mark($0.summary) })
                    .filter { $0.card.spaceID == nil }.map { ($0.card.key, $0.whose) },
                uniquingKeysWith: { first, _ in first }
            ),
            saved: saved
        )
        let featuredCards = featured.map(mark)
        let traditionCards = overTheYears.map { found -> (tradition: Tradition, people: [String: [UUID]]) in
            let tradition = OwnWords.naming(found, by: { words.named(byName($0)) })
            let players = seasons.whose(tradition)
            return players.isEmpty ? Self.naming(tradition, people: whoIsWho) : (tradition, players)
        }
        let wideTripCards = Self.featuredTrips(
            listedTrips, today: today, heroPlace: hero.flatMap(Self.place(of:)),
            limit: Self.wideLimit, fondness: fondness
        ).map(mark)
        // What happened once: the years of a tradition are its card's.
        let wideDayCards = Self.featuredOccasions(
            listedOccasions.filter { yearMarked($0.summary).tradition == nil },
            today: today, comingUp: comingUp, heroOccasion: heroOccasion,
            limit: Self.wideLimit, fondness: fondness
        ).map(mark)

        // Whoever a card names, its cover shows. One look at the photos of
        // everyone named, on every day of every card that names them. See
        // `showing`.
        let cards = [heroCard].compactMap { $0 } + tripCards + dayCards + allTripCards
            + allOccasionCards + featuredCards + wideTripCards + wideDayCards
        var askedPeople = Set<UUID>()
        var askedDays = Set<String>()
        for card in cards where !card.people.isEmpty {
            askedPeople.formUnion(card.people)
            askedDays.formUnion(Self.days(inKey: card.card.key))
        }
        for (tradition, named) in traditionCards where !named.isEmpty {
            askedPeople.formUnion(named.values.joined())
            for year in tradition.years { askedDays.formUnion(Self.days(inKey: year.key)) }
        }
        let pictured = try await Self.photosOf(
            askedPeople, on: askedDays, spaceID: spaceID, userID: userID, scope: scope, on: sql
        )
        // What each card could show besides the few it came with, and what
        // it's about: an event's own photos, a holiday's tree, every day of a
        // trip rather than its last. See CardCovers.swift.
        let signsOfYear = Dictionary(
            traditions.flatMap { tradition in
                tradition.years.compactMap { year in
                    year.coverAssetIDs.first.flatMap { signs[tradition.id]?[$0] }.map { (year.key, $0) }
                }
            },
            uniquingKeysWith: { first, _ in first }
        )
        let dayCovers = Dictionary(found.rows.map { ($0.day, $0.coverAssetIDs) }, uniquingKeysWith: { first, _ in first })
        func offered(_ card: CollectionSummary) -> (photos: [UUID], signs: [String], moment: Bool) {
            let days = Self.days(inKey: card.key)
            var photos = card.coverAssetIDs
            switch card.kind {
            case .trip, .anniversary:
                let each = days.compactMap { tripsFound.away[$0]?.coverAssetIDs }
                let turns = (0..<3).flatMap { turn in each.compactMap { $0.dropFirst(turn).first } }
                photos += Self.spread(turns, to: Self.coverPerTrip)
                let event = Self.tripEvent(days: days, evidence: evidence)
                return (photos, event.map { [$0.tag] } ?? [], false)
            case .day:
                if let event = days.lazy.compactMap({ events[$0] }).first {
                    photos += Self.spread(days.flatMap { scope.covers[$0] ?? [] }, to: Self.coverPerDay)
                    return (photos, [event.tag], CurationVocabulary.lifeEvents.contains(event.tag))
                }
                guard let holiday = days.lazy.compactMap({ cardHolidays[$0] }).first else { return (photos, [], false) }
                let shows = (signsOfYear[card.key] ?? [])
                    .sorted { ($0.priority, $0.confidence, $1.seed) > ($1.priority, $1.confidence, $0.seed) }
                photos += days.flatMap { dayCovers[$0] ?? [] } + shows.prefix(Self.coverPerDay).map(\.id)
                return (photos, CurationVocabulary.coverSigns(ofHoliday: holiday), false)
            default:
                return (photos, [], false)
            }
        }
        // A featured photo is the photo it is, and the family's cards show
        // theirs.
        func choosesCover(_ card: CollectionSummary) -> Bool {
            card.spaceID == nil && !card.isFeaturedPhoto && !card.coverAssetIDs.isEmpty
        }
        let ownCards = curation.enabled && curation.isPersonal ? cards.map(\.card).filter(choosesCover) : []
        let offers = Dictionary(ownCards.map { ($0.id, offered($0)) }, uniquingKeysWith: { first, _ in first })
        let shots = try await Self.coverShots(
            of: Set(offers.values.flatMap(\.photos)), userID: userID, faces: curation.showsPeople, on: sql
        )
        let everyone = Set(whoIsWho.firstDay.keys)
        var coversOf: [String: [UUID]] = [:]
        for card in ownCards where coversOf[card.id] == nil {
            guard let offer = offers[card.id] else { continue }
            var once = Set<UUID>()
            let ranked = Self.rankedCovers(
                offer.photos.filter { once.insert($0).inserted }.compactMap { shots[$0] },
                signs: offer.signs, moment: offer.moment, people: everyone, close: whoIsWho.close,
                current: card.coverAssetIDs.first
            )
            guard let best = ranked.first, best != card.coverAssetIDs.first else { continue }
            coversOf[card.id] = Array(([best] + card.coverAssetIDs.filter { $0 != best }).prefix(Self.coverDepth))
        }
        func shown(_ named: Named) -> CollectionSummary {
            let card = named.card.isNamed ? named.card.withKeptName(names.kept(on: named.card)) : named.card
            // Whoever it names, and otherwise the best there is.
            let covers = Self.showing(
                named.people, covers: card.coverAssetIDs, days: Self.days(inKey: card.key),
                photos: pictured, scope: scope, theMoment: !card.isFeaturedPhoto
            ) ?? coversOf[card.id] ?? card.coverAssetIDs
            return covers == card.coverAssetIDs ? card : card.withCovers(covers, versions: nil)
        }
        func shown(_ tradition: Tradition, naming named: [String: [UUID]]) -> Tradition {
            let years = tradition.years.map { year in shown(Named(card: year, people: named[year.key] ?? [])) }
            let covers = named[tradition.id].map { people in
                Self.showing(
                    people, covers: tradition.coverAssetIDs,
                    days: tradition.years.flatMap { Self.days(inKey: $0.key) }, photos: pictured, scope: scope,
                    signs: signs[tradition.id] ?? [:]
                ) ?? tradition.coverAssetIDs
            } ?? tradition.coverAssetIDs
            return Tradition(
                id: tradition.id, title: tradition.title, subtitle: tradition.subtitle,
                count: tradition.count, coverAssetIDs: covers, years: years,
                next: tradition.next, naming: tradition.naming
            )
        }

        let answer = CollectionsResponse(
            hero: heroCard.map(shown),
            trips: tripCards.map(shown),
            days: dayCards.map(shown),
            // Somewhere you haven't been in years is a lovely thing to open on
            // and a list of four of them is a lot to scroll past, so they are
            // the hero some days and a row on none.
            revisits: [],
            mediaTypes: types,
            recentlyDeleted: deleted,
            recentlyAdded: arrived,
            favorites: marked,
            allTrips: allTripCards.map(shown),
            allOccasions: allOccasionCards.map(shown),
            featured: featuredCards.map(shown),
            traditions: traditionCards.map { shown($0.tradition, naming: $0.people) },
            wideTrips: wideTripCards.map(shown),
            wideDays: wideDayCards.map(shown),
            // No Together: two people's album was one section too many on a
            // page that already had a lot going on (his call, 2026-11-09).
            // People's names go into the albums the page already has.
            people: people
        )
        // Every trip and occasion with the photos it takes in from the
        // family's libraries, and their rows, counted once the page is final.
        let filled = family?.filled(answer) { shown(mark($0)) } ?? answer
        // Which thumbnail each cover is, looked up once for the whole page
        // rather than in each section's cover query: a dozen ways of choosing
        // covers, and one place that has to remember the versions.
        var page = Page(answer: filled.withCoverVersions(
            try await Self.thumbVersions(of: filled.allCoverAssetIDs, on: sql)
        ))
        if asked.report {
            let listed = Set((allTripCards + allOccasionCards).flatMap { Self.days(inKey: $0.card.key) })
            let thin = Set(events.keys).union(holidays.keys).union(named.keys).subtracting(listed)
            page.thinDays = try await dayTotals(of: Array(thin), spaceID: spaceID, on: sql)
                .sorted { $0.day > $1.day }
                .compactMap { total in
                    guard let title = featuredDays.title(of: total.day, place: total.place) else { return nil }
                    let card = CollectionSummary(
                        kind: .day, key: total.day, title: title, subtitle: nil,
                        count: total.count, coverAssetIDs: []
                    )
                    return Self.naming(card, people: whoIsWho, occasion: featuredDays.occasion(of: card)).card
                }
        }
        return page
    }

    /// Each asset's `thumb_version`: what an answer's `coverVersions` say, so
    /// a device fetches a cover the NAS has made again rather than keeping
    /// the one it cached first. A cover's version is in its thumbnail's URL
    /// and the app's cache key, as a timeline item's is.
    ///
    /// One primary-key lookup for everything an answer draws, the Albums
    /// page's every card or the album list's covers: about a millisecond for
    /// 300 covers among 70,000 assets, measured on a Mac.
    static func thumbVersions(
        of assetIDs: Set<UUID>, on sql: any SQLDatabase
    ) async throws -> [UUID: Int] {
        guard !assetIDs.isEmpty else { return [:] }
        struct Row: Decodable {
            let id: UUID
            let thumbVersion: Int
        }
        let rows = try await sql.raw("""
            SELECT id, thumb_version AS "thumbVersion"
            FROM assets
            WHERE id = ANY(\(bind: Array(assetIDs)))
            """).all(decoding: Row.self)
        return Dictionary(rows.map { ($0.id, $0.thumbVersion) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Named for the people in it

    /// One person the owner named, in one day's photos.
    struct Presence {
        let personID: UUID
        let name: String
        let relation: String?
        let isMe: Bool
        let photos: Int
    }

    /// Who the owner named, for the page's titles: day by day, with the day
    /// each was first photographed and the day the library begins, which
    /// together say how old a child turned.
    struct NamedPeople {
        var byDay: [String: [Presence]] = [:]
        var firstDay: [UUID: String] = [:]
        var libraryFirstDay: String?
        /// Whose birthday each birthday party was, by day. See
        /// `whoseBirthday`.
        var birthdays: [String: Presence] = [:]
        /// The parties whose cake was photographed with somebody at it, in two
        /// photos at least, and the graduations whose caps and gowns were:
        /// there, those photos say whose it was, or that it isn't plain, and
        /// nothing else is asked.
        var settled: Set<String> = []
        /// When each person's birthday comes round, by the parties above.
        var comingRound = Birthdays()
        /// Whose graduation, wedding or game each other event was, by day. A
        /// wedding is two people's.
        var whose: [String: [Presence]] = [:]
        /// What's written in each party's photos of the cake, by day: the
        /// numbers the owner's devices read in each. See `writtenAge`.
        var writing: [String: [CakeWriting]] = [:]
        /// When they were born, by the cakes of several years. See `Births`.
        var births = Births()
        /// The owner's own people. See `closest`.
        var close: Set<UUID> = []
        /// Whose home each day was spent at, where it's plain, and what
        /// children did for the first time. See WhosePlace.swift and
        /// Firsts.swift.
        var places = PeoplesPlaces()
        var firsts = Firsts()
        var isEmpty: Bool { byDay.isEmpty }

        /// One of each, whichever day they were seen on.
        var everyone: [UUID: Presence] {
            var all: [UUID: Presence] = [:]
            for seen in byDay.values { for person in seen { all[person.personID] = person } }
            return all
        }

        /// The days somebody close to the owner is in the photos of. Not the
        /// owner: that's most selfies.
        var daysOfClose: Set<String> {
            Set(byDay.filter { $0.value.contains { !$0.isMe && close.contains($0.personID) } }.keys)
        }

        func isSettled(on days: [String]) -> Bool { days.contains(where: settled.contains) }

        /// Whose birthday it was, on any of these days.
        func birthday(on days: [String]) -> Presence? {
            days.lazy.compactMap { birthdays[$0] }.first
        }

        /// Whose birthday it was, on a card of these days with `count`
        /// photos: by the cake, and where the cake was photographed with no
        /// one, whoever the day's photos are of. Then someone whose birthday
        /// it is about now by other years, or else the one person it's plainly
        /// of, and never someone whose birthday is another time of year.
        func birthday(on days: [String], there: Presences, of count: Int) -> Presence? {
            if let theirs = birthday(on: days) { return theirs }
            guard !isSettled(on: days), let day = days.last else { return nil }
            let due = there.ranked.filter { $0.photos >= 3 && comingRound.isDue($0.personID, on: day) }
            if due.count == 1 { return due[0] }
            return there.focus(of: count).flatMap { comingRound.isElsewhere($0.personID, on: day) ? nil : $0 }
        }
    }

    /// One photo of a birthday's cake that has numbers written in it.
    struct CakeWriting {
        let numbers: Set<Int>
        /// Who the owner named in it.
        let people: Set<UUID>
    }

    /// `shown` is whose each event was the last time the page said. See
    /// `CuratedAlbums.whose`.
    static func namedPeople(
        spaceID: UUID, userID: UUID, scope: EventScope = EventScope(), shown: [String: [UUID]] = [:],
        on sql: any SQLDatabase
    ) async throws -> NamedPeople {
        struct Row: Decodable {
            let day: String
            let personID: UUID
            let name: String
            let relation: String?
            let isMe: Bool
            let photos: Int
        }
        let rows = try await sql.raw("""
            SELECT to_char(\(unsafeRaw: TimelineController.localTime), 'YYYY-MM-DD') AS day,
                   p.id AS "personID", p.name, p.relation, p.is_me AS "isMe",
                   count(DISTINCT a.sha256)::int AS photos
            FROM person_faces pf
            JOIN people p ON p.id = pf.person_id AND p.name IS NOT NULL AND NOT p.hidden
            JOIN assets a ON a.sha256 = pf.sha256
            JOIN space_assets sa ON sa.asset_id = a.id AND sa.space_id = \(bind: spaceID)
                                AND sa.deleted_at IS NULL
            WHERE pf.user_id = \(bind: userID) AND pf.state IN ('auto', 'confirmed')
              AND \(unsafeRaw: TimelineController.visible)
              \(scope.filter)
            GROUP BY 1, p.id, p.name, p.relation, p.is_me
            """).all(decoding: Row.self)
        guard !rows.isEmpty else { return NamedPeople() }
        struct First: Decodable { let day: String? }
        let library = try await sql.raw("""
            SELECT to_char(min(\(unsafeRaw: TimelineController.localTime)), 'YYYY-MM-DD') AS day
            FROM space_assets sa JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID) AND sa.deleted_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
            """).first(decoding: First.self)
        var people = NamedPeople()
        people.libraryFirstDay = library?.day
        for row in rows {
            people.byDay[row.day, default: []].append(Presence(
                personID: row.personID, name: row.name, relation: row.relation, isMe: row.isMe, photos: row.photos
            ))
            if row.day < people.firstDay[row.personID, default: "9999"] { people.firstDay[row.personID] = row.day }
        }
        people.close = closest(byDay: people.byDay)
        try await findWhoseDays(&people, userID: userID, scope: scope, shown: shown, on: sql)
        people.births = Births(parties: people.birthdays, people: people)
        return people
    }

    /// Whose each event was, from everyone in the photos that show it, and
    /// what the photos of a birthday's cake have written in them, for how old
    /// they turned (see `writtenAge`). The rules are in WhoseDay.swift.
    static func findWhoseDays(
        _ people: inout NamedPeople, userID: UUID, scope: EventScope, shown: [String: [UUID]] = [:],
        on sql: any SQLDatabase
    ) async throws {
        let theirs = scope.showing.filter { day, _ in
            scope.tags[day].map { CurationVocabulary.lifeEvents.contains($0) || games[$0] != nil } ?? false
        }
        let (shots, known) = try await eventShots(
            Array(Set(theirs.values.joined())), moments: Set(scope.moments.values.joined()),
            userID: userID, on: sql
        )
        func named(_ shots: [EventShot]) -> Int {
            shots.count { $0.faces.keys.contains { known[$0]?.name != nil } }
        }
        func presence(_ person: Someone, on day: String) -> Presence? {
            person.name.map { name in
                Presence(
                    personID: person.id, name: name, relation: person.relation, isMe: person.isMe,
                    photos: people.byDay[day]?.first { $0.personID == person.id }?.photos ?? 1
                )
            }
        }

        var cakes: [String: (seats: [EventSeat], photos: Int, strangers: Int)] = [:]
        for (day, files) in theirs {
            let all = files.sorted().compactMap { shots[$0] }
            let here = all.filter { !$0.faces.isEmpty }
            let seats = EventSeat.seats(at: here, people: known)
            let strangers = all.count(where: \.isOfStranger)
            let isSettled = named(here) >= 2 || strangers >= strangersDay
            switch scope.tags[day] {
            case "birthday":
                cakes[day] = (seats, named(here), strangers)
                if isSettled { people.settled.insert(day) }
            case "graduation":
                people.whose[day] = whoGraduated(seats, photos: here.count, strangers: strangers)
                    .flatMap { presence($0, on: day) }.map { [$0] }
                if isSettled { people.settled.insert(day) }
            case "wedding":
                let two = whoMarried(all, people: known).compactMap { presence($0, on: day) }
                people.whose[day] = two.isEmpty ? nil : two
            default:
                people.whose[day] = whoPlayed(seats, photos: named(here)).flatMap { presence($0, on: day) }.map { [$0] }
            }
        }
        // Twice: whose each party plainly was says when each birthday comes
        // round, and that settles some that weren't plain, or were wrong.
        func birthdays(knowing birthdays: Birthdays) -> [String: Someone] {
            var found: [String: Someone] = [:]
            for (day, cake) in cakes {
                let seen = (people.byDay[day] ?? []).sorted { $0.photos > $1.photos }
                let most = seen.first.flatMap { first in
                    first.photos >= 2 && (seen.dropFirst().first?.photos ?? 0) < first.photos ? first.personID : nil
                }
                found[day] = whoseBirthday(
                    cake.seats, photos: cake.photos, strangers: cake.strangers, on: day,
                    birthdays: birthdays, mostSeen: most
                )
            }
            return found
        }
        people.comingRound = Birthdays(parties: birthdays(knowing: Birthdays()).mapValues(\.id))
        for (day, person) in birthdays(knowing: people.comingRound) {
            people.birthdays[day] = presence(person, on: day)
        }

        // A name the page has shown stays on its album while nothing says
        // otherwise: a few more faces matched can turn a plain answer into a
        // close one, and "Emma's Birthday" going back to "Birthday party" is
        // the page changing its mind over nothing. It goes when the photos say
        // it was someone else's, when her birthday turns out to be another
        // time of year, and when the owner says that isn't her.
        for (day, ids) in shown where theirs[day] != nil {
            let still = ids.compactMap { id in people.byDay[day]?.first { $0.personID == id } }
            guard !still.isEmpty, still.count == ids.count else { continue }
            if scope.tags[day] == "birthday" {
                guard people.birthdays[day] == nil, still.count == 1,
                      cakes[day]?.seats.contains(where: { $0.person.id == ids[0] }) == true,
                      !people.comingRound.isElsewhere(ids[0], on: day) else { continue }
                people.birthdays[day] = still[0]
            } else if people.whose[day] == nil {
                people.whose[day] = still
            }
        }

        // The numbers the owner's phone read in them: whole numbers from 1 to
        // 18, never the writing (`PhotoAnalyzer.readNumbers`).
        struct Written: Decodable { let sha256: String; let written: [Int] }
        let party = theirs.filter { scope.tags[$0.key] == "birthday" }
        let files = Array(Set(party.values.joined()))
        guard !files.isEmpty else { return }
        let written = try await sql.raw("""
            SELECT sha256, written::int8[] AS written
            FROM media_observations
            WHERE user_id = \(bind: userID) AND sha256 = ANY(\(bind: files)::text[])
              AND cardinality(written) > 0
            """).all(decoding: Written.self)
        let numbers = Dictionary(written.map { ($0.sha256, Set($0.written)) }, uniquingKeysWith: { a, _ in a })
        for (day, files) in party {
            let read = files.compactMap { file in
                numbers[file].map { numbers in
                    CakeWriting(numbers: numbers, people: Set((shots[file]?.faces.keys).map(Array.init) ?? [])
                        .filter { known[$0]?.name != nil })
                }
            }
            if !read.isEmpty { people.writing[day] = read }
        }
    }

    /// One person across a card's days, the most photographed first.
    struct Presences {
        let ranked: [Presence]

        init(_ people: NamedPeople, days: [String]) {
            var total: [UUID: Presence] = [:]
            for day in days {
                for seen in people.byDay[day] ?? [] {
                    let photos = (total[seen.personID]?.photos ?? 0) + seen.photos
                    total[seen.personID] = Presence(
                        personID: seen.personID, name: seen.name, relation: seen.relation,
                        isMe: seen.isMe, photos: photos
                    )
                }
            }
            ranked = total.values.sorted {
                $0.photos != $1.photos ? $0.photos > $1.photos
                    : ($0.name, $0.personID.uuidString) < ($1.name, $1.personID.uuidString)
            }
        }

        /// Who the photos are of, where one person plainly is: in at least
        /// three and half of them, and twice as many as anyone else. Never
        /// the owner: their photos are of everyone else.
        func focus(of count: Int) -> Presence? {
            let others = ranked.filter { !$0.isMe }
            guard let first = others.first, first.photos >= 3, first.photos * 2 >= count,
                  first.photos >= 2 * (others.dropFirst().first?.photos ?? 0)
            else { return nil }
            return first
        }

        /// What a family gathering is called after the people at it: the
        /// last name most of them share ("Dalton"), or "Family" for three or
        /// more of the owner's family. Nil when neither is plain.
        var familyWord: String? {
            let there = ranked.filter { $0.photos >= 2 }
            let surnames = Dictionary(grouping: there.compactMap { CollectionsController.surname($0.name) }, by: { $0 })
            if let shared = surnames.max(by: { ($0.value.count, $1.key) < ($1.value.count, $0.key) }),
               shared.value.count >= 2, shared.value.count * 2 >= there.count {
                return shared.key
            }
            let family = there.filter { $0.isMe || Relationship(rawValue: $0.relation ?? "")?.isFamily == true }
            return family.count >= 3 ? "Family" : nil
        }
    }

    /// The holidays a family gathers for, which a family's name suits:
    /// "Dalton Christmas 2023", "Family Thanksgiving 2024".
    static let gatheringHolidays: Set<String> = [
        "Christmas", "Christmas Eve", "Christmas Day", "Thanksgiving", "Easter", "Fourth of July",
    ]

    /// Games that are somebody's: whoever the photos are of was playing. And
    /// what else is one person's day, by the same rule.
    static let games: [String: String] = [
        "soccer": "Soccer Game", "baseball": "Baseball Game", "softball": "Softball Game",
        "basketball": "Basketball Game", "football": "Football Game", "volleyball": "Volleyball Game",
        "hockey": "Hockey Game", "tennis": "Tennis Match", "gymnastics": "Gymnastics Meet",
        "sports": "Game Day",
        "recital": "Recital", "first_day_of_school": "First Day of School", "prom": "Prom",
        "baptism": "Baptism", "communion": "First Communion", "quinceanera": "Quinceañera",
        "baby_shower": "Baby Shower", "science_fair": "Science Fair",
    ]

    /// A card named for the people in it, and who it names.
    struct Named {
        var card: CollectionSummary
        /// Whoever the title is about first ("Emma's Birthday"), then whoever
        /// is under it ("with Emma and Jack"). Its cover shows the first of
        /// them (`showingWhoItNames`). Empty for a card that names no one,
        /// and for a family's name ("Rivera Thanksgiving 2023"), which is
        /// everyone's.
        var people: [UUID] = []
        /// Of those, whose event the title says it was, for the page to
        /// remember. See `CuratedAlbums.remember`.
        var whose: [UUID] = []
    }

    /// A trip or an occasion, named for the people in it where it plainly
    /// fits, and never wordy:
    /// - a birthday party plainly someone's: "Celebrating James's 2nd
    ///   Birthday", or "James's Birthday" when his age isn't plain;
    /// - a graduation, a wedding or a game: "Emma's Graduation", "Sam &
    ///   Alex's Wedding", "Jack's Soccer Game";
    /// - a family holiday: "Dalton Christmas 2023", "Family Thanksgiving 2024";
    ///   Halloween plainly one child's: "James's Halloween 2023".
    ///
    /// Otherwise one or two people who are the focus go under the title:
    /// "with James", "with James and Grandma". Never a list of everyone.
    /// A name the owner gave the album is never changed.
    ///
    /// Says who the card names as well. See `Named`.
    static func naming(
        _ card: CollectionSummary, people: NamedPeople, occasion: Occasion?
    ) -> Named {
        guard !people.isEmpty, [.trip, .day, .anniversary].contains(card.kind) else { return Named(card: card) }
        let days = days(inKey: card.key)
        // A season says whose it is already.
        if let season = occasion?.season { return Named(card: card, people: [season.player.personID]) }
        let there = Presences(people, days: days)
        let home = people.places.home(on: days, trip: card.kind != .day)

        if !card.isNamed, card.kind == .day, let occasion, let name = occasion.occasion,
           let renamed = retitled(card, occasion: name, isEvent: occasion.isEvent,
                                  isHoliday: occasion.isHoliday, there: there, people: people, days: days) {
            return at(home, renamed, from: card, occasion: occasion)
        }
        let card = at(home, Named(card: card), from: card, occasion: occasion).card
        guard !there.ranked.isEmpty else { return Named(card: card) }

        // One or two people the photos are of, each in a third of them. Whose
        // house it was says who it was with.
        let hosts = Set(home?.people ?? [])
        let focus = there.ranked.filter {
            !$0.isMe && $0.photos >= 2 && $0.photos * 3 >= card.count && !hosts.contains($0.personID)
        }
        var names: [String] = []
        var named: [UUID] = []
        for person in focus where !names.contains(firstName(person.name)) {
            names.append(firstName(person.name))
            named.append(person.personID)
        }
        // Three or more, as the family would say it. See `company`.
        if let with = company(there, of: card.count), !hosts.isSuperset(of: with.people.map(\.personID)) {
            return Named(
                card: card.withSubtitle([card.subtitle, "with \(with.phrase)"].compactMap { $0 }.joined(separator: " · ")),
                people: with.people.map(\.personID)
            )
        }
        guard (1...2).contains(names.count) else { return Named(card: card) }
        let phrase = names.count == 1 ? "with \(names[0])" : "with \(names[0]) and \(names[1])"
        return Named(
            card: card.withSubtitle([card.subtitle, phrase].compactMap { $0 }.joined(separator: " · ")),
            people: named
        )
    }

    /// An occasion card under a title that says whose it was, or nil.
    static func retitled(
        _ card: CollectionSummary, occasion: String, isEvent: Bool, isHoliday: Bool,
        there: Presences, people: NamedPeople, days: [String]
    ) -> Named? {
        if isEvent, let event = CurationVocabulary.events.first(where: { $0.title == occasion }) {
            // Whoever the photos that show it are of, and otherwise whoever
            // the day's are.
            let whose = days.lazy.compactMap { people.whose[$0] }.first ?? []
            if let first = people.firsts.outing(event.tag, on: days, there: there, of: card.count) {
                return Named(card: moved(card, to: first.title, from: event.title), people: first.whose)
            }
            let theirs: [Presence]
            switch event.tag {
            case "birthday": theirs = [people.birthday(on: days, there: there, of: card.count)].compactMap { $0 }
            case "wedding": theirs = whose
            // The baby, where the owner has said who that is: a child of the
            // family first photographed that day.
            case "new_baby":
                theirs = there.ranked.filter { person in
                    isChildLike(person.relation) && people.firstDay[person.personID].map(days.contains) == true
                        && arrival(of: person.personID, people: people) != nil
                }
                guard theirs.count == 1 else { return nil }
            default:
                theirs = whose.isEmpty && !people.isSettled(on: days)
                    ? [there.focus(of: card.count)].compactMap { $0 } : whose
            }
            guard let person = theirs.first else { return nil }
            let first = firstName(person.name)
            let title: String
            switch event.tag {
            case "birthday":
                title = birthdayTitle(first, age: turned(person, on: days, people: people))
            case "graduation":
                title = "\(first)'s Graduation"
            case "wedding":
                title = "\(theirs.map { firstName($0.name) }.joined(separator: " & "))'s Wedding"
            case "new_baby":
                title = "Welcoming \(first)"
            default:
                guard let game = games[event.tag] else { return nil }
                title = "\(first)'s \(game)"
            }
            let ids = theirs.map(\.personID)
            return Named(card: moved(card, to: title, from: event.title), people: ids, whose: ids)
        }
        if isHoliday, card.title.hasPrefix(occasion) {
            if let first = people.firsts.holiday(occasion, on: days, there: there, of: card.count, people: people) {
                return Named(card: moved(card, to: first.title, from: occasion), people: first.whose)
            }
            if let home = people.places.home(on: days, trip: false) {
                // Whose house, ahead of whose family: it says both.
                return Named(card: card.withTitle(placed(card.title, after: occasion, at: home)), people: home.people)
            }
            if gatheringHolidays.contains(occasion), let family = there.familyWord {
                return Named(card: card.withTitle("\(family) \(card.title)"))
            }
            if occasion == "Halloween", let focus = there.focus(of: card.count), isChildLike(focus.relation) {
                return Named(card: card.withTitle("\(firstName(focus.name))'s \(card.title)"), people: [focus.personID])
            }
        }
        return nil
    }

    /// "Thanksgiving at Grandma's 2023" from "Thanksgiving 2023".
    static func placed(_ title: String, after occasion: String, at home: PeoplesPlaces.Home) -> String {
        "\(occasion) at \(home.phrase)\(title.dropFirst(occasion.count))"
    }

    /// A card that was at somebody's house, saying so in place of the town:
    /// "Cookout at Grandma's", and "Christmas at Grandma's 2023" for a trip
    /// there over Christmas. A title that names someone keeps to that, and the
    /// line under it says whose house. A title the owner typed is theirs, and
    /// so is one that says whose house already.
    static func at(
        _ home: PeoplesPlaces.Home?, _ named: Named, from card: CollectionSummary, occasion: Occasion?
    ) -> Named {
        guard let home, !card.isNamed, !named.card.title.contains(" at \(home.phrase)") else { return named }
        var named = named
        var parts = (named.card.subtitle ?? "").components(separatedBy: " · ").filter { !$0.isEmpty }
        let said = "at \(home.phrase)"
        if card.kind == .day {
            // The town, where the title or the line under it said one.
            let phrase = occasion?.occasion ?? ""
            let town = card.title.hasPrefix(phrase)
                ? whereabouts(inTitle: String(card.title.dropFirst(phrase.count)))?.place : nil
            if named.card.title == card.title, let town, !phrase.isEmpty, occasion?.isEvent == true {
                named.card = card.withTitle("\(phrase) \(said)")
                parts.insert(town, at: min(1, parts.count))
            } else if let index = parts.firstIndex(where: { $0 == town }) {
                parts[index] = said
            } else {
                parts.insert(said, at: min(1, parts.count))
            }
        } else if card.kind == .trip, isHolidayTrip(card.title),
                  let (preposition, place) = whereabouts(inTitle: card.title),
                  let range = card.title.range(of: " \(preposition) \(place)") {
            // "Christmas in Columbus 2023": the place runs to the year.
            let year = place.split(separator: " ").last.map(String.init) ?? ""
            named.card = card.withTitle(card.title.replacingCharacters(in: range, with: " \(said) \(year)"))
            parts.insert(String(place.dropLast(year.count + 1)), at: min(1, parts.count))
        } else {
            parts.insert(said, at: min(1, parts.count))
        }
        named.card = named.card.withSubtitle(parts.joined(separator: " · "))
        return named
    }

    /// "Celebrating James's 2nd Birthday", or "James's Birthday".
    static func birthdayTitle(_ first: String, age: Int?) -> String {
        age.map { "Celebrating \(first)'s \(ordinal($0)) Birthday" } ?? "\(first)'s Birthday"
    }

    /// The card under its new title, with the place its old title carried
    /// ("Birthday party in Culpeper") moved to the line under it.
    static func moved(_ card: CollectionSummary, to title: String, from phrase: String) -> CollectionSummary {
        var renamed = card.withTitle(title)
        let rest = card.title.hasPrefix(phrase) ? card.title.dropFirst(phrase.count) : ""
        let words = rest.split(separator: " ", maxSplits: 1)
        if words.count == 2, ["in", "at", "to"].contains(words[0]) {
            var parts = (card.subtitle ?? "").components(separatedBy: " · ").filter { !$0.isEmpty }
            parts.insert(String(words[1]), at: min(1, parts.count))
            renamed = renamed.withSubtitle(parts.joined(separator: " · "))
        }
        return renamed
    }

    /// How old someone turned at their party on `days`, where the photos say.
    ///
    /// What's written on that day's cake, where two photos of it say so,
    /// since that's the family's own word and wins over anything worked out
    /// (decided 2026-11-10). Then the cakes of other years (`Births`), which
    /// are the family's word too: where two other years agree on another age,
    /// that day's number was a brother's candle or a street number. Then, for
    /// a child of the family, how long since they first appeared.
    ///
    /// Never for the owner or anyone grown. Someone the owner hasn't said is
    /// a child has an age only from the cakes of several years.
    static func turned(_ person: Presence, on days: [String], people: NamedPeople) -> Int? {
        guard mayHaveAge(person), let day = days.last else { return nil }
        let isChild = isChildLike(person.relation)
        let byYears = days.lazy.compactMap { people.births.age(of: person.personID, on: $0) }.first
        if let written = isChild ? writtenAge(of: person, on: days, people: people) : nil {
            guard let byYears, byYears != written, people.births.isSure(of: person.personID, on: day)
            else { return written }
            return byYears
        }
        if let byYears { return byYears }
        guard isChild, people.births.known[person.personID] == nil else { return nil }
        return age(of: person, on: day, people: people)
    }

    /// The age written in the photos of a party's cake: a "2" candle, "Happy
    /// 2nd Birthday", a "TWO" banner (`PhotoAnalyzer.readNumbers`).
    ///
    /// The number has to be in two of its photos at least (see
    /// `numbers(writtenFor:on:people:)`), and in more of them than any other
    /// number. One photo alone never decides it. Never younger than they've
    /// been in the library.
    static func writtenAge(of person: Presence, on days: [String], people: NamedPeople) -> Int? {
        let ranked = numbers(writtenFor: person, on: days, people: people)
            .sorted { ($0.value, $1.key) > ($1.value, $0.key) }
        guard let top = ranked.first, top.value >= 2,
              ranked.count == 1 || ranked[1].value < top.value, let day = days.last,
              !isTooYoung(top.key, for: person, on: day, people: people)
        else { return nil }
        return top.key
    }

    /// How old a child turned on `day`, where it's plain: a child, grandchild,
    /// niece, nephew or cousin of the owner, first photographed at least two
    /// months into the library, which is when they arrived, and a whole number
    /// of years from then to within three weeks.
    static func age(of person: Presence, on day: String, people: NamedPeople) -> Int? {
        guard !person.isMe, let relation = person.relation, isChildLike(relation),
              let first = arrival(of: person.personID, people: people), let party = CivilDay.number(day)
        else { return nil }
        let days = Double(party - first)
        let years = (days / 365.2425).rounded()
        guard (1...18).contains(Int(years)), abs(days - years * 365.2425) <= 21 else { return nil }
        return Int(years)
    }

    /// A child of the family's, by what the owner said they are.
    static func isChildLike(_ relation: String?) -> Bool {
        guard let kind = relation.flatMap(Relationship.init(rawValue:))?.kind else { return false }
        return [.child, .grandchild, .nieceOrNephew, .cousin].contains(kind)
    }

    /// "James" from "James Dalton", "Grandma" from "Grandma Dalton".
    static func firstName(_ name: String) -> String {
        name.split(separator: " ").first.map(String.init) ?? name
    }

    /// The family name in a name, when it has one: "Dalton" from "James Dalton".
    static func surname(_ name: String) -> String? {
        var words = name.split(separator: " ").map(String.init)
        if let last = words.last, ["Jr", "Jr.", "Sr", "Sr.", "II", "III", "IV"].contains(last) { words.removeLast() }
        guard words.count >= 2, let last = words.last, last.count >= 2,
              last.first?.isUppercase == true,
              last.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "'" })
        else { return nil }
        return last
    }

    /// 1st, 2nd, 3rd, 4th, 11th, 12th, 13th, 21st.
    static func ordinal(_ number: Int) -> String {
        let suffix: String
        switch (number % 100, number % 10) {
        case (11...13, _): suffix = "th"
        case (_, 1): suffix = "st"
        case (_, 2): suffix = "nd"
        case (_, 3): suffix = "rd"
        default: suffix = "th"
        }
        return "\(number)\(suffix)"
    }

    /// Over the Years, named the same way: a birthday that's plainly the same
    /// child's every year becomes "James's Birthday", each year "Celebrating
    /// James's 2nd Birthday"; a family holiday's years take the family's
    /// name where it fits. A name the owner gave is never touched.
    ///
    /// Says who it names as well: the person a birthday comes round for, on
    /// the card (by its id) and on each year that's theirs (by the year's
    /// key). See `Named`.
    static func naming(
        _ tradition: Tradition, people: NamedPeople
    ) -> (tradition: Tradition, people: [String: [UUID]]) {
        guard !people.isEmpty else { return (tradition, [:]) }
        let birthday = CurationVocabulary.events.first { $0.tag == "birthday" }?.title ?? "Birthday party"
        if tradition.title.hasPrefix("Birthday on ") || tradition.title.hasPrefix(birthday) {
            let whose = tradition.years.map { year in
                let days = days(inKey: year.key)
                return (year, people.birthday(on: days, there: Presences(people, days: days), of: year.count))
            }
            let found = Set(whose.compactMap { $0.1?.personID })
            guard found.count == 1, whose.filter({ $0.1 != nil }).count >= 2,
                  let person = whose.compactMap(\.1).first
            else { return (tradition, [:]) }
            let first = firstName(person.name)
            var named = [tradition.id: [person.personID]]
            let years = whose.map { year, focus -> CollectionSummary in
                let inYear = days(inKey: year.key)
                guard let focus, let day = inYear.last else { return year }
                named[year.key] = [focus.personID]
                let title = turned(focus, on: inYear, people: people)
                    .map { birthdayTitle(first, age: $0) } ?? "\(first)'s Birthday \(day.prefix(4))"
                return year.withTitle(title)
            }
            return (Tradition(
                id: tradition.id, title: "\(first)'s Birthday", subtitle: tradition.subtitle,
                count: tradition.count, coverAssetIDs: tradition.coverAssetIDs, years: years,
                next: tradition.next, naming: tradition.naming
            ), named)
        }
        if tradition.id.hasPrefix("holiday:") {
            let holiday = String(tradition.id.dropFirst("holiday:".count))
            // Each year as Holidays & Occasions calls it.
            var named: [String: [UUID]] = [:]
            var homes: [String] = []
            let years = tradition.years.map { year -> CollectionSummary in
                guard !year.isNamed, year.title.hasPrefix(holiday) else { return year }
                let days = days(inKey: year.key)
                if let home = people.places.home(on: days, trip: false) { homes.append(home.phrase) }
                guard let renamed = retitled(
                    year, occasion: holiday, isEvent: false, isHoliday: true,
                    there: Presences(people, days: days), people: people, days: days
                ) else { return year }
                if !renamed.people.isEmpty { named[year.key] = renamed.people }
                return renamed.card
            }
            // Where it always is: "Thanksgiving at Grandma's".
            let usual = Dictionary(grouping: homes, by: { $0 }).max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }
            let title = tradition.title == holiday && usual.map({ $0.value.count >= 2 && $0.value.count * 4 >= years.count * 3 }) == true
                ? "\(holiday) at \(usual?.key ?? "")" : tradition.title
            return (Tradition(
                id: tradition.id, title: title, subtitle: tradition.subtitle,
                count: tradition.count, coverAssetIDs: tradition.coverAssetIDs, years: years,
                next: tradition.next, naming: tradition.naming
            ), named)
        }
        return (tradition, [:])
    }

    /// At most this many cards to swipe through at the top of the page.
    static let featuredLimit = 6
    /// Of which at most this many are featured photos.
    static let featuredPhotoLimit = 2
    /// And how many photos are offered for those places, from different days,
    /// so one from a day the row already has can give way. See
    /// `featuredPhotos`.
    static let featuredPhotoChoices = 6

    /// The top row's cards in order: today's, in the day's order, then the
    /// highlights with the featured photos dealt in among them.
    ///
    /// Where a photo lands is the day's deal too. It used to be after the
    /// first highlight and the third, every day, and that sameness was part of
    /// why the row read as predictable. A photo still never opens the row while
    /// there's an album to, two photos never sit side by side while there's an
    /// album to put between them, and each lands where it survives the row
    /// being cut to length. Each set of photos once: an anniversary is a trip
    /// wearing a different sentence, and the same trip twice in one row is one
    /// card too many.
    static func featuredRow(
        today: [CollectionSummary], highlights: [CollectionSummary], photos: [CollectionSummary],
        deal: inout DailyDeal
    ) -> [CollectionSummary] {
        var seen = Set<String>()
        let lead = today.filter { seen.insert($0.key).inserted }.shuffled(using: &deal)
        let places = highlights.filter { seen.insert($0.key).inserted }
        // Not a photo from a day an album in the row already covers: that's
        // the trip's own photos again, under the trip's own name. The next
        // one waits behind it. See `featuredPhotos`.
        let covered = Set((lead + places).flatMap { days(inKey: $0.key) })
        let pictures = Array(
            photos.filter { !covered.contains($0.key) && seen.insert($0.key).inserted }
                .prefix(featuredPhotoLimit)
        )

        // The photos' places are chosen in the finished row, not inserted
        // into a list that's cut afterward. Inserting one photo ahead of
        // another pushed the other past the end, and it was dropped.
        let length = min(featuredLimit, lead.count + places.count + pictures.count)
        let firstSlot = lead.isEmpty ? min(1, places.count) : lead.count
        var open = firstSlot < length ? Array(firstSlot..<length) : []
        var chosen = Set<Int>()
        for _ in 0..<min(pictures.count, open.count) {
            let apart = open.filter { !chosen.contains($0 - 1) && !chosen.contains($0 + 1) }
            guard let slot = (apart.isEmpty ? open : apart).randomElement(using: &deal) else { break }
            chosen.insert(slot)
            open.removeAll { $0 == slot }
        }

        var albums = (lead + places)[...]
        var shots = pictures[...]
        return (0..<length).compactMap { index in
            chosen.contains(index) ? shots.popFirst() : albums.popFirst()
        }
    }

    /// What the top row deals from on a day with nothing tied to it, in the
    /// day's order.
    ///
    /// The latest trip, last season and the latest occasion, as always. The
    /// one place you haven't been in years is one of the first few rather
    /// than always the first. Then one trip and one occasion from further
    /// back. Without those, the row was the same four cards turned round by
    /// one each day, and he asked for it to be more random (2026-11-24). Each
    /// of them has already passed the rules every album on the page passes.
    /// They're the kept trips and occasions themselves.
    static func highlights(
        trips: [CollectionSummary], revisits: [CollectionSummary], season: CollectionSummary?,
        occasions: [CollectionSummary], fondness: Fondness = Fondness(), deal: inout DailyDeal
    ) -> [CollectionSummary] {
        let away = revisits.prefix(3).randomElement(using: &deal)
        // Leaning toward the ones with the owner's favorites and the people
        // closest to them. See `Fondness`.
        let olderTrip = fondness.pick(trips.dropFirst(), using: &deal)
        let olderOccasion = fondness.pick(occasions.dropFirst(), using: &deal)
        return [trips.first, season, occasions.first, away, olderTrip, olderOccasion]
            .compactMap { $0 }
            .shuffled(using: &deal)
    }

    /// The top row's dice. The same all day, on every device and for
    /// everyone in the library, and different tomorrow.
    ///
    /// Seeded from the date and the library, never from the system. The
    /// system's generator would deal a new row on every request: the page
    /// would change between one visit and the next a minute later, and the
    /// iPad would disagree with the phone. Swift's own hashing is seeded per
    /// process, so it can't make the seed either. FNV-1a turns the text into
    /// one, and SplitMix64 makes the numbers.
    struct DailyDeal: RandomNumberGenerator {
        private var state: UInt64

        init(day: String, spaceID: UUID) {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in "\(day) \(spaceID.uuidString.lowercased())".utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            }
            state = hash
        }

        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xbf58_476d_1ce4_e5b9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94d0_49bb_1331_11eb
            return mixed ^ (mixed >> 31)
        }
    }

    /// `items` begun at `turn`, wrapping round, so each day starts with a
    /// different one.
    static func rotated<Item>(_ items: [Item], by turn: Int) -> [Item] {
        guard !items.isEmpty else { return [] }
        let start = turn % items.count
        return Array(items[start...] + items[..<start])
    }

    /// A few of the library's best-looking photos, as Photos features its own:
    /// rated well by the person's own phone, never a screenshot or a receipt,
    /// at least a month old so they're a rediscovery rather than a rerun of
    /// the camera roll, each from a different day, and a different set each
    /// day. Each opens the day it was taken.
    ///
    /// More than the row shows. A photo from a day already in the row is that
    /// album's photos twice, under the album's own name twice, so the row
    /// skips it for the next (`featuredRow`). With two picks and a row dealing
    /// from more albums, both could land on days it already held, and the row
    /// went out with no photo at all.
    ///
    /// Only where the person's devices have analyzed the library; without
    /// their ratings, "featured" would only mean "random".
    private func featuredPhotos(
        spaceID: UUID, userID: UUID, today: Date, seed: String, close: Set<UUID> = [],
        naming: FeaturedDays = FeaturedDays(), on sql: any SQLDatabase
    ) async throws -> [CollectionSummary] {
        struct PhotoRow: Decodable {
            let id: UUID
            let day: String
            let place: String?
        }
        guard let cutoff = Self.utc.date(byAdding: .day, value: -30, to: today) else { return [] }
        let local = TimelineController.localTime
        let favorite: SQLQueryString = """
            EXISTS (SELECT 1 FROM space_asset_favorites f WHERE f.space_asset_id = sa.id AND f.user_id = \(bind: userID))
            """
        let ofClose: SQLQueryString = close.isEmpty ? "false" : """
            EXISTS (SELECT 1 FROM person_faces pf
                    WHERE pf.user_id = \(bind: userID) AND pf.sha256 = a.sha256
                      AND pf.person_id = ANY(\(bind: Array(close))::uuid[]) AND pf.state IN ('auto', 'confirmed'))
            """
        let candidates = try await sql.raw("""
            SELECT a.id, to_char(\(unsafeRaw: local), 'YYYY-MM-DD') AS day,
                   \(unsafeRaw: TimelineController.placeName) AS place
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            JOIN media_observations o ON o.user_id = \(bind: userID) AND o.sha256 = a.sha256
            WHERE sa.space_id = \(bind: spaceID) AND sa.deleted_at IS NULL
              AND a.media_type = 'photo' AND a.derived_at IS NOT NULL
              AND \(unsafeRaw: TimelineController.visible)
              AND NOT COALESCE(o.is_utility OR 'utility' = ANY(o.tags), false)
              AND (COALESCE(o.aesthetic, 0) > \(bind: Self.goodLooking) OR \(favorite))
              AND to_char(\(unsafeRaw: local), 'YYYY-MM-DD') < \(bind: Self.dayStamp(cutoff))
            -- The day's shuffle, in which one of the owner's favorites counts
            -- as four photos and one of somebody close to them as two. With
            -- neither it's the order of the shuffle alone.
            ORDER BY -ln(1 - ('x' || substr(md5(a.id::text || \(bind: seed)), 1, 8))::bit(32)::int8 / 4294967296.0)
                     / (CASE WHEN \(favorite) THEN 4 ELSE 1 END
                        * CASE WHEN \(ofClose) THEN 2 ELSE 1 END),
                     md5(a.id::text || \(bind: seed))
            LIMIT 24
            """).all(decoding: PhotoRow.self)

        var days = Set<String>()
        let picked = candidates.filter { days.insert($0.day).inserted }.prefix(Self.featuredPhotoChoices)
        guard !picked.isEmpty else { return [] }

        let counts = try await dayTotals(of: picked.map(\.day), spaceID: spaceID, on: sql)
        let byDay = Dictionary(counts.map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })

        return picked.map { photo in
            let date = Self.longDay(photo.day) ?? photo.day
            let place = photo.place ?? byDay[photo.day]?.place
            let title = naming.title(of: photo.day, place: place) ?? photo.place ?? date
            return CollectionSummary(
                kind: .day, key: photo.day,
                title: title,
                subtitle: title == date ? nil : date,
                count: byDay[photo.day]?.count ?? 1,
                coverAssetIDs: [photo.id],
                kicker: CollectionSummary.featuredPhotoKicker
            )
        }
    }

    /// How many photos a day holds, and where most of them were taken.
    struct DayTotal: Decodable {
        let day: String
        let count: Int
        let place: String?
    }

    private func dayTotals(
        of days: [String], spaceID: UUID, on sql: any SQLDatabase
    ) async throws -> [DayTotal] {
        guard !days.isEmpty else { return [] }
        let local = TimelineController.localTime
        return try await sql.raw("""
            SELECT to_char(\(unsafeRaw: local), 'YYYY-MM-DD') AS day, count(*)::int AS count,
                   mode() WITHIN GROUP (ORDER BY \(unsafeRaw: TimelineController.placeName)) AS place
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID) AND sa.deleted_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
              AND to_char(\(unsafeRaw: local), 'YYYY-MM-DD') = ANY(\(bind: days)::text[])
            GROUP BY 1
            """).all(decoding: DayTotal.self)
    }

    /// What a featured photo's day was, so its card says so: "Christmas in
    /// Clearwater Beach 2012" rather than "December 25, 2012" (his word,
    /// 2026-11-10).
    struct FeaturedDays {
        var trips: [CollectionSummary] = []
        var occasions: [Occasion] = []
        /// The holidays that looked like themselves, for a day at home: a
        /// Thanksgiving whose photos say it wasn't one isn't called one.
        var holidays: [String: String] = [:]
        /// And as a trip takes them, for a day away: the ones a family
        /// travels for, whatever the photos show.
        var awayHolidays: [String: String] = [:]
        /// The place the library holds most of.
        var home: String?
        /// Every day the person named, and every day their photos showed an
        /// event, of every year. `occasions` are only the newest sixty, and
        /// a featured photo can be from any year: Gavin at his cake in 2013
        /// was "September 25, 2013 · with Gavin" because his party was older
        /// than all sixty (his screenshot, 2026-12-14). A party too short to
        /// be an album of its own is still what its day was.
        var named: [String: String] = [:]
        var events: [String: CurationVocabulary.Event] = [:]

        /// A day of a trip is that trip, or, on a holiday, the holiday where
        /// the trip was: "Christmas in Clearwater Beach 2012". A day the
        /// person named is their name for it. A holiday at home is
        /// "Christmas 2012", and one spent somewhere else says where. A day
        /// that was an occasion is that occasion, and one whose photos showed
        /// an event is that event: "Birthday party in Linton Hall". Nil for
        /// any other day.
        func title(of day: String, place: String?) -> String? {
            let year = String(day.prefix(4))
            if let trip = trip(of: day) {
                guard !trip.isNamed, let holiday = awayHolidays[day] else { return trip.title }
                guard let word = CollectionsController.tripPlace(inTitle: trip.title) else { return "\(holiday) \(year)" }
                let there = Destinations.place(titled: word).map(Whereabouts.init) ?? Whereabouts(name: word)
                return "\(holiday) \(there.locative) \(year)"
            }
            if let name = named[day] { return name }
            if let place, let home, place != home, let holiday = awayHolidays[day] {
                return "\(holiday) \(Whereabouts(label: place).locative) \(year)"
            }
            if let holiday = holidays[day] { return "\(holiday) \(year)" }
            // Where no photo that day says where it was, the holiday a family
            // travels for is still its name: "Christmas 2012", not "December
            // 25, 2012". Only a day known to be at home asks it to look like
            // itself.
            if place == nil, let holiday = awayHolidays[day] { return "\(holiday) \(year)" }
            if let occasion = occasions.first(where: { CollectionsController.days(inKey: $0.summary.key).contains(day) }) {
                return occasion.summary.title
            }
            return events[day].map { CollectionsController.inPlace($0.title, place) }
        }

        /// What a featured photo's card says its day was, for naming it
        /// after the people in it as Holidays & Occasions names the same day
        /// (`naming`): "Emma's Birthday", "Rivera Christmas 2012". Only
        /// where its title is that day's own, so a day of a trip stays the
        /// trip's and a holiday away keeps where it was.
        func occasion(of card: CollectionSummary) -> Occasion? {
            let day = card.key
            guard trip(of: day) == nil, named[day] == nil else { return nil }
            if let found = occasions.first(where: { $0.summary.key == day }) { return found }
            let year = String(day.prefix(4))
            if let holiday = holidays[day] ?? awayHolidays[day], card.title == "\(holiday) \(year)" {
                return Occasion(summary: card, occasion: holiday, isHoliday: true)
            }
            guard let event = events[day], card.title.hasPrefix(event.title),
                  !occasions.contains(where: { CollectionsController.days(inKey: $0.summary.key).contains(day) })
            else { return nil }
            return Occasion(summary: card, occasion: event.title, isEvent: true)
        }

        private func trip(of day: String) -> CollectionSummary? {
            trips.first { CollectionsController.days(inKey: $0.key).contains(day) }
        }
    }

    /// The years the library holds, for tables that are built per year.
    func libraryYears(spaceID: UUID, on sql: any SQLDatabase) async throws -> [Int] {
        struct YearRow: Decodable { let year: Int }
        return try await sql.raw("""
            SELECT DISTINCT EXTRACT(YEAR FROM \(unsafeRaw: TimelineController.localTime))::int AS year
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID) AND sa.deleted_at IS NULL
            """).all(decoding: YearRow.self).map(\.year)
    }

    // MARK: - Choosing the few

    /// The trips the page itself shows.
    ///
    /// The ones that meant most — see `weight` — and one per place. A family
    /// with a lake house goes there every other weekend, and three rows of "A
    /// weekend in Bay Lake" are one fact said three times. Listed newest first
    /// once chosen.
    static func featuredTrips(
        _ trips: [CollectionSummary], today: Date, heroPlace: String?, limit: Int = pageTrips,
        fondness: Fondness = Fondness()
    ) -> [CollectionSummary] {
        func score(_ trip: CollectionSummary) -> Double { weight(trip, today: today) * fondness.lean(trip) }
        let ranked = trips.sorted { a, b in
            let (wa, wb) = (score(a), score(b))
            return wa != wb ? wa > wb : a.key > b.key
        }
        var places = Set(heroPlace.map { [$0] } ?? [])
        var chosen: [CollectionSummary] = []
        for trip in ranked where chosen.count < limit {
            guard places.insert(place(of: trip) ?? trip.key).inserted else { continue }
            chosen.append(trip)
        }
        return chosen.sorted { $0.key > $1.key }
    }

    /// The holidays and occasions the page itself shows.
    ///
    /// Only days that *are* something — a holiday, or a name somebody gave
    /// them. A busy Tuesday afternoon is a real thing, but on this page it was
    /// noise: the timeline already has it, and a row that can only say "A busy
    /// Saturday" is not an offer anyone takes up.
    ///
    /// Each occasion once — one Christmas rather than every Christmas in a row,
    /// which See All has. The one coming up first, then the ones that meant
    /// most. Listed newest first once chosen.
    static func featuredOccasions(
        _ occasions: [Occasion], today: Date,
        comingUp: CollectionSummary?, heroOccasion: String?, limit: Int = pageOccasions,
        fondness: Fondness = Fondness()
    ) -> [CollectionSummary] {
        // What somebody named counts double: they said it mattered.
        func score(_ candidate: Occasion) -> Double {
            let base = weight(candidate.summary, today: today) * fondness.lean(candidate.summary)
            return candidate.summary.isNamed ? base * 2 : base
        }
        let ranked = occasions.filter { $0.occasion != nil }.sorted { a, b in
            let aSoon = a.summary.key == comingUp?.key
            let bSoon = b.summary.key == comingUp?.key
            if aSoon != bSoon { return aSoon }
            let (sa, sb) = (score(a), score(b))
            return sa != sb ? sa > sb : a.summary.key > b.summary.key
        }
        var seen = Set(heroOccasion.map { [$0] } ?? [])
        var chosen: [CollectionSummary] = []
        for candidate in ranked where chosen.count < limit {
            guard let name = candidate.occasion, seen.insert(name).inserted else { continue }
            chosen.append(candidate.summary)
        }
        return chosen.sorted { $0.key > $1.key }
    }

    /// How much a trip or an occasion is likely to mean: how many photographs
    /// it holds, fading gently with age.
    ///
    /// Photographs because they are the family's own vote — forty on Labor Day
    /// means Labor Day mattered, four means it didn't, whatever the calendar
    /// thinks of it. Fading so that last summer can beat a bigger summer from
    /// ten years ago, but gently: two weeks in Maine are still worth offering
    /// three years on, where a hard cutoff at a year would drop them for a
    /// four-photo afternoon.
    static func weight(_ collection: CollectionSummary, today: Date) -> Double {
        let age = start(of: collection).map { today.timeIntervalSince($0) / (365.25 * 86_400) } ?? 10
        return Double(collection.count) / (1 + max(age, 0))
    }

    /// Where a card is — "Nags Head" from "Six days in Nags Head", or from
    /// "Beach trip to Nags Head", and "Walt Disney World" from "Four days at
    /// Walt Disney World" — for keeping one card per place. Nil for cards that
    /// aren't anywhere in particular.
    static func place(of collection: CollectionSummary) -> String? {
        switch collection.kind {
        case .trip:
            return tripPlace(inTitle: collection.title)
        case .anniversary:
            // "the Outer Banks" from its sentence, as a trip's name says it:
            // "OBX".
            return whereabouts(inTitle: collection.title).map {
                Destinations.place(spoken: $0.place)?.title ?? Whereabouts(name: $0.place).title
            }
        case .revisit:
            return collection.title
        default:
            return nil
        }
    }

    /// The place a trip's title names and the word before it: ("at", "Walt
    /// Disney World") from "Four days at Walt Disney World". The first of them
    /// in the title, since what comes before it is a length, a holiday or a
    /// kind of trip, and none of those has one.
    static func whereabouts(inTitle title: String) -> (preposition: String, place: String)? {
        let found = [" in ", " at ", " on ", " to "]
            .compactMap { title.range(of: $0) }
            .min { $0.lowerBound < $1.lowerBound }
        guard let found else { return nil }
        return (
            title[found].trimmingCharacters(in: .whitespaces),
            String(title[found.upperBound...])
        )
    }

    /// Last year's version of an occasion that is about to come round again —
    /// Christmas in the weeks before Christmas, a birthday the week before it.
    ///
    /// Only an earlier year's, never this year's own: a day that has only just
    /// happened is still in the timeline, and "remember this" about last
    /// Tuesday is not a memory. The soonest to come round wins, so the end of
    /// November brings back Thanksgiving before Christmas.
    ///
    /// Strictly ahead of today. On the day itself On This Day already has it.
    static func comingUp(_ occasions: [Occasion], today: Date) -> CollectionSummary? {
        guard let from = utc.date(byAdding: .day, value: 1, to: today),
              let to = utc.date(byAdding: .day, value: 30, to: today),
              let recent = utc.date(byAdding: .day, value: -60, to: today)
        else { return nil }
        let year = utc.component(.year, from: today)

        /// When this occasion next comes round inside the window, if it does.
        func anniversary(_ started: Date) -> Date? {
            let parts = utc.dateComponents([.month, .day], from: started)
            return [year, year + 1].lazy.compactMap { anniversaryYear -> Date? in
                var probe = DateComponents()
                probe.year = anniversaryYear
                probe.month = parts.month
                probe.day = parts.day
                // A 29 February probed in a year without one comes back as the
                // first of March; that is not its anniversary.
                guard let date = utc.date(from: probe),
                      utc.component(.day, from: date) == parts.day,
                      date >= from, date <= to else { return nil }
                return date
            }.first
        }

        // Newest first already, so among equally soon ones the first found is
        // the latest year's.
        //
        // Holidays and named days only. Last year's soccer game was an event,
        // not something that comes round again.
        var best: (date: Date, summary: CollectionSummary)?
        for candidate in occasions where candidate.occasion != nil && !candidate.isEvent {
            guard let started = start(of: candidate.summary), started < recent,
                  let next = anniversary(started) else { continue }
            if best == nil || next < best!.date { best = (next, candidate.summary) }
        }
        return best?.summary
    }

    /// The first day a trip or occasion covers, from its key.
    static func start(of collection: CollectionSummary) -> Date? {
        parseDate(String(collection.key.prefix(10)))
    }

    // MARK: - On this day

    private struct OnThisDayRow: Decodable {
        let year: Int
        let count: Int
        let coverAssetIDs: [UUID]
    }

    /// The same calendar day, in every earlier year that has photos.
    ///
    /// Matched on `local_captured_at` — the photo's own wall clock — so a
    /// picture taken at 9pm in Rome belongs to that evening and not to the next
    /// morning UTC. Getting this wrong shows the wrong day once a year to
    /// anyone who has traveled, which is the whole audience.
    private func onThisDayCollections(
        spaceID: UUID, today: Date, userID: UUID, on sql: any SQLDatabase
    ) async throws -> [CollectionSummary] {
        let parts = Self.utc.dateComponents([.year, .month, .day], from: today)
        guard let month = parts.month, let day = parts.day, let year = parts.year else {
            return []
        }

        let rows = try await sql.raw("""
            SELECT EXTRACT(YEAR FROM \(unsafeRaw: TimelineController.localTime))::int AS year,
                   count(*)::int AS count,
                   (ARRAY_AGG(a.id ORDER BY \(unsafeRaw: Self.coverOrder)))
                       [1:\(unsafeRaw: String(Self.coverDepth))] AS "coverAssetIDs"
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            \(Self.observed(by: userID))
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND EXTRACT(MONTH FROM \(unsafeRaw: TimelineController.localTime)) = \(bind: month)
              AND EXTRACT(DAY   FROM \(unsafeRaw: TimelineController.localTime)) = \(bind: day)
              AND EXTRACT(YEAR  FROM \(unsafeRaw: TimelineController.localTime)) < \(bind: year)
            GROUP BY year
            HAVING count(*) >= \(bind: Self.minimumItems)
            ORDER BY year DESC
            """).all(decoding: OnThisDayRow.self)

        return rows.map { row in
            let ago = year - row.year
            return CollectionSummary(
                kind: .onThisDay,
                key: String(row.year),
                title: ago == 1 ? "A year ago today" : "\(ago) years ago today",
                subtitle: Self.dayLabel(month: month, day: day, year: row.year),
                count: row.count,
                coverAssetIDs: row.coverAssetIDs
            )
        }
    }

    // MARK: - Trips

    struct TripDay: Decodable {
        let day: String
        let count: Int
        /// Everywhere this day went, not just where most of it was, by the
        /// names the places go by (`TimelineController.placeName`).
        ///
        /// The daily mode was the first attempt and it quietly lost the point:
        /// a week moving between Nags Head, Kill Devil Hills and Duck every day
        /// collapsed each day to one of them, and the trip ended up named after
        /// whichever won a tie — "Seven days in Duck" for a vacation that was
        /// nothing of the sort.
        let places: [String]
        /// How many of the day's photos each of `places` holds, in the same
        /// order.
        let placeCounts: [Int]
        /// Where each of `places` was that day: the middle of its photos.
        let placeLatitudes: [Double]
        let placeLongitudes: [Double]
        /// Where the library has most of its photos, so a trip can tell it
        /// went abroad.
        let home: String?
        let coverAssetIDs: [UUID]
        /// Minutes with photos in them. See `DayRow.moments`. Optional, so a
        /// query that doesn't select it still decodes.
        var moments: Int?
    }

    /// Runs of consecutive days spent a long way from home.
    ///
    /// The whole of it is arithmetic. Home is the coordinate center of wherever
    /// the library has most of its photographs — for a family that is the house,
    /// and it needs no setting up and no asking. A day whose photographs average
    /// more than eighty kilometers from there was a day away. Consecutive days
    /// away are one trip.
    ///
    /// Eighty kilometers rather than ten: the bar has to clear the ordinary
    /// radius of a life. Work, school, the stores and the next town over are all
    /// "not home" and none of them are trips, and a threshold that called them
    /// trips would bury two weeks on the Outer Banks under two hundred
    /// commutes.
    ///
    /// A single day that far away is a day out, not a trip, so a run has to
    /// span at least two.
    ///
    /// In a shared library (`homes`, see `FamilyAlbums`) each photo is away
    /// or not from the home of whoever took it, not from the library's: a
    /// family's library has several homes in it, and one in another state
    /// made every ordinary weekend there a trip. Whoever `homes` doesn't
    /// know is judged from the library's, as everyone is without it.
    func trips(
        spaceID: UUID, userID: UUID, holidays: [String: String],
        evidence: [String: DayEvidence] = [:], geocoder: Geocoder? = nil,
        homes: FamilyAlbums.Homes? = nil,
        on sql: any SQLDatabase
    ) async throws -> TripsFound {
        let local = TimelineController.localTime
        // Left as it always was without `homes`, word for word.
        let photographer: SQLQueryString = homes == nil ? "" : """
            ,
                                   COALESCE(sa.credited_to_user_id, sa.uploaded_by_user_id) AS photographer
            """
        let marked: SQLQueryString
        if let homes {
            let theirs = homes.byPhotographer.sorted { $0.key.uuidString < $1.key.uuidString }
            marked = """
                marked AS (
                    SELECT l.*,
                           6371 * acos(LEAST(1, GREATEST(-1,
                               sin(radians(l.lat)) * sin(radians(w.lat))
                             + cos(radians(l.lat)) * cos(radians(w.lat))
                             * cos(radians(l.lon - w.lon))
                           ))) > \(bind: Self.awayKilometers) AS far
                    FROM located l
                    CROSS JOIN home h
                    LEFT JOIN unnest(
                        \(bind: theirs.map(\.key))::uuid[],
                        \(bind: theirs.map(\.value.lat))::float8[],
                        \(bind: theirs.map(\.value.lon))::float8[]
                    ) AS g(photographer, lat, lon) ON g.photographer = l.photographer
                    CROSS JOIN LATERAL (
                        SELECT COALESCE(g.lat, h.lat) AS lat, COALESCE(g.lon, h.lon) AS lon
                    ) w
                    WHERE h.lat IS NOT NULL
                ),
                """
        } else {
            marked = """
                marked AS (
                    SELECT l.*,
                           6371 * acos(LEAST(1, GREATEST(-1,
                               sin(radians(l.lat)) * sin(radians(h.lat))
                             + cos(radians(l.lat)) * cos(radians(h.lat))
                             * cos(radians(l.lon - h.lon))
                           ))) > \(bind: Self.awayKilometers) AS far
                    FROM located l CROSS JOIN home h
                    WHERE h.lat IS NOT NULL
                ),
                """
        }
        let rows = try await sql.raw("""
            WITH located AS (
                SELECT to_char(\(unsafeRaw: local), 'YYYY-MM-DD') AS day,
                       date_trunc('minute', \(unsafeRaw: local)) AS minute,
                       a.lat, a.lon, \(unsafeRaw: TimelineController.placeName) AS place_name,
                       a.id, a.derived_at, a.camera_make,
                       a.burst_id, a.burst_pick, a.media_type,
                       -- For the covers below; see `coverOrder`.
                       COALESCE(o.is_utility OR 'utility' = ANY(o.tags), false) AS utility,
                       COALESCE(o.aesthetic, 0) AS aesthetic\(photographer)
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                \(Self.observed(by: userID))
                WHERE sa.space_id = \(bind: spaceID)
                  AND sa.deleted_at IS NULL
                  AND a.lat IS NOT NULL AND a.lon IS NOT NULL
            ),
            -- Home: the center of the place the library holds most of.
            busiest AS (
                SELECT place_name FROM located
                WHERE place_name IS NOT NULL
                GROUP BY place_name ORDER BY count(*) DESC, place_name LIMIT 1
            ),
            home AS (
                SELECT avg(l.lat) AS lat, avg(l.lon) AS lon
                FROM located l JOIN busiest b ON b.place_name = l.place_name
            ),
            -- Each photo, and whether it was taken away. A day is away when
            -- most of its photos were, never by where they average out: the
            -- cat at home and a few photos from somewhere far averaged to a
            -- town nobody was in, and five days of that were "Trip 2022" (his
            -- library, 2026-11-10).
            \(marked)
            -- Places worth naming the day after: ones holding at least a fifth
            -- of it. A trip picks up stray coordinates — the drive home, a
            -- screenshot, someone else's phone with a stale fix — and a single
            -- outlier should not be able to turn "Four days in Asheville" into
            -- "Four days away" by making the town count look like two.
            --
            -- Each with how many photos it holds and where they were, so the
            -- title can tell the place most of a trip was spent from one it
            -- passed through, and which area a place is in. See
            -- `whereabouts(of:)`.
            -- Of the photos taken away only: home on the morning you left is
            -- not where the trip was.
            per_place AS (
                SELECT day, place_name, count(*)::int AS n,
                       avg(lat) AS lat, avg(lon) AS lon
                FROM marked WHERE place_name IS NOT NULL AND far
                GROUP BY day, place_name
            ),
            day_total AS (
                SELECT day, sum(n)::int AS total FROM per_place GROUP BY day
            ),
            main_places AS (
                SELECT p.day,
                       ARRAY_AGG(p.place_name ORDER BY p.n DESC, p.place_name) AS places,
                       ARRAY_AGG(p.n::bigint ORDER BY p.n DESC, p.place_name) AS counts,
                       ARRAY_AGG(p.lat ORDER BY p.n DESC, p.place_name) AS lats,
                       ARRAY_AGG(p.lon ORDER BY p.n DESC, p.place_name) AS lons
                FROM per_place p JOIN day_total d ON d.day = p.day
                WHERE p.n * 5 >= d.total
                GROUP BY p.day
            ),
            per_day AS (
                SELECT day,
                       count(*)::int AS count,
                       count(*) FILTER (WHERE far)::int AS away,
                       count(DISTINCT minute) FILTER (WHERE far)::int AS moments,
                       (ARRAY_AGG(id ORDER BY
                            far DESC,
                            (derived_at IS NOT NULL) DESC,
                            utility ASC,
                            (aesthetic > \(unsafeRaw: String(Self.goodLooking))) DESC,
                            (camera_make IS NOT NULL) DESC,
                            (burst_id IS NULL OR burst_pick) DESC,
                            (media_type = 'photo') DESC,
                            md5(id::text || '\(unsafeRaw: Self.coverSeed)')
                        )) [1:\(unsafeRaw: String(Self.coverDepth))] AS cover
                FROM marked GROUP BY day
            )
            SELECT p.day, p.count,
                   COALESCE(m.places, ARRAY[]::text[]) AS places,
                   COALESCE(m.counts, ARRAY[]::bigint[]) AS "placeCounts",
                   COALESCE(m.lats, ARRAY[]::float8[]) AS "placeLatitudes",
                   COALESCE(m.lons, ARRAY[]::float8[]) AS "placeLongitudes",
                   (SELECT place_name FROM busiest) AS home,
                   p.cover AS "coverAssetIDs", p.moments
            FROM per_day p
            LEFT JOIN main_places m ON m.day = p.day
            WHERE p.away * 2 > p.count
            ORDER BY p.day DESC
            LIMIT 1000
            """).all(decoding: TripDay.self)

        // A thousand days away rather than four hundred, now that See All
        // reaches further back than the page does. Day trips count against it
        // too, and a family that drives to the coast most weekends used those
        // up within a couple of years.
        let cards = Self.tripRuns(from: rows)
            .filter { Self.isTrip($0, geocoder: geocoder) }
            .map {
                Self.describeTrip(
                    $0, holidays: holidays,
                    event: Self.tripEvent(days: $0.map(\.day), evidence: evidence),
                    geocoder: geocoder
                )
            }
        return TripsFound(
            cards: cards,
            away: Dictionary(rows.map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first }),
            since: rows.count >= 1000 ? rows.last?.day : nil
        )
    }

    /// The trips found, and the days away they were found from.
    struct TripsFound {
        var cards: [CollectionSummary] = []
        /// Each day most of whose photos were taken away, the latest thousand.
        var away: [String: TripDay] = [:]
        /// How far back `away` reaches, where it stopped at its limit; nil
        /// where it holds every day away the library has.
        var since: String?
    }

    /// Whether days away make a trip. It has to be somewhere: days away that
    /// no place holds most of are photos from all over, not a trip anyone
    /// took, unless there are days and days of them, which is a road trip.
    static func isTrip(_ run: [TripDay], geocoder: Geocoder?) -> Bool {
        let moments = run.reduce(0) { $0 + ($1.moments ?? $1.count) }
        guard run.count >= 2, run.reduce(0, { $0 + $1.count }) >= minimumItems,
              moments >= tripMoments else { return false }
        return whereabouts(of: run, geocoder: geocoder) != nil
            || (run.count >= roadTripDays && moments >= roadTripMoments)
    }

    /// What today's rules make of a trip kept from before that they no longer
    /// find: still a trip, under today's name; not one at all, as "Trip 2022"
    /// wasn't (his word, 2026-11-10); or from further back than the days read,
    /// which can't be told.
    static func judgeKept(
        trip key: String, in found: TripsFound, holidays: [String: String],
        evidence: [String: DayEvidence], geocoder: Geocoder?
    ) -> CuratedAlbums.TripVerdict {
        let days = days(inKey: key)
        guard !days.isEmpty else { return .unknown }
        if let since = found.since, days.allSatisfy({ $0 < since }) { return .unknown }
        let run = days.compactMap { found.away[$0] }.sorted { $0.day > $1.day }
        guard run.count * 2 > days.count, isTrip(run, geocoder: geocoder) else { return .notATrip }
        return .trip(describeTrip(
            run, holidays: holidays, event: tripEvent(days: run.map(\.day), evidence: evidence), geocoder: geocoder
        ))
    }

    /// How far from home stops being an errand.
    static let awayKilometers = 80
    /// A trip no one place holds most of is a road trip only with this many
    /// days and moments in it; less is photos from all over.
    static let roadTripDays = 3
    static let roadTripMoments = 18

    /// Groups consecutive days into trips. Rows arrive newest-first.
    ///
    /// A single missing day doesn't end a trip — there are days on any vacation
    /// when nobody takes a photograph, and splitting two weeks away into two
    /// trips because of one rainy Tuesday would be worse than useless.
    static func tripRuns(from rows: [TripDay]) -> [[TripDay]] {
        var runs: [[TripDay]] = []
        for row in rows {
            if let previous = runs.last?.last,
               let earlier = parseDate(previous.day), let this = parseDate(row.day),
               let gap = utc.dateComponents([.day], from: this, to: earlier).day,
               gap >= 1, gap <= 2 {
                runs[runs.count - 1].append(row)
            } else {
                runs.append([row])
            }
        }
        return runs
    }

    /// What the family calls the trip, as they'd name the album themselves:
    /// where, what kind of stay, and the year. "OBX Beach Week 2025", "WDW
    /// Vacation 2025", "Asheville Weekend 2024", "Italy Vacation 2024".
    /// Never how long it was: nobody says "seven days in the Outer Banks"
    /// (his word, 2026-11-10), and the dates under the title say it anyway.
    /// Where is as particular as is true (see `whereabouts(of:)`), by the
    /// name a family uses for it (`Destinations.Place.nickname`).
    ///
    /// A week or less away over a holiday is named for the holiday — "Christmas
    /// 2024 in Asheville" is what the family calls it, and the days it covers
    /// are claimed by the trip, so it is the only card that can say so. Two
    /// weeks away that happen to include Labor Day were not a Labor Day trip.
    static func describeTrip(
        _ run: [TripDay], holidays: [String: String] = [:],
        event: CurationVocabulary.Event? = nil, geocoder: Geocoder? = nil
    ) -> CollectionSummary {
        let ordered = run.reversed().map { $0 }        // oldest first
        let count = run.reduce(0) { $0 + $1.count }
        let where_ = whereabouts(of: run, geocoder: geocoder)

        let weekdays = ordered.compactMap { parseDate($0.day) }
            .map { utc.component(.weekday, from: $0) }
        let weekend = (run.count == 2 && weekdays.contains(1) && weekdays.contains(7))
            || (run.count == 3 && (weekdays.contains(1) || weekdays.contains(7)))

        let holiday = run.count <= 7
            ? run.filter { holidays[$0.day] != nil }
                .max { $0.count < $1.count }
                .flatMap { day in holidays[day.day].map { (name: $0, year: String(day.day.prefix(4))) } }
            : nil

        let title: String
        if let holiday {
            // "Christmas in Clearwater Beach 2012": the place in full, as it's
            // said in a sentence, and the year last, as every trip's is.
            title = where_.map { "\(holiday.name) \($0.locative) \(holiday.year)" }
                ?? "\(holiday.name) Road Trip \(holiday.year)"
        } else {
            var kind = tripKind(event: event, implies: where_?.implies ?? [], days: run.count, weekend: weekend)
            // "Lake Anna Weekend", not "Lake Anna Lake Weekend".
            if kind.hasPrefix("Lake "), let place = where_?.title, isLakeName(place) {
                kind = String(kind.dropFirst("Lake ".count))
            }
            // Days on the road that no place holds most of.
            if where_ == nil { kind = "Road Trip" }
            let year = ordered.first.map { String($0.day.prefix(4)) } ?? ""
            title = [where_?.title, kind, year].compactMap { $0 }.joined(separator: " ")
        }

        var parts: [String] = []
        if let from = ordered.first.flatMap({ parseDate($0.day) }),
           let to = ordered.last.flatMap({ parseDate($0.day) }) {
            parts.append(dateRange(from: from, to: to))
        }

        return CollectionSummary(
            kind: .trip,
            key: (ordered.first?.day ?? "") + ".." + (ordered.last?.day ?? ""),
            title: title,
            subtitle: parts.joined(separator: " · "),
            count: count,
            coverAssetIDs: Array(run.flatMap(\.coverAssetIDs).prefix(Self.coverDepth))
        )
    }

    /// What kind of stay a trip was, as a family would say it: a week at
    /// the beach is "Beach Week" and a weekend there "Beach Weekend"; a
    /// theme park, a "Vacation"; a wedding, a "Wedding"; a week anywhere, a
    /// "Vacation"; a weekend, a "Weekend"; anything shorter, a "Trip". What
    /// the person's devices saw names it first, then what the place is.
    static func tripKind(
        event: CurationVocabulary.Event?, implies: Set<String>, days: Int, weekend: Bool
    ) -> String {
        let tag = event?.tag
        if tag == "wedding" { return "Wedding" }
        if tag == "graduation" { return "Graduation" }
        if tag == "beach" || implies.contains("beach") {
            return days >= 5 ? "Beach Week" : weekend ? "Beach Weekend" : "Beach Trip"
        }
        // A stay at the lake house, said the same way.
        if tag == "lake" || implies.contains("lake") {
            return days >= 5 ? "Lake Week" : weekend ? "Lake Weekend" : "Lake Trip"
        }
        if implies.contains("snow") { return "Ski Trip" }
        if implies.contains("amusement_park") { return weekend ? "Weekend" : "Vacation" }
        if let tag, let kind = tripKinds[tag] { return kind }
        if days >= 5 { return "Vacation" }
        return weekend ? "Weekend" : "Trip"
    }

    /// The kinds of trip the photos can show, besides the beach.
    static let tripKinds: [String: String] = [
        "golf": "Golf Trip", "camping": "Camping Trip", "hiking": "Hiking Trip",
        "boating": "Boating Trip", "snow": "Snow Trip", "amusement_park": "Theme Park Trip",
        "fishing": "Fishing Trip",
    ]

    /// Every kind a trip's name can end in before its year, longest first, to
    /// read a name back. See `tripPlace(inTitle:)`. A lake stay is read as
    /// its last word, so the place keeps "Lake": "McHenry Lake" from
    /// "McHenry Lake Week 2021", and "Smith Mountain Lake" from "Smith
    /// Mountain Lake Week 2021", whose kind was "Week".
    static let tripKindWords = [
        "Theme Park Trip", "Weekend Away", "Beach Weekend", "Fishing Trip", "Camping Trip",
        "Boating Trip", "Hiking Trip", "Beach Week", "Beach Trip", "Graduation", "Golf Trip",
        "Snow Trip", "Road Trip", "Ski Trip", "Vacation", "Wedding", "Weekend", "Week", "Trip",
    ]

    /// Whether a place is named for its lake: "Lake Anna", "Smith Mountain
    /// Lake", "Lake of the Woods". A day on its water is *at* it, and a stay
    /// there doesn't say "Lake" twice.
    static func isLakeName(_ name: String) -> Bool {
        name.hasPrefix("Lake ") || name.hasSuffix(" Lake")
    }

    /// Days on the water, which happen *at* a lake rather than in it.
    static let waterEvents: Set<String> = ["lake", "boating", "fishing"]

    /// "OBX Beach Week" and 2025, from "OBX Beach Week 2025". Nil for a name
    /// that doesn't end in a year: a holiday's ("Christmas 2023 in
    /// Asheville") or one from before.
    static func yearless(_ title: String) -> (name: String, year: Int)? {
        guard let space = title.lastIndex(of: " "), let year = Int(title[title.index(after: space)...]),
              (1900...2999).contains(year) else { return nil }
        return (String(title[..<space]), year)
    }

    /// The place a trip's name says: "OBX" from "OBX Beach Week 2025". For a
    /// name from before, or a holiday's, the words after its preposition:
    /// "Walt Disney World" from "Four days at Walt Disney World".
    static func tripPlace(inTitle title: String) -> String? {
        if let (name, _) = yearless(title) {
            for kind in tripKindWords where name == kind || name.hasSuffix(" " + kind) {
                let place = name.dropLast(kind.count).trimmingCharacters(in: .whitespaces)
                return place.isEmpty ? nil : place
            }
            // A holiday's: "Asheville" from "Christmas in Asheville 2023".
            return whereabouts(inTitle: name)?.place
        }
        return whereabouts(inTitle: title)?.place
    }

    /// Whether a trip is named for a holiday: "Christmas in Asheville 2023".
    static func isHolidayTrip(_ title: String) -> Bool {
        Holidays.names.contains { title.hasPrefix($0 + " ") }
    }

    /// Where a trip or a day was, as a title says it.
    struct Whereabouts {
        /// "Walt Disney World", "the Outer Banks", "Nags Head", "Florida".
        let name: String
        /// "at", "in" or "on".
        let preposition: String
        /// Trip kinds the name already says. See `Destinations.Place.implies`.
        var implies: Set<String> = []
        /// What a trip's name calls it: "OBX", "WDW", "Nags Head", "Italy".
        let title: String

        /// "at Walt Disney World".
        var locative: String { "\(preposition) \(name)" }

        init(name: String, preposition: String = "in", implies: Set<String> = [], title: String? = nil) {
            self.name = name
            self.preposition = preposition
            self.implies = implies
            self.title = title ?? (name.hasPrefix("the ") ? String(name.dropFirst(4)) : name)
        }

        init(_ place: Destinations.Place) {
            self.init(name: place.spoken, preposition: place.preposition, implies: place.implies, title: place.title)
        }

        /// A stored place name as a title says it: a destination its own way,
        /// and a town by the town alone. "Culpeper, Virginia" is "in Culpeper".
        init(label: String) {
            if let place = Destinations.named(label: label) {
                self.init(place)
            } else {
                self.init(name: HeaderPlaces.town(label))
            }
        }

        /// How a title naming this place says being there: "at" for "Walt
        /// Disney World", from the list, and "in" for a town.
        static func locative(spoken: String) -> String {
            let preposition = Destinations.place(spoken: spoken)?.preposition ?? "in"
            return "\(preposition) \(spoken)"
        }
    }

    /// Where a trip was, as particularly as is true, or nil when it moved
    /// about too much to say.
    ///
    /// Tried from the most particular answer down, each by the share of the
    /// trip's photographs it holds:
    ///
    /// 1. A destination with half the photos, on at least half the days: "Six
    ///    days at Walt Disney World", hotel in Kissimmee and all. Both halves,
    ///    so one day at Epcot doesn't name two weeks in Tampa however many
    ///    photos it took.
    /// 2. A town with three quarters of them: "Six days in Asheville", the
    ///    drive down and all.
    /// 3. An area with three quarters of them, across its towns and
    ///    destinations: "Five days in Orlando" for Disney World, Universal and
    ///    the rental between them, and "Five days in the Smokies" for
    ///    Gatlinburg, Pigeon Forge and the park.
    /// 4. At home, a state with three quarters of them, "Ten days in Florida",
    ///    or two between them, "Ten days in Utah and Arizona". Abroad, the
    ///    country, "Ten days in Italy", or two, "in France and Italy", or the
    ///    continent of three or more, "in Europe": nobody calls a week in Rome
    ///    and Florence "Lazio and Tuscany". Except where a country's regions
    ///    are what people go to: Ontario, Scotland, Queensland.
    ///
    /// Three quarters where it used to be every one. A week in Nags Head with
    /// lunch in Virginia on the drive down was "Seven days away", and
    /// whichever town a trip's few strays landed in decided between a town
    /// and its state.
    ///
    /// Without the town dataset (`geocoder`) there are no countries to tell
    /// apart, and a trip abroad is named by its regions like one at home.
    static func whereabouts(of run: [TripDay], geocoder: Geocoder? = nil) -> Whereabouts? {
        struct Stay {
            var photos = 0
            var days = 0
            var latitude = 0.0
            var longitude = 0.0
            var located = 0.0
        }
        var stays: [String: Stay] = [:]
        for day in run {
            for (index, label) in day.places.enumerated() {
                let photos = index < day.placeCounts.count ? max(day.placeCounts[index], 1) : 1
                var stay = stays[label] ?? Stay()
                stay.photos += photos
                stay.days += 1
                if index < day.placeLatitudes.count, index < day.placeLongitudes.count {
                    stay.latitude += day.placeLatitudes[index] * Double(photos)
                    stay.longitude += day.placeLongitudes[index] * Double(photos)
                    stay.located += Double(photos)
                }
                stays[label] = stay
            }
        }
        let total = stays.values.reduce(0) { $0 + $1.photos }
        guard total > 0 else { return nil }
        let placedDays = run.filter { !$0.places.isEmpty }.count
        func most(_ photos: Int) -> Bool { photos * 4 >= total * 3 }
        // The alphabetically first of equals, so a title holds still between
        // two loads of the same page.
        func ranked(_ counts: [String: Int]) -> [(key: String, photos: Int)] {
            counts.map { ($0.key, $0.value) }
                .sorted { $0.photos != $1.photos ? $0.photos > $1.photos : $0.key < $1.key }
        }
        func biggest(_ counts: [String: Int]) -> (key: String, photos: Int)? { ranked(counts).first }
        // Two that hold most of it between them, each a real part of it.
        func pair(_ counts: [String: Int]) -> String? {
            let top = ranked(counts)
            guard top.count >= 2, most(top[0].photos + top[1].photos), top[1].photos * 4 >= total
            else { return nil }
            return "\(top[0].key) and \(top[1].key)"
        }

        var destinations: [String: Int] = [:]
        // By the town alone, so Niagara Falls on both sides of the border is
        // one place.
        var towns: [String: Int] = [:]
        var areas: [String: Int] = [:]
        var regions: [String: Int] = [:]
        var countries: [String: Int] = [:]
        for (label, stay) in stays {
            if Destinations.named(label: label) != nil {
                destinations[label] = stay.photos
            } else {
                towns[HeaderPlaces.town(label), default: 0] += stay.photos
            }
            if stay.located > 0 {
                let latitude = stay.latitude / stay.located
                let longitude = stay.longitude / stay.located
                for area in Destinations.areas(containing: latitude, longitude) {
                    areas[area.spoken, default: 0] += stay.photos
                }
            }
            if let region = label.split(separator: ",", maxSplits: 1).dropFirst().first?
                .trimmingCharacters(in: .whitespaces), !region.isEmpty {
                regions[region, default: 0] += stay.photos
            }
            if let country = geocoder?.country(ofLabel: label) {
                countries[country, default: 0] += stay.photos
            }
        }

        if let best = biggest(destinations), let place = Destinations.named(label: best.key),
           best.photos * 2 >= total, (stays[best.key]?.days ?? 0) * 2 >= placedDays {
            return Whereabouts(place)
        }
        if let best = biggest(towns), most(best.photos) {
            return Whereabouts(name: best.key)
        }
        if let best = biggest(areas), most(best.photos),
           let place = Destinations.place(spoken: best.key) {
            return Whereabouts(place)
        }

        let home = run.lazy.compactMap(\.home).first.flatMap { geocoder?.country(ofLabel: $0) }
        let country = biggest(countries)
        let abroad = home != nil && country != nil && country?.key != home
        if !abroad || Self.namedRegions.contains(country?.key ?? "") {
            if let best = biggest(regions), most(best.photos) {
                return Whereabouts(name: best.key)
            }
            if let both = pair(regions) { return Whereabouts(name: both) }
        }
        guard abroad, let geocoder else { return nil }

        var named: [String: Int] = [:]
        var continents: [String: (photos: Int, countries: Int)] = [:]
        for (code, photos) in countries {
            if let name = geocoder.countryName(code) { named[name, default: 0] += photos }
            if let continent = geocoder.continent(code) {
                continents[continent, default: (0, 0)].photos += photos
                continents[continent, default: (0, 0)].countries += 1
            }
        }
        if let best = biggest(named), most(best.photos) { return Whereabouts(name: best.key) }
        if let both = pair(named) { return Whereabouts(name: both) }
        if let (code, held) = continents.max(by: { $0.value.photos < $1.value.photos }),
           most(held.photos), held.countries >= 3, let name = Self.continents[code] {
            return Whereabouts(name: name)
        }
        return nil
    }

    /// Countries whose states and provinces are what people say they went
    /// to, abroad as at home: "Ten days in Ontario", "A week in Scotland".
    /// Elsewhere a trip abroad is named for the country.
    static let namedRegions: Set<String> = ["US", "CA", "AU", "NZ", "GB"]

    /// The continents a trip through several countries is named for. North
    /// America isn't one: a week in Vermont and Quebec isn't "in North
    /// America", and gets the pair of them instead.
    static let continents = [
        "EU": "Europe", "AS": "Asia", "AF": "Africa", "SA": "South America",
    ]

    // MARK: - Holidays and occasions

    /// A day that means something, and what it means.
    struct Occasion {
        let summary: CollectionSummary
        /// What the day *is* — "Christmas", "Mom's birthday" — without its year,
        /// so the page can offer each occasion once rather than every Christmas
        /// in a row. Nil for a date that only comes round busy every year,
        /// which See All offers to be named but the page doesn't lead with.
        let occasion: String?
        /// Found by what the photographs showed rather than by the calendar
        /// or a name. See `CurationVocabulary.events`.
        var isEvent = false
        /// Named for a holiday, which the person can turn off. See
        /// `CuratedAlbums`.
        var isHoliday = false
        /// The season it is, for a card that's a whole one. See Seasons.swift.
        var season: SportSeason?
    }

    /// Everything a day can say about itself, gathered in one pass.
    ///
    /// These are the raw facts the title is written from. Reading them costs
    /// nothing extra — the day is already being grouped and counted — and
    /// without them every occasion in the library is called "A busy Saturday".
    struct DayRow: Decodable {
        let day: String
        let count: Int
        let place: String?
        let placeCount: Int
        let videoCount: Int
        let firstHour: Int
        let lastHour: Int
        let peopleCount: Int
        let coverAssetIDs: [UUID]
        /// Whether the day clears the occasions query's busy bar. Optional so
        /// a query that doesn't select it still decodes.
        var busy: Bool?
        /// Minutes with photos in them: a burst, or the same thing shot nine
        /// times, is one moment. Optional, like `busy`.
        var moments: Int?
    }

    /// Holidays, the days somebody named, and the dates that come round busy
    /// every year — newest first.
    ///
    /// Only those, where this used to be every day busier than usual. Busy is
    /// a fact about a day, not a reason to open it: most of them could only be
    /// called "A busy Saturday" or "An evening in Culpeper", and a page of those
    /// read as the library listing what it could compute. A day that is
    /// *something* — Christmas, "Sarah's engagement", the date you photograph
    /// every year — is worth a card however busy it was.
    ///
    /// A holiday or a named day clears a low bar: Christmas is not unusual, it
    /// is expected, and a quiet Christmas with six photographs is still
    /// Christmas. A date that only recurs has to be busy as well — against this
    /// library's own median day, because forty pictures is a quiet afternoon to
    /// one person and a wedding to another — or every date anyone photographs
    /// most years would qualify.
    ///
    /// Deliberately fetches far more days than it returns. Consecutive days are
    /// one occasion rather than several — Christmas Eve into Christmas morning
    /// is one Christmas — so the grouping happens after the query and the limit
    /// applies to the *runs*.
    ///
    /// The same query brings back every year of what comes round every year
    /// (`yearly`), for Over the Years: those days are among the rows, and only
    /// the days this has always chosen become occasions. A date that comes
    /// round is asked about only where `yearly` found it a pattern, by the
    /// name it found for it.
    func occasions(
        spaceID: UUID, userID: UUID, named: [String: String],
        holidays: [String: String], events: [String: CurationVocabulary.Event] = [:],
        excluding claimed: Set<String>, recurring: Set<String>, yearly: YearlyPatterns,
        scope: EventScope = EventScope(), holidayPlace: Bool = false, limit: Int = Self.allOccasionsLimit,
        on sql: any SQLDatabase
    ) async throws -> (occasions: [Occasion], rows: [DayRow]) {
        let local = TimelineController.localTime

        // Joined and split rather than interpolated: these strings are
        // machine-generated dates, but a query that builds its own IN list is a
        // habit worth not having.
        //
        // A day the person's devices saw an occasion in clears the same bar as
        // a holiday: it is something, however busy it was.
        let specialDays = Set(holidays.keys).union(named.keys).union(events.keys)
        let companions = yearly.companions.values.sorted().joined(separator: ",")
        let special = specialDays.sorted().joined(separator: ",")
        let annual = recurring.sorted().joined(separator: ",")
        let extra = yearly.extraDays.subtracting(specialDays).sorted().joined(separator: ",")

        let rows = try await sql.raw("""
            WITH per_day AS (
                SELECT to_char(\(unsafeRaw: local), 'YYYY-MM-DD') AS day,
                       count(*)::int AS count,
                       mode() WITHIN GROUP (ORDER BY \(unsafeRaw: TimelineController.placeName)) AS place,
                       count(DISTINCT \(unsafeRaw: TimelineController.placeName))::int AS "placeCount",
                       count(*) FILTER (WHERE a.media_type = 'video')::int AS "videoCount",
                       min(EXTRACT(HOUR FROM \(unsafeRaw: local)))::int AS "firstHour",
                       max(EXTRACT(HOUR FROM \(unsafeRaw: local)))::int AS "lastHour",
                       count(DISTINCT COALESCE(sa.credited_to_user_id, sa.uploaded_by_user_id))::int
                           AS "peopleCount",
                       count(DISTINCT date_trunc('minute', \(unsafeRaw: local)))::int AS moments,
                       (ARRAY_AGG(a.id ORDER BY \(unsafeRaw: Self.coverOrder)))
                           [1:\(unsafeRaw: String(Self.coverDepth))] AS cover
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                \(Self.observed(by: userID))
                WHERE sa.space_id = \(bind: spaceID)
                  AND sa.deleted_at IS NULL
                  \(scope.filter)
                GROUP BY day
            ),
            baseline AS (
                SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY count) AS median FROM per_day
            )
            SELECT p.day, p.count, p.place, p."placeCount", p."videoCount",
                   p."firstHour", p."lastHour", p."peopleCount", p.cover AS "coverAssetIDs", p.moments,
                   p.count >= GREATEST(b.median * 3, \(bind: Self.minimumItems * 2)) AS busy
            FROM per_day p, baseline b
            WHERE p.day = ANY(string_to_array(\(bind: companions), ','))
               OR (p.day = ANY(string_to_array(\(bind: special), ','))
                   AND p.count >= \(bind: Self.minimumItems))
               OR (substr(p.day, 6) = ANY(string_to_array(\(bind: annual), ','))
                   AND p.count >= GREATEST(b.median * 3, \(bind: Self.minimumItems * 2)))
               OR (p.day = ANY(string_to_array(\(bind: extra), ','))
                   AND p.count >= \(bind: Self.minimumItems))
            ORDER BY p.day DESC
            LIMIT 5000
            """).all(decoding: DayRow.self)

        // The days this has always chosen, and as many: holidays, named days
        // and events, and dates that come round on a busy day. The rest of the
        // rows are other years of what comes round, for Over the Years.
        let dependent = Set(yearly.companions.values)
        let chosen = rows
            .filter { !dependent.contains($0.day) }
            .filter { specialDays.contains($0.day) || (recurring.contains(Self.monthDay($0.day)) && $0.busy == true) }
            .prefix(max(600, limit))

        // A date that only recurs is offered once, in its latest year: what it
        // is asking for is a name, and one name covers every year of it. Only a
        // date that really does come round, though: one busy three times in
        // twenty years is a coincidence, and asking to name it was a question
        // with no answer.
        var offered = Set<String>()
        // Keep pairs together even at the page limit.
        var included = Set(chosen.map(\.day)).subtracting(claimed)
        included.formUnion(chosen.compactMap { yearly.companions[$0.day] })
        let found = Self.split(Self.runs(from: rows.filter { included.contains($0.day) }), by: events)
            .compactMap {
                Self.occasion(
                    $0, holidays: holidays, named: named, recurring: recurring, events: events,
                    dates: yearly.dates, holidayPlace: holidayPlace
                )
            }
            .filter { candidate in
                guard candidate.occasion == nil else { return true }
                guard let date = Self.days(inKey: candidate.summary.key).lazy
                    .map(Self.monthDay).first(where: { yearly.dates[$0] != nil })
                else { return false }
                return offered.insert(date).inserted
            }
            .prefix(limit)
            .map { $0 }
        return (found, rows)
    }

    /// A run as an occasion: its card, and what it is.
    static func occasion(
        _ run: Run,
        holidays: [String: String],
        named: [String: String],
        recurring: Set<String>,
        events: [String: CurationVocabulary.Event] = [:],
        dates: [String: String] = [:],
        holidayPlace: Bool = false
    ) -> Occasion? {
        guard var summary = describe(
            run, holidays: holidays, named: named, recurring: recurring, events: events,
            holidayPlace: holidayPlace
        ) else { return nil }
        let userName = run.days.compactMap { named[$0.day] }.first
        // Enough to look at, or it isn't an album: a burst of one thing and
        // a stray beside it says nothing. A day the person named is theirs to
        // keep, however few.
        if userName == nil {
            let needed = holiday(in: run, holidays: holidays) != nil ? Self.holidayMoments : Self.minimumMoments
            guard run.moments >= needed else { return nil }
        }
        let holidayName = userName == nil ? holiday(in: run, holidays: holidays)?.name : nil
        let given = userName ?? holidayName
        // An event only where nothing better names the day, matching the
        // order `describe` titles it in.
        let found = given == nil ? event(in: run, events: events) : nil
        let name = given ?? found?.title

        // A date photographed every year that nobody has named yet is almost
        // always a birthday or an anniversary, and saying so is the whole
        // reason to show it. "A busy Tuesday" told you nothing about why it was
        // here; this tells you, and the card offers to name it every year.
        //
        // By what Over the Years found it to be — "Birthday on April 5" where
        // its photos showed one — and by the date that comes round, which in
        // a run of days isn't always the first.
        if name == nil, summary.recursAnnually,
           let title = run.days.reversed().lazy.compactMap({ dates[monthDay($0.day)] }).first {
            summary = CollectionSummary(
                kind: summary.kind, key: summary.key,
                title: title,
                // The place back in: the old title carried it, this one doesn't.
                subtitle: subtitle(run, place: run.place), count: summary.count,
                coverAssetIDs: summary.coverAssetIDs, isNamed: summary.isNamed,
                recursAnnually: summary.recursAnnually
            )
        }
        return Occasion(
            summary: summary, occasion: name, isEvent: found != nil, isHoliday: holidayName != nil
        )
    }

    /// The occasions with some days' names on them, for names found to be
    /// theirs after the list was made. See `Seasons.openers`.
    static func naming(_ names: [String: String], in occasions: [Occasion], rows: [DayRow]) -> [Occasion] {
        var occasions = occasions
        for (day, name) in names {
            if let index = occasions.firstIndex(where: { days(inKey: $0.summary.key).contains(day) }) {
                occasions[index] = Occasion(summary: occasions[index].summary.named(name), occasion: name)
            } else if let row = rows.first(where: { $0.day == day }),
                      let made = occasion(Run(days: [row]), holidays: [:], named: [day: name], recurring: []) {
                occasions.append(made)
            }
        }
        return occasions.sorted { $0.summary.key > $1.summary.key }
    }

    /// The holiday a run is, if it holds one. Where it holds two — Christmas
    /// Eve into Christmas morning — the busier names it, because that is the
    /// one people mean.
    static func holiday(
        in run: Run, holidays: [String: String]
    ) -> (name: String, day: String)? {
        run.days
            .filter { holidays[$0.day] != nil }
            .max { $0.count < $1.count }
            .flatMap { day in holidays[day.day].map { ($0, day.day) } }
    }

    /// A stretch of consecutive busy days, treated as one occasion.
    struct Run {
        var days: [DayRow]

        var count: Int { days.reduce(0) { $0 + $1.count } }
        var moments: Int { days.reduce(0) { $0 + ($1.moments ?? $1.count) } }
        var videoCount: Int { days.reduce(0) { $0 + $1.videoCount } }
        var first: DayRow { days.last! }   // rows arrive newest-first
        var last: DayRow { days.first! }
        var span: Int { days.count }

        /// The place most of the run happened in, or nil when it moved about.
        ///
        /// Weighted by photographs rather than by days: an afternoon somewhere
        /// with sixty pictures says more about where you were than a morning
        /// somewhere else with five.
        var place: String? {
            var weights: [String: Int] = [:]
            for day in days {
                guard let place = day.place else { continue }
                weights[place, default: 0] += day.count
            }
            // Two places level are settled by name: a dictionary's order isn't
            // the same twice, and the card changed towns between one load of
            // the page and the next.
            guard let best = weights.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }) else { return nil }
            // Only claim a place if most of the run actually happened there.
            return best.value * 2 >= count ? best.key : nil
        }

        var peopleCount: Int { days.map(\.peopleCount).max() ?? 1 }
        var placeCount: Int { days.map(\.placeCount).max() ?? 0 }
    }

    /// Groups consecutive days into runs. Rows arrive newest-first.
    static func runs(from rows: [DayRow]) -> [Run] {
        var runs: [Run] = []
        for row in rows {
            if var current = runs.last,
               let previous = current.days.last.flatMap({ CivilDay.number($0.day) }),
               let this = CivilDay.number(row.day), previous == this + 1 {
                current.days.append(row)
                runs[runs.count - 1] = current
            } else {
                runs.append(Run(days: [row]))
            }
        }
        return runs
    }

    // MARK: - What the photographs showed

    /// One day of a person's own library, as their devices saw it.
    struct DayEvidence {
        /// Everything the day holds.
        var total = 0
        /// How much of it has been analyzed.
        var analyzed = 0
        /// Analyzed, and a picture rather than a screenshot or a document:
        /// what shares are taken of.
        var usable = 0
        /// How many usable photos carry each tag.
        var tags: [String: Int] = [:]
        /// The same for the occasions only the NAS reads, and the pictures
        /// their shares are of: the NAS's, whoever read the rest. See
        /// `CurationVocabulary.occasions`.
        var occasions: [String: Int] = [:]
        var occasionsOf = 0
        /// Read by the NAS, where the devices haven't looked at half of the
        /// day. See `reading(devices:nas:)`.
        var isFilled = false
        /// South of the equator, where the year runs the other way around.
        var isSouth = false

        /// Whether enough of the day has been looked at to trust what wasn't
        /// found in it. Until then a day keeps the rules it had before
        /// curation, so the page doesn't thin out while a library is still
        /// being analyzed.
        var isAnalyzed: Bool { analyzed > 0 && analyzed * 2 >= total }

        func count(_ tag: String) -> Int {
            CurationVocabulary.occasionTags.contains(tag) ? occasions[tag, default: 0] : tags[tag, default: 0]
        }

        func share(_ tag: String) -> Double {
            let of = CurationVocabulary.occasionTags.contains(tag) ? occasionsOf : usable
            return of > 0 ? Double(count(tag)) / Double(of) : 0
        }

        /// Whether the day shows enough of an event, whatever else it shows;
        /// `times` as much of it, for one the NAS has to be surer of.
        func clears(_ event: CurationVocabulary.Event, times: Int = 1) -> Bool {
            count(event.tag) >= event.minPhotos * times && share(event.tag) >= min(event.minShare * Double(times), 0.6)
        }

        /// The same day without what `tags` say.
        func without(_ tags: Set<String>) -> DayEvidence {
            var rest = self
            for tag in tags {
                rest.tags[tag] = nil
                rest.occasions[tag] = nil
            }
            return rest
        }

        func meets(_ rules: [CurationVocabulary.Evidence]) -> Bool? {
            guard isAnalyzed else { return nil }
            return rules.contains { count($0.tag) >= $0.minPhotos && share($0.tag) >= $0.minShare }
        }
    }

    /// Every day of the library that the person's devices have seen any of.
    ///
    /// Two passes over the person's own library, both cheap next to the page's
    /// other queries: what each day holds, and how often each tag appears in
    /// it. Utility photos (screenshots, receipts, documents) count toward how
    /// much of a day was analyzed but are never evidence of an occasion.
    func dayEvidence(
        spaceID: UUID, userID: UUID, source: ObservationSource, days: [String]? = nil,
        on sql: any SQLDatabase
    ) async throws -> [String: DayEvidence] {
        struct TotalRow: Decodable {
            let day: String
            let total: Int
            let analyzed: Int
            let usable: Int
            let isSouth: Bool
        }
        struct TagRow: Decodable { let day: String; let tag: String; let n: Int }
        let local = TimelineController.localTime
        let only: SQLQueryString
        if let days {
            only = "AND to_char(\(unsafeRaw: local), 'YYYY-MM-DD') = ANY(\(bind: days)::text[])"
        } else {
            only = ""
        }

        let totals = try await sql.raw("""
            SELECT to_char(\(unsafeRaw: local), 'YYYY-MM-DD') AS day,
                   count(*)::int AS total,
                   count(o.sha256)::int AS analyzed,
                   count(o.sha256) FILTER (
                       WHERE NOT o.is_utility AND NOT ('utility' = ANY(o.tags))
                   )::int AS usable,
                   COALESCE(bool_and(a.lat < 0), false) AS "isSouth"
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            LEFT JOIN \(unsafeRaw: source.table) o
                   ON o.user_id = \(bind: userID) AND o.sha256 = a.sha256
            WHERE sa.space_id = \(bind: spaceID) AND sa.deleted_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
              \(only)
            GROUP BY 1
            HAVING count(o.sha256) > 0
            """).all(decoding: TotalRow.self)
        guard !totals.isEmpty else { return [:] }

        let tagged = try await sql.raw("""
            SELECT to_char(\(unsafeRaw: local), 'YYYY-MM-DD') AS day, t.tag, count(*)::int AS n
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            JOIN \(unsafeRaw: source.table) o ON o.user_id = \(bind: userID) AND o.sha256 = a.sha256
            CROSS JOIN LATERAL unnest(o.tags) AS t(tag)
            WHERE sa.space_id = \(bind: spaceID) AND sa.deleted_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
              AND NOT o.is_utility AND NOT ('utility' = ANY(o.tags))
              \(only)
            GROUP BY 1, 2
            """).all(decoding: TagRow.self)

        var evidence: [String: DayEvidence] = [:]
        for row in totals {
            evidence[row.day] = DayEvidence(
                total: row.total, analyzed: row.analyzed, usable: row.usable,
                occasionsOf: source == .nas ? row.usable : 0, isSouth: row.isSouth
            )
        }
        for row in tagged {
            if !CurationVocabulary.occasionTags.contains(row.tag) {
                evidence[row.day]?.tags[row.tag] = row.n
            } else if source == .nas {
                evidence[row.day]?.occasions[row.tag] = row.n
            }
        }
        return evidence
    }

    /// What the page goes by for each day: the devices' reading where they've
    /// looked at half of it, with the occasions only the NAS reads beside it,
    /// and the NAS's own where they haven't.
    ///
    /// An iPhone looks at a library while it charges, and a grandparent's
    /// phone, or one that was replaced, may never get to the photos from ten
    /// years ago. The NAS has read them all, so a day at the zoo is one
    /// whether or not anybody's phone has looked.
    ///
    /// Not for holidays, which the devices' reading alone rules out and which
    /// keep their date until it has. See `evidenced`.
    ///
    /// Without the events in `off`, which the NAS has been found to get wrong
    /// in this library. See `SelfCheck`.
    static func reading(
        devices: [String: DayEvidence], nas: [String: DayEvidence], off: Set<String> = []
    ) -> [String: DayEvidence] {
        var days = devices
        for (day, all) in nas where all.isAnalyzed {
            let seen = off.isEmpty ? all : all.without(off)
            if var looked = devices[day], looked.isAnalyzed {
                looked.occasions = seen.occasions
                looked.occasionsOf = seen.occasionsOf
                days[day] = looked
            } else {
                var filled = seen
                filled.isFilled = true
                days[day] = filled
            }
        }
        return days
    }

    /// What the photographs of a library showed, and which days were events:
    /// worked out once here, for the page and for the album one of its cards
    /// opens.
    struct Reading {
        /// The reading the page is built from. Holidays go by this one.
        var evidence: [String: DayEvidence] = [:]
        /// The NAS's own, beside the devices'. Empty where the page is built
        /// from one reading alone.
        var nas: [String: DayEvidence] = [:]
        /// Both, for everything else. See `reading(devices:nas:)`.
        var days: [String: DayEvidence] = [:]
        /// The holidays that looked like themselves.
        var holidays: [String: String] = [:]
        var events: [String: CurationVocabulary.Event] = [:]

        /// The days whose event is the NAS's word, the devices not having
        /// looked.
        var filled: Set<String> { Set(events.keys.filter { days[$0]?.isFilled == true }) }

        /// The days that have been looked at and hold no event. A birthday
        /// the NAS half sees on a day no device has looked at isn't settled:
        /// see `events(in:excluding:)`.
        var noEvent: Set<String> {
            Set(days.filter { day, seen in
                seen.isAnalyzed && events[day] == nil
                    && !(seen.isFilled && CurationVocabulary.lifeEvents.contains { seen.count($0) >= 2 })
            }.keys)
        }
    }

    /// `days` for those days only, and `saved` the albums kept so far.
    func read(
        spaceID: UUID, userID: UUID, curation: CurationController.Context, calendar: [String: String],
        days: [String]? = nil, saved: [CuratedAlbums.Saved], on sql: any SQLDatabase
    ) async throws -> Reading {
        // Both at once: neither needs the other.
        async let byNAS: [String: DayEvidence] = curation.readsBoth
            ? dayEvidence(spaceID: spaceID, userID: userID, source: .nas, days: days, on: sql) : [:]
        var reading = Reading()
        reading.evidence = try await dayEvidence(
            spaceID: spaceID, userID: userID, source: curation.source, days: days, on: sql
        )
        reading.nas = try await byNAS
        reading.days = Self.reading(devices: reading.evidence, nas: reading.nas, off: curation.events(.off))
        reading.holidays = Self.evidenced(calendar, by: reading.evidence)
        reading.events = Self.events(in: reading.days, excluding: reading.holidays, strict: curation.events(.strict))
        guard curation.readsBoth else { return reading }
        // What the devices missed and the NAS plainly saw.
        reading.events.merge(
            try await missedLifeEvents(
                events: reading.events, calendar: calendar, evidence: reading.days,
                spaceID: spaceID, userID: userID, on: sql
            ),
            uniquingKeysWith: { _, missed in missed }
        )
        reading.events.merge(
            Self.held(
                saved, events: reading.events, holidays: reading.holidays,
                nas: reading.nas.mapValues { $0.without(curation.events(.off)) }
            ),
            uniquingKeysWith: { found, _ in found }
        )
        return reading
    }

    /// The events already shown as albums on the NAS's word, on days the
    /// devices have since looked at and found nothing in. The photos haven't
    /// changed, and neither has what the NAS sees in them, so nor does the
    /// album: only a reading that finds something else takes its place.
    static func held(
        _ saved: [CuratedAlbums.Saved], events: [String: CurationVocabulary.Event],
        holidays: [String: String], nas: [String: DayEvidence]
    ) -> [String: CurationVocabulary.Event] {
        var held: [String: CurationVocabulary.Event] = [:]
        for album in saved where album.isEvent && album.byNAS && !album.hidden {
            guard let event = CurationVocabulary.events.first(where: { $0.title == album.occasion })
            else { continue }
            for day in days(inKey: album.key) where events[day] == nil && holidays[day] == nil {
                guard let seen = nas[day], seen.isAnalyzed, seen.clears(event) else { continue }
                held[day] = event
            }
        }
        return held
    }

    /// What of a `.day` album's days was an event, worked out as the page
    /// works it out, for the album endpoint.
    ///
    /// With `family`, also for a shared library's album found from the
    /// family's photos (`FamilyAlbums`), as the person's own page found it.
    func eventScope(
        forDays days: [String], isSeason: Bool = false, spaceID: UUID, userID: UUID, family: Bool = false,
        logger: Logger, on sql: any SQLDatabase
    ) async throws -> EventScope {
        guard !days.isEmpty else { return EventScope() }
        let curation = try await CurationController.context(userID: userID, spaceID: spaceID, on: sql)
        guard curation.enabled else { return EventScope() }
        guard curation.isPersonal else {
            guard family else { return EventScope() }
            return try await familyScope(
                forDays: days, spaceID: spaceID, userID: userID, holidays: curation.holidays,
                off: curation.events(.off), on: sql
            )
        }
        let years = Set(days.compactMap { Int($0.prefix(4)) }).sorted()
        let reading = try await read(
            spaceID: spaceID, userID: userID, curation: curation,
            calendar: curation.holidays ? Holidays.table(forYears: years) : [:],
            days: days, saved: await CuratedAlbums(
                spaceID: spaceID, userID: userID, sql: sql, logger: logger
            ).load() ?? [], on: sql
        )
        let events = reading.events
        guard !events.isEmpty else { return EventScope() }
        // A season's name is kept on its first day, and that day is still a
        // game like the others.
        let named = isSeason ? [:]
            : try await occasionNames(spaceID: spaceID, userID: userID, years: years, on: sql).days
        return try await Self.eventScope(
            spaceID: spaceID, userID: userID, source: curation.source, both: curation.readsBoth,
            events: events, filled: reading.filled, named: named, on: sql
        )
    }

    /// The holidays that looked like themselves.
    ///
    /// A holiday on a day the devices have looked at stays only if the day
    /// shows the evidence `CurationVocabulary.holidayEvidence` asks of it. One
    /// not looked at yet, or with no rule, keeps the date-only rule it always
    /// had.
    static func evidenced(
        _ holidays: [String: String], by evidence: [String: DayEvidence]
    ) -> [String: String] {
        holidays.filter { day, name in looksLike(name, on: day, by: evidence) != false }
    }

    /// Whether a holiday's photos look like it: nil until the devices have
    /// looked at its day. A holiday that asks for no evidence always does.
    static func looksLike(
        _ name: String, on day: String, by evidence: [String: DayEvidence]
    ) -> Bool? {
        guard let rules = CurationVocabulary.holidayEvidence[name] else { return true }
        return evidence[day]?.meets(rules)
    }

    /// The days whose photographs show an occasion, and which: the first in
    /// `CurationVocabulary.events` that the day clears both bars for.
    ///
    /// Holidays are left to be holidays. A Fourth of July baseball game is
    /// the Fourth of July.
    ///
    /// On a day only the NAS has read, a birthday, a graduation or a wedding
    /// takes more than its reading of the day: it takes the moment itself.
    /// See `missedLifeEvents`.
    ///
    /// An event in `strict` takes twice as much of the NAS's reading. See
    /// `SelfCheck`.
    static func events(
        in evidence: [String: DayEvidence], excluding holidays: [String: String], strict: Set<String> = []
    ) -> [String: CurationVocabulary.Event] {
        var found: [String: CurationVocabulary.Event] = [:]
        for (day, seen) in evidence where seen.isAnalyzed && holidays[day] == nil {
            found[day] = CurationVocabulary.event(
                clearing: { event in
                    let byNAS = seen.isFilled || CurationVocabulary.occasionTags.contains(event.tag)
                    return seen.clears(event, times: byNAS && strict.contains(event.tag) ? 2 : 1)
                        && event.season?.contains(day, isSouth: seen.isSouth) != false
                        && !(seen.isFilled && CurationVocabulary.lifeEvents.contains(event.tag))
                },
                count: seen.count
            )
        }
        return found
    }

    /// How sure the NAS has to be of a birthday cake no device saw.
    static let surelyCake: Float = 0.5

    /// The birthdays, graduations and weddings the NAS plainly saw on days
    /// the devices looked at and called something else, or nothing, or haven't
    /// looked at.
    ///
    /// Held to the moment itself: photos with a face in them that show the
    /// event and its moment both, as many and as large a share of the day as
    /// the event asks of either reading. A cake on a table says nothing, and
    /// nor do presents without a cake: the days around Christmas are full of
    /// them. Not a day the devices already gave one of the three, and never a
    /// holiday, which is that holiday, as `holidays` decides.
    ///
    /// Only days in `evidence`, so the album finds what the page found.
    func missedLifeEvents(
        events: [String: CurationVocabulary.Event], calendar: [String: String],
        evidence: [String: DayEvidence], spaceID: UUID, userID: UUID, on sql: any SQLDatabase
    ) async throws -> [String: CurationVocabulary.Event] {
        guard !evidence.isEmpty else { return [:] }
        struct Row: Decodable { let day: String; let tag: String; let n: Int }
        let tags = CurationVocabulary.lifeEvents.sorted()
        // Found by `terms`, which hold every one of these tags and are
        // indexed.
        let rows = try await sql.raw("""
            SELECT to_char(\(unsafeRaw: TimelineController.localTime), 'YYYY-MM-DD') AS day, w.tag,
                   count(DISTINCT a.sha256)::int AS n
            FROM nas_observations o
            JOIN unnest(\(bind: tags)::text[]) AS w(tag)
              ON w.tag = ANY(o.tags) AND (w.tag || '_moment') = ANY(o.tags)
            JOIN assets a ON a.sha256 = o.sha256
            JOIN space_assets sa ON sa.asset_id = a.id AND sa.space_id = \(bind: spaceID)
                                AND sa.deleted_at IS NULL
            WHERE o.user_id = \(bind: userID) AND o.terms && \(bind: tags)::text[]
              AND o.people_count >= 1 AND NOT ('utility' = ANY(o.tags))
              AND (w.tag <> 'birthday' OR EXISTS (
                  SELECT 1 FROM jsonb_array_elements(o.labels) AS l
                  WHERE l->>'id' = 'birthday_cake' AND (l->>'confidence')::real >= \(bind: Self.surelyCake)))
              AND \(unsafeRaw: TimelineController.visible)
            GROUP BY 1, 2
            """).all(decoding: Row.self)
        var counts: [String: [String: Int]] = [:]
        for row in rows { counts[row.day, default: [:]][row.tag] = row.n }
        var missed: [String: CurationVocabulary.Event] = [:]
        for (day, seen) in counts {
            guard let looked = evidence[day], looked.isAnalyzed, calendar[day] == nil,
                  events[day].map({ !CurationVocabulary.lifeEvents.contains($0.tag) }) ?? true
            else { continue }
            missed[day] = CurationVocabulary.event(
                clearing: { event in
                    let n = seen[event.tag, default: 0]
                    return n >= event.minPhotos && Double(n) >= event.minShare * Double(looked.usable)
                },
                count: { seen[$0, default: 0] }
            )
        }
        return missed
    }

    /// What a trip turned out to be, over all of its days together: the first
    /// event that can name a trip and that enough of it shows.
    static func tripEvent(
        days: [String], evidence: [String: DayEvidence]
    ) -> CurationVocabulary.Event? {
        var whole = DayEvidence()
        for day in days {
            guard let seen = evidence[day] else { continue }
            whole.total += seen.total
            whole.analyzed += seen.analyzed
            whole.usable += seen.usable
            whole.tags.merge(seen.tags, uniquingKeysWith: +)
        }
        guard whole.isAnalyzed else { return nil }
        return CurationVocabulary.event(
            clearing: { event in
                event.tripTitle != nil
                    && whole.count(event.tag) >= event.minPhotos
                    && whole.share(event.tag) >= CurationVocabulary.tripShare
            },
            count: whole.count
        )
    }

    /// The event a run of days was, if any of its days was one. After `split`
    /// a run holds at most one kind.
    static func event(
        in run: Run, events: [String: CurationVocabulary.Event]
    ) -> CurationVocabulary.Event? {
        run.days.lazy.compactMap { events[$0.day] }.first
    }

    /// Splits runs where what the photographs showed changes, so a birthday on
    /// Saturday and a soccer game on Sunday are two occasions rather than one
    /// named for whichever came first. Christmas Eve into Christmas Day, with
    /// no event on either, stays one.
    static func split(_ runs: [Run], by events: [String: CurationVocabulary.Event]) -> [Run] {
        guard !events.isEmpty else { return runs }
        return runs.flatMap { run -> [Run] in
            var pieces: [Run] = []
            for day in run.days {
                if let previous = pieces.last?.days.last,
                   events[previous.day]?.tag == events[day.day]?.tag {
                    pieces[pieces.count - 1].days.append(day)
                } else {
                    pieces.append(Run(days: [day]))
                }
            }
            return pieces
        }
    }

    // MARK: - Naming an occasion

    /// Writes a title from what the media actually is.
    ///
    /// Every rule here has to be *true* before it fires, and they are tried
    /// most-specific first. That ordering is the whole design: a title picked
    /// from a bag of phrases reads as decoration and people spot the repetition
    /// anyway, where a title that is earned — three places, an evening, mostly
    /// video — tells you something you would otherwise have to open the
    /// collection to find out.
    ///
    /// The generic weekday remains as the last resort, because a day that is
    /// simply busy is a real thing and deserves an honest name rather than a
    /// stretched one.
    ///
    /// Nil when even that fails. A run of several days that happened nowhere in
    /// particular, on no named occasion, has nothing to be called except how
    /// long it was — and "Two days" is not a name, it is this function's
    /// working shown on the page. One of those on a page is enough to make the
    /// good titles beside it look accidental too, and a library ten times this
    /// size produces them by the hundred rather than by the fewer.
    ///
    /// Dropping it loses nothing: the photographs are in the timeline where
    /// they were taken, and the collection was only ever an offer to look at
    /// them a different way. An offer that cannot say what it is offering is
    /// better not made.
    static func describe(
        _ run: Run,
        holidays: [String: String] = [:],
        named: [String: String] = [:],
        recurring: Set<String> = [],
        events: [String: CurationVocabulary.Event] = [:],
        holidayPlace: Bool = false
    ) -> CollectionSummary? {
        let place = run.place
        let title: String
        // Whether the title already names where this happened, so the subtitle
        // doesn't say it twice — and, for a run that visited several places,
        // doesn't contradict a title that just said so.
        var titleNamedPlace = place != nil

        // A named day wins over everything. "Christmas 2024" is a better answer
        // than "An afternoon in Culpeper" even though both are true, and it is
        // the answer somebody scanning the page is actually looking for.
        //
        // What somebody typed beats everything the library worked out, including
        // the holiday table. If a person renamed the 25th "Christmas at the
        // lake", that is the better answer and it is not the app's place to
        // argue — nor to add a year to it, since renaming starts from the title
        // and a year would end up typed into a name that applies every year.
        let userName = run.days.compactMap { named[$0.day] }.first

        if let userName {
            title = userName
            titleNamedPlace = false
        } else if let holiday = holiday(in: run, holidays: holidays) {
            // With its year. "Christmas" alone was a card that could have been
            // any of ten Christmases until you read the line under it.
            if holidayPlace, let place {
                // Someone else's holiday, in a shared library's row: where
                // they spent it, as a trip over a holiday says it, "Christmas
                // in Columbus 2025". Your own Christmas is just Christmas.
                title = "\(holiday.name) \(Whereabouts(label: place).locative) \(holiday.day.prefix(4))"
                titleNamedPlace = true
            } else {
                title = "\(holiday.name) \(holiday.day.prefix(4))"
                titleNamedPlace = false
            }
        } else if let event = event(in: run, events: events) {
            // What the photographs showed, where the person's own devices
            // looked: "Birthday party in Culpeper". Earned the same way as
            // every rule below, so it outranks them. A day on the water at a
            // place named for its lake is at it: "Lake day at Lake Anna".
            if waterEvents.contains(event.tag), let place,
               case let town = Whereabouts(label: place).name, isLakeName(town) {
                title = "\(event.title) at \(town)"
            } else {
                title = inPlace(event.title, place)
            }
        } else if run.span > 1 {
            // Only when it can say where, or what kind of stretch it was. A
            // weekend is a thing; "four days" is a measurement.
            guard let earned = runTitle(run, place: place) else { return nil }
            title = earned
        } else if run.placeCount >= 3 {
            title = "\(spelled(run.placeCount).capitalized) places in one day"
            titleNamedPlace = true
        } else if run.videoCount * 2 > run.count {
            title = inPlace("\(timeOfDay(run.first)) of video", place)
        } else if run.peopleCount >= 3 {
            title = inPlace("Everyone's photographs", place)
        } else if run.first.lastHour - run.first.firstHour >= 9 {
            title = inPlace("All day", place)
        } else if let phrase = narrowWindow(run.first) {
            title = inPlace(phrase, place)
        } else {
            title = "A busy \(stampFormatter("EEEE").string(from: parseDate(run.first.day) ?? Date()))"
            titleNamedPlace = false
        }

        return CollectionSummary(
            kind: .day,
            key: run.days.map(\.day).reversed().joined(separator: ".."),
            title: title,
            subtitle: subtitle(run, place: titleNamedPlace ? nil : place),
            count: run.count,
            coverAssetIDs: Array(run.days.flatMap(\.coverAssetIDs).prefix(Self.coverDepth)),
            isNamed: userName != nil,
            recursAnnually: run.days.contains { recurring.contains(monthDay($0.day)) }
        )
    }

    /// Every date a run key spans, so a trip can claim its own days.
    ///
    /// Counted out by hand. The keys are this file's own `yyyy-MM-dd`, and a
    /// `DateFormatter` made for every day cost the Albums page more than half
    /// a millisecond a trip.
    static func days(inKey key: String) -> [String] {
        // A season is its games, not every day between the first and the last.
        if let games = SportSeason.days(inKey: key) { return games }
        let ends = key.components(separatedBy: "..")
        guard let first = ends.first.flatMap(KeyDay.init),
              let last = ends.last.flatMap(KeyDay.init) else { return ends }
        var result: [String] = []
        var cursor = first
        while cursor <= last, result.count < 400 {
            result.append(Self.key(year: cursor.year, month: cursor.month, day: cursor.day))
            cursor = cursor.next
        }
        return result
    }

    /// A day of a run key, and the one after it.
    private struct KeyDay: Comparable {
        let year: Int
        let month: Int
        let day: Int

        init?(_ stamp: String) {
            let parts = stamp.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 3, parts.map(\.count) == [4, 2, 2],
                  parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
                  let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
                  (1...12).contains(month), (1...Self.length(of: month, in: year)).contains(day)
            else { return nil }
            self.init(year: year, month: month, day: day)
        }

        private init(year: Int, month: Int, day: Int) {
            self.year = year
            self.month = month
            self.day = day
        }

        var next: KeyDay {
            if day < Self.length(of: month, in: year) { return KeyDay(year: year, month: month, day: day + 1) }
            if month < 12 { return KeyDay(year: year, month: month + 1, day: 1) }
            return KeyDay(year: year + 1, month: 1, day: 1)
        }

        static func length(of month: Int, in year: Int) -> Int {
            switch month {
            case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
            case 4, 6, 9, 11: return 30
            default: return 31
            }
        }

        static func < (lhs: KeyDay, rhs: KeyDay) -> Bool {
            (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
        }
    }

    /// `"2026-08-14"` → `"08-14"`.
    static func monthDay(_ day: String) -> String {
        String(day.dropFirst(5))
    }

    /// Names a stretch of days. A weekend is worth recognizing by name; four
    /// days in a row is worth counting.
    ///
    /// Nil where neither applies and there is no place to hang it on, which is
    /// the one case that produced titles like "Two days".
    private static func runTitle(_ run: Run, place: String?) -> String? {
        let weekdays = run.days.compactMap { parseDate($0.day) }
            .map { utc.component(.weekday, from: $0) }   // 1 = Sunday, 7 = Saturday
        let isWeekendPair = run.span == 2 && weekdays.contains(1) && weekdays.contains(7)
        let touchesWeekend = weekdays.contains(1) || weekdays.contains(7)

        let phrase: String
        if isWeekendPair {
            phrase = "A weekend"
        } else if run.span == 3, touchesWeekend {
            phrase = "A long weekend"
        } else if place != nil {
            // "Four days in Asheville" earns its place — the count is doing
            // real work once there is somewhere for it to have happened.
            phrase = "\(spelled(run.span).capitalized) days"
        } else {
            return nil
        }
        return inPlace(phrase, place)
    }

    /// "An evening in Culpeper", or "at Walt Disney World" — and just "An
    /// evening" where there is no location to name, rather than a sentence
    /// with a hole in it.
    static func inPlace(_ phrase: String, _ place: String?) -> String {
        guard let place else { return phrase }
        // The stored name is "Culpeper, Virginia"; a title wants the town.
        return "\(phrase) \(Whereabouts(label: place).locative)"
    }

    /// A day that happened inside one part of it.
    private static func narrowWindow(_ day: DayRow) -> String? {
        if day.lastHour < 11 { return "A morning" }
        if day.firstHour >= 17 { return "An evening" }
        if day.firstHour >= 12, day.lastHour < 18 { return "An afternoon" }
        return nil
    }

    private static func timeOfDay(_ day: DayRow) -> String {
        narrowWindow(day) ?? "A day"
    }

    /// Dates and counts go here, so the title never has to carry them.
    private static func subtitle(_ run: Run, place: String?) -> String {
        var parts: [String] = []
        if run.span == 1 {
            parts.append(longDay(run.first.day) ?? run.first.day)
        } else if let from = parseDate(run.first.day), let to = parseDate(run.last.day) {
            parts.append(dateRange(from: from, to: to))
        }
        // The caller passes nil when the title already named the place, so a
        // card never reads "An evening in Culpeper · Culpeper, Virginia" — nor
        // "Three places in one day · Asheville", which is worse, because it
        // contradicts the line above it.
        if let place { parts.append(place) }
        if let videos = videoNote(videos: run.videoCount, of: run.count) { parts.append(videos) }
        return parts.joined(separator: " · ")
    }

    /// "3 videos", where a day's videos are worth a mention: some, but no more
    /// than half of it.
    static func videoNote(videos: Int, of count: Int) -> String? {
        guard videos > 0, videos * 2 <= count else { return nil }
        return videos == 1 ? "1 video" : "\(videos) videos"
    }

    /// Small numbers read better as words in a title.
    private static func spelled(_ n: Int) -> String {
        let words = ["zero", "one", "two", "three", "four", "five",
                     "six", "seven", "eight", "nine"]
        return n < words.count ? words[n] : String(n)
    }

    // MARK: - What the person called it

    /// Every name this person has given a day in this space, keyed by
    /// `YYYY-MM-DD` for the years the library holds.
    ///
    /// Expanded here rather than matched in SQL because an annual name applies
    /// to a date in *every* year, and the alternative is a join with an OR
    /// across two shapes on every day row. Fetching the handful of rows a person
    /// has actually written and expanding them in memory is both cheaper and
    /// far easier to be sure about.
    ///
    /// A name for a specific year beats the annual one, so "Christmas at the
    /// lake" can apply to 2024 while "Christmas" carries on for every other.
    private func occasionNames(
        spaceID: UUID, userID: UUID, years: [Int], on sql: any SQLDatabase
    ) async throws -> DayNames {
        struct NameRow: Decodable {
            let month: Int
            let day: Int
            let year: Int?
            let name: String
            let typed: Date
            let since: Date?
        }
        let rows = try await sql.raw("""
            SELECT month, day, year, name, updated_at AS typed,
                   (SELECT applied_at FROM schema_migrations WHERE name = \(bind: Self.seasonsMigration)) AS since
            FROM occasion_names
            WHERE user_id = \(bind: userID) AND space_id = \(bind: spaceID)
            """).all(decoding: NameRow.self)
        guard !rows.isEmpty else { return DayNames() }

        var names = DayNames()
        names.seasonsSince = rows.first?.since
        // Annual first so a year-specific name written afterward overwrites it.
        for row in rows where row.year == nil {
            for year in years {
                names.days[Self.key(year: year, month: row.month, day: row.day)] = row.name
            }
        }
        for row in rows {
            guard let year = row.year else { continue }
            let day = Self.key(year: year, month: row.month, day: row.day)
            names.days[day] = row.name
            names.once[day] = row.name
            names.typed[day] = row.typed
        }
        return names
    }

    static let seasonsMigration = "0051_learned_names"

    /// The names a person gave days.
    struct DayNames {
        /// Every named day, by whichever name is its own.
        var days: [String: String] = [:]
        /// Of those, the days named for one year only.
        var once: [String: String] = [:]
        /// And when each of those was typed.
        var typed: [String: Date] = [:]
        /// When this server first had seasons. A name typed before then can't
        /// be a season's. See `Seasons.openers`.
        var seasonsSince: Date?

        /// What the person called a trip. The apps save it on the day the
        /// trip began, for that year. A name for every year is of the date
        /// itself: a birthday that fell on the first day of a vacation isn't
        /// what the vacation was.
        func ofTrip(_ key: String) -> String? { once[String(key.prefix(10))] }

        /// Which of these names a card is showing, for Rename and Remove Name
        /// to change that one. Nil where none of them is the card's title: an
        /// album somebody made can name a day too.
        func kept(on card: CollectionSummary) -> KeptName? {
            // Another library's days aren't named from here.
            guard card.spaceID == nil else { return nil }
            if card.kind == .trip {
                return ofTrip(card.key).map { _ in KeptName(day: String(card.key.prefix(10)), everyYear: false) }
            }
            guard card.kind == .day else { return nil }
            // A year of a tradition has its year after the name.
            let day = CollectionsController.days(inKey: card.key).first { day in
                days[day].map { card.title == $0 || card.title == "\($0) \(day.prefix(4))" } ?? false
            }
            return day.map { KeptName(day: $0, everyYear: once[$0] == nil) }
        }
    }

    // Dates that come round — photographed in three or more years — are
    // `LibraryDays.recurring`, worked out from the one pass of the library's
    // days that Over the Years reads too. See `YearlyPatterns`.

    static func key(year: Int, month: Int, day: Int) -> String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// Names a day, or takes the name back off.
    ///
    /// Per user, always: two people in the same household remember the same
    /// afternoon differently, and neither should be able to rename it for the
    /// other.
    @Sendable
    func name(req: Request) async throws -> HTTPStatus {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)
        let input = try req.content.decode(NameOccasionRequest.self)

        try await SpaceAccess.requireMembership(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )

        guard let date = Self.parseDate(input.day) else {
            throw Abort(.badRequest, reason: "That isn't a date.")
        }
        let parts = Self.utc.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else {
            throw Abort(.badRequest, reason: "That isn't a date.")
        }

        let trimmed = input.name?.trimmingCharacters(in: .whitespacesAndNewlines)

        // An empty name is a request to forget, not a name of no characters.
        guard let trimmed, !trimmed.isEmpty else {
            if input.everyYear {
                try await req.sql.raw("""
                    DELETE FROM occasion_names
                    WHERE user_id = \(bind: device.userID) AND space_id = \(bind: spaceID)
                      AND month = \(bind: month) AND day = \(bind: day) AND year IS NULL
                    """).run()
            } else {
                // This year's own name. An app that can't say which name the
                // card shows asks for this either way, and where the year has
                // none the card shows the one for every year: Remove Name did
                // nothing there, so for those apps that's the one that goes.
                try await req.sql.raw("""
                    DELETE FROM occasion_names n
                    WHERE user_id = \(bind: device.userID) AND space_id = \(bind: spaceID)
                      AND month = \(bind: month) AND day = \(bind: day)
                      AND (year = \(bind: year) OR (\(bind: input.showing == nil) AND year IS NULL AND NOT EXISTS (
                          SELECT 1 FROM occasion_names own
                          WHERE own.user_id = n.user_id AND own.space_id = n.space_id
                            AND own.month = n.month AND own.day = n.day AND own.year = \(bind: year)
                      )))
                    """).run()
            }
            return .noContent
        }

        guard trimmed.count <= 80 else {
            throw Abort(.badRequest, reason: "That name is too long for a card.")
        }

        // Two statements rather than one with a nullable conflict target: the
        // unique indexes are partial, so each shape needs the index that
        // actually covers it.
        if input.everyYear {
            try await req.sql.raw("""
                INSERT INTO occasion_names (user_id, space_id, month, day, year, name)
                VALUES (\(bind: device.userID), \(bind: spaceID), \(bind: month),
                        \(bind: day), NULL, \(bind: trimmed))
                ON CONFLICT (user_id, space_id, month, day) WHERE year IS NULL
                DO UPDATE SET name = EXCLUDED.name, updated_at = now()
                """).run()
            if input.showing?.everyYear == false {
                try await req.sql.raw("""
                    DELETE FROM occasion_names
                    WHERE user_id = \(bind: device.userID) AND space_id = \(bind: spaceID)
                      AND month = \(bind: month) AND day = \(bind: day) AND year = \(bind: year)
                    """).run()
            }
        } else {
            try await req.sql.raw("""
                INSERT INTO occasion_names (user_id, space_id, month, day, year, name)
                VALUES (\(bind: device.userID), \(bind: spaceID), \(bind: month),
                        \(bind: day), \(bind: year), \(bind: trimmed))
                ON CONFLICT (user_id, space_id, month, day, year) WHERE year IS NOT NULL
                DO UPDATE SET name = EXCLUDED.name, updated_at = now()
                """).run()
        }
        return .noContent
    }

    // MARK: - Trips every year

    /// Trips a family takes year after year: the same place and the same
    /// kind of stay, by the name the family gives it, in three years at
    /// least. "OBX Beach Week · Every July · 6 years". Each year is that
    /// year's trip, which opens as it does under Trips. A trip over a holiday
    /// is a year of that holiday instead, and has no year at the end of its
    /// name.
    ///
    /// `gathered` are the owner's yearly get-togethers: one that is always
    /// this trip says who it's with.
    static func tripTraditions(
        _ trips: [CollectionSummary], today: Date, with gathered: [GetTogether] = [], ended: (Int) -> Bool = { _ in false }
    ) -> [Tradition] {
        var byName: [String: [(trip: CollectionSummary, year: Int)]] = [:]
        for trip in trips where trip.kind == .trip && !isHolidayTrip(trip.title) {
            guard let (name, year) = yearless(trip.title), tripPlace(inTitle: trip.title) != nil else { continue }
            byName[name, default: []].append((trip, year))
        }
        let todayNumber = CivilDay.number(of: today)
        return byName.compactMap { name, found -> Tradition? in
            let years = Set(found.map(\.year))
            guard years.count >= 3, let first = years.min(), let last = years.max() else { return nil }
            let newest = found.map(\.trip).sorted { $0.key > $1.key }
            let starts = newest.compactMap { CivilDay.number(String($0.key.prefix(10))) }
            // One that has stopped keeps its card without saying "Every July".
            let isOver = starts.first.map(ended) ?? false
            let every = isOver ? nil : YearlyPatterns.every(starts)
            // Next time round: the latest one's start date, in the year ahead.
            let next = isOver ? nil : starts.first.flatMap { Seasons.next($0, after: todayNumber) }
            let keys = Set(newest.map(\.key))
            let with = gathered.first { one in
                let same = one.members.count { $0.trip.map { keys.contains($0.key) } ?? false }
                return one.isATrip && same * 3 >= newest.count * 2
            }.map { "with \($0.phrase)" }
            // Which year leads the card, held as Over the Years holds it, and
            // every year's, for `coverFirst` to choose from.
            let turned = rotated(newest, by: coverTurn)
            return Tradition(
                id: "trip:\(name.lowercased())", title: name,
                subtitle: [every, "\(years.count) years · \(first)–\(last)", with].compactMap { $0 }.joined(separator: " · "),
                count: newest.reduce(0) { $0 + $1.count },
                coverAssetIDs: turned.compactMap(\.coverAssetIDs.first),
                years: Array(newest.prefix(YearlyPatterns.yearLimit).reversed()),
                next: next.map(CivilDay.stamp), naming: nil
            )
        }
    }

    /// The holidays a family gathers for, and the days either side: whoever is
    /// there then is there for the holiday.
    static func aroundGatherings(years: [Int]) -> Set<String> {
        Set(Holidays.table(forYears: years).filter {
            YearlyPatterns.gatherings.contains(YearlyPatterns.family(of: $0.value))
        }.keys.compactMap(CivilDay.number).flatMap { [$0 - 1, $0, $0 + 1] }.map(CivilDay.stamp))
    }

    // MARK: - Anniversaries

    /// The trip you were on this week, in an earlier year.
    ///
    /// Costs nothing beyond the trips already computed: a trip whose span
    /// covers today's date in a previous year is an anniversary of itself. It
    /// is also the single most direct thing this page can say — "a year ago you
    /// were in North Carolina" needs no explanation and lands immediately.
    static func anniversaries(
        of trips: [CollectionSummary], today: Date
    ) -> [CollectionSummary] {
        let parts = utc.dateComponents([.year, .month, .day], from: today)
        guard let year = parts.year, let month = parts.month, let day = parts.day else {
            return []
        }

        return trips.compactMap { trip -> CollectionSummary? in
            let ends = trip.key.components(separatedBy: "..")
            guard let from = ends.first.flatMap(parseDate),
                  let to = ends.last.flatMap(parseDate) else { return nil }
            let tripYear = utc.component(.year, from: from)
            let ago = year - tripYear
            guard ago >= 1 else { return nil }

            // Does today's date, moved back to the trip's year, land inside it?
            var probe = DateComponents()
            probe.year = tripYear
            probe.month = month
            probe.day = day
            guard let anchor = utc.date(from: probe), anchor >= from, anchor <= to else {
                return nil
            }

            // "at Walt Disney World" from "WDW Vacation 2025": the place by
            // its whole name, as it's said in a sentence. A trip from before
            // says it after its preposition, and a trip *to* somewhere was a
            // time you were *in* it, or at it.
            let title: String
            if yearless(trip.title) != nil, let word = tripPlace(inTitle: trip.title) {
                let place = Destinations.place(titled: word).map(Whereabouts.init) ?? Whereabouts(name: word)
                title = "\(agoPhrase(ago)) you were \(place.locative)"
            } else if let (preposition, place) = whereabouts(inTitle: trip.title) {
                let locative = preposition == "to"
                    ? Whereabouts.locative(spoken: place)
                    : "\(preposition) \(place)"
                title = "\(agoPhrase(ago)) you were \(locative)"
            } else {
                title = "\(agoPhrase(ago)) you were away"
            }

            return CollectionSummary(
                kind: .anniversary,
                key: trip.key,
                title: title,
                subtitle: trip.subtitle,
                count: trip.count,
                coverAssetIDs: trip.coverAssetIDs
            )
        }
    }

    private static func agoPhrase(_ years: Int) -> String {
        years == 1 ? "A year ago" : "\(spelled(years).capitalized) years ago"
    }

    // MARK: - Somewhere you haven't been

    private struct RevisitRow: Decodable {
        let place: String
        let count: Int
        let lastSeen: String
        let coverAssetIDs: [UUID]
    }

    /// A place the library knows well and hasn't seen in years.
    ///
    /// Quietly one of the better things a library can notice about itself. It
    /// needs no cleverness — a place with a decent number of photographs whose
    /// most recent one is old — and it surfaces exactly the corners that a
    /// timeline buries, because the only way to reach 2021 by scrolling is to
    /// scroll through everything since.
    private func revisits(
        spaceID: UUID, userID: UUID, on sql: any SQLDatabase
    ) async throws -> [CollectionSummary] {
        let local = TimelineController.localTime
        let place = TimelineController.placeName
        // The places first, and covers only for those: home, with most of a
        // library's photos, is never one of them, and putting all of them in
        // cover order was the slowest thing on a big library's page.
        let rows = try await sql.raw("""
            WITH there AS MATERIALIZED (
                SELECT \(unsafeRaw: place) AS place, count(*)::int AS count, max(\(unsafeRaw: local)) AS last
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                WHERE sa.space_id = \(bind: spaceID)
                  AND sa.deleted_at IS NULL
                  AND \(unsafeRaw: place) IS NOT NULL
                GROUP BY 1
                HAVING count(*) >= \(bind: Self.minimumItems * 3)
                   AND max(\(unsafeRaw: local)) < now() - interval '2 years'
                ORDER BY max(\(unsafeRaw: local)) DESC
                LIMIT 4
            )
            SELECT there.place, there.count, to_char(there.last, 'YYYY-MM-DD') AS "lastSeen",
                   (ARRAY_AGG(a.id ORDER BY \(unsafeRaw: Self.coverOrder)))
                       [1:\(unsafeRaw: String(Self.coverDepth))] AS "coverAssetIDs"
            FROM there
            JOIN assets a ON \(unsafeRaw: place) = there.place
            JOIN space_assets sa ON sa.asset_id = a.id AND sa.space_id = \(bind: spaceID)
                                AND sa.deleted_at IS NULL
            \(Self.observed(by: userID))
            GROUP BY there.place, there.count, there.last
            ORDER BY there.last DESC
            """).all(decoding: RevisitRow.self)

        return rows.map { row in
            let town = HeaderPlaces.town(row.place)
            let when = Self.parseDate(row.lastSeen)
                .map { Self.stampFormatter("MMMM yyyy").string(from: $0) }
            return CollectionSummary(
                kind: .revisit,
                key: row.place,
                title: town,
                subtitle: when.map { "Last there in \($0)" },
                count: row.count,
                coverAssetIDs: row.coverAssetIDs
            )
        }
    }

    // MARK: - Seasons

    private struct SeasonRow: Decodable {
        let count: Int
        let coverAssetIDs: [UUID]
    }

    /// The most recent season that has finished.
    ///
    /// Only a completed one: "last winter" while it is still February is a
    /// season you are standing in, and a page offering to reminisce about this
    /// morning is a page that has run out of things to say.
    private func lastSeason(
        spaceID: UUID, today: Date, userID: UUID, on sql: any SQLDatabase
    ) async throws -> CollectionSummary? {
        guard let season = Self.completedSeason(before: today) else { return nil }
        let local = TimelineController.localTime
            // `::int` on both binds, and not decoration. Swift's `Int` binds as
            // BIGINT, and Postgres will not implicitly narrow that for a named
            // `make_interval` argument or an array subscript — so without the
            // casts this query raised, and because it is built alongside every
            // other collection it took the *whole* Albums page down with it. A
            // 500 on one new row is not a missing row, it is an empty page.
        let row = try await sql.raw("""
            SELECT count(*)::int AS count,
                   COALESCE(
                       (ARRAY_AGG(a.id ORDER BY \(unsafeRaw: Self.coverOrder)))
                           [1:\(unsafeRaw: String(Self.coverDepth))],
                       ARRAY[]::uuid[]
                   ) AS "coverAssetIDs"
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            \(Self.observed(by: userID))
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND to_char(\(unsafeRaw: local), 'YYYY-MM-DD')
                  BETWEEN \(bind: season.from) AND \(bind: season.to)
            """).first(decoding: SeasonRow.self)

        guard let row, row.count >= Self.minimumItems * 4 else { return nil }
        return CollectionSummary(
            kind: .season,
            key: "\(season.from)..\(season.to)",
            title: season.name,
            subtitle: season.span,
            count: row.count,
            coverAssetIDs: row.coverAssetIDs
        )
    }

    struct Season {
        let name: String
        let span: String
        let from: String
        let to: String
    }

    /// Northern-hemisphere seasons, matching the household this is for and the
    /// same assumption the holiday table already makes.
    ///
    /// Named by the season and its year, "Fall 2026", never "Last fall". In
    /// American speech "last fall" is the fall of the year before: said in
    /// December, it meant 2025, while the card held Thanksgiving from the
    /// week before. Americans also count fall to the solstice, so December 1
    /// is still fall to them. A name with its year is right whenever it's
    /// read (his question, 2026-12-01).
    ///
    /// The year is in the name, so the line under it gives only the months,
    /// with a year only where winter crosses one.
    static func completedSeason(before today: Date) -> Season? {
        let year = utc.component(.year, from: today)
        let month = utc.component(.month, from: today)

        // Each entry: the season that has most recently *ended* by this month.
        switch month {
        case 3...5:
            return Season(name: "Winter \(year - 1)–\(String(format: "%02d", year % 100))",
                          span: "December \(year - 1) – February \(year)",
                          from: "\(year - 1)-12-01", to: "\(year)-02-29")
        case 6...8:
            return Season(name: "Spring \(year)", span: "March – May",
                          from: "\(year)-03-01", to: "\(year)-05-31")
        case 9...11:
            return Season(name: "Summer \(year)", span: "June – August",
                          from: "\(year)-06-01", to: "\(year)-08-31")
        case 12:
            return Season(name: "Fall \(year)", span: "September – November",
                          from: "\(year)-09-01", to: "\(year)-11-30")
        default:
            // January and February: the fall of the year before.
            return Season(name: "Fall \(year - 1)", span: "September – November",
                          from: "\(year - 1)-09-01", to: "\(year - 1)-11-30")
        }
    }

    // MARK: - Recently deleted

    /// Removals inside their retention window, in any library.
    ///
    /// Shared libraries used to be left out, on the grounds that their removals
    /// were recovered through File Station. That stopped being true when shared
    /// photographs moved into each member's home: removing one withdraws every
    /// member's copy, straight past DSM's recycle bin, so a shared deletion had
    /// no way back at all for 29 days while the server still held the bytes.
    /// Who may undo whose deletion has the same answer as who may delete: any
    /// contributor may remove anyone's photograph from a shared library, so any
    /// contributor may put one back.
    ///
    /// This used to read `recycled_path` and stat the file, because the bytes
    /// sat in a bin DSM could empty from under us and a row was no proof the
    /// file was there. Retention moved the bytes back into the blob store,
    /// where nothing else reclaims them, so `purged_at` is now the whole
    /// answer — one column, no filesystem round trip per row.
    private func recentlyDeleted(
        spaceID: UUID, on sql: any SQLDatabase
    ) async throws -> CollectionSummary? {
        struct CountRow: Decodable { let count: Int }
        let row = try await sql.raw("""
            SELECT count(*) AS count
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NOT NULL
              AND sa.purged_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
            """).first(decoding: CountRow.self)

        guard let count = row?.count, count > 0 else { return nil }

        return CollectionSummary(
            kind: .recentlyDeleted,
            key: "all",
            title: "Recently Deleted",
            subtitle: nil,
            count: count,
            coverAssetIDs: []
        )
    }

    /// What has arrived lately, by upload time rather than capture time.
    ///
    /// Every other collection on this page is built from when a photograph was
    /// *taken*, which is the right axis for remembering and the wrong one for
    /// reassurance. Restore an old shoebox of scans and they land in 1974,
    /// correctly, and nowhere near anything that says they arrived safely.
    ///
    /// Thirty days, and only when something is in it — an empty "Recently
    /// Added" is a row that says the app is not being used.
    private func recentlyAdded(
        spaceID: UUID, on sql: any SQLDatabase
    ) async throws -> CollectionSummary? {
        struct Row: Decodable {
            let count: Int
            let coverAssetIDs: [UUID]?
        }
        let row = try await sql.raw("""
            SELECT count(*)::int AS count,
                   (array_agg(a.id ORDER BY sa.uploaded_at DESC))[1:\(bind: Self.coverDepth)::int]
                       AS "coverAssetIDs"
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              AND sa.uploaded_at >= now() - make_interval(days => \(bind: Self.recentlyAddedDays)::int)
            """).first(decoding: Row.self)

        guard let row, row.count > 0 else { return nil }
        return CollectionSummary(
            kind: .recentlyAdded,
            key: String(Self.recentlyAddedDays),
            title: "Recently Added",
            subtitle: "Last \(Self.recentlyAddedDays) days",
            count: row.count,
            coverAssetIDs: row.coverAssetIDs ?? []
        )
    }

    /// The photographs this person marked, in this space.
    ///
    /// The only collection on the page that is nobody's inference. Everything
    /// else is the library saying "you might want this"; a favorite is the
    /// person having already said so, which is why it belongs near the top and
    /// why it never needs a rule about when to show it — if it is empty there
    /// is nothing to show, and if it is not, they put it there on purpose.
    ///
    /// Keyed on the viewer as well as the space, so two people in one shared
    /// album each see their own.
    private func favorites(
        spaceID: UUID, userID: UUID, on sql: any SQLDatabase
    ) async throws -> CollectionSummary? {
        struct Row: Decodable {
            let count: Int
            let coverAssetIDs: [UUID]?
        }
        let row = try await sql.raw("""
            SELECT count(*)::int AS count,
                   (array_agg(a.id ORDER BY f.favorited_at DESC))[1:\(bind: Self.coverDepth)::int]
                       AS "coverAssetIDs"
            FROM space_asset_favorites f
            JOIN space_assets sa ON sa.id = f.space_asset_id
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND f.user_id = \(bind: userID)
              AND sa.deleted_at IS NULL
            """).first(decoding: Row.self)

        guard let row, row.count > 0 else { return nil }
        return CollectionSummary(
            kind: .favorites,
            key: "all",
            title: "Favorites",
            subtitle: nil,
            count: row.count,
            coverAssetIDs: row.coverAssetIDs ?? []
        )
    }

    static let recentlyAddedDays = 30

    // MARK: - Media types

    private struct TypeRow: Decodable {
        let count: Int
        let coverAssetIDs: [UUID]
    }

    /// The file-shaped collections, each behind its own count.
    ///
    /// Every one of these is a `WHERE` clause over columns that already exist —
    /// there is no detection here and nothing to get wrong. They are listed
    /// last and behind one heading because that is what they are worth: a way
    /// to find every video you have, not a way to remember a holiday.
    ///
    /// A type with nothing in it is absent rather than shown as zero, which is
    /// the same rule the rest of the page follows.
    private func mediaTypes(
        spaceID: UUID, userID: UUID, curation: CurationController.Context, on sql: any SQLDatabase
    ) async throws -> [CollectionSummary] {
        // (key, title, predicate)
        var kinds: [(String, String, SQLQueryString)] = [
            ("video", "Videos", "a.media_type = 'video'"),
            ("live", "Live Photos", "a.live_group_id IS NOT NULL"),
            ("burst", "Bursts", "a.burst_id IS NOT NULL"),
        ]
        // Everything the device told us about itself. Ordered by how much of a
        // library each usually accounts for, so the common ones lead.
        for subtype in [
            MediaSubtype.screenshot, .panorama, .portrait,
            .slomo, .timelapse, .screenRecording, .cinematic,
        ] {
            kinds.append((subtype.rawValue, subtype.title, Self.subtypeFilter(subtype)))
            if subtype == .screenshot, curation.isPersonal {
                kinds.append(("social", "Social Media", Self.socialFilter(userID: userID, enabled: curation.enabled)))
            }
        }
        kinds.append(("raw", "RAW", "a.is_raw"))

        var result: [CollectionSummary] = []
        for (key, title, predicate) in kinds {
            let row = try await sql.raw("""
                SELECT count(*)::int AS count,
                       -- ARRAY_AGG over nothing is NULL, not an empty array, and
                       -- a media type with no photographs is the normal case
                       -- rather than the exception — most libraries hold no RAW
                       -- and no panoramas at all. Decoding ran before the count
                       -- check could skip the row, so one absent type failed the
                       -- whole page with a 500.
                       COALESCE(
                           (ARRAY_AGG(a.id ORDER BY \(unsafeRaw: Self.coverOrder)))
                               [1:\(unsafeRaw: String(Self.coverDepth))],
                           ARRAY[]::uuid[]
                       ) AS "coverAssetIDs"
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                \(Self.observed(by: userID))
                WHERE sa.space_id = \(bind: spaceID)
                  AND sa.deleted_at IS NULL
                  AND \(predicate)
                """).first(decoding: TypeRow.self)
            guard let row, row.count >= 1 else { continue }
            result.append(CollectionSummary(
                kind: .mediaType,
                key: key,
                title: title,
                subtitle: nil,
                count: row.count,
                coverAssetIDs: row.coverAssetIDs
            ))
        }
        return result
    }

    /// What makes an asset one of these types.
    ///
    /// The device's own answer where there is one, and the old guess only for
    /// assets that have none — anything uploaded before subtypes existed, or
    /// imported from disk by the `import` CLI, which has no PhotoKit to ask.
    ///
    /// The `media_subtypes = '{}'` guard is what keeps the fallback from
    /// undoing the fix. Without it a photograph the device explicitly did *not*
    /// call a screenshot would still be caught by "PNG, no camera", and being
    /// precise about the new rows would have bought nothing.
    static func subtypeFilter(_ subtype: MediaSubtype) -> SQLQueryString {
        let tag = SQLQueryString(stringLiteral: "'\(subtype.rawValue)'")
        guard let guess = Self.legacyGuess(subtype) else {
            return "\(tag) = ANY(a.media_subtypes)"
        }
        return "(\(tag) = ANY(a.media_subtypes) OR (a.media_subtypes = '{}' AND \(guess)))"
    }

    /// How the server used to infer a subtype, kept only for rows recorded
    /// before the device started telling us. Nil where there was never a guess
    /// worth making — a screen recording is indistinguishable from any other
    /// video on disk, so claiming otherwise would invent data.
    private static func legacyGuess(_ subtype: MediaSubtype) -> SQLQueryString? {
        switch subtype {
        case .screenshot:
            return "a.camera_make IS NULL AND a.media_type = 'photo' AND a.mime = 'image/png'"
        case .panorama:
            return "a.width IS NOT NULL AND a.height > 0 AND a.width::float / a.height >= 2"
        case .screenRecording, .slomo, .timelapse, .portrait, .cinematic:
            return nil
        }
    }

    /// Both the card and the opened album use this. A screenshot is in when
    /// either the person's iPhone or the NAS found a post in it. A download
    /// still identifies itself when the person switches off analysis.
    static func socialFilter(userID: UUID, enabled: Bool) -> SQLQueryString {
        let reading: SQLQueryString = enabled ? """
            OR (\(subtypeFilter(.screenshot)) AND (EXISTS (
                SELECT 1 FROM media_observations r
                WHERE r.user_id = \(bind: userID) AND r.sha256 = a.sha256
                  AND r.social IS NOT NULL AND r.social_version IS NOT NULL
                  AND r.social = ANY(\(bind: SocialPlatform.allCases.map(\.rawValue)))
            ) OR EXISTS (
                SELECT 1 FROM nas_social r
                WHERE r.user_id = \(bind: userID) AND r.sha256 = a.sha256
                  AND r.platform IS NOT NULL
                  AND r.platform = ANY(\(bind: SocialPlatform.allCases.map(\.rawValue)))
            )))
            """ : ""
        return """
            \(unsafeRaw: TimelineController.visible)
            AND (a.saved_from IS NOT NULL \(reading))
            AND NOT EXISTS (
                SELECT 1 FROM social_exclusions e
                WHERE e.user_id = \(bind: userID) AND e.sha256 = a.sha256
            )
            """
    }

    /// The `WHERE` clause behind one media type, for opening it.
    static func mediaTypeFilter(
        _ key: String, userID: UUID, curation: CurationController.Context?
    ) -> SQLQueryString? {
        if key == "social" {
            guard let curation, curation.isPersonal else { return nil }
            return "AND \(socialFilter(userID: userID, enabled: curation.enabled))"
        }
        if let subtype = MediaSubtype(rawValue: key) {
            return "AND \(subtypeFilter(subtype))"
        }
        switch key {
        case "video": return "AND a.media_type = 'video'"
        case "live": return "AND a.live_group_id IS NOT NULL"
        case "burst": return "AND a.burst_id IS NOT NULL"
        case "raw": return "AND a.is_raw"
        default: return nil
        }
    }

    // MARK: - Recently deleted, opened

    /// Everything removed from this library and still recoverable, most
    /// recently removed first, each carrying the date it goes for good.
    ///
    /// Built from `TimelineController.itemColumns` like every other list of
    /// items. This one kept a hand-written column list, and it drifted the way
    /// that comment warns: no `thumbVersion`, so the app asked for version 0 of
    /// thumbnails it held cached as version 3 and could not reuse a single one.
    ///
    /// A Live Photo's video half is left out, as it is everywhere else: it is
    /// removed, restored and purged along with its still, never on its own.
    @Sendable
    func deletedItems(req: Request) async throws -> SearchResults {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)
        try await SpaceAccess.requireMembership(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )

        let rows = try await req.sql.raw("""
            SELECT \(unsafeRaw: TimelineController.itemColumns),
                   false AS "isFavorite",
                   -- The day this becomes unrecoverable, computed here so the
                   -- client never has to know the window to count down to it.
                   (sa.deleted_at + \(unsafeRaw: Retention.interval)) AT TIME ZONE 'UTC'
                       AS "purgeAt"
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NOT NULL
              AND sa.purged_at IS NULL
              AND \(unsafeRaw: TimelineController.visible)
            ORDER BY sa.deleted_at DESC, sa.id
            LIMIT 500
            """).all(decoding: TimelineController.ItemRow.self)

        let items = rows.map { $0.toItem() }
        return SearchResults(items: items, total: items.count, nextOffset: nil)
    }

    /// Puts photographs back.
    ///
    /// Clearing `deleted_at` is the whole of it. This used to move a file out of
    /// `#recycle` and undo the delete only if that move succeeded — necessary
    /// then, because deleting had moved the bytes somewhere restoring had to
    /// find them again. Nothing moves the bytes now: they never left the blob
    /// store, and the browse-tree reconciler puts the copy back in each member's
    /// home on its next sweep, exactly as it would for a new upload.
    ///
    /// Rows past their window are excluded. `purged_at` means the bytes are
    /// gone, so restoring one would return a photograph that could never load.
    ///
    /// One transaction for the batch and its announcements, like every other
    /// write that other devices have to hear about: it used to restore row by
    /// row with each announcement behind a `try?`, and one that failed left a
    /// photograph back in the library here and missing everywhere else.
    @Sendable
    func restore(req: Request) async throws -> MediaEditResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)
        let input = try req.content.decode(RestoreAssetsRequest.self)
        try await SpaceAccess.requireContributor(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )
        let chosen = Array(input.assetIDs.prefix(500))
        guard !chosen.isEmpty else { return MediaEditResponse(updated: 0) }

        let restored = try await req.withPinnedConnection { sql -> Int in
            try await sql.raw("BEGIN").run()
            do {
                struct Row: Decodable { let id: UUID }
                let rows = try await sql.raw("""
                    UPDATE space_assets
                    SET deleted_at = NULL, deleted_by = NULL
                    WHERE space_id = \(bind: spaceID)
                      AND asset_id = ANY(\(bind: chosen))
                      AND deleted_at IS NOT NULL
                      AND purged_at IS NULL
                    RETURNING id
                    """).all(decoding: Row.self)

                // A Live Photo's motion comes back with its still — it was
                // removed with it. See `AssetController.remove`.
                try await sql.raw("""
                    UPDATE space_assets pv
                    SET deleted_at = NULL, deleted_by = NULL
                    FROM assets still, assets video
                    WHERE still.id = ANY(\(bind: chosen))
                      AND still.live_group_id IS NOT NULL
                      AND video.live_group_id = still.live_group_id
                      AND video.media_type = 'video'
                      AND video.id <> still.id
                      AND pv.asset_id = video.id
                      AND pv.space_id = \(bind: spaceID)
                      AND pv.deleted_at IS NOT NULL
                      AND pv.purged_at IS NULL
                    """).run()

                // And whatever was stacked under it, removed with it too.
                try await sql.raw("""
                    UPDATE space_assets pm
                    SET deleted_at = NULL, deleted_by = NULL
                    FROM assets member
                    WHERE member.stacked_under = ANY(\(bind: chosen))
                      AND pm.asset_id = member.id
                      AND pm.space_id = \(bind: spaceID)
                      AND pm.deleted_at IS NOT NULL
                      AND pm.purged_at IS NULL
                    """).run()

                for row in rows {
                    _ = try await ChangeLog.append(
                        spaceID: spaceID, entity: "space_asset", entityID: row.id,
                        op: "insert", on: sql
                    )
                }
                try await sql.raw("COMMIT").run()
                return rows.count
            } catch {
                try? await sql.raw("ROLLBACK").run()
                throw error
            }
        }
        return MediaEditResponse(updated: restored)
    }

    /// Deletes chosen removals now, ahead of the sweep — "Delete Permanently".
    ///
    /// Only rows that are already removed and not yet purged, and only what the
    /// caller could have removed in the first place: see
    /// `SpacePermissions.mayRemove`. Anyone who could put a photo back used to
    /// be able to finish deleting it instead, so a photo the album's owner had
    /// removed could be gone for good at somebody else's hand, with 29 days
    /// left to change their mind. Putting one back is still anyone's who can
    /// add, since it loses nothing. What the caller may not delete is left
    /// where it is, and a request for nothing else is refused, saying why.
    ///
    /// Each teardown runs through the very code the retention sweeper uses,
    /// so a photo deleted by hand and one that ran out its 29 days leave the
    /// disk in exactly the same state. Irreversible past this point; the client
    /// confirms before calling.
    @Sendable
    func purge(req: Request) async throws -> MediaEditResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)
        let input = try req.content.decode(PurgeAssetsRequest.self)
        let role = try await SpaceAccess.requireMembership(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )
        guard role != .viewer else {
            throw Abort(.forbidden, reason: "You have view-only access to this space.")
        }

        struct Row: Decodable {
            let id: UUID
            let sha256: String
            let blobExt: String
            let requested: Bool
        }

        let asked = Array(input.assetIDs.prefix(500))
        guard !asked.isEmpty else { return MediaEditResponse(updated: 0) }

        struct Removed: Decodable {
            let assetID: UUID
            let kind: String
            let addedBy: UUID?
        }
        let removed = try await req.sql.raw("""
            SELECT sa.asset_id AS "assetID", s.kind,
                   COALESCE(sa.credited_to_user_id, sa.uploaded_by_user_id) AS "addedBy"
            FROM space_assets sa
            JOIN spaces s ON s.id = sa.space_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.asset_id = ANY(\(bind: asked))
              AND sa.deleted_at IS NOT NULL
              AND sa.purged_at IS NULL
            """).all(decoding: Removed.self)
        let chosen = removed.filter {
            SpacePermissions.mayRemove(
                kind: SpaceKind(rawValue: $0.kind) ?? .shared, role: role,
                addedBy: $0.addedBy, user: device.userID
            )
        }.map(\.assetID)
        guard !chosen.isEmpty else {
            guard removed.isEmpty else {
                throw Abort(.forbidden, reason: SpacePermissions.purgeRefusal)
            }
            return MediaEditResponse(updated: 0)
        }

        // The chosen removals, and the video half of any Live Photo among them —
        // it was removed with its still and goes for good with it too — and
        // whatever was stacked under one.
        let rows = try await req.sql.raw("""
            SELECT sa.id, a.sha256, a.blob_ext AS "blobExt",
                   (a.id = ANY(\(bind: chosen))) AS requested
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NOT NULL
              AND sa.purged_at IS NULL
              AND (a.id = ANY(\(bind: chosen))
                   OR a.stacked_under = ANY(\(bind: chosen))
                   OR (a.media_type = 'video' AND a.live_group_id IN (
                       SELECT still.live_group_id FROM assets still
                       WHERE still.id = ANY(\(bind: chosen))
                         AND still.live_group_id IS NOT NULL)))
            """).all(decoding: Row.self)

        for row in rows {
            await RetentionWorker.purge(
                placementID: row.id, sha256: row.sha256, blobExt: row.blobExt,
                on: req.sql, blobStore: req.blobStore, logger: req.logger
            )
        }
        return MediaEditResponse(updated: rows.filter(\.requested).count)
    }

    // MARK: - Contents

    /// The best few photos of a collection, in the order they were taken, with
    /// `total` saying how many it holds in all. Nil when the person's devices
    /// haven't analyzed enough of it to choose, and then the caller sends
    /// everything as before.
    ///
    /// "Best" means what a person would keep:
    /// - never a screenshot or a document, and only the chosen frame of a
    ///   burst;
    /// - one photo per two minutes at most, so ten near-identical shots of the
    ///   cake don't crowd out the rest of the party;
    /// - the highest aesthetic scores among what's left, shown in time order
    ///   so the highlights still tell the day in sequence.
    private func highlights(
        of filter: SQLQueryString, count: Int,
        spaceID: UUID, userID: UUID, on sql: any SQLDatabase
    ) async throws -> SearchResults? {
        let local = TimelineController.localTime

        struct Coverage: Decodable { let total: Int; let analyzed: Int }
        guard let coverage = try await sql.raw("""
            SELECT count(*)::int AS total, count(o.sha256)::int AS analyzed
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            \(Self.observed(by: userID))
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              \(filter)
            """).first(decoding: Coverage.self),
              coverage.total > count,
              coverage.analyzed * 2 >= coverage.total
        else { return nil }

        let rows = try await sql.raw("""
            WITH candidates AS (
                SELECT \(unsafeRaw: TimelineController.itemColumns),
                       EXISTS (
                           SELECT 1 FROM space_asset_favorites f
                           WHERE f.space_asset_id = sa.id AND f.user_id = \(bind: userID)
                       ) AS "isFavorite",
                       \(unsafeRaw: local) AS taken,
                       COALESCE(o.aesthetic, -1) AS quality,
                       row_number() OVER (
                           PARTITION BY floor(extract(epoch FROM \(unsafeRaw: local)) / 120)
                           ORDER BY COALESCE(o.aesthetic, -1) DESC, sa.id
                       ) AS rank_in_moment
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                \(Self.observed(by: userID))
                WHERE sa.space_id = \(bind: spaceID)
                  AND sa.deleted_at IS NULL
                  AND NOT COALESCE(o.is_utility OR 'utility' = ANY(o.tags), false)
                  AND (a.burst_id IS NULL OR a.burst_pick)
                  \(filter)
            ),
            best AS (
                SELECT * FROM candidates
                WHERE rank_in_moment = 1
                ORDER BY quality DESC, taken
                LIMIT \(bind: count)
            )
            SELECT * FROM best ORDER BY taken ASC
            """).all(decoding: TimelineController.ItemRow.self)

        return SearchResults(items: rows.map { $0.toItem() }, total: coverage.total, nextOffset: nil)
    }

    /// The photos in one collection, decoded from the key the summary carried.
    ///
    /// With `highlights=N`, the best N instead, where the person's devices have
    /// analyzed enough of it to tell. See `highlights(of:)`.
    @Sendable
    func items(req: Request) async throws -> SearchResults {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)
        guard let rawKind = req.query[String.self, at: "kind"],
              let kind = CollectionKind(rawValue: rawKind),
              let key = req.query[String.self, at: "key"]
        else {
            throw Abort(.badRequest, reason: "Missing collection kind or key.")
        }

        try await SpaceAccess.requireMembership(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )
        // The family's photos, for an app that asks for them: a trip or an
        // occasion takes in the photos from the person's other libraries
        // that the page counted in it. See `FamilyAlbums`. An older app acts
        // on the library it opened, so it gets that library's alone.
        let family = req.query[String.self, at: "family"] == "1"
            && [.trip, .day, .anniversary].contains(kind)

        // An event's album is the event, not the whole of its day. See
        // `EventScope`.
        let scope = kind == .day
            ? try await eventScope(
                forDays: Self.days(inKey: key), isSeason: SportSeason.isSeason(key), spaceID: spaceID,
                userID: device.userID, family: family, logger: req.logger, on: req.sql
            )
            : EventScope()
        let filter: SQLQueryString
        switch kind {
        case .onThisDay:
            guard let year = Int(key) else {
                throw Abort(.badRequest, reason: "On This Day needs a year.")
            }
            // The month and day come from the request rather than the key, for
            // the same reason the page does: it is the phone's today.
            let today = req.query[String.self, at: "date"].flatMap(Self.parseDate) ?? Date()
            let parts = Self.utc.dateComponents([.month, .day], from: today)
            filter = """
                AND EXTRACT(YEAR  FROM \(unsafeRaw: TimelineController.localTime)) = \(bind: year)
                AND EXTRACT(MONTH FROM \(unsafeRaw: TimelineController.localTime)) = \(bind: parts.month ?? 1)
                AND EXTRACT(DAY   FROM \(unsafeRaw: TimelineController.localTime)) = \(bind: parts.day ?? 1)
                """
        case .day where SportSeason.isSeason(key):
            // A season's games, and none of the weeks between them.
            filter = """
                AND to_char(\(unsafeRaw: TimelineController.localTime), 'YYYY-MM-DD')
                    = ANY(\(bind: Self.days(inKey: key))::text[])
                \(scope.filter)
                """
        case .day, .trip:
            // Both carry a run key: a single date, or "first..last". Matching on
            // the range rather than the enumerated days keeps the query one
            // comparison wide however long the trip was.
            let ends = key.components(separatedBy: "..")
            let from = ends.first ?? key
            let to = ends.last ?? key
            filter = """
                AND to_char(\(unsafeRaw: TimelineController.localTime), 'YYYY-MM-DD')
                    BETWEEN \(bind: from) AND \(bind: to)
                \(scope.filter)
                """
        case .anniversary, .season:
            // Both are date ranges, like a trip.
            let ends = key.components(separatedBy: "..")
            filter = """
                AND to_char(\(unsafeRaw: TimelineController.localTime), 'YYYY-MM-DD')
                    BETWEEN \(bind: ends.first ?? key) AND \(bind: ends.last ?? key)
                """
        case .revisit:
            // Keyed by place rather than by date — the whole point of it is
            // everything from somewhere, whenever that was.
            filter = "AND \(unsafeRaw: TimelineController.placeName) = \(bind: key)"
        case .mediaType:
            let context = key == "social"
                ? try await CurationController.context(userID: device.userID, spaceID: spaceID, on: req.sql)
                : nil
            guard let predicate = Self.mediaTypeFilter(key, userID: device.userID, curation: context) else {
                throw Abort(.badRequest, reason: "No such media type.")
            }
            filter = predicate
        case .favorites:
            filter = """
                AND EXISTS (
                    SELECT 1 FROM space_asset_favorites f
                    WHERE f.space_asset_id = sa.id
                      AND f.user_id = \(bind: device.userID)
                )
                """
        case .recentlyAdded:
            // Days, from the key. The only collection keyed by a window rather
            // than by a date or a place, because it is the only one that means
            // "lately" rather than "then".
            let days = Int(key) ?? Self.recentlyAddedDays
            filter = """
                AND sa.uploaded_at >= now() - make_interval(days => \(bind: days)::int)
                """
        case .recentlyDeleted:
            throw Abort(.badRequest, reason: "Recently Deleted has its own endpoint.")
        case .together:
            // The photos two people are both in. The page no longer offers
            // these, but an app drawing a page it saved before may still
            // open one. Ids of anyone else's people simply find nothing.
            let ids = key.split(separator: ",").compactMap { UUID(uuidString: String($0)) }
            guard ids.count == 2 else {
                throw Abort(.badRequest, reason: "Together needs two people.")
            }
            filter = """
                AND EXISTS (
                    SELECT 1 FROM person_faces pf
                    JOIN people p ON p.id = pf.person_id
                    WHERE pf.person_id = \(bind: ids[0]) AND p.user_id = \(bind: device.userID)
                      AND pf.user_id = \(bind: device.userID) AND pf.sha256 = a.sha256
                      AND pf.state IN ('auto', 'confirmed')
                )
                AND EXISTS (
                    SELECT 1 FROM person_faces pf
                    JOIN people p ON p.id = pf.person_id
                    WHERE pf.person_id = \(bind: ids[1]) AND p.user_id = \(bind: device.userID)
                      AND pf.user_id = \(bind: device.userID) AND pf.sha256 = a.sha256
                      AND pf.state IN ('auto', 'confirmed')
                )
                """
        case .person:
            // Someone the NAS found in the caller's own library. Another
            // person's id simply finds nothing.
            guard let personID = UUID(uuidString: key) else {
                throw Abort(.badRequest, reason: "A person needs an id.")
            }
            filter = """
                AND EXISTS (
                    SELECT 1 FROM person_faces pf
                    JOIN people p ON p.id = pf.person_id
                    WHERE pf.person_id = \(bind: personID) AND p.user_id = \(bind: device.userID)
                      AND pf.user_id = \(bind: device.userID) AND pf.sha256 = a.sha256
                      AND pf.state IN ('auto', 'confirmed')
                )
                """
        }

        let fromFamily = family
            ? try await familyItems(
                kind: kind, key: key, spaceID: spaceID, viewer: device.userID, scope: scope, on: req.sql
            )
            : FamilyTaken()
        let taken = fromFamily.more
        // A shared library's trip on your page is its photos taken away from
        // home in one place, not all it holds from those days, and its
        // highlights are chosen from those. See `familyTrips`.
        let opened = fromFamily.own.map { own -> SQLQueryString in
            "AND sa.id = ANY(\(bind: own)::uuid[])"
        } ?? filter
        let people = kind == .person || kind == .together
        let social = kind == .mediaType && key == "social"
        let byPage = people || social

        if !social, let wanted = req.query[Int.self, at: "highlights"],
           let best = try await highlights(
               of: opened, count: min(max(wanted, 10), 100),
               spaceID: spaceID, userID: device.userID, on: req.sql
           ) {
            // Chosen from the album's own library, as they always were, out
            // of everything it holds of the album.
            return taken.isEmpty
                ? best
                : SearchResults(items: best.items, total: best.total + taken.count, nextOffset: best.nextOffset)
        }

        // A person or Social Media can have thousands of photos. Both
        // come newest first, a page at a time, with
        // `nextOffset` saying there's more. Every other kind is one answer in
        // the order things happened, as it always was.
        let offset = byPage ? max(0, req.query[Int.self, at: "offset"] ?? 0) : 0

        // A person's photos in every library the person is in, for an app
        // that asks (`family=1`) from their own page, as People counts them:
        // the kids in the photos their grandparents took. See
        // `PeopleController.Viewer`.
        if people, req.query[String.self, at: "family"] == "1" {
            let mine = try await FamilyAlbums.libraries(of: device.userID, on: req.sql)
            if mine.personal == spaceID, mine.all.count > 1 {
                return try await Self.personItems(
                    matching: filter, in: mine.all, offset: offset, viewer: device.userID, on: req.sql
                )
            }
        }
        let rows = try await req.sql.raw("""
            SELECT \(unsafeRaw: TimelineController.itemColumns),
                   EXISTS (
                       SELECT 1 FROM space_asset_favorites f
                       WHERE f.space_asset_id = sa.id AND f.user_id = \(bind: device.userID)
                   ) AS "isFavorite"
            FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.deleted_at IS NULL
              \(opened)
            ORDER BY \(unsafeRaw: TimelineController.localTime) \(unsafeRaw: byPage ? "DESC" : "ASC"), sa.id
            LIMIT \(bind: byPage ? Self.personPage + 1 : SportSeason.isSeason(key) ? 2000 : 500) OFFSET \(bind: offset)
            """).all(decoding: TimelineController.ItemRow.self)

        if byPage {
            // Counted whole, so a page can say how many there are in all.
            struct Count: Decodable { let n: Int }
            let total = try await req.sql.raw("""
                SELECT count(*)::int AS n
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                WHERE sa.space_id = \(bind: spaceID)
                  AND sa.deleted_at IS NULL
                  \(opened)
                """).first(decoding: Count.self)?.n ?? 0
            let more = rows.count > Self.personPage
            let items = rows.prefix(Self.personPage).map { $0.toItem() }
            return SearchResults(
                items: items, total: total,
                nextOffset: more ? offset + items.count : nil
            )
        }
        let items = Self.merged(rows.map { $0.toItem() }, taken)
        return SearchResults(items: items, total: items.count, nextOffset: nil)
    }

    /// How many of someone's photos one answer carries. Smaller in the smoke
    /// tests, so a few photos make more than a page.
    static let personPage = Environment.get("FRAMESTATION_PERSON_PAGE").flatMap(Int.init) ?? 300

    /// Someone's photos across `libraries`, the owner's own first, for
    /// `items` with `family=1`: newest first and a page at a time, as their
    /// photos in the owner's own library come. Each file once, however many
    /// of the libraries hold it, by its copy in the first that does: the
    /// owner's own where it's there. Each item carries that copy's library,
    /// which the app opens it in.
    ///
    /// One query in one order, the file picked before the page is cut, so a
    /// page boundary never repeats or skips a photo, and `total` counts the
    /// same files. Only the page's rows are read whole: the item columns ask
    /// for a Live Photo's video row by row, and the total comes from the same
    /// pass that picked the files, so the family's page costs about what the
    /// plain page's two queries do.
    static func personItems(
        matching filter: SQLQueryString, in libraries: [UUID], offset: Int, viewer: UUID,
        on sql: any SQLDatabase
    ) async throws -> SearchResults {
        let rows = try await sql.raw("""
            WITH copies AS (
                SELECT DISTINCT ON (a.sha256) sa.id, sa.asset_id,
                       \(unsafeRaw: TimelineController.localTime) AS taken
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                WHERE sa.space_id = ANY(\(bind: libraries)::uuid[])
                  AND sa.deleted_at IS NULL
                  \(filter)
                ORDER BY a.sha256, array_position(\(bind: libraries)::uuid[], sa.space_id), sa.id
            ), page AS (
                SELECT id, asset_id, taken, count(*) OVER ()::int AS total
                FROM copies
                ORDER BY taken DESC, id
                LIMIT \(bind: personPage + 1) OFFSET \(bind: offset)
            )
            SELECT \(unsafeRaw: TimelineController.itemColumns),
                   EXISTS (
                       SELECT 1 FROM space_asset_favorites f
                       WHERE f.space_asset_id = sa.id AND f.user_id = \(bind: viewer)
                   ) AS "isFavorite",
                   p.total
            FROM page p
            JOIN space_assets sa ON sa.id = p.id
            JOIN assets a ON a.id = p.asset_id
            ORDER BY p.taken DESC, p.id
            """).all()
        let total: Int
        if let first = rows.first {
            total = try first.decode(column: "total", as: Int.self)
        } else if offset == 0 {
            total = 0
        } else {
            // Past the last page: no row to carry the count, so it's counted
            // on its own.
            struct Count: Decodable { let n: Int }
            total = try await sql.raw("""
                SELECT count(DISTINCT a.sha256)::int AS n
                FROM space_assets sa
                JOIN assets a ON a.id = sa.asset_id
                WHERE sa.space_id = ANY(\(bind: libraries)::uuid[])
                  AND sa.deleted_at IS NULL
                  \(filter)
                """).first(decoding: Count.self)?.n ?? 0
        }
        let more = rows.count > personPage
        let items = try rows.prefix(personPage).map {
            try $0.decode(model: TimelineController.ItemRow.self).toItem()
        }
        return SearchResults(items: items, total: total, nextOffset: more ? offset + items.count : nil)
    }

    // MARK: - Choosing a cover

    /// Orders a collection's photos so the first one is worth putting on a card.
    ///
    /// Random picks badly more often than it seems: a library is full of blurry
    /// frames, pocket shots and photographs of parking signs taken to remember
    /// where the car was, and any of them can end up representing a holiday.
    /// None of that needs a model to avoid — only an order of preference over
    /// columns that already exist.
    ///
    /// A photo the NAS has not rendered yet comes last, whatever else it has
    /// going for it. A cover is the one image on a card, and choosing one that
    /// cannot be drawn produces a gray rectangle where a photograph should be —
    /// while a perfectly good alternative sits in the same collection.
    ///
    /// Where the person's own devices have looked at the photos, what they saw
    /// comes next. A screenshot or a document never fronts a card, and a photo
    /// Vision rated good-looking goes ahead of one it didn't. Among photos
    /// equally good by all of that, `coverSeed` decides, and it never changes,
    /// so an album keeps its cover. Expects the caller's observations joined as
    /// `o`; see `observed(by:)`. Where there are none, the order is what it
    /// always was.
    static var coverOrder: String {
        """
        (a.derived_at IS NOT NULL) DESC,
        COALESCE(o.is_utility OR 'utility' = ANY(o.tags), false) ASC,
        (COALESCE(o.aesthetic, 0) > \(goodLooking)) DESC,
        (a.camera_make IS NOT NULL) DESC,
        (a.burst_id IS NULL OR a.burst_pick) DESC,
        (a.media_type = 'photo') DESC,
        md5(a.id::text || '\(coverSeed)')
        """
    }

    /// What settles which of a collection's best photos is its cover. A fixed
    /// string, not the date.
    ///
    /// It was the date: covers held still all day and were different the next.
    /// He didn't like it (2026-11-24). A cover is how you recognize an album,
    /// and one that changed every morning, and changed only as you arrived,
    /// because that's when the app asked, made the whole page look unsettled.
    /// So it stopped on the day it last turned, and the covers stay the ones
    /// that day showed: anyone who looked that day saw them last, so there's
    /// no switch to notice. From then on an album's cover moves only when
    /// what's in the album does: its photo deleted, or a better one added.
    ///
    /// The top row still changes daily. It deals from the date. See
    /// `DailyDeal`.
    static let coverSeed = "2026-11-24"

    /// The same day as a position, for the covers that are picked by position
    /// rather than by `coverOrder`: which year leads an Over the Years card.
    /// Turned by the date, those changed daily too.
    static let coverTurn = stampFormatter("yyyy-MM-dd").date(from: coverSeed)
        .flatMap { utc.ordinality(of: .day, in: .year, for: $0) } ?? 0

    /// How many photographs to send for a card.
    ///
    /// Five is what the hero cycles through. Sending them costs nothing — they
    /// are ids in a response that was being built anyway — and only the hero
    /// actually fetches beyond the first.
    static let coverDepth = 5

    /// Vision's aesthetic score, from -1 to 1, above which a photo counts as
    /// good-looking enough to prefer for a cover. A starting point, to tune
    /// against real libraries.
    static let goodLooking = 0.1

    /// The caller's own observations, joined as `o`, for anything that reads
    /// quality off them. At most one row per photo, since observations are
    /// keyed by (person, file), so it never changes a count.
    static func observed(by userID: UUID) -> SQLQueryString {
        "LEFT JOIN media_observations o ON o.user_id = \(bind: userID) AND o.sha256 = a.sha256"
    }

    /// All eligible photos with a sign, keyed by tradition and then by the
    /// original lead that identifies each year in the fixed turn.
    typealias TraditionSigns = [String: [UUID: [SignPhoto]]]

    struct SignPhoto {
        let id: UUID
        let priority: Int
        let clear: Bool
        /// Shows the event's moment. See `CurationVocabulary.moments`.
        let moment: Bool
        let confidence: Float
        let seed: String
    }

    static func signPhotos(
        _ traditions: [Tradition], patterns: [YearlyPatterns.Pattern], events: [String: CurationVocabulary.Event],
        spaceID: UUID, userID: UUID, nas: Bool, scope: EventScope, on sql: any SQLDatabase
    ) async throws -> TraditionSigns {
        let byID = Dictionary(patterns.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // One request per day and sign. Use the actual year keys, including
        // both halves of a holiday that crosses midnight or the new year.
        struct Request {
            let tradition: String
            let lead: UUID
            let day: String
            let tag: String
            let priority: Int
        }
        var requests: [Request] = []
        for tradition in traditions {
            guard let pattern = byID[tradition.id] else { continue }
            let birthday = tradition.years.contains { year in
                days(inKey: year.key).contains { events[$0]?.tag == "birthday" }
            }
            let tags = CurationVocabulary.coverSigns(for: pattern, birthdayEvent: birthday)
            guard !tags.isEmpty else { continue }
            for year in tradition.years {
                guard let lead = year.coverAssetIDs.first else { continue }
                for day in days(inKey: year.key) {
                    for (index, tag) in tags.enumerated() {
                        requests.append(Request(tradition: tradition.id, lead: lead, day: day,
                                                tag: tag, priority: tags.count - index))
                    }
                }
            }
        }
        guard !requests.isEmpty else { return [:] }
        struct Row: Decodable {
            let ordinal: Int
            let id: UUID
            let both: Bool
            let moment: Bool
            let labels: String
            let seed: String
        }
        // Postgres underestimated unnest and joined whole tables before checking
        // dates. OFFSET 0 keeps the indexed scan per distinct day without a cap.
        // 255 requests went from 3.9 s to about 0.03 s warm (December 26, 2026).
        let days = requests.map(\.day)
        let rows = try await sql.raw("""
            SELECT r.ordinal, a.id, md5(a.id::text || \(bind: coverSeed)) AS seed,
                   COALESCE(r.tag = ANY(o.tags) AND r.tag = ANY(n.tags), false) AS "both",
                   COALESCE((r.tag || '_moment') = ANY(o.tags), false)
                       OR COALESCE((r.tag || '_moment') = ANY(n.tags), false) AS moment,
                   (COALESCE(o.labels, '[]'::jsonb) || COALESCE(n.labels, '[]'::jsonb))::text AS labels
            FROM (SELECT DISTINCT d FROM unnest(\(bind: days)::text[]) d) q
            CROSS JOIN LATERAL (
                SELECT a.id, a.sha256 FROM assets a
                WHERE a.local_captured_at >= q.d::date AND a.local_captured_at < q.d::date + 1
                  AND a.media_type = 'photo' AND a.derived_at IS NOT NULL
                  AND \(unsafeRaw: TimelineController.visible) AND (a.burst_id IS NULL OR a.burst_pick)
                OFFSET 0
            ) a
            JOIN LATERAL (
                SELECT id FROM space_assets
                WHERE asset_id = a.id AND space_id = \(bind: spaceID) AND deleted_at IS NULL
                LIMIT 1
            ) sa ON true
            LEFT JOIN LATERAL (
                SELECT is_utility, tags, labels FROM media_observations
                WHERE user_id = \(bind: userID) AND sha256 = a.sha256
                LIMIT 1
            ) o ON true
            LEFT JOIN LATERAL (
                SELECT is_utility, tags, labels FROM nas_observations
                WHERE \(bind: nas) AND user_id = \(bind: userID) AND sha256 = a.sha256
                LIMIT 1
            ) n ON true
            JOIN unnest(\(bind: days)::text[], \(bind: requests.map(\.tag))::text[])
                 WITH ORDINALITY AS r(day, tag, ordinal)
              ON r.day = q.d AND (r.tag = ANY(o.tags) OR r.tag = ANY(n.tags))
            WHERE NOT COALESCE(o.is_utility OR 'utility' = ANY(o.tags), false)
              AND NOT COALESCE(n.is_utility OR 'utility' = ANY(n.tags), false)
              \(scope.filter)
            """).all(decoding: Row.self)
        let decoder = JSONDecoder()
        var result: TraditionSigns = [:]
        for row in rows {
            let request = requests[row.ordinal - 1]
            let rule = CurationVocabulary.rules.first { $0.tag == request.tag }
            let labels = try decoder.decode([ObservedLabel].self, from: Data(row.labels.utf8))
            // Prefer confidence in the sign itself. Use supporting labels
            // when they are all we have. A gathering may have neither.
            let strong = labels.filter { rule?.strong[$0.id] != nil }.map(\.confidence).max()
            let supporting = labels.filter { rule?.supporting[$0.id] != nil }.map(\.confidence).max() ?? 0
            let photo = SignPhoto(id: row.id, priority: request.priority, clear: row.both || (strong ?? 0) >= 0.5,
                                  moment: row.moment, confidence: strong ?? supporting, seed: row.seed)
            result[request.tradition, default: [:]][request.lead, default: []].append(photo)
        }
        return result
    }

    /// The main Over the Years cards keep one cover per year, up to
    /// `coverDepth`. A sign anywhere in a year's photos takes precedence
    /// over the usual short list. Without one, use the same few offers
    /// from each day and the year's own card, in their original order.
    /// Between years equal in sign, clarity and people, `coverTurn` wins.
    static func coverFirst(
        _ traditions: [Tradition], signs: TraditionSigns, dayCovers: [String: [UUID]], userID: UUID, faces: Bool,
        on sql: any SQLDatabase
    ) async throws -> [Tradition] {
        let offered = traditions.map { offeredCovers($0, dayCovers: dayCovers) }
        var candidates = Set<UUID>()
        for byLead in offered { for covers in byLead.values { candidates.formUnion(covers) } }
        for tradition in traditions { candidates.formUnion(tradition.coverAssetIDs) }
        for years in signs.values {
            for photos in years.values { candidates.formUnion(photos.map(\.id)) }
        }
        let grades = try await coverGrades(of: candidates, userID: userID, faces: faces, on: sql)
        return zip(traditions, offered).map {
            coverFirst($0, offered: $1, signs: signs[$0.id] ?? [:], grades: grades)
        }
    }

    /// Each year's covers to choose from, found by the one that stands for
    /// the year in the turn: its card's own, then the rest of its days'.
    static func offeredCovers(_ tradition: Tradition, dayCovers: [String: [UUID]]) -> [UUID: [UUID]] {
        var offeredBy: [UUID: [UUID]] = [:]
        for year in tradition.years {
            guard let lead = year.coverAssetIDs.first else { continue }
            var covers = year.coverAssetIDs
            for day in days(inKey: year.key) {
                for id in dayCovers[day] ?? [] where !covers.contains(id) { covers.append(id) }
            }
            offeredBy[lead] = covers
        }
        return offeredBy
    }

    /// Compare confidence and face size only within the same year.
    static func coverFirst(
        _ tradition: Tradition, offered offeredBy: [UUID: [UUID]], signs: [UUID: [SignPhoto]],
        grades: [UUID: CoverGrade]
    ) -> Tradition {
        let grade = { (id: UUID) in grades[id] ?? .missing }
        func better(_ a: SignPhoto, _ b: SignPhoto) -> Bool {
            if a.priority != b.priority { return a.priority > b.priority }
            if a.clear != b.clear { return a.clear }
            let left = grade(a.id), right = grade(b.id)
            // Somebody at the moment itself, over a good photo of the cake.
            let atLeft = a.moment && left.level >= 3, atRight = b.moment && right.level >= 3
            if atLeft != atRight { return atLeft }
            if left.level != right.level { return left.level > right.level }
            if a.confidence != b.confidence { return a.confidence > b.confidence }
            if left.face != right.face { return left.face > right.face }
            return (a.seed, a.id.uuidString) < (b.seed, b.id.uuidString)
        }
        struct Pick {
            let cover: UUID
            let priority: Int
            let clear: Bool
            let level: Int
            let turn: Int
        }
        let picks = tradition.coverAssetIDs.enumerated().map { turn, lead -> Pick in
            if let photo = signs[lead]?.min(by: better) {
                return Pick(cover: photo.id, priority: photo.priority, clear: photo.clear,
                            level: grade(photo.id).level, turn: turn)
            }
            let offered = offeredBy[lead] ?? [lead]
            let best = offered.map(grade).max() ?? .missing
            let cover = offered.first { grade($0) == best } ?? lead
            return Pick(cover: cover, priority: 0, clear: false, level: best.level, turn: turn)
        }
        let covers = picks.sorted { a, b in
            if a.priority != b.priority { return a.priority > b.priority }
            if a.clear != b.clear { return a.clear }
            if a.level != b.level { return a.level > b.level }
            return a.turn < b.turn
        }.prefix(coverDepth).map(\.cover)
        return Tradition(
            id: tradition.id, title: tradition.title, subtitle: tradition.subtitle,
            count: tradition.count, coverAssetIDs: Array(covers),
            years: tradition.years, next: tradition.next, naming: tradition.naming
        )
    }

    /// How good a cover a photo would make.
    ///
    /// `level` says who's in it: 4 someone the owner named in People, 3
    /// anyone's face, 2 a photo the phone rated good-looking, 1 any photo
    /// that's drawn and isn't a screenshot or a document, 0 a video or
    /// anything else, -1 a photo that wasn't found. `face` is the biggest
    /// face at that level, in pixels of the analyzer's 1,280-pixel render,
    /// and breaks ties after sign confidence within a year.
    struct CoverGrade: Comparable, Sendable {
        let level: Int
        let face: Int

        static let missing = CoverGrade(level: -1, face: 0)

        static func < (a: CoverGrade, b: CoverGrade) -> Bool {
            a.level != b.level ? a.level < b.level : a.face < b.face
        }
    }

    /// The smallest face a cover counts, in the analyzer's 1,280-pixel render:
    /// big enough for People to start someone from (`PeopleClusterer`). The
    /// concert's crowd was 16 to 33.
    static let coverFacePixels = PeopleClusterer.seedPixels

    /// Each photo's `CoverGrade`. Faces only where `faces`: the NAS's, where
    /// People is on.
    ///
    /// A face counts where it's sure (`PeopleClusterer.minScore`), at least
    /// `coverFacePixels`, and its center is inside the square a card cuts
    /// from the middle of the photo: someone at the top of a tall photo is
    /// off the card, and a cover chosen for them shows their shoulders.
    /// Named means a face People gave to someone the owner named, and didn't
    /// hide.
    ///
    /// Each photo looked up by its own keys, and each table reached through
    /// a `LIMIT 1` or a key, so Postgres can't decide to read a whole table
    /// instead. As a join it did, all 70,000 rows of each, because a library
    /// has one person's observations and faces. About 6.5 ms for 800 photos,
    /// on a Mac with a library that size and People's names (2026-12-01).
    static func coverGrades(
        of assetIDs: Set<UUID>, userID: UUID, faces: Bool, on sql: any SQLDatabase
    ) async throws -> [UUID: CoverGrade] {
        guard !assetIDs.isEmpty else { return [:] }
        struct Row: Decodable {
            let id: UUID
            let level: Int
            let face: Int
        }
        let rows = try await sql.raw("""
            SELECT a.id,
                   (CASE
                        WHEN a.derived_at IS NULL OR a.media_type <> 'photo'
                             OR COALESCE(o.is_utility OR 'utility' = ANY(o.tags), false) THEN 0
                        WHEN seen.named IS NOT NULL THEN 4
                        WHEN seen.anyone IS NOT NULL THEN 3
                        WHEN COALESCE(o.aesthetic, 0) > \(unsafeRaw: String(goodLooking)) THEN 2
                        ELSE 1
                    END)::int AS level,
                   (CASE
                        WHEN a.derived_at IS NULL OR a.media_type <> 'photo'
                             OR COALESCE(o.is_utility OR 'utility' = ANY(o.tags), false) THEN 0
                        ELSE COALESCE(seen.named, seen.anyone, 0)
                    END)::int AS face
            FROM unnest(\(bind: Array(assetIDs))::uuid[]) AS c(id)
            JOIN LATERAL (
                SELECT id, sha256, derived_at, media_type,
                       -- How far in from each edge the card's square starts,
                       -- as a fraction of the photo.
                       greatest(0, (1 - COALESCE(NULLIF(height, 0), 1)::float8
                                      / COALESCE(NULLIF(width, 0), 1)) / 2) AS mx,
                       greatest(0, (1 - COALESCE(NULLIF(width, 0), 1)::float8
                                      / COALESCE(NULLIF(height, 0), 1)) / 2) AS my
                FROM assets WHERE assets.id = c.id LIMIT 1
            ) a ON true
            LEFT JOIN LATERAL (
                SELECT m.is_utility, m.tags, m.aesthetic FROM media_observations m
                WHERE m.user_id = \(bind: userID) AND m.sha256 = a.sha256 LIMIT 1
            ) o ON true
            LEFT JOIN LATERAL (
                SELECT max(f.size_px) FILTER (WHERE EXISTS (
                           SELECT 1 FROM person_faces pf
                           JOIN people pe ON pe.id = pf.person_id
                           WHERE pf.user_id = f.user_id AND pf.sha256 = f.sha256
                             AND pf.ordinal = f.ordinal AND pf.state IN ('auto', 'confirmed')
                             AND pe.name IS NOT NULL AND NOT pe.hidden
                       ))::int AS named,
                       max(f.size_px)::int AS anyone
                FROM nas_faces f
                WHERE \(bind: faces) AND f.user_id = \(bind: userID) AND f.sha256 = a.sha256
                  AND f.frame_ms IS NULL
                  AND f.score >= \(bind: PeopleClusterer.minScore)
                  AND f.size_px >= \(bind: coverFacePixels)
                  AND f.box[1] + f.box[3] / 2 BETWEEN a.mx AND 1 - a.mx
                  AND f.box[2] + f.box[4] / 2 BETWEEN a.my AND 1 - a.my
            ) seen ON true
            """).all(decoding: Row.self)
        return Dictionary(
            rows.map { ($0.id, CoverGrade(level: $0.level, face: $0.face)) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    // MARK: - A cover that shows who the card names

    /// One named person's face in one photo, for a cover. See `showing`.
    struct Pictured: Decodable, Sendable {
        let id: UUID
        let sha256: String
        let personID: UUID
        let day: String
        /// The face's shorter side in the analyzer's 1,280-pixel render; 0
        /// where that isn't known.
        let size: Int
        let sharpness: Double
        /// x, y, width, height as fractions of the photo.
        let box: [Float]
        let width: Int?
        let height: Int?
        let drawn: Bool
        let utility: Bool
        let aesthetic: Double
        let pick: Bool
        let seed: String

        /// Where the card shows it: its middle inside the square a card cuts
        /// from the middle of the photo, as `coverGrades` counts a face.
        var onTheCard: Bool {
            guard box.count == 4 else { return false }
            let w = Double(max(width ?? 1, 1)), h = Double(max(height ?? 1, 1))
            let mx = max(0, (1 - h / w) / 2), my = max(0, (1 - w / h) / 2)
            let cx = Double(box[0] + box[2] / 2), cy = Double(box[1] + box[3] / 2)
            return (mx...(1 - mx)).contains(cx) && (my...(1 - my)).contains(cy)
        }

        /// Big enough to be someone rather than a face in a crowd.
        var isClear: Bool { onTheCard && size >= CollectionsController.coverFacePixels }
    }

    /// Every photo on `days` of anyone in `people`, the owner's named people,
    /// by day: what `showing` chooses a card's cover from. Only photos, since
    /// a video's cover is its first frame and the face may be minutes in,
    /// and only those inside each event's stretch of its day (`EventScope`),
    /// as the album itself holds.
    ///
    /// Read from the people's faces, through the indexes `namedPeople`
    /// already reads them by on every visit.
    static func photosOf(
        _ people: Set<UUID>, on days: Set<String>, spaceID: UUID, userID: UUID, scope: EventScope,
        on sql: any SQLDatabase
    ) async throws -> [String: [Pictured]] {
        guard !people.isEmpty, !days.isEmpty else { return [:] }
        let rows = try await sql.raw("""
            SELECT a.id, a.sha256, pf.person_id AS "personID",
                   to_char(a.local_captured_at, 'YYYY-MM-DD') AS day,
                   COALESCE(f.size_px, 0)::int AS size, COALESCE(f.sharpness, 0)::float8 AS sharpness,
                   pf.box, a.width, a.height,
                   (a.derived_at IS NOT NULL) AS drawn,
                   COALESCE(o.is_utility OR 'utility' = ANY(o.tags), false) AS utility,
                   COALESCE(o.aesthetic, 0)::float8 AS aesthetic,
                   (a.burst_id IS NULL OR a.burst_pick) AS pick,
                   md5(a.id::text || '\(unsafeRaw: coverSeed)') AS seed
            FROM person_faces pf
            JOIN assets a ON a.sha256 = pf.sha256
            JOIN space_assets sa ON sa.asset_id = a.id AND sa.space_id = \(bind: spaceID)
                                AND sa.deleted_at IS NULL
            LEFT JOIN nas_faces f ON f.user_id = pf.user_id AND f.sha256 = pf.sha256
                                 AND f.ordinal = pf.ordinal AND f.frame_ms IS NULL
            \(observed(by: userID))
            WHERE pf.user_id = \(bind: userID)
              AND pf.person_id = ANY(\(bind: Array(people))::uuid[])
              AND pf.state IN ('auto', 'confirmed')
              AND a.media_type = 'photo' AND \(unsafeRaw: TimelineController.visible)
              AND a.local_captured_at IS NOT NULL
              AND to_char(a.local_captured_at, 'YYYY-MM-DD') = ANY(\(bind: Array(days))::text[])
              \(scope.filter)
            """).all(decoding: Pictured.self)
        return Dictionary(grouping: rows, by: \.day)
    }

    /// A card's covers, led by a photo of whoever the card names.
    ///
    /// "Gavin's Birthday" was a featured photo of two other people and a dog
    /// on his birthday, and "with Gavin" a photo of Gavin at his cake under
    /// the date (his screenshots, 2026-12-14). A card says who it's about
    /// and shows someone else, or shows someone and doesn't say so. So a
    /// card that names someone shows them: the first person it names
    /// (`Named.people`), big enough to be them and where the card shows
    /// it, and with the others it names where a photo has them too. At a
    /// party, at the cake. Then the photos where they're sharp, the ones the
    /// phone rated good-looking, the bigger face, and `coverSeed`, so it holds still. On a main
    /// tradition card, prefer a replacement that also shows the occasion.
    ///
    /// A cover that already shows them stays, a featured photo too: only a
    /// card whose cover doesn't changes. With `theMoment`, it gives way to one
    /// of them at the moment itself, behind the candles or in the cap and
    /// gown, which is what the card is about, or else to one of them that
    /// shows the event: on the field, not in the car. Nil where no photo shows
    /// them clearly, or the card names no one.
    static func showing(
        _ people: [UUID], covers: [UUID], days: [String], photos: [String: [Pictured]], scope: EventScope,
        signs: [UUID: [SignPhoto]] = [:], theMoment: Bool = false
    ) -> [UUID]? {
        guard let lead = people.first else { return nil }
        // Each photo's faces of the people the card names.
        var faces: [UUID: [Pictured]] = [:]
        for day in Set(days) {
            for shot in photos[day] ?? [] where people.contains(shot.personID) {
                faces[shot.id, default: []].append(shot)
            }
        }
        struct Choice {
            let face: Pictured
            let named: Int
            let atTheEvent: Bool
            let atTheMoment: Bool
            let sharp: Bool
            var good: Bool { face.aesthetic > CollectionsController.goodLooking }
        }
        let sharpest = faces.values.joined().filter(\.isClear).map(\.sharpness).max() ?? 0
        let choices = faces.values
            .compactMap { shots -> Choice? in
                guard let face = shots.filter({ $0.personID == lead && $0.isClear }).max(by: { $0.size < $1.size }),
                      face.drawn, !face.utility
                else { return nil }
                return Choice(
                    face: face, named: Set(shots.map(\.personID)).count,
                    atTheEvent: scope.showing[face.day]?.contains(face.sha256) == true,
                    atTheMoment: scope.moments[face.day]?.contains(face.sha256) == true,
                    sharp: face.sharpness * blurred >= sharpest
                )
            }
            .sorted { a, b in
                if a.named != b.named { return a.named > b.named }
                if a.atTheMoment != b.atTheMoment { return a.atTheMoment }
                if a.atTheEvent != b.atTheEvent { return a.atTheEvent }
                if a.sharp != b.sharp { return a.sharp }
                if a.good != b.good { return a.good }
                if a.face.size != b.face.size { return a.face.size > b.face.size }
                if a.face.pick != b.face.pick { return a.face.pick }
                return (a.face.seed, a.face.id.uuidString) < (b.face.seed, b.face.id.uuidString)
            }
        guard let best = choices.first else { return nil }
        let ranked = choices.map(\.face.id)
        if let current = covers.first, let now = choices.first(where: { $0.face.id == current }) {
            guard theMoment, best.named >= now.named,
                  (best.atTheMoment && !now.atTheMoment) || (best.atTheEvent && !now.atTheEvent)
            else { return covers }
        }
        let depth = max(covers.count, 1)
        // Only the parent tradition gets this preference. Promote one
        // portrait with the sign, replacing that year's pick if present.
        let yearOf = Dictionary(signs.flatMap { lead, photos in photos.map { ($0.id, lead) } },
                                uniquingKeysWith: { first, _ in first })
        if let portrait = ranked.first(where: { yearOf[$0] != nil }) {
            return Array(([portrait] + covers.filter { yearOf[$0] != yearOf[portrait] }).prefix(depth))
        }
        let picks = Array(ranked.prefix(depth))
        return Array((picks + covers.filter { !picks.contains($0) }).prefix(depth))
    }

    // MARK: - Formatting

    /// One calendar, fixed to UTC, used everywhere a date is taken apart.
    ///
    /// The dates here are wall-clock labels, not instants: `"2026-08-31"` from
    /// the phone means that calendar day, and `local_captured_at` is already the
    /// photo's own wall clock. Parsing that string as UTC midnight and then
    /// reading its components back through the *server's* calendar shifted the
    /// day by one anywhere west of Greenwich — so On This Day quietly asked for
    /// yesterday, found nothing, and showed no hero at all.
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    private static func parseDate(_ text: String) -> Date? {
        stampFormatter("yyyy-MM-dd").date(from: text)
    }

    /// Every formatter here is UTC, for the same reason the calendar is.
    ///
    /// These are wall-clock labels, not instants. A formatter left on the
    /// server's own zone renders 31 August as "30 August" anywhere west of
    /// Greenwich — which is how the hero came to be captioned with the day
    /// before the one it had just correctly selected.
    private static func stampFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter
    }

    private static func dayStamp(_ date: Date) -> String {
        stampFormatter("yyyy-MM-dd").string(from: date)
    }

    /// "August 25, 2019".
    private static func dayLabel(month: Int, day: Int, year: Int) -> String {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard let date = Self.utc.date(from: components) else {
            return "\(year)"
        }
        return stampFormatter("MMMM d, yyyy").string(from: date)
    }

    static func longDay(_ key: String) -> String? {
        guard let date = parseDate(key) else { return nil }
        return stampFormatter("MMMM d, yyyy").string(from: date)
    }

    /// The days a trip or an occasion covers, the American way: "August
    /// 12–16, 2026" inside one month, "August 28 – September 2, 2026" across
    /// two, and "December 30, 2024 – January 2, 2025" across a new year, which
    /// needs both years. The month is said once where it doesn't change, and
    /// never left off one end only, which read as a mistake.
    static func dateRange(from: Date, to: Date) -> String {
        let sameYear = utc.component(.year, from: from) == utc.component(.year, from: to)
        let sameMonth = sameYear
            && utc.component(.month, from: from) == utc.component(.month, from: to)
        if sameMonth {
            return stampFormatter("MMMM d").string(from: from) + "–"
                + stampFormatter("d, yyyy").string(from: to)
        }
        let left = stampFormatter(sameYear ? "MMMM d" : "MMMM d, yyyy").string(from: from)
        return "\(left) – \(stampFormatter("MMMM d, yyyy").string(from: to))"
    }
}
