#if os(macOS)
import FrameStationAPI
import FrameStationKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// Adding photographs to a library from a Mac.
///
/// The Mac has no photo library to back up and no business pretending to — it
/// gets no automatic backup and no Focused Backup, because both exist to work
/// around a phone being suspended mid-transfer and neither problem exists here.
/// What a Mac has is *files*: a folder of scans, a card from a real camera,
/// something dragged out of Messages. So this is upload only, driven by the two
/// gestures a Mac user already expects — choose files, or drop them on the grid.
///
/// Metadata is deliberately thin. Only the filename, MIME type and whether it
/// is a photo or a video are sent; dimensions, capture date, GPS and camera all
/// arrive at the server inside the file, and the derivation pass reads them out
/// with exiftool and fills what came in empty. Parsing EXIF here to send the
/// same answers would be a second implementation that could only ever disagree
/// with the first — and a wrong guess would stick, because the server only
/// fills blanks and never overwrites.
///
/// A dropped connection used to fail every file in the queue, one after the
/// other, with nothing to do about it but drop them all in again. Now the files
/// wait and carry on when the NAS answers (`ServerWait`), what really can't be
/// sent has a Try Again (`AddRetry` decides which is which), and the Mac isn't
/// left to doze off in the middle of it (`keepAwake`).
@Observable
@MainActor
final class MacUploads {

    struct Item: Identifiable {
        let id = UUID()
        let url: URL
        let filename: String
        /// The library it goes to.
        let spaceID: UUID
        /// The album it joins once it's in the library, if any. See
        /// `add(_:to:joining:client:)`.
        var album: UUID?
        var sent: Int64 = 0
        var total: Int64 = 0
        /// Taken by one of the pool's lanes, so no other lane claims it.
        var isClaimed = false
        /// Being read or sent right now, rather than waiting for the NAS or for
        /// its next try.
        var isUploading = false

        var fraction: Double? {
            guard total > 0 else { return nil }
            return min(1, Double(sent) / Double(total))
        }
    }

    /// What became of a file the queue has finished with.
    enum Outcome {
        case uploaded
        /// The bytes were already in this user's library, so the transfer was
        /// skipped — the "duplicate detected" case. See `FileUpload.Result`.
        case duplicate
        case failed
    }

    /// One finished file, kept so the popover can show what happened rather than
    /// the row simply vanishing. Newest first, capped so a thousand-file drop
    /// doesn't grow this without bound.
    struct Finished: Identifiable {
        let id: UUID
        let filename: String
        let outcome: Outcome
        /// Why it failed, if it did.
        var reason: String?
    }

    private(set) var queue: [Item] = []
    private(set) var isRunning = false
    private(set) var completed = 0
    /// Files skipped because they were already in the library — surfaced so a
    /// re-drop of photos already uploaded reads as "already have these" rather
    /// than as nothing happening.
    private(set) var skipped = 0
    private(set) var finished: [Finished] = []
    private(set) var lastError: String?
    /// The NAS can't be reached, and the queue is waiting for it.
    private(set) var isWaitingForServer = false

    /// What a Mac may sensibly send. Anything else the picker or a drag offers
    /// is refused up front rather than uploaded and rejected later.
    static let acceptedTypes: [UTType] = [.image, .movie]

    var pending: Int { queue.count }

    /// How far through the whole batch, counting the item in flight.
    ///
    /// Whole items plus the fraction of the current one, rather than bytes
    /// across everything: byte-accurate progress would need every file's size
    /// up front, and a drop of four hundred photographs would stat all of them
    /// before the first byte moved. Counting items is honest at the only
    /// resolution that matters here and starts instantly.
    var overallFraction: Double {
        let done = Double(completed)
        let outstanding = Double(queue.count)
        guard done + outstanding > 0 else { return 0 }
        // Sum every in-flight lane's progress; waiting items contribute nothing
        // (their fraction is nil), so this generalises the single-item case to
        // the parallel pool.
        let partial = queue.reduce(0.0) { $0 + ($1.fraction ?? 0) }
        return min(1, (done + partial) / (done + outstanding))
    }

    /// Errors are surfaced but never block the batch, so the files they stopped
    /// are kept rather than left only in `lastError`, where a second failure
    /// would erase the first. Kept whole, so that they can be tried again.
    private(set) var failures: [Item] = []
    var failed: Int { failures.count }

    /// Uploaded photos waiting to join their album, by album.
    ///
    /// Sent in batches rather than one request per photo: a drop of a hundred
    /// photos is four shares into the album's space, not a hundred, and the
    /// people in it hear about one arrival rather than a stream of them.
    private var awaitingAlbum: [UUID: [UUID]] = [:]
    private static let albumBatch = 25
    /// How many photos have joined an album, so the grid showing it knows to
    /// look again: they reach the album's space a step after they upload.
    private(set) var joinedAlbum = 0

    /// Clears a finished run so the toolbar indicator can stand down.
    func reset() {
        guard queue.isEmpty else { return }
        completed = 0
        failures.removeAll()
        skipped = 0
        finished.removeAll()
        lastError = nil
    }

    /// Records the fate of a file the queue has finished with, newest first.
    private func recordFinished(_ item: Item, _ outcome: Outcome, reason: String? = nil) {
        finished.insert(
            Finished(id: item.id, filename: item.filename, outcome: outcome, reason: reason), at: 0
        )
        if finished.count > 100 { finished.removeLast(finished.count - 100) }
    }

    /// Adds files and starts working through them.
    ///
    /// Directories are walked one level deep rather than refused: dropping a
    /// folder of photographs is the obvious thing to try, and telling somebody
    /// their folder is not a file is a pedantic way to lose a gesture.
    ///
    /// With an album, each file goes to `spaceID` — your own library — and
    /// then joins the album, which shares it into an album's own space. That's
    /// how adding to an album works everywhere; an album is never where a
    /// photo first lands.
    func add(
        _ urls: [URL], to spaceID: UUID, joining album: UUID? = nil,
        client: FrameStationClient
    ) {
        let files = urls.flatMap { Self.expand($0) }
        guard !files.isEmpty else { return }

        queue.append(contentsOf: files.map {
            Item(url: $0, filename: $0.lastPathComponent, spaceID: spaceID, album: album)
        })
        guard !isRunning else { return }
        Task { await run(client: client) }
    }

    /// Sends the ones that failed once more, from the start of their tries.
    func tryAgain(client: FrameStationClient) {
        let again = failures
        guard !again.isEmpty else { return }
        failures.removeAll()
        lastError = nil
        let ids = Set(again.map(\.id))
        finished.removeAll { ids.contains($0.id) }
        queue.append(contentsOf: again)
        guard !isRunning else { return }
        Task { await run(client: client) }
    }

    /// Looks for the NAS now rather than at the next check.
    func checkNow() { server.checkNow() }

    /// Drops everything, for an account that's signing out. The session starts
    /// a new one of these for whoever is next (`AppSession.signOut`).
    func stop() {
        queue.removeAll()
        failures.removeAll()
        awaitingAlbum.removeAll()
        server.stop()
        letSleep()
    }

    private func run(client: FrameStationClient) async {
        isRunning = true
        defer {
            isRunning = false
            keepAwake()
        }

        // A small pool of lanes rather than one serial pass, matching the backup
        // engine: while one lane holds a big video the others keep photos
        // moving, so a drop's speed no longer depends on the mix. Bounded to
        // `UploadConcurrency.maxLanes`. The `repeat` picks up files dropped while
        // the pool was draining its last items.
        repeat {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<UploadConcurrency.maxLanes {
                    group.addTask { @MainActor [weak self] in
                        await self?.drainLane(client: client)
                    }
                }
            }
            // Inside the loop, so a file dropped while the last few join their
            // album is still picked up by the check below.
            await sendToAlbums(client: client)
        } while queue.contains { !$0.isClaimed }
    }

    /// One upload lane: claim the next waiting file, see it through, repeat
    /// until there is nothing left to claim.
    private func drainLane(client: FrameStationClient) async {
        while let item = claimNext() {
            await carry(item, client: client)
            finish(item.id)
        }
    }

    /// Sends one file, however many tries and outages that takes, or gives up
    /// on it. One unreadable file must not strand the rest of a drop.
    private func carry(_ item: Item, client: FrameStationClient) async {
        var retry = AddRetry()
        // Out of the queue only once it's finished with, or when `stop` has
        // emptied it.
        while queue.contains(where: { $0.id == item.id }) {
            mark(item.id, isUploading: true)
            do {
                let result = try await upload(item, to: item.spaceID, client: client)
                // `deduplicated` is set only on the `.have` fast path, where the
                // file was already in this user's library and nothing was sent —
                // exactly the accidental re-upload to flag as a duplicate.
                if result.deduplicated {
                    skipped += 1
                    recordFinished(item, .duplicate)
                } else {
                    completed += 1
                    recordFinished(item, .uploaded)
                }
                // A duplicate joins too: it's already in your library, and
                // the album is where it was put.
                if let album = item.album, let placement = result.spaceAssetID {
                    awaitingAlbum[album, default: []].append(placement)
                    if (awaitingAlbum[album]?.count ?? 0) >= Self.albumBatch {
                        await sendToAlbums(client: client)
                    }
                }
                return
            } catch {
                let failure = TransferFailure.ofUpload(error)
                let answers = failure == .authentication ? true : await Self.answers(client)
                guard let sent = queue.first(where: { $0.id == item.id })?.sent else { return }
                mark(item.id, isUploading: false)
                switch retry.failed(failure, serverAnswers: answers, sent: sent) {
                case .waitForServer:
                    isWaitingForServer = true
                    keepAwakeThroughOutage()
                    await server.untilItAnswers { await Self.answers(client) }
                    isWaitingForServer = false
                case .again(let pause):
                    try? await Task.sleep(for: .seconds(pause))
                case .signIn:
                    // Every other file will be told the same, and each is kept
                    // for Try Again once someone has signed in.
                    giveUp(item, because: "Sign in again, then try again.")
                    return
                case .giveUp:
                    giveUp(item, because: failure == .unreachable
                        ? "The connection kept dropping partway." : error.localizedDescription)
                    return
                }
            }
        }
    }

    private func giveUp(_ item: Item, because reason: String) {
        lastError = reason
        var kept = item
        kept.sent = 0
        kept.total = 0
        kept.isClaimed = false
        kept.isUploading = false
        failures.append(kept)
        recordFinished(item, .failed, reason: reason)
    }

    private let server = ServerWait()

    /// Whether the NAS answers right now. One that answers with a refusal is
    /// one that answered.
    private static func answers(_ client: FrameStationClient) async -> Bool {
        do {
            _ = try await client.health()
            return true
        } catch {
            return TransferFailure.classify(error) != .unreachable
        }
    }

    // MARK: - Staying awake

    /// Held while files are moving, so the Mac doesn't go to sleep under them.
    ///
    /// A Mac left alone sleeps after a few minutes, uploads or not, and a drop
    /// of forty videos is precisely what someone starts and walks away from.
    /// This is the ordinary way to say work is going on; closing the lid or
    /// choosing Sleep still sleeps, and the upload carries on after.
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    /// When the outage being waited out began.
    @ObservationIgnored private var outageAllowance: Task<Void, Never>?

    /// How long a NAS that has gone away keeps the Mac up. Long enough for a
    /// restart or an update, and not all night for one that's switched off.
    private static let outageGrace: Duration = .seconds(15 * 60)

    private func keepAwake() {
        let isBusy = isRunning && queue.contains { $0.isUploading }
        if isBusy {
            outageAllowance?.cancel()
            outageAllowance = nil
            guard activity == nil else { return }
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiated, reason: "Uploading photos and videos to your NAS"
            )
        } else if !isRunning || (outageAllowance == nil && isWaitingForServer) {
            letSleep()
        }
    }

    /// Stays awake for a while in case the NAS is only restarting: the Mac may
    /// have been left long enough to sleep the moment nothing holds it, and
    /// then nobody would be there to notice the NAS come back.
    private func keepAwakeThroughOutage() {
        guard activity != nil, outageAllowance == nil else { return }
        outageAllowance = Task { [weak self] in
            try? await Task.sleep(for: Self.outageGrace)
            guard !Task.isCancelled, let self else { return }
            self.outageAllowance = nil
            self.letSleep()
        }
    }

    private func letSleep() {
        outageAllowance?.cancel()
        outageAllowance = nil
        guard let activity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        self.activity = nil
    }

    /// Puts what's waiting into its albums. Taken out before the request, so
    /// a lane finishing meanwhile starts the next batch rather than resending
    /// this one.
    private func sendToAlbums(client: FrameStationClient) async {
        let batches = awaitingAlbum
        awaitingAlbum.removeAll()
        for (album, placements) in batches where !placements.isEmpty {
            do {
                _ = try await client.addToAlbum(
                    album, AlbumAssetsRequest(spaceAssetIDs: placements)
                )
                joinedAlbum += placements.count
            } catch {
                // They're safe in the library; only the album is missing
                // them, and the popover says why.
                lastError = error.localizedDescription
            }
        }
    }

    /// Marks the next waiting file in-flight and returns it, atomically:
    /// synchronous on the main actor, so two lanes can never claim the same file
    /// — the mark lands before any other lane's claim runs.
    private func claimNext() -> Item? {
        guard let index = queue.firstIndex(where: { !$0.isClaimed }) else { return nil }
        queue[index].isClaimed = true
        return queue[index]
    }

    private func mark(_ id: UUID, isUploading: Bool) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].isUploading = isUploading
        keepAwake()
    }

    /// Drops a finished file from the queue — it lives in `finished` now.
    private func finish(_ id: UUID) {
        queue.removeAll { $0.id == id }
    }

    @discardableResult
    private func upload(
        _ item: Item, to spaceID: UUID, client: FrameStationClient
    ) async throws -> FileUpload.Result {
        // Sandboxed: a dropped or chosen URL carries permission that has to be
        // opened explicitly, and reading without it fails with a bare
        // "no such file" that looks like the file moved.
        let scoped = item.url.startAccessingSecurityScopedResource()
        defer { if scoped { item.url.stopAccessingSecurityScopedResource() } }

        let type = UTType(filenameExtension: item.url.pathExtension.lowercased())
        let isVideo = type?.conforms(to: .movie) ?? false

        // The file's own creation date, as a last-resort capture time. A
        // screenshot has no EXIF date, but this is when it was taken — the same
        // date Finder's Get Info shows. Sent as a *fallback*: the server keeps
        // EXIF's date when a real photo has one, and only uses this when it
        // doesn't. The device's current offset comes along so the date reads in
        // local time rather than UTC.
        let created = (try? item.url.resourceValues(forKeys: [.creationDateKey]))?
            .creationDate
        // A screenshot names itself, and a Mac drag has no PhotoKit to ask, so
        // the name is where the kind comes from. Sending it means the photo
        // reads as "Screenshot" the moment it lands, rather than waiting for the
        // server's filename backfill on its next boot.
        let subtypes: [MediaSubtype] =
            item.filename.lowercased().hasPrefix("screenshot") ? [.screenshot] : []

        let descriptor = UploadDescriptor(
            filename: item.filename,
            mime: type?.preferredMIMEType ?? "application/octet-stream",
            mediaType: isVideo ? .video : .photo,
            capturedTZOffsetFallback: created.map { TimeZone.current.secondsFromGMT(for: $0) },
            capturedAtFallback: created,
            isRaw: Self.rawExtensions.contains(item.url.pathExtension.lowercased()),
            subtypes: subtypes
        )

        let id = item.id
        return try await FileUpload.send(
            file: item.url, descriptor: descriptor, to: spaceID, client: client,
            onPhase: { [weak self] phase in
                Task { @MainActor in self?.record(phase, for: id) }
            }
        )
    }

    private func record(_ phase: FileUpload.Phase, for id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        if case .sending(let sent, let total) = phase {
            // Never backwards: a chunk that's sent again starts its count over.
            queue[index].sent = max(queue[index].sent, sent)
            queue[index].total = total
        }
    }

    /// A folder becomes the files inside it; anything else is itself.
    private static func expand(_ url: URL) -> [URL] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return []
        }
        guard isDirectory.boolValue else { return accepts(url) ? [url] : [] }

        let contents = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        return contents.filter(accepts)
    }

    private static func accepts(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else {
            return false
        }
        return acceptedTypes.contains { type.conforms(to: $0) }
    }

    static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2",
    ]
}
#endif
