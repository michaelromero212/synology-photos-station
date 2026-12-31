import Foundation

// MARK: - The same person at the same age
//
// A face changes most in the years a family photographs it most. One average
// of a child from birth to ten is nobody at any age, and a look
// (`PeopleClusterer.Looks`) takes a group of faces that are already alike. So
// a face is also compared with the same person's faces from around the same
// time: a photo of Emma at three with the other photos of her at three.
//
// It settles brothers and sisters too. Jack at three is often more like Emma
// at three than he is like himself at nine, and the photo says which year it
// was: she was eight by then. So it can say who somebody is, and who they
// can't be.
//
// Worked out afresh each pass from the person's own faces and the dates of
// their photos, and never stored. It's held to four things:
//
// - The bar is the one every face is held to, `join`.
// - A face counts toward someone's age only where it's also something like
//   them in the years either side (`suggest`), or the owner said it's them. A
//   few of a brother's that crept in aren't: nobody grows three years younger
//   and back again. Without this they'd bring in the rest of him.
// - A time whose faces are as like someone else *at that time* as like their
//   own person is left out, as a look is.
// - It's only used in a library where it's been shown to help. See `checkAges`.
//
// The numbers come from made-up families of two alike children, in eight
// situations: few photos of one of them at three, none, or five of his filed
// as hers. NAS-ANALYSIS.md §7 has what each came to.

extension PeopleClusterer {
    /// Each named person's average face around each time of their life.
    struct Ages {
        /// Times are this many days apart, and take in this many either side:
        /// a year and a half in all, in which a child still looks like
        /// themselves.
        static let step = 60
        static let reach = 270
        /// Someone photographed for less than this has one age. Also how far
        /// either side of a time their faces are looked at to tell whether
        /// the ones from then are theirs, and how long before their first
        /// photo or after their last somebody wasn't there to be mistaken for.
        static let span = 2 * 365

        /// The averages, side by side, each at a time in one person's life.
        private(set) var centroids = Centroids()
        private var slots: [[Int: Int]]

        init(people: Int) { slots = Array(repeating: [:], count: people) }

        var isEmpty: Bool { centroids.count == 0 }

        private static func slot(_ day: Int) -> Int { Int((Double(day) / Double(step)).rounded(.down)) }

        /// The person's face around that day, or nil where there are too few
        /// of them then to go by.
        func at(_ day: Int?, of g: Int) -> Int? {
            guard let day, g < slots.count else { return nil }
            return slots[g][Self.slot(day)]
        }

        /// What a face's likeness to someone comes to, knowing how like them
        /// at the time it is: how like them at their likest, and where that
        /// puts them among others it could be. Of two people, whoever it's
        /// like at the time comes first, unless it's clearly more like the
        /// other. Nil where it only just looks like them at some age, and not
        /// at the one they were.
        static func judge(_ s: Float, then: Float?, needed: Float) -> (similarity: Float, rank: Float)? {
            guard let then else { return (s, s) }
            if s < PeopleClusterer.merge, then < PeopleClusterer.suggest { return nil }
            let most = max(s, then)
            return (most, then >= needed ? most + PeopleClusterer.foldMargin : most)
        }

        init(
            of centroids: Centroids, looks: Looks, people: Int, faces: [Face], confirmed: Set<Int>,
            vectors: UnsafePointer<Float>
        ) {
            self.init(people: people)
            let raw = UnsafeRawPointer(vectors)
            /// When each person was photographed, first to last.
            let around = (0..<people).map { p -> ClosedRange<Int>? in
                let days = centroids.members[p].compactMap { faces[$0].day }
                guard let first = days.min(), let last = days.max() else { return nil }
                return first...last
            }
            var found: [(person: Int, slot: Int, work: Int)] = []
            var work = Centroids()
            for p in 0..<people where centroids.named[p] {
                let dated = centroids.members[p].compactMap { f in faces[f].day.map { (face: f, day: $0) } }
                    .sorted { ($0.day, $0.face) < ($1.day, $1.face) }
                guard let first = dated.first?.day, let last = dated.last?.day, last - first >= Self.span else { continue }
                for slot in Self.slot(first - Self.reach)...Self.slot(last + Self.reach) {
                    let middle = slot * Self.step + Self.step / 2
                    var near = dated.filter { abs($0.day - middle) <= Self.reach }
                    guard near.count >= PeopleClusterer.newPersonFaces else { continue }
                    let beside = dated.filter {
                        abs($0.day - middle) > Self.reach && abs($0.day - middle) <= Self.reach + Self.span
                    }
                    if beside.count >= PeopleClusterer.newPersonFaces {
                        var years = Centroids()
                        let b = years.append(id: nil, named: false)
                        for one in beside { years.add(one.face, to: b, faces: faces, vectors: vectors) }
                        near = near.filter {
                            confirmed.contains($0.face)
                                || years.similarity(b, to: raw + $0.face * PeopleClusterer.dimensions * 4)
                                    >= PeopleClusterer.suggest
                        }
                    }
                    guard near.count >= PeopleClusterer.newPersonFaces,
                          Set(near.map { faces[$0.face].file }).count >= PeopleClusterer.newPersonFiles
                    else { continue }
                    let made = work.append(id: centroids.ids[p], named: true)
                    for one in near { work.add(one.face, to: made, faces: faces, vectors: vectors) }
                    found.append((p, slot, made))
                }
            }
            // As like someone else as like their own person: as they were
            // then, where that's known, or else at any time, unless they
            // weren't around.
            let then = Dictionary(grouping: found, by: \.slot)
            for one in found {
                var own = work.similarity(one.work, to: centroids, one.person)
                if let main = looks.main.indices.contains(one.person) ? looks.main[one.person] : nil {
                    own = max(own, work.similarity(one.work, to: looks.centroids, main))
                }
                let middle = one.slot * Self.step + Self.step / 2
                let others = (0..<people).contains { q in
                    guard q != one.person, centroids.counts[q] > 0,
                          centroids.named[q] || !centroids.frames[q].isDisjoint(with: centroids.frames[one.person])
                    else { return false }
                    if let theirs = then[one.slot]?.first(where: { $0.person == q }) {
                        return work.similarity(one.work, theirs.work) >= own
                    }
                    if let days = around[q], middle < days.lowerBound - Self.span || middle > days.upperBound + Self.span {
                        return false
                    }
                    return work.similarity(one.work, to: centroids, q) >= own
                }
                guard !others else { continue }
                slots[one.person][one.slot] = self.centroids.append(copyOf: one.work, from: work)
            }
        }
    }

    /// What matching by age would have got right and wrong in one library, by
    /// the faces whose owner has said who they are.
    struct AgeCheck: Sendable, Equatable {
        /// Faces somebody confirmed, each taken out and asked about again.
        var confirmed = 0
        var plainRight = 0, plainWrong = 0
        var agedRight = 0, agedWrong = 0
        /// Faces the owner said aren't someone, and how many times each would
        /// have given one to them all the same.
        var refused = 0, plainRefused = 0, agedRefused = 0
        /// Faces placed by the NAS, and how many would go to someone else.
        var placed = 0, moved = 0

        var checked: Int { confirmed + refused + placed }
        var wrong: Int { agedWrong + agedRefused + moved }

        /// Never more wrong than without it, never fewer right, and at most
        /// one placed face in two hundred going to somebody else. Not with
        /// nothing to go by.
        var helps: Bool {
            checked > 0 && agedWrong <= plainWrong && agedRefused <= plainRefused && agedRight >= plainRight
                && moved * 200 <= placed
        }
    }

    /// The most faces of each kind a check asks about.
    static let checkedFaces = 800

    /// Asks again about faces that are already somebody's, each compared with
    /// everyone as if it weren't there, by the rules with matching by age and
    /// without. Pure, and the same every time.
    static func checkAges(_ library: Library, looks useLooks: Bool) -> AgeCheck {
        var check = AgeCheck()
        let faces = library.faces
        guard !faces.isEmpty, library.vectors.count == faces.count * dimensions else { return check }
        var centroids = Centroids()
        for id in library.people { _ = centroids.append(id: id, named: library.named.contains(id)) }
        let known = centroids.count
        library.vectors.withUnsafeBufferPointer { buffer in
            let vectors = buffer.baseAddress!
            let raw = UnsafeRawPointer(vectors)
            for m in library.members { centroids.add(m.face, to: m.person, faces: faces, vectors: vectors) }
            var looks = Looks(people: 0)
            if useLooks { looks = Self.looks(of: centroids, people: known, faces: faces, vectors: vectors) }
            let ages = Ages(
                of: centroids, looks: looks, people: known, faces: faces, confirmed: library.confirmed, vectors: vectors
            )
            guard !ages.isEmpty else { return }
            let aged = ages.centroids.members.map(Set.init)
            var lookOf: [Int: Int] = [:]
            for l in 0..<looks.centroids.count { for f in looks.centroids.members[l] { lookOf[f] = l } }

            /// Whoever `f` would join, were it nobody's: `own` is who has it.
            func pick(_ f: Int, own: Int?, byAge: Bool) -> Int? {
                let vector = raw + f * dimensions * 4
                let needed = faces[f].pixels >= seedPixels ? join : joinSmall
                var best: (g: Int, rank: Float)?
                for g in 0..<known where g == own || !centroids.frames[g].contains(faces[f].frame) {
                    let isOwn = g == own
                    var s = centroids.similarity(g, to: vector, leavingOut: isOwn)
                    if useLooks {
                        for l in looks.usable[g] {
                            s = max(s, looks.centroids.similarity(l, to: vector, leavingOut: isOwn && lookOf[f] == l))
                        }
                    }
                    let then = byAge ? ages.at(faces[f].day, of: g).map { a in
                        ages.centroids.similarity(a, to: vector, leavingOut: isOwn && aged[a].contains(f))
                    } : nil
                    guard let judged = Ages.judge(s, then: then, needed: needed), judged.similarity >= needed,
                          judged.rank > (best?.rank ?? -1) else { continue }
                    best = (g, judged.rank)
                }
                return best?.g
            }

            let ownerOf = Dictionary(library.members.map { ($0.face, $0.person) }, uniquingKeysWith: { first, _ in first })
            func sample(_ all: [Int]) -> [Int] { CollectionsController.spread(all.sorted(), to: checkedFaces) }
            let settled = ownerOf.filter { centroids.named[$0.value] && centroids.counts[$0.value] > newPersonFaces }
            for f in sample(settled.keys.filter(library.confirmed.contains)) {
                let own = ownerOf[f]
                check.confirmed += 1
                let plain = pick(f, own: own, byAge: false), aged = pick(f, own: own, byAge: true)
                if plain == own { check.plainRight += 1 } else if plain != nil { check.plainWrong += 1 }
                if aged == own { check.agedRight += 1 } else if aged != nil { check.agedWrong += 1 }
            }
            for f in sample(settled.keys.filter { !library.confirmed.contains($0) }) {
                let own = ownerOf[f]
                check.placed += 1
                if let aged = pick(f, own: own, byAge: true), aged != own, pick(f, own: own, byAge: false) == own {
                    check.moved += 1
                }
            }
            for f in sample(Array(library.rejected.keys)) {
                let own = ownerOf[f]
                let refused = library.rejected[f] ?? []
                func isRefused(_ g: Int?) -> Bool { g.flatMap { centroids.ids[$0] }.map(refused.contains) ?? false }
                check.refused += 1
                if isRefused(pick(f, own: own, byAge: false)) { check.plainRefused += 1 }
                if isRefused(pick(f, own: own, byAge: true)) { check.agedRefused += 1 }
            }
        }
        return check
    }
}
