#if os(iOS)
import Foundation
import SwiftData
import UIKit

/// The one backup engine this process has, whether the app is on screen or iOS
/// launched it in the background.
///
/// The engine used to be built by the tab view, so it existed only once the app
/// had drawn a screen. When iOS woke a closed app for a background window, or
/// for the NAS's nudge, it drew nothing: there was no engine, the wake-up did
/// nothing, and a window that found nothing never booked the next one. Backup
/// in the background stopped whenever iOS had quit the app, until someone
/// opened it. Built here, it's there for whichever needs it first, and the
/// screen adopts the same one — two engines on one queue would claim the same
/// photos twice.
@MainActor
final class BackupRuntime {
    static let shared = BackupRuntime()

    private(set) var engine: BackupEngine?
    private(set) var connection: ConnectionMonitor?
    /// Reads photos for curated albums. Here for the same reason the engine is:
    /// iOS can launch the app just to read, with no screen to build one, and a
    /// second beside the screen's would read the same photos twice.
    private(set) var curation: CurationRunner?

    /// What else a reconnect restarts, beyond backup. The screen sets it for
    /// curation. A background window that loses the NAS just ends, and the next
    /// one tries again.
    var onReconnect: (@MainActor () async -> Void)?

    private var restoring: Task<Void, Never>?

    private init() {}

    /// The engine for this session, built the first time anybody asks.
    func engine(session: AppSession, settings: BackupSettings) -> BackupEngine {
        if let engine { return engine }
        let container = BackupStore.container
        // Before anything reads the ledger: it may belong to whoever was signed
        // in last. See `BackupAccount.adopt`.
        if let userID = session.user?.id {
            BackupAccount.adopt(userID: userID, container: container)
        }
        // The monitor must not retain the session: it outlives any one use of
        // it, and the session is the app's for as long as the app runs.
        let monitor = ConnectionMonitor { [weak session] in session?.client }
        monitor.start()
        let created = BackupEngine(
            container: container, session: session, settings: settings, connection: monitor
        )
        // Picking up where the outage stopped it. Waiting for the next
        // background window instead would mean a phone that reconnects on the
        // sofa does nothing until iOS decides to wake us. `start()` checks the
        // settings itself, so this can't send with backup switched off.
        monitor.onReconnect = { [weak created, weak self, weak session] in
            // First, since the backup's run is waited for.
            session?.pendingUploads.checkNow()
            Task.detached(priority: .userInitiated) {
                await BackgroundTransfers.shared.retryStalledChunks(afterOutage: true)
            }
            await created?.start()
            await self?.onReconnect?()
        }
        // And where leaving Wi-Fi stopped it. That isn't a reconnect: the NAS
        // was reachable throughout, over cellular.
        monitor.onUnmetered = { [weak created] in
            await created?.networkBecameUnmetered()
        }
        // Before the first grid draws, and whether or not backup is on: this is
        // what lets a tile whose thumbnail the NAS hasn't made yet be drawn from
        // the copy still on the phone. See `LocalOriginals`.
        created.seedLocalOriginals()
        if settings.enabled { created.enableBackgroundRuns() }
        connection = monitor
        engine = created
        curation = CurationRunner(
            session: session, connection: monitor,
            isBackingUp: { [weak created] in created?.isRunning ?? false }
        )
        return created
    }

    /// Lets go of the engine when its account signs out, so whoever signs in
    /// next gets one built for their own ledger. Called before the session lets
    /// go of its connection; see `BackupEngine.retire`.
    func discard() {
        engine?.retire()
        engine = nil
        connection = nil
        onReconnect = nil
        curation?.stop()
        curation = nil
        CurationScheduler.cancel()
    }

    /// A wake-up from iOS or from the NAS. Answers whether anything moved.
    ///
    /// A closed app launched in the background has drawn nothing, so nothing
    /// has restored the sign-in either. The restore here is the same one
    /// launch runs, and the screen, if it appears later, finds it done.
    func wake() async -> Bool {
        let settings = BackupSettings.load()
        guard settings.enabled, !BackupSettings.pauseRequested else { return false }
        // The next window, booked before anything can go wrong with this one.
        // It used to be booked only at the end of a run that got that far, so
        // a wake-up that found the sign-in unreadable, or a window iOS ended
        // early, was the last one there was until the app was opened.
        BackupScheduler.schedule(requiresPower: settings.chargingOnly)
        let session = AppSession.shared
        guard await isSignedIn(session) else {
            Diagnostics.shared.log(.backup, "woken to back up, but not signed in")
            return false
        }
        return await engine(session: session, settings: settings).runInBackground()
    }

    /// Restores the sign-in if nothing has yet. iOS can launch the app for
    /// backup and for reading photos at once, and both wait for one restore.
    private func isSignedIn(_ session: AppSession) async -> Bool {
        if session.phase == .launching {
            let restore = restoring ?? Task { _ = await session.restore() }
            restoring = restore
            await restore.value
            restoring = nil
        }
        return session.phase == .connected
    }

    /// A window from iOS to read photos in, while the device charges. Whether
    /// or not backup is on.
    func readPhotos() async {
        // Booked first, as in `wake`, so a window that goes wrong isn't the
        // last one.
        CurationScheduler.schedule(caughtUp: false)
        let session = AppSession.shared
        guard await isSignedIn(session) else {
            Diagnostics.shared.log(.measurement, "Curation: woken to read photos, but not signed in")
            return
        }
        _ = engine(session: session, settings: BackupSettings.load())
        guard let curation else { return }
        Diagnostics.shared.log(.measurement, "Curation: woken by iOS to read photos")
        await curation.runInBackground()
        // Signed out meanwhile, which canceled the booking.
        guard self.curation === curation else { return }
        curation.bookWindow()
    }

    /// The window ended. Someone opening the app ends it too, and then the
    /// reading goes on in front of them.
    func stopReadingPhotos() {
        guard UIApplication.shared.applicationState != .active else { return }
        curation?.stop()
    }
}

/// The durable backup queue, opened once for the whole process. On-disk because
/// the engine must survive being killed mid-run — see `BackupQueue`.
@MainActor
enum BackupStore {
    static let container: ModelContainer = {
        // SwiftData puts its store in Application Support, and iOS does not
        // create that directory for you — only `Library` itself. On a fresh
        // install the store therefore fails to open, CoreData dumps a few
        // hundred lines of filesystem diagnostics walking the tree looking for
        // somewhere writable, and *then* recovers by creating the directory it
        // needed all along. The store ends up fine; the log looks like the app
        // is broken. Creating it first skips the whole performance.
        if let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first {
            try? FileManager.default.createDirectory(
                at: support, withIntermediateDirectories: true
            )
        }
        do { return try ModelContainer(for: BackupItem.self, ManualUpload.self) }
        catch {
            // Degraded, never dead.
            //
            // This was a `fatalError`, which made an unopenable queue a phone
            // that cannot start its photo library at all — the one outcome
            // worse than losing the queue. A store can fail to open for
            // reasons that have nothing to do with the photographs: a disk
            // full at the wrong moment, a schema the app can't migrate, a file
            // left unreadable by a restore.
            //
            // An in-memory container keeps every other part of the app
            // working: browsing, uploading by hand, shared albums, playback.
            // Only the durable queue is lost, and it rebuilds itself from the
            // photo library on the next scan.
            Diagnostics.shared.log(
                .launch, "backup queue unavailable, running in memory: \(error)"
            )
            do {
                return try ModelContainer(
                    for: BackupItem.self, ManualUpload.self,
                    configurations: ModelConfiguration(isStoredInMemoryOnly: true)
                )
            } catch {
                fatalError("Could not open even an in-memory queue: \(error)")
            }
        }
    }()
}
#endif
