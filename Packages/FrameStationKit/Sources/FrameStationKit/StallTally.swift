import Foundation

/// Counts how often a clip has stopped for want of data, to tell a connection
/// that can't carry it from one that hiccuped.
///
/// One stop is a hiccup: somebody walked past the router, the NAS was busy for
/// a second. Another within the minute is a pattern, and a third is what
/// playing the smaller version is meant to spare whoever is watching.
public struct StallTally: Equatable, Sendable {
    /// Stops this many times…
    public static let limit = 2
    /// …within this many seconds, and the clip is struggling.
    public static let window: TimeInterval = 60

    private var stalls: [Date] = []

    public init() {}

    /// Records a stop. True when the clip has now stopped too often.
    public mutating func note(at moment: Date) -> Bool {
        stalls.removeAll { moment.timeIntervalSince($0) > Self.window }
        stalls.append(moment)
        return stalls.count >= Self.limit
    }

    /// Starts over, for a clip given another version to play.
    public mutating func reset() { stalls = [] }
}
