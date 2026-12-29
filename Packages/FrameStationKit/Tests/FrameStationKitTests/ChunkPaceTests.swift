@testable import FrameStationKit
import Testing

/// How many pieces go at once after the connection drops. See `ChunkPace`.
struct ChunkPaceTests {
    @Test func aSteadyConnectionIsNeverHeldBack() async throws {
        let pace = ChunkPace(most: 6)
        for _ in 0..<6 { try await pace.start() }
        for _ in 0..<6 { await pace.landed() }
        #expect(await pace.limit == 6)
    }

    @Test func aDropLeavesOneAtATimeAndLandingBringsThemBack() async throws {
        let pace = ChunkPace(most: 3)
        for _ in 0..<3 { try await pace.start() }
        for _ in 0..<3 { await pace.dropped() }
        #expect(await pace.limit == 1)

        try await pace.start()
        await pace.landed()
        #expect(await pace.limit == 2)
        // Two have to land before there may be three.
        for _ in 0..<2 { try await pace.start() }
        await pace.landed()
        #expect(await pace.limit == 2)
        await pace.landed()
        #expect(await pace.limit == 3)
        try await pace.start()
        await pace.landed()
        #expect(await pace.limit == 3)
    }

    @Test func theNextOneGoesWhenTheOneBeforeItEnds() async throws {
        let pace = ChunkPace(most: 1)
        try await pace.start()
        let second = Task { try await pace.start() }
        try await Task.sleep(for: .milliseconds(50))
        await pace.stopped()
        try await second.value
        await pace.landed()
        #expect(await pace.limit == 1)
    }

    @Test func givingUpTheWaitTakesNobodysTurn() async throws {
        let pace = ChunkPace(most: 1)
        try await pace.start()
        let waiting = Task { try await pace.start() }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        await pace.landed()
        // Still free for the next.
        try await pace.start()
        await pace.landed()
    }
}
