#if os(iOS)
import BackgroundTasks
import Foundation
import os

/// Asks iOS for time to read photos for curated albums while the app is closed
/// and the device is charging.
///
/// Its own request rather than a share of backup's. Someone can have curated
/// albums with backup switched off, and a long backup would use up a window
/// the two had to split. When both are running, backup still goes first
/// (`CurationRunner.holdBack`).
///
/// How often and for how long is up to iOS: typically some minutes at a time,
/// overnight. It gives none to an app that hasn't been opened in a week, one
/// swiped away in the app switcher, or one with Background App Refresh off.
enum CurationScheduler {
    static let taskIdentifier = "com.michaelromero.FrameStation.curation"
    private static let logger = Logger(
        subsystem: "com.michaelromero.FrameStation", category: "scheduler"
    )

    /// Must be called before the app finishes launching, or iOS throws.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            // Said once, by whichever comes first: the reading ending or the
            // window. Telling iOS twice is a programmer error it traps on.
            let finished = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Bool) -> Void = { success in
                let first = finished.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { task.setTaskCompleted(success: success) }
            }
            Task {
                await BackupRuntime.shared.readPhotos()
                finish(true)
            }
            // Out of time, off the charger, or someone picked the device up.
            // The photo in hand is dropped and offered again next time.
            task.expirationHandler = {
                Task { @MainActor in
                    BackupRuntime.shared.stopReadingPhotos()
                    finish(false)
                }
            }
        }
    }

    /// Books the next window, replacing one already booked.
    ///
    /// `caughtUp` is for a library with nothing left to read, which only needs
    /// a look now and then for what backup has added. A few hours and not a
    /// day: counted from the last time the app was put away in the evening, a
    /// day would skip the whole night.
    static func schedule(caughtUp: Bool) {
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        // Every photo is fetched from the NAS.
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: caughtUp ? 4 * 3600 : 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Simulators refuse, as they do for backup's.
            logger.info("couldn't schedule reading photos: \(error.localizedDescription)")
        }
    }

    static func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
    }
}
#endif
