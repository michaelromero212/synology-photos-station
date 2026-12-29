// Not built for tvOS at all.
//
// An Apple TV has no camera, no photo library, no Files app and no way to put a
// photograph anywhere — it is a screen for looking at a library somebody else
// filled. Nothing here would ever be called there, and compiling an upload
// engine into a binary that must never upload is the kind of dead weight that
// eventually grows a caller.
#if !os(tvOS)
import CryptoKit
import FrameStationAPI
import FrameStationKit
import Foundation
import Network
import os

/// The resumable upload, from a file on disk to a committed asset.
///
/// Deliberately platform-neutral and deliberately the only copy. Everything
/// after "get the bytes into a file" is identical on every platform — hash,
/// probe, send what's missing, commit — and the one part that genuinely differs
/// is how a chunk goes out: iOS needs its background session so a transfer in
/// flight survives suspension, a Mac just sends it.
///
/// Splitting it this way rather than writing a second uploader for the Mac is
/// the point. Resumable chunked transfer with dedup and a removal check is
/// exactly the kind of code where two copies drift, and the second copy is
/// always the one that stops handling a case the first one learned about.
enum FileUpload {

    struct Result {
        let assetID: UUID?
        /// Where the photo now sits in the space it was sent to, so whoever
        /// sent it can point at exactly that one. Nil where the server had no
        /// copy to place.
        let spaceAssetID: UUID?
        /// The server already had these bytes, so only a placement was created.
        let deduplicated: Bool
        /// Whether the space gained a photograph it didn't already hold — true
        /// for every file actually sent, and for a link unless the space had it.
        ///
        /// Not the same question as `deduplicated`, which is about bytes: a
        /// photo already backed up to Personal and then shared into a family
        /// space sends nothing and still arrives there as a new photograph.
        let addedToSpace: Bool
        let byteSize: Int64
        let sha256: String
    }

    /// What the uploader is doing right now, so a queue can say so.
    enum Phase {
        /// Reading the file and hashing it. For a 4 GB video this is not a
        /// brief moment.
        case preparing
        /// Being fetched from iCloud first, and how far that has got, for a
        /// photo this phone keeps only a small copy of.
        case fetching(Double)
        /// `sent` of `total` bytes on the wire.
        case sending(sent: Int64, total: Int64)
    }

    /// Hashes, probes, sends only what's missing, and commits.
    ///
    /// `shouldContinue`, when given, is asked before every chunk and aborts with
    /// `UploadError.pausedByCaller` the moment it says no. Backup uses it to
    /// stop a file mid-flight when Wi-Fi drops to cellular — see
    /// `BackupEngine.allowedOnCurrentNetwork`. Nothing is lost by stopping: the
    /// chunks already accepted stay on the server and the next run's probe
    /// resumes from exactly there. Defaults to nil, so the Mac drop and the
    /// share sheet — both of which are someone standing there watching — behave
    /// exactly as before.
    ///
    /// On iOS, `handOff` queues every chunk of the file with iOS at once rather
    /// than a couple at a time — see `handOffChunks` for why that is what makes
    /// cellular as quick as Wi-Fi. Not when the app is itself running on in the
    /// background: see `BackgroundTransfers.hasGrantedTime`. `preparation`, when given, is released the
    /// moment the file is in iOS's hands, so the caller's next file can start
    /// getting ready while this one is still on the wire. `sourceIsScratch`
    /// says `file` is a copy made for this upload and may be deleted as soon as
    /// its chunks are written, which halves the disk a large video needs.
    ///
    /// `onlyUnmetered` puts "Wi-Fi Only" on every chunk request, so iOS itself
    /// holds a queued chunk back on cellular or a personal hotspot.
    static func send(
        file: URL,
        descriptor: UploadDescriptor,
        to spaceID: UUID,
        client: FrameStationClient,
        isAutomaticBackup: Bool = false,
        handOff: Bool = true,
        onlyUnmetered: Bool = false,
        sourceIsScratch: Bool = false,
        preparation: AsyncLimiter.Permit? = nil,
        shouldContinue: (@Sendable () async -> Bool)? = nil,
        onPhase: (@Sendable (Phase) -> Void)? = nil
    ) async throws -> Result {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw UploadError.emptyExport }

        let digest = try hashFile(at: file)
        #if os(iOS)
        if let shouldContinue, await !shouldContinue() { throw UploadError.pausedByCaller }
        #endif

        // The commit goes with the probe, so a NAS that can will commit the
        // file itself when its last chunk lands: the app may be asleep by then.
        // See `ServerCapability.uploadAutoCommit`. A NAS that can't ignores it.
        let commitRequest = descriptor.commitRequest(spaceID: spaceID)
        let probe = try await client.probeUpload(
            UploadProbeRequest(
                spaceID: spaceID, sha256: digest, byteSize: size,
                filename: descriptor.filename, isAutomaticBackup: isAutomaticBackup,
                commit: commitRequest, chunkSize: await wantedChunkSize(for: size)
            )
        )

        #if os(iOS)
        if let shouldContinue, await !shouldContinue() { throw UploadError.pausedByCaller }
        #endif
        switch probe.status {
        case .removed:
            // Deleted from this library on purpose. Not an error, and not
            // something to retry.
            throw UploadError.removedByUser

        case .have:
            // Already on the NAS — another family member's copy, or an earlier
            // run. Link it rather than sending the bytes again.
            var added = false
            var placement: UUID?
            if let assetID = probe.assetID {
                let linked = try await client.linkAsset(
                    spaceID: spaceID, assetID: assetID,
                    LinkAssetRequest(sourceLocalID: descriptor.sourceLocalID)
                )
                // The server logs a change only when it placed something; a
                // space that already held the photo gets a sequence of zero.
                added = linked.changeSeq > 0
                placement = linked.spaceAssetID
            }
            #if os(iOS)
            await rememberLocalOriginal(assetID: probe.assetID, descriptor: descriptor)
            #endif
            return Result(
                assetID: probe.assetID, spaceAssetID: placement, deduplicated: true,
                addedToSpace: added, byteSize: size, sha256: digest
            )

        case .need, .partial:
            guard let uploadID = probe.uploadID else { throw UploadError.noUploadSession }
            #if os(iOS)
            // Running on in the background, the app does better sending a file
            // itself, unless iOS already has some of it from before.
            var handsOver = handOff
            if handsOver, !isAutomaticBackup,
               await BackgroundTransfers.shared.shouldCarryItself() {
                handsOver = await !BackgroundTransfers.shared.outstandingChunks(
                    uploadID: uploadID, missing: Set(probe.missingChunks), backup: false
                ).isEmpty
            }
            if handsOver {
                try await handOffChunks(
                    probe: probe, uploadID: uploadID, file: file, client: client,
                    total: size, onlyUnmetered: onlyUnmetered,
                    backup: isAutomaticBackup, sourceIsScratch: sourceIsScratch, preparation: preparation,
                    shouldContinue: shouldContinue, onPhase: onPhase
                )
            } else {
                try await sendChunks(
                    probe: probe, uploadID: uploadID, file: file, client: client,
                    total: size, onlyUnmetered: onlyUnmetered,
                    shouldContinue: shouldContinue, onPhase: onPhase
                )
            }
            #else
            try await sendChunks(
                probe: probe, uploadID: uploadID, file: file, client: client,
                total: size, onlyUnmetered: onlyUnmetered,
                shouldContinue: shouldContinue, onPhase: onPhase
            )
            #endif
            // A NAS that committed the file itself answers with that commit's
            // result, so this is the same call either way.
            let committed = try await client.commitUpload(
                uploadID: uploadID, commitRequest
            )
            #if os(iOS)
            // Before the thumbnail handover below, not after it. The grid can
            // see this asset from the moment the commit returned.
            await rememberLocalOriginal(assetID: committed.assetID, descriptor: descriptor)
            #endif
            #if os(macOS)
            // The Mac's half of the thumbnail handover. iOS does this in
            // `AssetUploader`, where PhotoKit gives a better rendering than
            // anything read back off disk; a Mac has only the file, so it
            // renders from that. Without this, everything dropped on the Mac is
            // a gray tile on every phone until the NAS derives it.
            await sendThumbnail(
                file: file, mediaType: descriptor.mediaType,
                assetID: committed.assetID, client: client
            )
            #endif
            return Result(
                assetID: committed.assetID, spaceAssetID: committed.spaceAssetID,
                deduplicated: false, addedToSpace: true, byteSize: size, sha256: digest
            )
        }
    }

    /// The chunk size to ask the NAS for, or nil for the usual one.
    ///
    /// Smaller on cellular or a personal hotspot, where a few megabits a second
    /// is ordinary and a 16 MB chunk can wait so long for its turn that the
    /// NAS's proxy gives up on it (`UploadChunkSize.metered`). A file that fits
    /// in one usual chunk is left as one: it would gain nothing, and photos
    /// would lose the queue that keeps them ahead of videos
    /// (`BackgroundTransfers.Lane`).
    private static func wantedChunkSize(for size: Int64) async -> Int? {
        #if os(iOS)
        guard size > Int64(UploadChunkSize.standard) else { return nil }
        let isMetered = await MainActor.run {
            BackupRuntime.shared.connection?.isMetered ?? false
        }
        return isMetered ? UploadChunkSize.metered : nil
        #else
        // A Mac on an iPhone's hotspot.
        guard size > Int64(UploadChunkSize.standard) else { return nil }
        for await path in NWPathMonitor() {
            return path.isExpensive ? UploadChunkSize.metered : nil
        }
        return nil
        #endif
    }

    // MARK: - Sending one chunk again

    /// How many times in a row one chunk is sent before the file is given up
    /// on for now, with nothing else of the file landing in between.
    ///
    /// One refusal used to end the file's whole run. The rest of its chunks
    /// went on, but the app exported and hashed the video again from the start
    /// to find that out, minutes of work and gigabytes of disk for one 16 MB
    /// piece. Now that piece is sent again by itself. The waits between tries
    /// add up to about half a minute, which covers a proxy that lost patience
    /// or a connection that blinked; a longer outage is the queue's to wait
    /// out.
    private static let chunkTries = 5

    /// Two seconds, then doubling.
    private static func chunkPause(after tries: Int) -> Duration {
        .seconds(2 << min(max(tries, 1) - 1, 3))
    }

    /// Whether a chunk that failed this way may go through if it's just sent
    /// again. Not one the NAS turned down, and not one that was stopped.
    private static func isWorthResending(_ error: any Error) -> Bool {
        if (error as? URLError)?.code == .cancelled || error is CancellationError { return false }
        return TransferFailure.ofUpload(error) == .unreachable
    }

    /// How many of one file's chunks are on the wire at once.
    ///
    /// Two. One at a time, each 16 MB chunk waited for the NAS to write it to
    /// its hard drives and answer before the next one set off, so the link sat
    /// idle for every one of those writes. In a phone's log of an eight-file
    /// burst, a 287 MB video was still sending 27 seconds in, long after the
    /// photos beside it had finished. With a second chunk already traveling
    /// while the NAS writes the first, the wait overlaps the transfer instead
    /// of following it.
    ///
    /// Not more. Every chunk in flight is 16 MB of memory on the NAS while it is
    /// received, and the three upload lanes already share one Wi-Fi link. Two
    /// keeps the link busy, and more would mostly queue at the NAS.
    static let chunksInFlight = 2

    /// Fewer than that, across every file, while the connection keeps dropping.
    private static let pace = ChunkPace(most: UploadConcurrency.maxLanes * chunksInFlight)

    /// Sends only the chunks the server says are missing, so a resumed upload
    /// continues instead of restarting a large video from zero.
    ///
    /// Up to `chunksInFlight` at a time. The server takes chunks in any order:
    /// each is its own file until the commit puts them together, and the commit
    /// checks the whole file against its SHA-256. So nothing about the bytes
    /// changes, only how many travel at once.
    private static func sendChunks(
        probe: UploadProbeResponse,
        uploadID: UUID,
        file: URL,
        client: FrameStationClient,
        total: Int64,
        onlyUnmetered: Bool,
        shouldContinue: (@Sendable () async -> Bool)?,
        onPhase: (@Sendable (Phase) -> Void)?
    ) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }

        let chunkSize = Int64(probe.chunkSize)
        func length(of index: Int) -> Int64 {
            max(min(chunkSize, total - Int64(index) * chunkSize), 0)
        }
        // Chunks already on the server count as sent, or a resumed upload
        // would appear to start from zero.
        let progress = ChunkProgress(
            alreadySent: total - probe.missingChunks.reduce(0) { $0 + length(of: $1) },
            total: total
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            var inFlight = 0
            for index in probe.missingChunks {
                if inFlight == chunksInFlight {
                    _ = try await group.next()
                    inFlight -= 1
                }
                // Between chunks and not merely between files. A 3 GB video is
                // one item to the queue but hundreds of chunks on the wire, so a
                // gate checked only at the top of a file lets the whole of that
                // video go out over cellular after the network has already
                // changed underneath it. On iOS, upload also checks while
                // each chunk travels. The server keeps any that landed.
                if let shouldContinue, await !shouldContinue() {
                    throw UploadError.pausedByCaller
                }
                // Both transports send from a file rather than memory, so the
                // part is written once here and the platforms differ only in who
                // carries it.
                //
                // Into the temporary directory, *not* beside the source. This
                // used to write `IMG_4021.jpg.0` next to the original, which was
                // merely untidy on iOS — the source there is always a scratch
                // export this code made itself — and broken on a Mac, where the
                // source is the user's own file wherever they picked it. The
                // sandbox grants access to the *file* the user chose, not to the
                // folder holding it, so creating a sibling threw; the throw was
                // caught upstream, the queue drained, and the upload appeared to
                // do nothing at all.
                let part = FileManager.default.temporaryDirectory
                    .appendingPathComponent("fs-chunk-\(uploadID)-\(index)")
                // Read here and not in the task that sends it: the handle is
                // shared, and a seek and a read from two tasks at once could
                // interleave into the wrong bytes.
                //
                // In a pool of its own, for the reason `hashFile` gives: the
                // read is handed back autoreleased, and it should be gone the
                // moment it's on disk, not when this loop next yields.
                let sent: Int64? = try autoreleasepool {
                    try handle.seek(toOffset: UInt64(index) * UInt64(probe.chunkSize))
                    let data = try handle.read(upToCount: probe.chunkSize) ?? Data()
                    guard !data.isEmpty else { return nil }
                    try data.write(to: part, options: .atomic)
                    return Int64(data.count)
                }
                guard let sent else { continue }

                group.addTask {
                    defer { try? FileManager.default.removeItem(at: part) }
                    var tries = 1
                    var landedBefore = progress.landed
                    while true {
                        try await pace.start()
                        do {
                            // Its turn may have been a while coming.
                            if let shouldContinue, await !shouldContinue() {
                                throw UploadError.pausedByCaller
                            }
                            try await sendChunk(
                                part, index: index, uploadID: uploadID, client: client,
                                total: total, onlyUnmetered: onlyUnmetered, progress: progress,
                                shouldContinue: shouldContinue, onPhase: onPhase
                            )
                            await pace.landed()
                            break
                        } catch {
                            guard isWorthResending(error) else {
                                await pace.stopped()
                                throw error
                            }
                            await pace.dropped()
                            if progress.landed > landedBefore {
                                tries = 1
                                landedBefore = progress.landed
                            }
                            guard tries < chunkTries else { throw error }
                            _ = progress.sending(index, sent: 0)
                            try await Task.sleep(for: chunkPause(after: tries))
                            tries += 1
                        }
                    }
                    onPhase?(.sending(sent: progress.finished(index, bytes: sent), total: total))
                }
                inFlight += 1
            }
            try await group.waitForAll()
        }
    }

    /// Sends one chunk from its file and returns when the NAS has it.
    private static func sendChunk(
        _ part: URL, index: Int, uploadID: UUID, client: FrameStationClient, total: Int64,
        onlyUnmetered: Bool, progress: ChunkProgress,
        shouldContinue: (@Sendable () async -> Bool)?,
        onPhase: (@Sendable (Phase) -> Void)?
    ) async throws {
        #if os(iOS)
        // Through the background session, so a chunk in flight when iOS
        // suspends us still lands.
        var request = try await client.chunkUploadRequest(uploadID: uploadID, index: index)
        if onlyUnmetered { request.restrictToUnmetered() }
        let (_, response) = try await BackgroundTransfers.shared.upload(
            request, fromFile: part,
            tag: ChunkTag(uploadID: uploadID, index: index, deferred: false, backup: true),
            shouldContinue: shouldContinue
        ) { sentInChunk in
            onPhase?(.sending(sent: progress.sending(index, sent: sentInChunk), total: total))
        }
        try checkChunk(response, index: index)
        #else
        // No background session to need: a Mac is not suspended out from under
        // an upload, so the chunk goes out on the ordinary client and progress
        // ticks once per chunk rather than continuously.
        _ = try await client.uploadChunk(uploadID: uploadID, index: index, fileURL: part)
        #endif
    }

    #if os(iOS)
    /// Disk kept free while chunk files are written ahead. A phone nearly out
    /// of space has bigger problems than a slow upload, so below this a file
    /// is staged a few chunks at a time instead of all at once.
    private static let stagingReserve: Int64 = 1_500_000_000

    /// Hands every missing chunk of the file to iOS at once, then waits for
    /// them to land.
    ///
    /// Why all at once: iOS keeps sending a suspended app's background-session
    /// tasks at full speed only if they were queued while the app was in
    /// front. Two chunks at a time meant that once the app was put away, every
    /// later chunk was queued from the background, which iOS treats as
    /// discretionary and holds for Wi-Fi. That is the 11-26 cellular upload: a
    /// 1.74 GB video that took five hours, finishing only when the phone got
    /// home. Queued whole, the video carries on at whatever the cellular link
    /// gives it, and the NAS commits it when the last chunk lands
    /// (`ServerCapability.uploadAutoCommit`), so nothing waits for the app.
    ///
    /// Chunks iOS is already sending for this upload — from before a relaunch,
    /// or a run that was paused — are waited for, not sent twice. One queued
    /// from the background is promoted when the app comes to the front (see
    /// `BackgroundTransfers.promoteDeferredChunks`), so it needn't be here.
    ///
    /// Each chunk is its own file, because a background upload can only send a
    /// whole file. Written ahead as far as the disk allows (`stagingReserve`);
    /// past that, a chunk is written as an earlier one lands.
    private static func handOffChunks(
        probe: UploadProbeResponse,
        uploadID: UUID,
        file: URL,
        client: FrameStationClient,
        total: Int64,
        onlyUnmetered: Bool,
        backup: Bool,
        sourceIsScratch: Bool,
        preparation: AsyncLimiter.Permit?,
        shouldContinue: (@Sendable () async -> Bool)?,
        onPhase: (@Sendable (Phase) -> Void)?
    ) async throws {
        let transfers = BackgroundTransfers.shared
        let chunkSize = Int64(probe.chunkSize)
        func length(of index: Int) -> Int64 {
            max(min(chunkSize, total - Int64(index) * chunkSize), 0)
        }
        let progress = ChunkProgress(
            alreadySent: total - probe.missingChunks.reduce(0) { $0 + length(of: $1) },
            total: total
        )
        // A photo is one chunk and a video many, and each waits in its own
        // queue, so a photo never waits behind a video's chunks.
        let lane: BackgroundTransfers.Lane = probe.chunkCount == 1 ? .small : .large

        let missing = Set(probe.missingChunks)
        var adopted = await transfers.outstandingChunks(
            uploadID: uploadID, missing: missing, backup: backup
        )
        var stopped: [ChunkTransfer] = []
        for (index, transfer) in adopted {
            let allowsCellular = transfer.task.originalRequest?.allowsCellularAccess ?? true
            let notStarted = transfer.task.countOfBytesSent == 0
            // Queued before "Wi-Fi Only" changed. Stopped if it may no longer
            // use cellular; queued again if it now may and hasn't started.
            let wrongNetwork = (onlyUnmetered && allowsCellular)
                || (!onlyUnmetered && !allowsCellular && notStarted)
            // Backup can wait on a manual transfer, but cannot change its network policy.
            let canReplace = !backup || ChunkTag(transfer.task.taskDescription)?.backup == true
            if transfer.task.state == .canceling || (wrongNetwork && canReplace) {
                if transfer.task.state != .canceling { transfer.task.cancel() }
                stopped.append(transfer)
                adopted[index] = nil
            }
        }
        // Their files are the ones about to be written again, and a stopped
        // task deletes its file when it finishes. So it finishes first.
        for transfer in stopped { _ = try? await transfers.completion(of: transfer) }
        let toQueue = probe.missingChunks.filter { adopted[$0] == nil }

        enum Finished: Sendable { case chunk, watcher }

        try await withThrowingTaskGroup(of: Finished.self) { group in
            do {
                // While the chunks travel, the caller can still say stop —
                // backup switched off, or the phone has left Wi-Fi under "Wi-Fi
                // Only". Asked every second rather than before every chunk,
                // since the chunks are no longer sent one by one.
                if let shouldContinue {
                    group.addTask {
                        while !Task.isCancelled {
                            try await Task.sleep(for: .seconds(1))
                            if await !shouldContinue() { throw UploadError.pausedByCaller }
                        }
                        return .watcher
                    }
                }
                var traveling = 0
                for (index, transfer) in adopted {
                    let bytes = length(of: index)
                    group.addTask {
                        try await land(
                            transfer, index: index, bytes: bytes, uploadID: uploadID,
                            total: total, progress: progress, onPhase: onPhase
                        )
                        return .chunk
                    }
                    traveling += 1
                }

                if !toQueue.isEmpty {
                    let handle = try FileHandle(forReadingFrom: file)
                    defer { try? handle.close() }
                    for index in toQueue {
                        if let shouldContinue, await !shouldContinue() {
                            throw UploadError.pausedByCaller
                        }
                        // Out of room: wait for a chunk to land and free its
                        // file. With nothing traveling, write it regardless, so
                        // a full phone still makes progress a chunk at a time.
                        while traveling > 0, !hasRoom(for: length(of: index)) {
                            if try await group.next() == .chunk { traveling -= 1 }
                        }
                        let part = ChunkTag.fileURL(uploadID: uploadID, index: index)
                        // In a pool of its own, as in `hashFile`: the read comes
                        // back autoreleased and should be gone once it's on disk.
                        let written: Bool = try autoreleasepool {
                            try handle.seek(toOffset: UInt64(index) * UInt64(probe.chunkSize))
                            let data = try handle.read(upToCount: probe.chunkSize) ?? Data()
                            guard !data.isEmpty else { return false }
                            try data.write(to: part, options: .atomic)
                            return true
                        }
                        guard written else { continue }
                        var request = try await client.chunkUploadRequest(
                            uploadID: uploadID, index: index
                        )
                        if onlyUnmetered { request.restrictToUnmetered() }
                        let transfer = await transfers.handOff(
                            request, fromFile: part, uploadID: uploadID, index: index,
                            lane: lane, backup: backup
                        )
                        let bytes = length(of: index)
                        group.addTask {
                            try await land(
                                transfer, index: index, bytes: bytes, uploadID: uploadID,
                                total: total, progress: progress, onPhase: onPhase
                            )
                            return .chunk
                        }
                        traveling += 1
                    }
                }

                // Every chunk is in iOS's hands. The source has done its job,
                // and the caller's next file can start getting ready.
                if sourceIsScratch { try? FileManager.default.removeItem(at: file) }
                await preparation?.release()

                while traveling > 0 {
                    if try await group.next() == .chunk { traveling -= 1 }
                }
                group.cancelAll()
            } catch {
                // A pause, a setting that stops this file, or a rejection
                // (including a refused token) stops this upload's own chunks:
                // whatever iOS still holds for this file goes too. What landed
                // stays on the NAS for the next probe.
                //
                // Anything else leaves iOS sending, a 408 included. On 12-04,
                // over HTTP/2, iOS opened a stream for every chunk of a video
                // at once and fed a few at a time; the proxy gave up on one
                // that waited a minute for its first byte, and the app stopped
                // all 27 of the video's chunks over it. The retry a moment
                // later queued them again from the background, where iOS may
                // hold them for Wi-Fi: the five-hour upload this design exists
                // to prevent. Left alone they are still queued from the front,
                // and the next try's probe finds them and waits instead. That
                // refused chunk is sent again on its own these days (`land`),
                // so getting here with one means that didn't help either.
                //
                // The waits end first, so no chunk is about to be sent again
                // once this file's are stopped. See `resend`.
                group.cancelAll()
                switch error {
                case UploadError.pausedByCaller:
                    await transfers.cancel(uploadID: uploadID, backup: backup)
                case UploadError.chunkRejected(let status, _)
                    where TransferFailure.classify(httpStatus: status) != .unreachable:
                    await transfers.cancel(uploadID: uploadID, backup: backup)
                default:
                    break
                }
                handOffLog.error(
                    "stopped waiting on \(uploadID.uuidString, privacy: .public): \(Self.describe(error), privacy: .public)"
                )
                throw error
            }
        }
    }

    /// Waits for one chunk in iOS's hands to land, and sends it again by
    /// itself if it's refused or dropped. See `chunkTries`.
    ///
    /// Its file stays until it has landed, since that's what it would be sent
    /// again from, and goes when it has or when it's given up on. Not when only
    /// the wait ended: iOS is still sending the chunk then, from that file.
    private static func land(
        _ first: ChunkTransfer, index: Int, bytes: Int64, uploadID: UUID, total: Int64,
        progress: ChunkProgress, onPhase: (@Sendable (Phase) -> Void)?
    ) async throws {
        let transfers = BackgroundTransfers.shared
        let part = ChunkTag.fileURL(uploadID: uploadID, index: index)
        var transfer = first
        var tries = 1
        var landedBefore = progress.landed
        while true {
            do {
                let response = try await transfers.completion(of: transfer) { sent in
                    onPhase?(.sending(sent: progress.sending(index, sent: sent), total: total))
                }
                try checkChunk(response, index: index)
                break
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // As long as the file's other chunks keep landing, one that is
                // turned away again and again is only waiting its turn.
                if progress.landed > landedBefore {
                    tries = 1
                    landedBefore = progress.landed
                }
                guard isWorthResending(error), tries < chunkTries,
                      FileManager.default.fileExists(atPath: part.path)
                else {
                    try? FileManager.default.removeItem(at: part)
                    throw error
                }
                handOffLog.notice(
                    "sending chunk \(index) of \(uploadID.uuidString, privacy: .public) again: \(Self.describe(error), privacy: .public)"
                )
                _ = progress.sending(index, sent: 0)
                try await Task.sleep(for: chunkPause(after: tries))
                tries += 1
                guard let again = await transfers.resend(transfer, fromFile: part) else {
                    throw Task.isCancelled ? CancellationError() : error
                }
                transfer = again
            }
        }
        try? FileManager.default.removeItem(at: part)
        onPhase?(.sending(sent: progress.finished(index, bytes: bytes), total: total))
    }

    /// An error's kind and code, without the URL a `URLError` carries.
    private static func describe(_ error: any Error) -> String {
        if let url = error as? URLError { return "URLError \(url.code.rawValue)" }
        return String(reflecting: error)
    }

    private static let handOffLog = Logger(
        subsystem: "com.michaelromero.FrameStation", category: "upload"
    )

    /// Turns anything but a 2xx into the error that names the chunk.
    private static func checkChunk(_ response: URLResponse, index: Int) throws {
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode)
        else {
            throw UploadError.chunkRejected(
                (response as? HTTPURLResponse)?.statusCode ?? -1, index
            )
        }
    }

    /// Whether `bytes` more can be written ahead and still leave
    /// `stagingReserve` free.
    private static func hasRoom(for bytes: Int64) -> Bool {
        let folder = FileManager.default.temporaryDirectory
        guard let free = try? folder.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage else { return true }
        return free - bytes > stagingReserve
    }
    #endif

    /// How much of one file has been sent, with chunks finishing out of order.
    ///
    /// Each chunk on the wire reports its own progress, from URLSession's
    /// delegate queue, so the total is kept behind a lock rather than worked
    /// out from whichever chunk reported last.
    private final class ChunkProgress: @unchecked Sendable {
        private let lock = NSLock()
        private let alreadySent: Int64
        private let total: Int64
        private var finishedBytes: Int64 = 0
        private var finishedChunks = 0
        private var traveling: [Int: Int64] = [:]

        init(alreadySent: Int64, total: Int64) {
            self.alreadySent = alreadySent
            self.total = total
        }

        /// Notes how far one chunk on the wire has got, and returns the total.
        func sending(_ index: Int, sent: Int64) -> Int64 {
            lock.lock()
            defer { lock.unlock() }
            traveling[index] = sent
            return current
        }

        /// Notes that a chunk has landed, and returns the total.
        func finished(_ index: Int, bytes: Int64) -> Int64 {
            lock.lock()
            defer { lock.unlock() }
            traveling[index] = nil
            finishedBytes += bytes
            finishedChunks += 1
            return current
        }

        /// How many chunks have landed.
        var landed: Int {
            lock.lock()
            defer { lock.unlock() }
            return finishedChunks
        }

        /// Called with the lock held.
        private var current: Int64 {
            min(alreadySent + finishedBytes + traveling.values.reduce(0, +), total)
        }
    }

    /// Streamed — a 4 GB video must not be read into memory to be hashed.
    ///
    /// Each read in an autorelease pool of its own, and without that it wasn't
    /// streamed at all. `FileHandle` hands every read back autoreleased, so the
    /// loop kept each 4 MB piece alive until the whole file had been read.
    /// Measured on a 1 GB file: 705 MB of memory at the peak without the pool,
    /// 11 MB with it. Three upload lanes reading large videos at once took the
    /// app to 3.4 GB on an iPhone 16 Pro Max, and iOS killed it mid-upload.
    static func hashFile(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: { () throws -> Bool in
            let chunk = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
            guard !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    #if os(iOS)
    /// Remembers which photograph on this phone became which asset on the NAS,
    /// at the earliest moment both are known.
    ///
    /// The timing is the entire point. This used to be done by the callers,
    /// after `AssetUploader.send` returned — which is after the commit *and*
    /// after the thumbnail handover, a second network round trip with a retry
    /// behind it. But the server knows about the asset the instant the commit
    /// lands, so `/changes` offers it to the grid immediately and the grid
    /// builds a tile for it about six hundred milliseconds later. The tile
    /// therefore asked whether this phone had the original a full second or
    /// more before anything had said that it did, found nothing, and drew gray.
    ///
    /// A device log named it exactly: every blank tile read `no mapping`, while
    /// the same run reported sixteen mappings known and fetched each blank
    /// tile's thumbnail successfully a second or two later. The registry was
    /// never missing the photographs. It was being told too late.
    ///
    /// Recorded here instead, in the one place that holds both halves at commit
    /// time and covers every caller — backup, the share picker, and anything
    /// added later — rather than in each of them separately.
    private static func rememberLocalOriginal(
        assetID: UUID?, descriptor: UploadDescriptor
    ) async {
        guard let assetID, let localIdentifier = descriptor.sourceLocalID else { return }
        await LocalOriginals.shared.record(assetID: assetID, localIdentifier: localIdentifier)
    }
    #endif

    #if os(macOS)
    /// Hands the rendered thumbnail over, and never lets that failure matter.
    ///
    /// The upload has already succeeded by the time this runs. Turning a stored
    /// photograph into a thrown error — and therefore into a retry that sends
    /// the whole file again — would be a poor trade for a picture the NAS will
    /// produce on its own a minute later.
    private static func sendThumbnail(
        file: URL, mediaType: MediaType, assetID: UUID?, client: FrameStationClient
    ) async {
        guard let assetID,
              let rendered = FileThumbnail.render(file: file, mediaType: mediaType)
        else { return }
        let request = UploadThumbnailRequest(
            jpeg: rendered.jpeg,
            thumbHash: rendered.thumbHash,
            size: PhotoGridMetrics.thumbnailPixels
        )
        for attempt in 0..<2 {
            do {
                try await client.sendThumbnail(assetID: assetID, request)
                return
            } catch {
                guard attempt == 0, !Task.isCancelled else { return }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }
    #endif
}

extension URLRequest {
    /// "Wi-Fi Only", said to iOS: never over cellular, a personal hotspot, or
    /// Low Data Mode. Each covers what another misses — `isExpensive` once
    /// reported a cellular-only phone as unmetered (see `ConnectionMonitor`),
    /// and a hotspot is reached over Wi-Fi. iOS holds a queued request until a
    /// network it may use comes along.
    mutating func restrictToUnmetered() {
        allowsCellularAccess = false
        allowsExpensiveNetworkAccess = false
        allowsConstrainedNetworkAccess = false
    }
}

enum UploadError: LocalizedError {
    case noExportableResource
    case emptyExport
    case noUploadSession
    case chunkRejected(Int, Int)
    case removedByUser
    case unreadableFile(String)
    /// The caller withdrew permission to keep sending part-way through — for
    /// backup, Wi-Fi dropped to cellular mid-file. Not a failure: the chunks
    /// already on the server stand, and the next run resumes from them.
    case pausedByCaller

    var errorDescription: String? {
        switch self {
        case .noExportableResource:
            return "This item has no file that can be exported."
        case .emptyExport:
            return "The photo exported as an empty file — it may still be downloading from iCloud."
        case .noUploadSession:
            return "The server didn't return an upload session."
        case .removedByUser:
            return "You removed this photo from this library."
        case .chunkRejected(let status, let index):
            return "The server rejected part \(index + 1) of this file (HTTP \(status))."
        case .unreadableFile(let name):
            return "\(name) couldn't be read."
        case .pausedByCaller:
            return "Paused part-way — it will resume where it stopped."
        }
    }


}

#endif
