import FrameStationAPI
import Foundation
import SQLKit

// MARK: - What the owner cares about
//
// The top of the page is dealt by the day, and every album that passed the
// rules had the same chance. A heart on a photo and a day with the kids in it
// are the owner saying which matter, so those come up more often. More often,
// not always: the deal still turns, and the albums nobody has marked still
// come round.

/// How much more a trip or an occasion is likely to mean than its size says.
struct Fondness: Sendable {
    /// The owner's favorites, by day.
    var favorites: [String: Int] = [:]
    /// The days the owner's own people are in the photos of.
    var close: Set<String> = []

    /// The most a favorite, and the people in it, each add.
    static let forFavorites = 0.75
    static let forPeople = 0.25
    /// This many favorites say it all.
    static let enough = 4

    /// From 1, for a card with neither, to twice as likely.
    func lean(_ card: CollectionSummary) -> Double {
        let days = CollectionsController.days(inKey: card.key)
        guard !days.isEmpty else { return 1 }
        let hearts = days.reduce(0) { $0 + (favorites[$1] ?? 0) }
        let together = Double(days.count(where: close.contains)) / Double(days.count)
        return 1 + Self.forFavorites * Double(min(hearts, Self.enough)) / Double(Self.enough) + Self.forPeople * together
    }

    /// One of some cards, by the day's deal, leaning toward the ones that
    /// mean more. With nothing to go by it's the deal alone, as it was.
    func pick(_ cards: some Collection<CollectionSummary>, using deal: inout CollectionsController.DailyDeal) -> CollectionSummary? {
        let weights = cards.map(lean)
        guard let least = weights.min(), let most = weights.max(), most > least else {
            return cards.randomElement(using: &deal)
        }
        var point = Double.random(in: 0..<weights.reduce(0, +), using: &deal)
        for (card, weight) in zip(cards, weights) {
            point -= weight
            if point < 0 { return card }
        }
        return cards.reversed().first
    }

    /// The owner's favorites in one library, by day.
    static func favorites(spaceID: UUID, userID: UUID, on sql: any SQLDatabase) async throws -> [String: Int] {
        struct Row: Decodable { let day: String; let n: Int }
        let rows = try await sql.raw("""
            SELECT to_char(\(unsafeRaw: TimelineController.localTime), 'YYYY-MM-DD') AS day, count(*)::int AS n
            FROM space_asset_favorites f
            JOIN space_assets sa ON sa.id = f.space_asset_id AND sa.space_id = \(bind: spaceID)
                                AND sa.deleted_at IS NULL
            JOIN assets a ON a.id = sa.asset_id
            WHERE f.user_id = \(bind: userID)
            GROUP BY 1
            """).all(decoding: Row.self)
        return Dictionary(rows.map { ($0.day, $0.n) }, uniquingKeysWith: +)
    }
}
