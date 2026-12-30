import Foundation

/// How many transfers run at once — for backup and manual uploads alike.
///
/// One set of numbers so the two can't drift apart again. The backup engine
/// runs a pool of `maxLanes` lanes; the manual upload paths — a Mac file drop
/// (`MacUploads`) and an iOS share / library-pick (`PendingUploads`) — run the
/// same-size pool rather than sending single-file.
enum UploadConcurrency {
    #if os(iOS)
    /// Files in progress at once on a phone.
    ///
    /// More than the three that do the work, because on a phone most of a
    /// file's time in progress is now spent in iOS's hands: its chunks are all
    /// queued on the background session, and the lane only waits for them to
    /// land. While it waits, the next lane can be getting the next file ready.
    /// The more of a batch that is queued while the app is open, the more of
    /// it iOS carries on sending at full speed after the app is put away —
    /// see `BackgroundTransfers.handOff` for why only what's queued from the
    /// front counts. The network side is iOS's to pace, and it sends a few
    /// chunks at a time whatever is queued.
    static let maxLanes = 10
    #else
    /// Files in progress at once on a Mac, which sends every chunk itself and
    /// is never suspended mid-file. Three keeps a fast link busy (while one
    /// lane holds a big video the others keep photos moving) without
    /// saturating home Wi-Fi for everything else in the house.
    static let maxLanes = 3
    #endif

    /// Files being read out of Photos, hashed, and cut into chunks at once.
    ///
    /// The heavy part, bounded on its own: three large videos being exported
    /// and hashed together is already a lot of disk and memory on a phone (a
    /// past jetsam kill was three lanes reading big files at once). A lane
    /// holds one of these until its file is in iOS's hands.
    static let preparing = AsyncLimiter(limit: 3)
}

/// A counting semaphore for async code: at most `limit` holders at once, the
/// rest waiting in order.
actor AsyncLimiter {
    private let limit: Int
    private var held = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    /// Waits for a place. Every `acquire` must be matched by one `release`;
    /// `Permit` makes that hard to get wrong.
    func acquire() async {
        if held < limit {
            held += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty {
            held = max(held - 1, 0)
        } else {
            // The place passes straight to the next in line, so `held` stays.
            waiting.removeFirst().resume()
        }
    }

    /// Takes a place and returns a permit that gives it back exactly once,
    /// however many times it's released.
    func permit() async -> Permit {
        await acquire()
        return Permit(limiter: self)
    }

    final class Permit: @unchecked Sendable {
        private let limiter: AsyncLimiter
        private let lock = NSLock()
        private var released = false

        fileprivate init(limiter: AsyncLimiter) { self.limiter = limiter }

        func release() async {
            let first = lock.withLock {
                defer { released = true }
                return !released
            }
            if first { await limiter.release() }
        }
    }
}
