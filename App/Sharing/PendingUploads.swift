#if os(iOS)
import FrameStationAPI
import FrameStationKit
import Foundation
import Observation
import Photos
import SwiftData

/// Photos that are on their way to a space but not there yet.
///
/// The grid used to have no idea these existed. Backup had its own queue and
/// drew its own tiles from it; sharing straight from the library had nothing —
/// the picker held the screen behind a progress bar until the last byte landed,
/// and only then let go. Share a four-minute video and you watched a progress
/// bar, then arrived at a gray square, and the photograph appeared some seconds
/// after that when the NAS finished rendering it.
///
/// So the upload moves here, out of the sheet's lifetime, and the sheet closes
/// as soon as it has handed the work over. The grid draws each queued item from
/// the phone's own library immediately — the picture is already on the device,
/// which is the whole reason waiting for the server to send it back was silly —
/// with a badge saying where it has got to.
///
/// One registry for the app rather than one per grid: an upload outlives the
/// view that started it, and has to be visible from the destination as well as
/// the source.
///
/// A photo stays here until it's on the NAS or can't be sent. Losing the
/// connection is neither: its tile waits, and it goes when the NAS answers
/// again (`ServerWait`). One that really can't be sent is kept in `failures`,
/// for `UploadFailurePill` to say so and offer to try again. See `AddRetry` for
/// which is which.
@Observable
@MainActor
final class PendingUploads {
    struct Item: Identifiable {
        let id = UUID()
        let localIdentifier: String
        let capturedAt: Date
        let spaceID: UUID
        var state: UploadState
        /// Who else wants to know where it landed, when it's being tried again
        /// after the batch it came in has been answered: the album it was
        /// picked for. See `upload`.
        fileprivate var lateLanding: LateLanding?
    }

    /// Told where photos landed, once they have.
    typealias LateLanding = @MainActor ([UUID]) -> Void

    private(set) var items: [Item] = []

    /// A photo that couldn't be sent, until someone tries it again or lets it
    /// go. These used to drop out of the grid without a word.
    struct Failure: Identifiable {
        let id = UUID()
        let localIdentifier: String
        let capturedAt: Date
        let spaceID: UUID
        let reason: String
        fileprivate var lateLanding: LateLanding?
    }

    private(set) var failures: [Failure] = []

    /// A photograph that has just reached the NAS, from this queue or from
    /// backup, held as a tile until the grid has the server's copy of it.
    ///
    /// Without this a tile vanished the moment its upload committed and came
    /// back a moment later as the server's copy — and with several uploads in
    /// flight, a refresh prompted by one of them could bring in the server's
    /// copy of another while its own tile was still up, so four photos
    /// briefly showed as five or six. Now the tile stays, shows it is safe,
    /// and the grid swaps it for the real photograph in the same place. See
    /// `TimelineView.stillQueued`, which does the swapping.
    struct Landed {
        /// The upload's own identity — what the server hands back as the
        /// item's `sourceLocalID`, which is how the grid recognizes the swap.
        let localIdentifier: String
        let capturedAt: Date
        let spaceID: UUID
        fileprivate let token = UUID()
    }

    private(set) var landed: [Landed] = []

    /// How long a landed tile may stand in before it is let go regardless. The
    /// server's copy is normally in the grid within a second or two; this only
    /// matters for a day the grid hasn't loaded, where there is nothing to
    /// swap with and the day's placeholders account for the photograph instead.
    private static let landedGrace: Duration = .seconds(60)

    /// Bumped whenever a batch finishes, so a grid can refresh once at the end
    /// rather than after each item.
    private(set) var completedBatches = 0
    /// Bumped as each item lands, so a grid can close the gap between a pending
    /// tile retiring and its server row arriving without waiting for the whole
    /// batch. Readers debounce it — see `TimelineView.scheduleLandingRefresh`.
    private(set) var completedItems = 0

    /// Where the queue is written down. Set once, at launch.
    ///
    /// Optional because this object is built with the session, long before the
    /// SwiftData container exists — and because an unopenable store must
    /// degrade to the old in-memory behavior rather than take the app with it.
    /// Everything below works either way; without a context the queue simply
    /// does not survive termination, which is exactly where this started.
    private var context: ModelContext?

    private var client: FrameStationClient?
    /// Moves on when the account signs out, so what was in progress for it is
    /// left alone when it returns.
    private var generation = 0

    /// Adopts the store and picks up anything a previous run left behind.
    ///
    /// The resume is the whole point. A share of two hundred photos that was
    /// interrupted by iOS reclaiming the app used to leave nothing at all —
    /// no record of what was outstanding, and no way to finish it. Now the
    /// rows are still there and the batch carries on.
    ///
    /// Called at every sign-in, which is also what sends the photos that were
    /// turned away for want of one.
    func attach(container: ModelContainer, client: FrameStationClient) {
        self.client = client
        defer {
            queueAgain { $0.reason == Self.signInReason }
            startLanes()
        }
        guard context == nil else { return }
        let context = ModelContext(container)
        self.context = context

        // Anything left `uploading` was in flight when we died. Back to
        // pending: the server keeps the chunks it already accepted, so the
        // probe resumes from there rather than starting the file again.
        let rows = (try? context.fetch(FetchDescriptor<ManualUpload>())) ?? []
        guard !rows.isEmpty else { return }
        for row in rows where row.state == .uploading { row.state = .pending }
        try? context.save()

        enqueue(rows.filter { $0.state != .failed }.map {
            Item(localIdentifier: $0.localIdentifier, capturedAt: $0.capturedAt,
                 spaceID: $0.spaceID, state: .pending)
        })
        failures = rows.filter { $0.state == .failed }.map {
            Failure(localIdentifier: $0.localIdentifier, capturedAt: $0.capturedAt,
                    spaceID: $0.spaceID, reason: $0.lastError ?? "")
        }
    }

    /// Lets go of everything when its account signs out. What was still to go
    /// stays written down, for the same person signing back in; for anyone else
    /// it's cleared (`BackupAccount.adopt`).
    func detach() {
        generation += 1
        lanes = 0
        claimed.removeAll()
        sent.removeAll()
        fractions.removeAll()
        client = nil
        context = nil
        items.removeAll()
        failures.removeAll()
        placed.removeAll()
        gaveUp.removeAll()
        queuedInRun = 0
        finishedInRun = 0
        isWaitingForServer = false
        server.stop()
        time.finish(success: false)
        let waiting = watchers
        watchers.removeAll()
        for watcher in waiting { watcher.done.resume() }
    }

    /// What is still on its way into one space, in capture order.
    func items(in spaceID: UUID) -> [Item] {
        items.filter { $0.spaceID == spaceID }
    }

    /// What has just arrived in one space. See `Landed`.
    func landed(in spaceID: UUID) -> [Landed] {
        landed.filter { $0.spaceID == spaceID }
    }

    /// Records a photograph that has just reached the NAS — called by this
    /// queue and by backup, before either lets go of its own tile, so there is
    /// never a moment with neither.
    func noteLanded(_ localIdentifier: String, capturedAt: Date, spaceID: UUID) {
        let entry = Landed(
            localIdentifier: localIdentifier, capturedAt: capturedAt, spaceID: spaceID
        )
        landed.removeAll { $0.spaceID == spaceID && $0.localIdentifier == localIdentifier }
        landed.append(entry)
        Task { [weak self] in
            try? await Task.sleep(for: Self.landedGrace)
            self?.landed.removeAll { $0.token == entry.token }
        }
    }

    func isEmpty(in spaceID: UUID) -> Bool {
        !items.contains { $0.spaceID == spaceID }
    }

    // MARK: - Running a batch

    /// Uploads `assets` into `space`, keeping the grid informed as it goes.
    ///
    /// Runs a bounded pool of `UploadConcurrency.maxLanes` lanes — the same size
    /// the backup queue uses — so a share of several videos moves a few at a
    /// time instead of single-file, while the bound keeps it from saturating
    /// home wifi for the rest of the house. (It used to be serial "to match the
    /// backup queue"; the backup queue went parallel, so this follows.)
    ///
    /// Returns how many failed, and where the rest landed, for whoever wants
    /// to say so or to do something with exactly those photos. That's when the
    /// last of them has landed or been given up on, so it can be after an
    /// outage of any length. One that failed and goes through later, from Try
    /// Again, is told to `lateLanding` by itself.
    @discardableResult
    func upload(
        _ assets: [PHAsset], to space: SpaceDTO, client: FrameStationClient,
        lateLanding: LateLanding? = nil
    ) async -> Batch {
        guard !assets.isEmpty else { return Batch(failed: 0, placements: []) }
        self.client = client
        let queued = assets.map {
            Item(
                localIdentifier: $0.localIdentifier,
                capturedAt: $0.creationDate ?? Date(),
                spaceID: space.id,
                state: .pending
            )
        }
        for item in queued {
            // Picked again after it had failed: this is its new try.
            failures.removeAll {
                $0.localIdentifier == item.localIdentifier && $0.spaceID == item.spaceID
            }
        }
        // Written down before a byte moves, so an interruption leaves a record
        // rather than a gap.
        if let context {
            for item in queued {
                context.insert(
                    ManualUpload(
                        localIdentifier: item.localIdentifier,
                        spaceID: item.spaceID,
                        capturedAt: item.capturedAt
                    )
                )
            }
            try? context.save()
        }
        enqueue(queued)
        // Not for a photo or two, which are gone before the app could be: the
        // Lock Screen is for work someone might wonder about.
        if assets.count > 10 || assets.contains(where: { $0.mediaType == .video }) {
            time.ask(title: progressTitle, subtitle: progressSubtitle)
        }
        startLanes()

        await settled(Set(queued.map(\.id)))
        completedBatches += 1
        let failed = Set(queued.map(\.id)).intersection(gaveUp).count
        gaveUp.subtract(queued.map(\.id))
        for item in queued {
            guard let index = failures.firstIndex(where: {
                $0.localIdentifier == item.localIdentifier && $0.spaceID == item.spaceID
            }) else { continue }
            failures[index].lateLanding = lateLanding
        }
        return Batch(
            failed: failed,
            placements: queued.compactMap { placed.removeValue(forKey: $0.id) }
        )
    }

    /// What one batch did.
    struct Batch {
        let failed: Int
        /// Where its photos landed in the space, in the order they were picked.
        let placements: [UUID]
    }

    /// Sends the ones that couldn't be sent once more, from the start of their
    /// tries.
    func tryAgain() {
        queueAgain { _ in true }
        time.ask(title: progressTitle, subtitle: progressSubtitle)
        startLanes()
    }

    private func queueAgain(where isWanted: (Failure) -> Bool) {
        let again = failures.filter(isWanted)
        guard !again.isEmpty else { return }
        failures.removeAll(where: isWanted)
        for failure in again {
            guard let row = row(localIdentifier: failure.localIdentifier, spaceID: failure.spaceID)
            else { continue }
            row.attempts = 0
            row.state = .pending
        }
        try? context?.save()
        enqueue(again.map {
            Item(localIdentifier: $0.localIdentifier, capturedAt: $0.capturedAt,
                 spaceID: $0.spaceID, state: .pending, lateLanding: $0.lateLanding)
        })
    }

    private static let signInReason = "Sign in again to add them."

    /// Forgets the ones that couldn't be sent. They're still in Photos.
    func dismissFailures() {
        for failure in failures {
            forget(localIdentifier: failure.localIdentifier, spaceID: failure.spaceID)
        }
        failures.removeAll()
    }

    // MARK: - While the app comes and goes

    /// Looks for the NAS now rather than at the next check: the network is
    /// back, or somebody has opened the app.
    func checkNow() { server.checkNow() }

    func appBecameActive() {
        time.giveBack()
        checkNow()
    }

    func appWentToBackground() {
        guard !items.isEmpty else { return }
        time.appWentToBackground()
        Task { await BackgroundTransfers.shared.handBackToSystem() }
    }

    private let server = ServerWait()
    private let time = AddingTime()

    private func serverAnswers() async -> Bool {
        if let connection = BackupRuntime.shared.connection {
            return await connection.confirmReachable()
        }
        guard let client else { return false }
        do {
            _ = try await client.health()
            return true
        } catch {
            return TransferFailure.classify(error) != .unreachable
        }
    }

    // MARK: - Who is waiting for what

    /// Batches waiting for the last of their photos to land or be given up on.
    @ObservationIgnored private var watchers: [Watcher] = []
    /// Where the photos of a waiting batch have landed, by item. Only theirs: a
    /// photo resumed at launch has nobody waiting for it, and keeping its
    /// placement would only grow this.
    @ObservationIgnored private var placed: [UUID: UUID] = [:]
    /// And the ones of theirs that failed.
    @ObservationIgnored private var gaveUp: Set<UUID> = []

    private struct Watcher {
        var ids: Set<UUID>
        let done: CheckedContinuation<Void, Never>
    }

    private func settled(_ ids: Set<UUID>) async {
        await withCheckedContinuation { watchers.append(Watcher(ids: ids, done: $0)) }
    }

    private func isWatched(_ id: UUID) -> Bool {
        watchers.contains { $0.ids.contains(id) }
    }

    /// An item is finished with, one way or the other: its tile retires and
    /// whoever was waiting for it hears.
    private func settle(_ item: Item) {
        items.removeAll { $0.id == item.id }
        claimed.remove(item.id)
        sent[item.id] = nil
        fractions[item.id] = nil
        finishedInRun += 1
        completedItems += 1
        for index in watchers.indices { watchers[index].ids.remove(item.id) }
        let finished = watchers.filter(\.ids.isEmpty)
        watchers.removeAll(where: \.ids.isEmpty)
        for watcher in finished { watcher.done.resume() }
        if items.isEmpty {
            time.finish()
            queuedInRun = 0
            finishedInRun = 0
        } else {
            showProgress()
        }
    }

    // MARK: - Progress, for the Lock Screen

    /// How many have been queued since there was last nothing to send, and how
    /// many of those are finished with.
    @ObservationIgnored private var queuedInRun = 0
    @ObservationIgnored private var finishedInRun = 0
    /// How far each file in progress has got. Not observed: it changes many
    /// times a second, and the grid draws from `items`.
    @ObservationIgnored private var fractions: [UUID: Double] = [:]
    /// The most of each file that has gone, for `AddRetry`.
    @ObservationIgnored private var sent: [UUID: Int64] = [:]
    @ObservationIgnored private var isWaitingForServer = false

    private func enqueue(_ added: [Item]) {
        items.append(contentsOf: added)
        queuedInRun += added.count
    }

    private var progressTitle: String {
        queuedInRun == 1 ? "Adding 1 Item" : "Adding \(queuedInRun) Items"
    }

    private var progressSubtitle: String {
        if isWaitingForServer { return "Waiting for your NAS" }
        return finishedInRun == 0 ? "Uploading" : "\(finishedInRun) of \(queuedInRun) done"
    }

    private func showProgress() {
        guard queuedInRun > 0 else { return }
        let done = Double(finishedInRun) + fractions.values.reduce(0, +)
        time.show(
            fraction: done / Double(queuedInRun),
            title: progressTitle, subtitle: progressSubtitle
        )
    }

    private func note(_ phase: AssetUploader.Phase, for id: UUID) {
        guard claimed.contains(id) else { return }
        // A download from iCloud is the first part of the way for a file that
        // needs one. Reading and hashing are too short to have a share.
        let soFar = fractions[id] ?? 0
        switch phase {
        case .preparing:
            return
        case .fetching(let fetched):
            fractions[id] = max(soFar, fetched * 0.3)
        case .sending(let bytes, let total):
            guard total > 0 else { return }
            sent[id] = max(sent[id] ?? 0, bytes)
            fractions[id] = max(soFar, 0.3 + 0.7 * Double(bytes) / Double(total))
        }
        showProgress()
    }

    // MARK: - The lanes

    /// How many lanes are running, for every space together.
    @ObservationIgnored private var lanes = 0
    /// The items a lane has taken, whether it's sending or waiting to.
    @ObservationIgnored private var claimed: Set<UUID> = []

    /// Brings the pool up to strength. Shared by a fresh batch, Try Again and
    /// the resume at launch, so an interrupted share finishes exactly the way
    /// it would have if nothing had happened.
    private func startLanes() {
        guard client != nil else { return }
        watchForStalls()
        let waiting = items.lazy.filter { !self.claimed.contains($0.id) }.count
        for _ in 0..<min(waiting, UploadConcurrency.maxLanes - lanes) {
            lanes += 1
            let started = generation
            Task {
                while started == generation, let item = claimNext() {
                    await carry(item)
                }
                if started == generation { lanes -= 1 }
            }
        }
    }

    @ObservationIgnored private var watch: Task<Void, Never>?

    /// Keeps an eye on iOS's queue for as long as there's something in this
    /// one. See `BackgroundTransfers.watchForStalls`.
    private func watchForStalls() {
        guard watch == nil, !items.isEmpty else { return }
        watch = Task { [weak self] in
            await BackgroundTransfers.shared.watchForStalls { self?.items.isEmpty == false }
            self?.watch = nil
            // For what was added while it was finishing.
            self?.watchForStalls()
        }
    }

    /// Takes the next photo nobody has — atomic because it is synchronous on
    /// the main actor, so no two lanes take the same one. The asset is refetched
    /// by local id inside the lane rather than captured, so no `PHAsset`
    /// crosses a task boundary.
    private func claimNext() -> Item? {
        guard let item = items.first(where: { !claimed.contains($0.id) }) else { return nil }
        claimed.insert(item.id)
        return item
    }

    /// Sees one photo through: sent, however many tries and outages that takes,
    /// or given up on.
    private func carry(_ item: Item) async {
        let started = generation
        var retry = AddRetry(
            failures: row(localIdentifier: item.localIdentifier, spaceID: item.spaceID)?.attempts ?? 0
        )
        while true {
            guard let client else { return }
            show(item, as: .uploading)
            do {
                try await send(item, client: client, started: started)
                return
            } catch {
                guard started == generation else { return }
                let failure = TransferFailure.ofUpload(error)
                let answers = failure == .authentication ? true : await serverAnswers()
                guard started == generation else { return }
                let next = retry.failed(failure, serverAnswers: answers, sent: sent[item.id] ?? 0)
                record(retry.failures, error, for: item)
                // Still its own tile, waiting rather than going.
                show(item, as: .pending)
                switch next {
                case .waitForServer:
                    // So the pill over the tab bar says why nothing's moving.
                    BackupRuntime.shared.connection?.noteFailure(.unreachable)
                    isWaitingForServer = true
                    showProgress()
                    await server.untilItAnswers { [weak self] in
                        await self?.serverAnswers() ?? true
                    }
                    guard started == generation else { return }
                    isWaitingForServer = false
                    showProgress()
                case .again(let pause):
                    try? await Task.sleep(for: .seconds(pause))
                    guard started == generation else { return }
                case .signIn:
                    giveUp(item, because: Self.signInReason)
                    return
                case .giveUp:
                    giveUp(item, because: TransferFailure.reason(for: error))
                    return
                }
            }
        }
    }

    /// One try at one photo. Returns when it's on the NAS, or gone from this
    /// phone's library.
    private func send(_ item: Item, client: FrameStationClient, started: Int) async throws {
        // Off the main actor. Describing reads the file's details from
        // Photos, which loads them on demand: on the main thread that was
        // the "Missing prefetched properties … on the main queue" warning,
        // and a stall, once per file.
        let identifier = item.localIdentifier
        let prepared = await Task.detached(priority: .userInitiated) {
            () -> (PHAsset, UploadDescriptor)? in
            guard let asset = PhotoLibraryScanner.asset(for: identifier),
                  let candidate = PhotoLibraryScanner.describe(asset)
            else { return nil }
            return (asset, UploadDescriptor(asset: asset, candidate: candidate))
        }.value
        guard started == generation else { return }
        guard let (asset, descriptor) = prepared else {
            // Gone from the camera roll between queueing and sending.
            // Nothing to retry and nothing to report as broken.
            forget(localIdentifier: identifier, spaceID: item.spaceID)
            if isWatched(item.id) { gaveUp.insert(item.id) }
            settle(item)
            return
        }
        let id = item.id
        let result = try await AssetUploader.send(
            asset,
            descriptor: descriptor,
            to: item.spaceID,
            client: client,
            onPhase: { [weak self] phase in
                Task { @MainActor in self?.note(phase, for: id) }
            }
        )
        // The server has the file and will get to a thumbnail of it in
        // its own time; this phone has one now. See `LocalOriginals`.
        if let assetID = result.assetID {
            LocalOriginals.shared.record(assetID: assetID, localIdentifier: identifier)
        }
        guard started == generation else { return }
        if let placement = result.spaceAssetID {
            if isWatched(id) {
                placed[id] = placement
            } else {
                item.lateLanding?([placement])
            }
        }
        // Before the pending tile is let go of, so the photograph is never
        // absent from the grid in between. Not for a photo this space already
        // had: nothing new arrives to take the tile's place, and it would stand
        // beside the copy already there. A photo the NAS had *elsewhere* does
        // count — sharing one that's already backed up still adds it here.
        if result.addedToSpace {
            noteLanded(identifier, capturedAt: item.capturedAt, spaceID: item.spaceID)
        }
        forget(localIdentifier: identifier, spaceID: item.spaceID)
        settle(item)
    }

    /// Out of tries. The tile goes, since nothing is on its way any more, and
    /// the photo is kept where `UploadFailurePill` can say so.
    private func giveUp(_ item: Item, because reason: String) {
        if let row = row(localIdentifier: item.localIdentifier, spaceID: item.spaceID) {
            row.state = .failed
            row.lastError = reason
            try? context?.save()
        }
        failures.append(Failure(
            localIdentifier: item.localIdentifier, capturedAt: item.capturedAt,
            spaceID: item.spaceID, reason: reason, lateLanding: item.lateLanding
        ))
        if isWatched(item.id) { gaveUp.insert(item.id) }
        settle(item)
    }

    /// Shows where a photo has got to, on its tile and on disk, so a run that
    /// dies mid-file is recognizable as one that was in flight.
    private func show(_ item: Item, as state: UploadState) {
        if let index = items.firstIndex(where: { $0.id == item.id }), items[index].state != state {
            items[index].state = state
        }
        if let row = row(localIdentifier: item.localIdentifier, spaceID: item.spaceID) {
            row.state = state == .uploading ? .uploading : .pending
            try? context?.save()
        }
    }

    private func record(_ failures: Int, _ error: any Error, for item: Item) {
        guard let row = row(localIdentifier: item.localIdentifier, spaceID: item.spaceID)
        else { return }
        row.attempts = failures
        row.lastError = error.localizedDescription
    }

    /// Drops the row for a photo that no longer needs one.
    private func forget(localIdentifier: String, spaceID: UUID) {
        guard let context, let row = row(localIdentifier: localIdentifier, spaceID: spaceID)
        else { return }
        context.delete(row)
        try? context.save()
    }

    private func row(localIdentifier: String, spaceID: UUID) -> ManualUpload? {
        guard let context else { return nil }
        let key = ManualUpload.key(localIdentifier: localIdentifier, spaceID: spaceID)
        var descriptor = FetchDescriptor<ManualUpload>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }
}
#endif
