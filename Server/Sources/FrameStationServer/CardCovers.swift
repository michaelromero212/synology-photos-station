import FrameStationAPI
import Foundation
import SQLKit

// MARK: - Which photo stands for an album
//
// An album's cover used to be the best-looking photo of its day, and a trip's
// the best-looking of its last day, whatever was in it: a parking lot on the
// drive home, somebody else's children at the zoo. What an album is about and
// who the owner's people are is known by now, so the cover goes by both.
//
// - It shows what the album is: the cake, the field, the pumpkins, the tree.
// - It shows somebody, and somebody close before somebody else. A stranger's
//   face counts for nothing once the owner has named anyone.
// - Their face is sharp, and where the card shows it.
// - Then more of them rather than fewer, and a photo the phone rated well.
//
// Between two as good as each other the one already there stays, so a cover
// moves only for a better one. A card that names someone shows them, as it
// has since 2026-12-14: see `CollectionsController.showing`.

extension CollectionsController {
    /// One photo a cover could be, with what's in it.
    struct CoverShot: Sendable {
        let id: UUID
        /// Drawn, a photo, and not a screenshot or a document.
        let usable: Bool
        /// The phone's rating says good-looking.
        let good: Bool
        let pick: Bool
        /// What either reading says it shows.
        let tags: Set<String>
        let seed: String
        /// The faces the card would show, big enough to be someone.
        var faces: [(person: UUID?, sharpness: Double)] = []
    }

    /// This many times softer than the sharpest face on offer is out of
    /// focus. Real motion blur measures several times softer (see
    /// `Derivatives.posterSharperBy`), and a dim kitchen isn't blur.
    static let blurred = 4.0

    /// The most photos of one day and of one trip looked at for a cover.
    static let coverPerDay = 16
    static let coverPerTrip = 30

    /// `shots` by how good a cover each would make for an album of what
    /// `signs` stand for, best first. `people` is everyone the owner named
    /// and `close` their own (`closest`). `current` wins a tie.
    static func rankedCovers(
        _ shots: [CoverShot], signs: [String], moment: Bool, people: Set<UUID>, close: Set<UUID>, current: UUID?
    ) -> [UUID] {
        let sharpest = shots.flatMap(\.faces).map(\.sharpness).max() ?? 0
        func score(_ shot: CoverShot) -> [Int] {
            let clear = shot.faces.filter { $0.sharpness * blurred >= sharpest }
            let known = Set(clear.compactMap(\.person)).intersection(people)
            let ours = known.intersection(close)
            // Who's in it. Before the owner has named anyone, a face is the
            // best there is to go by.
            let who = !ours.isEmpty ? 3 : !known.isEmpty ? 2 : people.isEmpty && !clear.isEmpty ? 1 : 0
            let shows = signs.contains(where: shot.tags.contains)
            let atTheMoment = moment && !shot.faces.isEmpty
                && signs.contains { shot.tags.contains(CurationVocabulary.momentTag($0)) }
            return [
                shot.usable ? 1 : 0,
                atTheMoment ? 1 : 0,
                shows && who > 0 ? 1 : 0,
                shows ? 1 : 0,
                who,
                min(known.count, 4),
                shot.good ? 1 : 0,
                shot.pick ? 1 : 0,
            ]
        }
        return shots.map { (shot: $0, score: score($0)) }
            .filter { $0.score[0] == 1 }
            .sorted { a, b in
                if a.score != b.score { return b.score.lexicographicallyPrecedes(a.score) }
                if (a.shot.id == current) != (b.shot.id == current) { return a.shot.id == current }
                return (a.shot.seed, a.shot.id.uuidString) < (b.shot.seed, b.shot.id.uuidString)
            }
            .map(\.shot.id)
    }

    /// What's in each of these photos, for `rankedCovers`. Faces only where
    /// `faces`: People is on.
    ///
    /// Each photo and each table by its own key, for the reason `coverGrades`
    /// gives.
    static func coverShots(
        of assetIDs: Set<UUID>, userID: UUID, faces: Bool, on sql: any SQLDatabase
    ) async throws -> [UUID: CoverShot] {
        guard !assetIDs.isEmpty else { return [:] }
        struct Row: Decodable {
            let id: UUID
            let usable: Bool
            let good: Bool
            let pick: Bool
            let tags: [String]
            let seed: String
            let isFace: Bool
            let personID: UUID?
            let sharpness: Double
        }
        let rows = try await sql.raw("""
            SELECT a.id,
                   (a.derived_at IS NOT NULL AND a.media_type = 'photo'
                    AND NOT COALESCE(o.is_utility OR 'utility' = ANY(o.tags), false)
                    AND NOT COALESCE('utility' = ANY(n.tags) AND o.tags IS NULL, false)) AS usable,
                   COALESCE(o.aesthetic, 0) > \(unsafeRaw: String(goodLooking)) AS good,
                   (a.burst_id IS NULL OR a.burst_pick) AS pick,
                   COALESCE(o.tags, '{}') || COALESCE(n.tags, '{}') AS tags,
                   md5(a.id::text || '\(unsafeRaw: coverSeed)') AS seed,
                   (f.ordinal IS NOT NULL) AS "isFace", f.person_id AS "personID",
                   COALESCE(f.sharpness, 0)::float8 AS sharpness
            FROM unnest(\(bind: Array(assetIDs))::uuid[]) AS c(id)
            JOIN LATERAL (
                SELECT id, sha256, derived_at, media_type, burst_id, burst_pick,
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
                SELECT s.tags FROM nas_observations s
                WHERE s.user_id = \(bind: userID) AND s.sha256 = a.sha256 LIMIT 1
            ) n ON true
            LEFT JOIN LATERAL (
                SELECT f.ordinal, f.sharpness, (
                           SELECT pf.person_id FROM person_faces pf
                           JOIN people pe ON pe.id = pf.person_id
                           WHERE pf.user_id = f.user_id AND pf.sha256 = f.sha256
                             AND pf.ordinal = f.ordinal AND pf.state IN ('auto', 'confirmed')
                             AND pe.name IS NOT NULL AND NOT pe.hidden
                           LIMIT 1
                       ) AS person_id
                FROM nas_faces f
                WHERE \(bind: faces) AND f.user_id = \(bind: userID) AND f.sha256 = a.sha256
                  AND f.frame_ms IS NULL
                  AND f.score >= \(bind: PeopleClusterer.minScore)
                  AND f.size_px >= \(bind: coverFacePixels)
                  AND f.box[1] + f.box[3] / 2 BETWEEN a.mx AND 1 - a.mx
                  AND f.box[2] + f.box[4] / 2 BETWEEN a.my AND 1 - a.my
            ) f ON true
            """).all(decoding: Row.self)
        var shots: [UUID: CoverShot] = [:]
        for row in rows {
            var shot = shots[row.id] ?? CoverShot(
                id: row.id, usable: row.usable, good: row.good, pick: row.pick, tags: Set(row.tags), seed: row.seed
            )
            if row.isFace { shot.faces.append((row.personID, row.sharpness)) }
            shots[row.id] = shot
        }
        return shots
    }

    /// `items` spread evenly down to `limit`, in order: some of every day of
    /// a long trip rather than all of its first.
    static func spread<Item>(_ items: [Item], to limit: Int) -> [Item] {
        guard items.count > limit, limit > 0 else { return items }
        return (0..<limit).map { items[$0 * items.count / limit] }
    }
}
