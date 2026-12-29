import Foundation

/// What to do next about a file someone chose to add, when sending it fails.
///
/// For the files a person picks: the + on an iPhone or iPad, and what's dropped
/// on the Mac app. Backup has rules of its own, spread over days and launches
/// (`BackupEngine`); here somebody is waiting for these particular files, so
/// they are tried again now, or as soon as the NAS answers, and it says so when
/// one can't be sent.
///
/// The iPhone used to count every failure against the file, a dropped
/// connection included, and try again only when the app was next launched.
/// Three tunnels and the photo was given up on without a word. The Mac didn't
/// try again at all. Now an outage costs a file nothing, however long it lasts,
/// and only two things end in giving up: the file failing on its own merits, or
/// a transfer that keeps breaking off with the NAS there and nothing more
/// getting across.
public struct AddRetry: Equatable, Sendable {
    public enum Next: Equatable, Sendable {
        /// Leave everything until the NAS answers. Nothing is counted.
        case waitForServer
        /// Send this file again after a pause.
        case again(after: TimeInterval)
        /// Nothing will go until someone signs in again.
        case signIn
        /// This file can't be sent. Say so, and offer to try again.
        case giveUp
    }

    /// How many times a file may fail on its own merits.
    public static let failureLimit = 3
    /// How many times in a row a transfer may break off without a byte more
    /// arriving than the time before.
    public static let stuckLimit = 5

    /// Failures that were the file's own.
    public private(set) var failures: Int
    /// Breaks in a row that got no further than the last.
    private var stuck = 0
    /// The most of the file that has ever been sent.
    private var furthest: Int64 = 0

    /// `failures` is what an earlier launch had already counted.
    public init(failures: Int = 0) {
        self.failures = failures
    }

    /// Counts one failed try and says what comes next.
    ///
    /// `serverAnswers` is whether the NAS could be reached just after it, and
    /// `sent` how much of the file had gone by then, what the NAS already had
    /// included.
    public mutating func failed(
        _ failure: TransferFailure, serverAnswers: Bool, sent: Int64
    ) -> Next {
        if failure == .authentication { return .signIn }
        // With no NAS to be reached, nothing that went wrong is evidence about
        // the file. That includes a photo iCloud keeps, which can't be fetched
        // either and fails in Photos' own words rather than the network's.
        guard serverAnswers else { return .waitForServer }

        if failure == .itemFailed {
            failures += 1
            guard failures < Self.failureLimit else { return .giveUp }
            return .again(after: Self.pause(failures))
        }
        // The connection broke but the NAS is there. A long video over a poor
        // signal does this again and again and still gets there, so it's only
        // held against the file when it stops getting anywhere.
        if sent > furthest {
            furthest = sent
            stuck = 0
        }
        stuck += 1
        guard stuck < Self.stuckLimit else { return .giveUp }
        return .again(after: Self.pause(stuck))
    }

    /// Two seconds, doubling, up to half a minute.
    static func pause(_ tries: Int) -> TimeInterval {
        min(2 * pow(2, Double(min(max(tries, 1), 10) - 1)), 30)
    }

    /// How long to leave the NAS between asking whether it's back: a few quick
    /// looks, since most outages are a restart or a lift, then every half
    /// minute for as long as it takes.
    public static func pauseBetweenChecks(_ checks: Int) -> TimeInterval {
        let pauses: [TimeInterval] = [2, 5, 10, 20]
        return checks < pauses.count ? pauses[max(checks, 0)] : 30
    }
}
