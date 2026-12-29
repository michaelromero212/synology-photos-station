#if os(iOS)
import Foundation
import UIKit
import os

/// Chunk transfers, routed to whichever session suits the moment.
///
/// The important property falls out of the protocol rather than this class: a
/// chunk that lands after iOS has terminated us is still recorded server-side,
/// so the next run's `probeUpload` comes back `.partial` with exactly the
/// chunks still missing. Nothing has to be replayed and nothing is lost.
///
/// Two ways in. `handOff` queues a chunk in one of iOS's background queues
/// (`Lane`) whatever the app is doing, so a whole file is in iOS's hands before
/// the app can be suspended. `upload` is the older, chunk-at-a-time path, kept
/// for backups that wait for the charger: an ordinary session while the app is
/// active, the background one only once it isn't.
final class BackgroundTransfers: NSObject {
    static let shared = BackgroundTransfers()

    /// Set by the app delegate when iOS relaunches us to report finished
    /// transfers; calling it is how we tell the system we're done.
    ///
    /// Behind the lock like everything else here, and for the same reason: it
    /// is written on the main thread by the delegate and taken again on
    /// URLSession's delegate queue, which is two threads touching one mutable
    /// reference. `@Sendable` is doing real work on this type — the closure
    /// genuinely crosses isolation domains — so it stays.
    ///
    /// One per background session: iOS may relaunch us for both queues, each
    /// with a handler of its own, and every one of them has to be called.
    private var _systemCompletionHandlers: [String: @Sendable () -> Void] = [:]

    func setSystemCompletionHandler(
        for identifier: String, _ handler: @escaping @Sendable () -> Void
    ) {
        guard let lane = Lane.allCases.first(where: { $0.identifier == identifier }) else {
            // Not a session of ours, so nothing of ours will ever call it.
            DispatchQueue.main.async { handler() }
            return
        }
        lock.lock()
        _systemCompletionHandlers[identifier] = handler
        lock.unlock()
        // Its events are delivered to the session, which has to exist for that.
        _ = session(lane)
    }

    /// Hands the handler over and forgets it, so it can only ever fire once.
    private func takeSystemCompletionHandler(for identifier: String?) -> (@Sendable () -> Void)? {
        guard let identifier else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return _systemCompletionHandlers.removeValue(forKey: identifier)
    }

    private let logger = Logger(subsystem: "com.michaelromero.FrameStation", category: "upload")
    private let lock = NSLock()

    /// A transfer, by the session that carries it as well as its number.
    ///
    /// A task identifier is only unique *within its session*, and there are two
    /// sessions — each numbers its tasks from one. Keyed on the number alone, a
    /// foreground chunk and a background chunk could share a slot: the second
    /// overwrote the first's continuation, which then never resumed, and the
    /// upload lane waiting on it waited for ever while the rest of the backup
    /// queued behind it. Caught on the simulator as "leaked its continuation"
    /// at the same instant two chunks both went out as task 1.
    private struct Key: Hashable {
        let session: ObjectIdentifier
        let task: Int

        init(_ session: URLSession, _ task: URLSessionTask) {
            self.session = ObjectIdentifier(session)
            self.task = task.taskIdentifier
        }
    }

    /// Who is waiting on each transfer, and how each wants to hear progress.
    ///
    /// More than one can wait on a transfer. The same photo saved twice is two
    /// files with the same bytes, and the NAS gives both one upload: the second
    /// lane finds the first one's chunk already in iOS's hands and waits on it
    /// too. With room for only one, the second replaced the first, whose lane
    /// then waited for ever ("leaked its continuation", 12-04).
    private var waiters: [Key: [UUID: Waiter]] = [:]

    private struct Waiter {
        let continuation: CheckedContinuation<(Data, URLResponse), any Error>
        let onProgress: (@Sendable (Int64) -> Void)?
    }
    /// Chunk tasks that finished with nobody waiting, kept briefly for a run
    /// that found the task a moment before it finished. See `completion(of:)`.
    private var unclaimed: [Key: Result<URLResponse, any Error>] = [:]
    /// Tasks replaced by `swap`: stopped on purpose, with
    /// their waiter and their file passed to the replacement.
    private var superseded: Set<Key> = []
    /// What took over from a chunk task: queued again from the front, or sent
    /// again after a refusal. So everyone who was waiting on the first finds
    /// the same second one. See `resend`.
    private var successors: [Key: ChunkTransfer] = [:]
    private var bodies: [Key: Data] = [:]
    private var _hasGrantedTime = false

    /// Whether iOS is letting the app run on behind another one, for as long
    /// as what was just added takes. See `AddingTime`.
    ///
    /// It changes who should carry a chunk. Anything handed to iOS from the
    /// background is discretionary, granted time or not, and on cellular it
    /// can sit there until there's Wi-Fi. The app itself is running, though,
    /// so it sends what comes up then on its own connection, at full speed.
    var hasGrantedTime: Bool {
        get { lock.withLock { _hasGrantedTime } }
        set { lock.withLock { _hasGrantedTime = newValue } }
    }

    /// Whether a file started now is better sent by the app itself than handed
    /// to iOS whole.
    func shouldCarryItself() async -> Bool {
        guard hasGrantedTime else { return false }
        return await MainActor.run { UIApplication.shared.applicationState == .background }
    }

    private var _bytesSent: Int64 = 0

    /// Every byte this app has put on the wire since launch, whichever upload
    /// it belonged to — what `BackupEngine` measures speed from.
    ///
    /// Counted here, from the delegate's own figure for each report, rather
    /// than from an upload's progress: that jumps ahead by whatever the NAS
    /// already had when an upload resumes, and a resumed video would read as
    /// a burst of impossible speed.
    var bytesSent: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return _bytesSent
    }

    /// Made once, under the lock — see `foregroundSession`.
    private var _foregroundSession: URLSession?
    private var _backgroundSessions: [Lane: URLSession] = [:]

    /// The two queues iOS sends our background uploads from.
    ///
    /// iOS sends a background session's uploads strictly in the order they
    /// were queued, and pays no attention to a task's priority. Measured on the
    /// simulator 12-04: three photos queued 18 s after a 417 MB video waited
    /// three minutes, for every one of its chunks, though each photo was marked
    /// high priority. On cellular, a 1.7 GB video would hold every photo queued
    /// after it for ten minutes and more. So a file that goes in one piece — a
    /// photo, a Live Photo's movie, a short clip — waits in a queue of its own,
    /// and the chunks of anything bigger in another. Each queue has its own
    /// connections, so a photo starts as soon as it's queued and shares the
    /// link with a video instead of waiting for it.
    enum Lane: CaseIterable, Sendable {
        case small
        case large

        var identifier: String {
            switch self {
            // The identifier from before there were two, so a transfer an
            // older build queued is still found and waited for.
            case .small: "com.michaelromero.FrameStation.upload"
            case .large: "com.michaelromero.FrameStation.upload.large"
            }
        }

        /// Connections to the NAS at once, where it speaks HTTP/1.1. iOS's own
        /// default, six (measured 12-04), splits a cellular link six ways, so
        /// each video chunk takes six times as long to land and a dropped
        /// connection throws away part of six. Four keeps the link full with
        /// less in flight. Photos are small and each waits for the NAS to file
        /// it, so they keep six. Over HTTP/2, which DSM's proxy speaks, each
        /// queue is one connection and these limits don't apply: iOS ran about
        /// seven chunks of a queue at once in the lab.
        var connections: Int {
            switch self {
            case .small: 6
            case .large: 4
            }
        }
    }

    /// Ordinary in-process session for foreground work.
    ///
    /// Behind the lock, not a `lazy var`. A lazy property is not safe to
    /// initialize from two threads at once, and the upload lanes reach for this
    /// concurrently: the first two chunks after launch each built a session of
    /// their own, both numbered their first task 1, and one lane lost its
    /// continuation. Two background sessions under one identifier would be
    /// worse still — iOS refuses the second outright.
    private var foregroundSession: URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let existing = _foregroundSession { return existing }
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        let created = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        _foregroundSession = created
        return created
    }

    private func session(_ lane: Lane) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let existing = _backgroundSessions[lane] { return existing }
        let configuration = URLSessionConfiguration.background(withIdentifier: lane.identifier)
        // Not discretionary: the user asked for a backup, and letting iOS defer
        // it indefinitely is how "backup is stuck" bug reports happen. The
        // BGProcessingTask already gates on power and network.
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.allowsCellularAccess = true
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        configuration.httpMaximumConnectionsPerHost = lane.connections
        let created = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        _backgroundSessions[lane] = created
        return created
    }

    /// Every task iOS holds for us, in either queue, with the session that
    /// holds it, and the chunks the app has taken back from it.
    private func backgroundTasks() async -> [ChunkTransfer] {
        var all: [ChunkTransfer] = await takenBack()
        for lane in Lane.allCases {
            let session = self.session(lane)
            all += await session.allTasks.map { ChunkTransfer(task: $0, session: session) }
        }
        return all
    }

    /// Starts the background sessions early so iOS can hand back any transfers
    /// that completed while we weren't running, and clears chunk files that no
    /// transfer is reading any more.
    func reconnect() {
        for lane in Lane.allCases { _ = session(lane) }
        Task.detached(priority: .utility) { await self.clearStaleChunkFiles() }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task.detached(priority: .userInitiated) {
                await self.promoteDeferredChunks()
                await self.retryStalledChunks(afterOutage: false)
            }
        }
    }

    /// Queues again, from the front, every chunk that was queued while the app
    /// was in the background and hasn't started.
    ///
    /// iOS treats those as discretionary and may hold them for Wi-Fi, even
    /// with the app open in front of them. A run keeps waiting on the same
    /// tasks, so they are swapped underneath it: the replacement takes over
    /// the old task's waiter, progress and file, and the old one is stopped.
    /// One that has already started sending is left alone.
    func promoteDeferredChunks() async {
        var promoted = 0
        for found in await backgroundTasks() {
            let task = found.task, session = found.session
            guard let tag = ChunkTag(task.taskDescription), tag.deferred,
                  task.state == .running || task.state == .suspended,
                  task.countOfBytesSent == 0,
                  let request = task.originalRequest
            else { continue }
            if swap(task, in: session, for: session, tag: tag, request: request) != nil {
                promoted += 1
            }
        }
        if promoted > 0 {
            logger.info("queued \(promoted) chunk(s) again from the front, so iOS sends them now")
            await MainActor.run { [promoted] in
                Diagnostics.shared.log(
                    .backup, "queued \(promoted) chunk(s) again now the app is open: queued from the background, iOS could have held them for Wi-Fi"
                )
            }
        }
    }

    /// Swaps a queued chunk for a new task, in the same session or another,
    /// which takes over everything about the old one. Nil for a chunk that
    /// isn't wanted or whose file has gone.
    private func swap(
        _ task: URLSessionTask, in session: URLSession, for carrier: URLSession,
        tag: ChunkTag, request: URLRequest, deferred: Bool = false
    ) -> ChunkTransfer? {
        if tag.backup && BackupSettings.pauseRequested { return nil }
        let file = ChunkTag.fileURL(uploadID: tag.uploadID, index: tag.index)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let replacement = carrier.uploadTask(with: request, fromFile: file)
        replacement.taskDescription = ChunkTag(
            uploadID: tag.uploadID, index: tag.index, deferred: deferred, backup: tag.backup
        ).description
        let next = ChunkTransfer(task: replacement, session: carrier)
        let old = Key(session, task)
        let new = Key(carrier, replacement)
        lock.withLock {
            superseded.insert(old)
            noteSuccessor(next, of: old)
            if let waiting = waiters.removeValue(forKey: old) { waiters[new] = waiting }
        }
        task.cancel()
        replacement.resume()
        return next
    }

    /// Sends the queued chunks now if iOS has left them for later, once the NAS
    /// is back or the app is opened.
    ///
    /// iOS tries a dropped background transfer again by itself, and waits twice
    /// as long each time: 1, 2, 4, 8, 16, then 32 seconds, on 12-29. After 40
    /// seconds without the NAS, nothing moved until 28 seconds after it was
    /// back, and a longer outage would mean a longer wait. The app knows better
    /// than that when to try. Only a queue where nothing at all has moved for a
    /// few seconds: in one that's going, the rest are only waiting their turn.
    ///
    /// A chunk that has all been sent may be waiting for the NAS to put the
    /// file together, and is left to it. Not `afterOutage`, though: what was
    /// said on that connection is lost, and iOS goes on counting the bytes.
    func retryStalledChunks(afterOutage: Bool) async {
        guard await isInFront() else { return }
        let before = await sentSoFar()
        guard !before.isEmpty else { return }
        try? await Task.sleep(for: .seconds(3))
        let after = await sentSoFar()
        let isMetered = await MainActor.run { BackupRuntime.shared.connection?.isMetered ?? false }
        // Not from the background, where these would become the discretionary
        // kind that `promoteDeferredChunks` is for.
        guard await isInFront() else { return }

        var again = 0
        for (lane, sent) in after where before[lane] == sent {
            let session = self.session(lane)
            let tasks = await session.allTasks.sorted { $0.taskIdentifier < $1.taskIdentifier }
            for task in tasks {
                guard let tag = ChunkTag(task.taskDescription),
                      task.state == .running || task.state == .suspended,
                      let request = task.originalRequest,
                      afterOutage || !Self.isAllSent(task),
                      // Held back on purpose: "Wi-Fi Only", and this isn't.
                      !isMetered || request.allowsExpensiveNetworkAccess
                else { continue }
                if swap(task, in: session, for: session, tag: tag, request: request) != nil {
                    again += 1
                }
            }
        }
        guard again > 0 else { return }
        logger.info("queued \(again) chunk(s) again that iOS was leaving for later")
        await MainActor.run { [again] in
            Diagnostics.shared.log(
                .backup, "queued \(again) chunk(s) again: nothing was moving, and iOS was waiting before its next try"
            )
        }
    }

    private static func isAllSent(_ task: URLSessionTask) -> Bool {
        task.countOfBytesSent > 0 && task.countOfBytesSent >= task.countOfBytesExpectedToSend
    }

    // MARK: - Taking a chunk back from iOS

    /// Takes chunks of manual uploads back from iOS, one at a time, while its
    /// queue stands still, and sends them on the app's own connection.
    ///
    /// iOS copes with one drop, and with an outage that ends. With a drop every
    /// few seconds it gets nowhere: it tries four chunks together, they share
    /// the link, none gets across in time, and it waits twice as long before
    /// trying the same four together again. On 12-29, with a cut every eight
    /// seconds, two videos were no further after eight minutes. One chunk with
    /// the link to itself does get across.
    ///
    /// The rest stay with iOS, so leaving the app loses nothing, and the one
    /// taken back returns to it then (`handBackToSystem`). Backup's chunks are
    /// left alone: nobody is waiting for them, and they have to be where Pause
    /// can find them (`cancelBackupChunks`).
    func watchForStalls(while isNeeded: @escaping @MainActor () -> Bool) async {
        var seen: [Lane: [Int: Int64]] = [:]
        /// Looks in a row at which nothing in a queue had moved.
        var stillFor: [Lane: Int] = [:]
        var isGoingWell = false
        while await isNeeded(), !Task.isCancelled {
            // Straight on to the next after one that got across.
            if !isGoingWell { try? await Task.sleep(for: .seconds(4)) }
            isGoingWell = false
            let now = await sentSoFar()
            let before = seen
            seen = now
            for lane in Lane.allCases {
                let isStill = now[lane]?.allSatisfy { before[lane]?[$0.key] == $0.value } ?? false
                stillFor[lane] = isStill ? stillFor[lane, default: 0] + 1 : 0
            }
            guard await canSendItself(), await takenBack().isEmpty else { continue }
            for lane in Lane.allCases where stillFor[lane, default: 0] > 0 {
                // Four looks is a quarter of a minute, long enough to doubt
                // that the NAS is still working on one that's all sent.
                guard let taken = await takeBack(
                    from: lane, evenAllSent: stillFor[lane, default: 0] >= 4
                ) else { continue }
                let response = try? await completion(of: taken) { _ in }
                isGoingWell = (response as? HTTPURLResponse).map {
                    (200..<300).contains($0.statusCode)
                } ?? false
                break
            }
        }
    }

    /// Whether the app is running and there's a NAS to send to.
    private func canSendItself() async -> Bool {
        let isOnline = await MainActor.run {
            BackupRuntime.shared.connection.map { $0.state == .online } ?? true
        }
        guard isOnline else { return false }
        if hasGrantedTime { return true }
        return await isInFront()
    }

    /// The chunk that has got least far, so that the least is sent twice.
    private func takeBack(from lane: Lane, evenAllSent: Bool) async -> ChunkTransfer? {
        let session = self.session(lane)
        let own = foregroundSession
        let candidates = await session.allTasks
            .filter { $0.state == .running || $0.state == .suspended }
            .filter { evenAllSent || !Self.isAllSent($0) }
            .sorted { ($0.countOfBytesSent, $0.taskIdentifier) < ($1.countOfBytesSent, $1.taskIdentifier) }
        for task in candidates {
            guard let tag = ChunkTag(task.taskDescription), !tag.backup,
                  let request = task.originalRequest,
                  let taken = swap(task, in: session, for: own, tag: tag, request: request)
            else { continue }
            logger.info("took chunk \(tag.index) back from iOS: its queue had stopped")
            return taken
        }
        return nil
    }

    /// The chunks the app is sending itself that iOS had before.
    private func takenBack() async -> [ChunkTransfer] {
        let own = foregroundSession
        return await own.allTasks.compactMap { task in
            // Backup's are the ones `upload` sends, which look after themselves.
            guard task.state != .completed, let tag = ChunkTag(task.taskDescription), !tag.backup
            else { return nil }
            return ChunkTransfer(task: task, session: own)
        }
    }

    /// Gives them back to iOS, which goes on sending after the app is
    /// suspended. For when that's about to happen.
    func handBackToSystem() async {
        guard !hasGrantedTime, await !isInFront() else { return }
        let queue = session(.large)
        for transfer in await takenBack() {
            guard let tag = ChunkTag(transfer.task.taskDescription),
                  let request = transfer.task.originalRequest
            else { continue }
            // Queued again when the app is next in front, if it's still there.
            _ = swap(
                transfer.task, in: transfer.session, for: queue,
                tag: tag, request: request, deferred: true
            )
        }
    }

    private func isInFront() async -> Bool {
        await MainActor.run { UIApplication.shared.applicationState != .background }
    }

    /// Which chunks each queue is holding and how much of each has gone, to see
    /// whether anything is moving. Only queues that hold some.
    private func sentSoFar() async -> [Lane: [Int: Int64]] {
        var all: [Lane: [Int: Int64]] = [:]
        for lane in Lane.allCases {
            for task in await session(lane).allTasks
            where ChunkTag(task.taskDescription) != nil && task.state != .completed {
                all[lane, default: [:]][task.taskIdentifier] = task.countOfBytesSent
            }
        }
        return all
    }

    // MARK: - Handing a whole file to iOS

    /// Queues one chunk in a background queue and returns it, to be awaited
    /// with `completion(of:)`.
    ///
    /// Always a background session, whatever the app is doing. That's the
    /// point: iOS sends a background-session task at full speed after the app
    /// is suspended *only if it was queued while the app was in front*. One
    /// queued from the background is discretionary whatever the session says,
    /// and iOS holds those for Wi-Fi and power. On 11-26 that turned a
    /// 1.74 GB video over cellular into five hours: the app queued two chunks
    /// at a time, so every chunk after the first two waited for a wake-up and
    /// then went out discretionary. Queuing every chunk of a file while the
    /// app is open hands the whole file to iOS at once.
    ///
    /// A task queued while the app *is* in the background is tagged so, so
    /// that the next time the app is in front it can be queued again at full
    /// priority. See `FileUpload.handOffChunks`.
    func handOff(
        _ request: URLRequest, fromFile fileURL: URL, uploadID: UUID, index: Int, lane: Lane, backup: Bool
    ) async -> ChunkTransfer {
        let deferred = await MainActor.run {
            UIApplication.shared.applicationState == .background
        }
        let session = self.session(lane)
        let task = session.uploadTask(with: request, fromFile: fileURL)
        task.taskDescription = ChunkTag(
            uploadID: uploadID, index: index, deferred: deferred, backup: backup
        ).description
        task.resume()
        return ChunkTransfer(task: task, session: session)
    }

    /// Queues a chunk again after it was refused or dropped, from the file it
    /// was first sent from, and returns the new transfer to wait for.
    ///
    /// Two lanes can be waiting on one chunk (see `waiters`) and both hear that
    /// it failed. The first to ask sends it; the other is given the same
    /// transfer. Nil when the caller has been told to stop meanwhile: once a
    /// pause has cancelled this upload's chunks, none may appear after it.
    ///
    /// By iOS, or by the app itself: when that's who sent it before, and when
    /// the app is running on in the background, since iOS would put it behind
    /// everything else. Never for backup: a chunk of that has to be where Pause
    /// can find it (`cancelBackupChunks`).
    func resend(_ failed: ChunkTransfer, fromFile fileURL: URL) async -> ChunkTransfer? {
        let inBackground = await MainActor.run {
            UIApplication.shared.applicationState == .background
        }
        let own = foregroundSession
        let queue = session(.large)
        let isRunningOn = inBackground && hasGrantedTime
        return lock.withLock { () -> ChunkTransfer? in
            guard !Task.isCancelled else { return nil }
            var latest = failed
            while let next = successors[Key(latest.session, latest.task)] { latest = next }
            if latest.task !== failed.task,
               latest.task.state == .running || latest.task.state == .suspended {
                return latest
            }
            guard let request = latest.task.originalRequest,
                  let tag = ChunkTag(latest.task.taskDescription)
            else { return nil }
            let carrier: URLSession
            if latest.session === own {
                carrier = !inBackground || isRunningOn ? own : queue
            } else {
                carrier = isRunningOn && !tag.backup ? own : latest.session
            }
            let task = carrier.uploadTask(with: request, fromFile: fileURL)
            // Whoever owned the last one owns this one: see `outstandingChunks`.
            task.taskDescription = ChunkTag(
                uploadID: tag.uploadID, index: tag.index,
                deferred: inBackground && carrier !== own, backup: tag.backup
            ).description
            let next = ChunkTransfer(task: task, session: carrier)
            noteSuccessor(next, of: Key(latest.session, latest.task))
            task.resume()
            return next
        }
    }

    /// Called with the lock held.
    private func noteSuccessor(_ next: ChunkTransfer, of old: Key) {
        // Bounded, as `unclaimed` is. Losing the record only means two lanes
        // waiting on one chunk could each send it, and the NAS takes either.
        // Room for every 4 MB chunk of a 16 GB video.
        if successors.count > 4096 { successors.removeAll() }
        successors[old] = next
    }

    /// The chunks of one upload that iOS is still sending, by index.
    ///
    /// What makes queuing a whole file safe across a relaunch: the app may be
    /// killed with half a video still in iOS's hands, and the next run's probe
    /// lists those chunks as missing. Sending them again would spend the data
    /// twice, so they're found here and waited for instead.
    func outstandingChunks(uploadID: UUID, missing: Set<Int>, backup: Bool) async -> [Int: ChunkTransfer] {
        var found: [Int: ChunkTransfer] = [:]
        for transfer in await backgroundTasks() {
            let task = transfer.task
            guard task.state != .completed, let tag = ChunkTag(task.taskDescription),
                  tag.uploadID == uploadID, missing.contains(tag.index), found[tag.index] == nil
            else { continue }
            // Both senders share one file. A manual waiter takes ownership
            // so Pause leaves it alone. Backup never takes ownership back.
            if !backup, tag.backup {
                task.taskDescription = ChunkTag(
                    uploadID: uploadID, index: tag.index, deferred: tag.deferred, backup: false
                ).description
            }
            found[tag.index] = transfer
        }
        return found
    }

    /// Waits for a chunk task to finish, whether this run queued it or found
    /// it already in iOS's hands.
    ///
    /// A found task may finish while this is being set up. The waiter goes in
    /// first, under the lock, and the task's state is read after: if it had
    /// already finished, its delegate call found no one to tell, and this
    /// answers from the task itself. The lock makes sure each waiter is
    /// answered once.
    ///
    /// Canceling the caller ends the wait, not the transfer: the chunk stays
    /// in iOS's hands, still queued from the front, for the next run to find.
    /// Stopping the transfer is `cancel(uploadID:backup:)`, for when nobody wants the
    /// file any more.
    func completion(
        of transfer: ChunkTransfer, onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> URLResponse {
        let first = Key(transfer.session, transfer.task)
        let id = UUID()
        let (_, response) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<(Data, URLResponse), any Error>) in
                lock.lock()
                // Swapped for another since the caller found it. The first will
                // never be heard from again: see `swap`.
                var latest = transfer
                while let next = successors[Key(latest.session, latest.task)] { latest = next }
                let task = latest.task
                let key = Key(latest.session, task)
                if let finished = unclaimed.removeValue(forKey: key) {
                    lock.unlock()
                    continuation.resume(with: finished.map { (Data(), $0) })
                    return
                }
                waiters[key, default: [:]][id] = Waiter(
                    continuation: continuation, onProgress: onProgress
                )
                lock.unlock()
                // Cancelled before the waiter went in, so the handler below
                // has already run and found nothing to end.
                if Task.isCancelled {
                    stopWaiting(key, id)?.resume(throwing: CancellationError())
                    return
                }
                guard task.state == .completed else { return }
                lock.lock()
                let waiting = waiters.removeValue(forKey: key) ?? [:]
                bodies.removeValue(forKey: key)
                lock.unlock()
                for waiter in waiting.values {
                    if let error = task.error {
                        waiter.continuation.resume(throwing: error)
                    } else if let response = task.response {
                        waiter.continuation.resume(returning: (Data(), response))
                    } else {
                        waiter.continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
            }
        } onCancel: {
            stopWaiting(first, id)?.resume(throwing: CancellationError())
        }
        return response
    }

    /// Takes one waiter off a transfer, if nothing has answered it yet.
    private func stopWaiting(
        _ key: Key, _ id: UUID
    ) -> CheckedContinuation<(Data, URLResponse), any Error>? {
        lock.lock()
        defer { lock.unlock() }
        // Promotion may have moved this waiter to a different task.
        let owner = waiters[key]?[id] != nil ? key : waiters.first { $0.value[id] != nil }?.key
        guard let owner else { return nil }
        let waiter = waiters[owner]?.removeValue(forKey: id)
        if waiters[owner]?.isEmpty == true { waiters.removeValue(forKey: owner) }
        return waiter?.continuation
    }

    /// A manual upload can have the very same upload ID. Old descriptions
    /// have no owner, so backup never cancels them either.
    func cancel(uploadID: UUID, backup: Bool) async {
        for transfer in await backgroundTasks() {
            if let tag = ChunkTag(transfer.task.taskDescription),
               tag.uploadID == uploadID, tag.backup == backup {
                transfer.task.cancel()
            }
        }
    }

    @MainActor
    func cancelBackupChunks(if stillNeeded: () -> Bool) async {
        let tasks = await backgroundTasks()
        guard stillNeeded() else { return }
        for transfer in tasks where ChunkTag(transfer.task.taskDescription)?.backup == true {
            transfer.task.cancel()
        }
    }

    /// Deletes chunk files that no task in iOS's hands is reading.
    ///
    /// A chunk's file is deleted when its task finishes, but only if the app
    /// is there to hear it. Killed with a video queued, the app relaunches to
    /// find the files of every chunk that finished meanwhile. Only files older
    /// than a few minutes go, so nothing being written right now is touched.
    func clearStaleChunkFiles() async {
        let live = Set(await backgroundTasks().compactMap {
            ChunkTag($0.task.taskDescription).map { ChunkTag.fileURL(uploadID: $0.uploadID, index: $0.index).lastPathComponent }
        })
        let fm = FileManager.default
        let folder = fm.temporaryDirectory
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys
        ) else { return }
        let cutoff = Date().addingTimeInterval(-10 * 60)
        var removed = 0
        for file in files where file.lastPathComponent.hasPrefix(ChunkTag.filePrefix) {
            guard !live.contains(file.lastPathComponent),
                  let modified = try? file.resourceValues(forKeys: Set(keys)).contentModificationDate,
                  modified < cutoff
            else { continue }
            if (try? fm.removeItem(at: file)) != nil { removed += 1 }
        }
        if removed > 0 { logger.info("cleared \(removed) chunk file(s) no transfer was reading") }
    }

    /// Which session to hand this transfer to.
    ///
    /// The background one only once the app is actually in the background. A
    /// moment of `.inactive` — Control Center pulled down, a banner tapped, the
    /// app switcher — used to send that chunk out of process in the middle of a
    /// burst, for no gain: the app is still running and will be again in a
    /// second. The same goes for the time iOS grants (`hasGrantedTime`).
    private func transport() async -> URLSession {
        guard !hasGrantedTime else { return foregroundSession }
        let background = await MainActor.run {
            UIApplication.shared.applicationState == .background
        }
        return background ? session(.small) : foregroundSession
    }

    /// Sends one chunk, waiting for it while the app is alive.
    ///
    /// If we're killed mid-flight the continuation dies with us and the upload
    /// still completes — the next probe reconciles. That's why this is safe to
    /// await rather than needing durable per-chunk bookkeeping.
    func upload(
        _ request: URLRequest,
        fromFile fileURL: URL,
        tag: ChunkTag,
        shouldContinue: (@Sendable () async -> Bool)?,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> (Data, URLResponse) {
        let carrier = await transport()
        let task = carrier.uploadTask(with: request, fromFile: fileURL)
        let key = Key(carrier, task)
        var watcher: Task<Bool, Never>?
        defer { watcher?.cancel() }
        do {
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                waiters[key] = [UUID(): Waiter(continuation: continuation, onProgress: onProgress)]
                lock.unlock()
                if let shouldContinue {
                    task.taskDescription = tag.description
                    // Keep watching even if another chunk stopped the group.
                    // Only the delegate resumes this continuation, including
                    // when URLSession cancellation races a normal completion.
                    watcher = Task {
                        while !Task.isCancelled {
                            do { try await Task.sleep(for: .seconds(1)) }
                            catch { return false }
                            if await !shouldContinue(), !Task.isCancelled {
                                task.cancel()
                                return true
                            }
                        }
                        return false
                    }
                }
                task.resume()
            }
        } catch {
            watcher?.cancel()
            if await watcher?.value == true { throw UploadError.pausedByCaller }
            throw error
        }
    }
}

extension BackgroundTransfers: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        bodies[Key(session, dataTask), default: Data()].append(data)
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        // iOS reports upload progress here and nowhere else; there is no
        // polling equivalent.
        lock.lock()
        let reporters = waiters[Key(session, task)]?.values.compactMap(\.onProgress) ?? []
        _bytesSent += bytesSent
        lock.unlock()
        for report in reporters { report(totalBytesSent) }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
        let key = Key(session, task)
        lock.lock()
        // Replaced by `swap`, which handed its waiter and its
        // file to the replacement. Nothing of it is left to tidy.
        if superseded.remove(key) != nil {
            bodies.removeValue(forKey: key)
            lock.unlock()
            return
        }
        let waiting = waiters.removeValue(forKey: key) ?? [:]
        let body = bodies.removeValue(forKey: key) ?? Data()
        lock.unlock()

        // No waiter means we were relaunched after this finished, or a run is
        // about to adopt it (see `completion(of:)`, which reads the task's own
        // state for that case). Either way the server has the chunk, or the
        // next probe says it doesn't. Its file is done with only if no run is
        // about to wait on it, which a finished task can no longer be.
        guard !waiting.isEmpty else {
            if let error { logger.error("background chunk failed: \(error.localizedDescription)") }
            if let tag = ChunkTag(task.taskDescription) {
                try? FileManager.default.removeItem(
                    at: ChunkTag.fileURL(uploadID: tag.uploadID, index: tag.index)
                )
                let outcome: Result<URLResponse, any Error>
                if let error {
                    outcome = .failure(error)
                } else if let response = task.response {
                    outcome = .success(response)
                } else {
                    outcome = .failure(URLError(.badServerResponse))
                }
                lock.lock()
                // Bounded: nearly all of these are chunks that finished while
                // the app was away, which nobody will ever ask about.
                if unclaimed.count > 512 { unclaimed.removeAll() }
                unclaimed[key] = outcome
                lock.unlock()
            }
            return
        }
        for waiter in waiting.values {
            if let error {
                waiter.continuation.resume(throwing: error)
            } else if let response = task.response {
                waiter.continuation.resume(returning: (body, response))
            } else {
                waiter.continuation.resume(throwing: URLError(.badServerResponse))
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // Must be called on the main thread, and must be called, or iOS
        // penalises the app's future background time.
        let handler = takeSystemCompletionHandler(for: session.configuration.identifier)
        DispatchQueue.main.async { handler?() }
    }
}
/// A chunk in iOS's hands, with the session that holds it: a task's number is
/// only unique within its session, so waiting on one takes both.
struct ChunkTransfer: Sendable {
    let task: URLSessionTask
    fileprivate let session: URLSession
}

/// What a chunk task carries in its `taskDescription`, so a relaunched app can
/// tell which upload and which chunk iOS is still sending, and where its file
/// is. Plain text: `fs-chunk <upload id> <index>`, with ` deferred` when it was
/// queued in the background and a trailing backup flag for automatic uploads.
struct ChunkTag: Equatable {
    static let filePrefix = "fs-chunk-"
    private static let marker = "fs-chunk"

    let uploadID: UUID
    let index: Int
    /// Queued from the background, which iOS treats as discretionary: on
    /// cellular it can wait hours for Wi-Fi. Queued again from the front.
    let deferred: Bool
    let backup: Bool

    init(uploadID: UUID, index: Int, deferred: Bool, backup: Bool) {
        self.uploadID = uploadID
        self.index = index
        self.deferred = deferred
        self.backup = backup
    }

    init?(_ description: String?) {
        guard let parts = description?.split(separator: " "),
              parts.count >= 3, parts[0] == Self.marker,
              let uploadID = UUID(uuidString: String(parts[1])),
              let index = Int(parts[2])
        else { return nil }
        let flags = parts.dropFirst(3)
        self.init(uploadID: uploadID, index: index, deferred: flags.contains("deferred"),
                  backup: flags.contains("backup"))
    }

    var description: String {
        "\(Self.marker) \(uploadID.uuidString) \(index)" + (deferred ? " deferred" : "") + (backup ? " backup" : "")
    }

    /// Where a chunk's bytes wait for iOS to send them. In the temporary
    /// directory, never beside the source: see `FileUpload.sendChunks`.
    static func fileURL(uploadID: UUID, index: Int) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(filePrefix)\(uploadID)-\(index)")
    }
}
#endif
