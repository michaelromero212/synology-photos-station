import Foundation

/// How many pieces of files the app sends at once on its own connections,
/// by how well the last ones got through.
///
/// A piece that's cut off starts over from its first byte. Six at once share
/// the link, so on a connection that drops every few seconds none of them ever
/// got across before the next drop, and they all began again together. Tried on
/// 12-29 with a cut every four seconds: two photos arrived, and three videos
/// were given up on after eight minutes.
///
/// So a drop brings it down to one piece with the whole link to itself, which
/// is the likeliest to land before the next. Each round that lands adds one
/// more, back up to `most`. A connection that never drops never notices.
///
/// Not for pieces handed to iOS's background queue, which paces its own.
public actor ChunkPace {
    private let most: Int
    /// How many may be on the way now.
    private(set) var limit: Int
    private var sending = 0
    /// Landed since the limit last changed.
    private var landedInRound = 0
    private var waiting: [(id: UUID, turn: CheckedContinuation<Bool, Never>)] = []

    public init(most: Int) {
        self.most = max(most, 1)
        self.limit = max(most, 1)
    }

    /// Waits for a turn to send. Every turn has to end in `landed`, `dropped`
    /// or `stopped`. Throws only when the task is cancelled while waiting.
    public func start() async throws {
        try Task.checkCancellation()
        if waiting.isEmpty, sending < limit {
            sending += 1
            return
        }
        let id = UUID()
        let hasTurn = await withTaskCancellationHandler {
            await withCheckedContinuation { turn in
                if Task.isCancelled {
                    turn.resume(returning: false)
                } else {
                    waiting.append((id, turn))
                }
            }
        } onCancel: {
            Task { await self.leave(id) }
        }
        guard hasTurn else { throw CancellationError() }
    }

    /// The piece got there.
    public func landed() {
        landedInRound += 1
        if landedInRound >= limit, limit < most {
            limit += 1
            landedInRound = 0
        }
        endTurn()
    }

    /// The connection broke, or the NAS's proxy lost patience.
    public func dropped() {
        limit = 1
        landedInRound = 0
        endTurn()
    }

    /// It ended for a reason that says nothing about the connection: the NAS
    /// turned it down, or it was called off.
    public func stopped() { endTurn() }

    private func endTurn() {
        sending -= 1
        while sending < limit, !waiting.isEmpty {
            sending += 1
            waiting.removeFirst().turn.resume(returning: true)
        }
    }

    private func leave(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).turn.resume(returning: false)
    }
}
