import Foundation

/// Tells a clip that is slow to load from one that has stopped loading.
///
/// Both look the same to whoever is watching, and to the player, which calls
/// each of them waiting. The difference is whether anything is still arriving:
/// a weak connection brings a little at a time, and is worth waiting for. A
/// clip that has had nothing for a while, from a NAS that is answering, isn't
/// going to start by being waited for.
///
/// Counted in looks rather than by the clock, so an app that was put away and
/// opened again doesn't take the time in between for time spent waiting.
public struct StuckWatch: Equatable, Sendable {
    private var arrived: Double?
    private var looksWithoutChange = 0

    public init() {}

    /// Looks once at how much of the clip has arrived, by any measure that
    /// changes when more does. True when the clip is stuck: `patience` looks in
    /// a row with nothing new.
    ///
    /// Asked for at each look, since how long is fair can change partway: the
    /// player counts a piece of a clip only once it has all of it, so on a slow
    /// connection there can be nothing to see for a while with plenty going on,
    /// and it takes a moment to learn that the connection is slow.
    public mutating func look(arrived now: Double, patience: Int) -> Bool {
        if now != arrived {
            arrived = now
            looksWithoutChange = 0
            return false
        }
        looksWithoutChange += 1
        return looksWithoutChange >= patience
    }
}
