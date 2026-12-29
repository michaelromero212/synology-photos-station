#if os(iOS)
import BackgroundTasks
import Foundation
import UIKit
import os

/// Time to carry on adding photos and videos once the app is put away.
///
/// iOS finishes sending what it's already been handed, but only a running app
/// can get the next file ready: read it out of Photos (or down from iCloud),
/// hash it and cut it into chunks. Suspended a few seconds after someone left
/// it, the app did none of that, so of five videos added with + the first two
/// or three went and the rest waited until it was opened again.
///
/// On iOS 26 and later there is a way to ask for as long as it takes. It's for
/// exactly this, work someone has just started with a tap, and iOS shows how
/// it's going on the Lock Screen and in the Dynamic Island, with a button to
/// stop it. Earlier systems give half a minute, which is what everything here
/// falls back to.
///
/// Stop, there, ends the extra time and not the upload: iOS tells an app only
/// that its time is up, never whether a person or the system said so. What iOS
/// has been handed still goes, and the rest waits for the app to be opened.
@MainActor
final class AddingTime {
    /// In Info.plist too (`project.yml`). Under the app's own bundle id, which
    /// iOS asks of these and which the Debug build has a different one of.
    private static let identifier =
        (Bundle.main.bundleIdentifier ?? "com.michaelromero.FrameStation") + ".add"

    /// One of iOS's tasks, answered exactly once: twice is a mistake it traps
    /// on, and its time running out can race the work finishing.
    private final class Granted: @unchecked Sendable {
        private let task: BGTask
        private let answered = OSAllocatedUnfairLock(initialState: false)

        init(_ task: BGTask) { self.task = task }

        func finish(success: Bool) {
            let first = answered.withLock { done -> Bool in
                defer { done = true }
                return !done
            }
            if first { task.setTaskCompleted(success: success) }
        }

        @available(iOS 26.0, *)
        func show(fraction: Double, title: String, subtitle: String) {
            guard let task = task as? BGContinuedProcessingTask,
                  !answered.withLock({ $0 }) else { return }
            task.progress.totalUnitCount = 1_000
            // Never backwards: iOS ends the tasks that look stuck first.
            task.progress.completedUnitCount = max(
                task.progress.completedUnitCount, Int64(min(fraction, 1) * 1_000)
            )
            if task.title != title || task.subtitle != subtitle {
                task.updateTitle(title, subtitle: subtitle)
            }
        }
    }

    private var granted: Granted? {
        didSet { BackgroundTransfers.shared.hasGrantedTime = granted != nil }
    }
    private var isRegistered = false
    /// Asked for and not yet answered.
    private var isAsking = false
    private var borrowed: UIBackgroundTaskIdentifier = .invalid
    private var latest: (fraction: Double, title: String, subtitle: String) = (0, "", "")

    /// Asks for time to see this through, from the tap that started it: iOS
    /// takes these only from an app in front, for something a person just did.
    func ask(title: String, subtitle: String) {
        guard #available(iOS 26.0, *), granted == nil, !isAsking else { return }
        register()
        let request = BGContinuedProcessingTaskRequest(
            identifier: Self.identifier, title: title, subtitle: subtitle
        )
        // Now or not at all. Queued behind other apps' work it could turn up
        // long after there was anything left for it to do.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            latest = (0, title, subtitle)
            isAsking = true
        } catch {
            Diagnostics.shared.log(
                .backup, "iOS gave no extra time for adding photos: \(error.localizedDescription)"
            )
        }
    }

    @available(iOS 26.0, *)
    private func register() {
        guard !isRegistered else { return }
        isRegistered = true
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.identifier, using: .main
        ) { [weak self] task in
            let time = Granted(task)
            task.expirationHandler = { [weak self] in
                Task { @MainActor in
                    self?.ended(time)
                    // The app is suspended as soon as this is answered.
                    await BackgroundTransfers.shared.handBackToSystem()
                    time.finish(success: false)
                }
            }
            MainActor.assumeIsolated { self?.began(time) }
        }
    }

    @available(iOS 26.0, *)
    private func began(_ time: Granted) {
        // Finished already, before iOS got round to it.
        guard isAsking else {
            time.finish(success: true)
            return
        }
        isAsking = false
        granted = time
        time.show(fraction: latest.fraction, title: latest.title, subtitle: latest.subtitle)
    }

    private func ended(_ time: Granted) {
        guard granted === time else { return }
        granted = nil
        Diagnostics.shared.log(
            .backup, "the extra time for adding photos was ended, by iOS or from the Lock Screen"
        )
    }

    /// How far along everything is, for the Lock Screen.
    func show(fraction: Double, title: String, subtitle: String) {
        latest = (fraction, title, subtitle)
        if #available(iOS 26.0, *) {
            granted?.show(fraction: fraction, title: title, subtitle: subtitle)
        }
    }

    /// Everything is sent or given up on, or, without `success`, nothing more
    /// can go for now.
    func finish(success: Bool = true) {
        isAsking = false
        granted?.finish(success: success)
        granted = nil
        giveBack()
    }

    /// The app has been put away with files still to send. Borrows the half
    /// minute every app may ask for, unless iOS has granted more.
    func appWentToBackground() {
        guard granted == nil, borrowed == .invalid else { return }
        borrowed = UIApplication.shared.beginBackgroundTask(withName: "Adding photos") { [weak self] in
            self?.giveBack()
        }
    }

    func giveBack() {
        guard borrowed != .invalid else { return }
        UIApplication.shared.endBackgroundTask(borrowed)
        borrowed = .invalid
    }
}
#endif
