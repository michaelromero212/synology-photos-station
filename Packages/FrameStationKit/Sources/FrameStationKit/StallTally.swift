import Foundation

/// Counts how often a clip has stopped for want of data, to tell a connection
/// that can't carry it from one that hiccuped.
///
/// One stop is a hiccup: somebody walked past the router, the NAS was busy for
/// a second. Another within the minute is a pattern, and a third is what
/// playing the smaller version is meant to spare whoever is watching.
///
/// A stop right after a jump is neither. Whatever was jumped to isn't here yet,
/// however good the connection, and somebody skipping quickly makes one with
/// every press: five in half a second, on a television on the same network as
/// the NAS (2026-12-29).
public struct StallTally: Equatable, Sendable {
    /// Stops this many times…
    public static let limit = 2
    /// …within this many seconds, and the clip is struggling.
    public static let window: TimeInterval = 60

    /// Seconds after a jump in which a stop says nothing about the connection.
    public static let settling: TimeInterval = 5

    private var stalls: [Date] = []
    /// When the clip was last sent to another moment: a skip, or the scrubber.
    public private(set) var jumpedAt: Date?
    /// Whether the last stop counted is still waiting for the clip to go on.
    private var isStopped = false

    public init() {}

    /// Records a jump to another moment in the clip.
    ///
    /// The player says the same of a clip that only goes on after a stop, which
    /// excuses nothing. That comes once enough of it has arrived, a second or
    /// more later.
    public mutating func jumped(at moment: Date) {
        if isStopped, let last = stalls.last, moment.timeIntervalSince(last) > 1 {
            isStopped = false
            return
        }
        jumpedAt = moment
    }

    /// Records a stop. True when the clip has now stopped too often.
    public mutating func note(at moment: Date) -> Bool {
        if let jumpedAt, moment.timeIntervalSince(jumpedAt) < Self.settling { return false }
        stalls.removeAll { moment.timeIntervalSince($0) > Self.window }
        stalls.append(moment)
        isStopped = true
        return stalls.count >= Self.limit
    }

    /// Starts over, for a clip given another version to play.
    public mutating func reset() {
        stalls = []
        isStopped = false
    }
}
