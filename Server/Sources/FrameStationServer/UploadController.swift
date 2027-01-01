import Foundation
import NIOCore
import FrameStationAPI
import SQLKit
import Vapor

extension UploadProbeRequest: @retroactive Content {}
extension UploadProbeResponse: @retroactive Content {}
extension ChunkAcceptedResponse: @retroactive Content {}
extension CommitUploadRequest: @retroactive Content {}
extension CommitUploadResponse: @retroactive Content {}
extension LinkAssetRequest: @retroactive Content {}

struct UploadController: RouteCollection {
    /// Uniform chunks, 16 MB unless the phone asked for smaller ones when it
    /// opened the upload (`UploadProbeRequest.chunkSize`). Small photos land in
    /// a single chunk, so there's no need for a separate single-shot path.
    ///
    /// The size is the upload's own, kept with it: read `SessionRow.chunkSize`,
    /// never this, for anything about an upload already open.
    static let chunkSize = UploadChunkSize.standard
    /// The largest file an upload may be: four times the largest the analyzer
    /// will open, and hours of a phone's biggest video. The chunk count, and
    /// the mask with a bit for each, are worked out from a size the client
    /// only claims, so there has to be one that's too big to be true.
    static let maxByteSize: Int64 = 256 * 1024 * 1024 * 1024

    func boot(routes: any RoutesBuilder) throws {
        let protected = routes
            .grouped(DeviceTokenAuthenticator())
            .grouped(AuthenticatedDevice.guardMiddleware())

        protected.post("uploads", "probe", use: probe)
        protected.on(.PUT, "uploads", ":uploadID", "chunk", ":index",
                     body: .collect(maxSize: "20mb"), use: uploadChunk)
        protected.post("uploads", ":uploadID", "commit", use: commit)
        protected.post("spaces", ":spaceID", "assets", ":assetID", use: link)
    }

    // MARK: - Row types

    private struct IDRow: Decodable { let id: UUID }
    private struct IndexRow: Decodable { let idx: Int }
    private struct SessionRow: Decodable {
        let id: UUID
        let userID: UUID
        let spaceID: UUID
        let sha256: String
        let byteSize: Int64
        let filename: String
        let chunkSize: Int
        let chunkCount: Int
        let committed: Bool
        /// Another request holds the claim to finish it (`claimFinish`).
        let finishing: Bool
        let assetID: UUID?
        let spaceAssetID: UUID?
        let changeSeq: Int64?
        let deduplicated: Bool?

        /// What its commit made, when that is on record. Nil for an upload
        /// committed before migration 0044 kept it.
        var result: CommitUploadResponse? {
            guard let assetID, let spaceAssetID, let changeSeq, let deduplicated else { return nil }
            return CommitUploadResponse(
                assetID: assetID, spaceAssetID: spaceAssetID,
                deduplicated: deduplicated, changeSeq: changeSeq
            )
        }
    }

    /// The commit a probe sent ahead, as `upload_sessions.commit_request`
    /// keeps it until the last chunk lands.
    ///
    /// Dates as Foundation's own number, not the ISO 8601 the wire uses: that
    /// keeps whole seconds only, and what comes back out has to be the very
    /// request the probe carried, so a file committed here is recorded exactly
    /// as the phone's own commit would have recorded it. Storage, not the wire,
    /// so `FrameStationCoding` doesn't apply.
    enum PendingCommit {
        static func encode(_ request: CommitUploadRequest) throws -> String {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .deferredToDate
            return String(decoding: try encoder.encode(request), as: UTF8.self)
        }

        static func decode(_ text: String) throws -> CommitUploadRequest {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .deferredToDate
            return try decoder.decode(CommitUploadRequest.self, from: Data(text.utf8))
        }
    }

    // MARK: - Probe

    @Sendable
    func probe(req: Request) async throws -> UploadProbeResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let input = try req.content.decode(UploadProbeRequest.self)

        let sha = input.sha256.lowercased()
        guard sha.count == 64, sha.allSatisfy(\.isHexDigit) else {
            throw Abort(.badRequest, reason: "sha256 must be 64 hex characters.")
        }
        guard input.byteSize > 0 else {
            throw Abort(.badRequest, reason: "byteSize must be positive.")
        }
        guard input.byteSize <= Self.maxByteSize else {
            throw Abort(.payloadTooLarge, reason: "That file is too large to upload.")
        }
        // For this probe's library and no other: the contributor check below
        // is what lets the NAS commit it later without the phone.
        if let commit = input.commit, commit.spaceID != input.spaceID {
            throw Abort(.badRequest, reason: "commit.spaceID must be the probe's spaceID.")
        }

        try await SpaceAccess.requireContributor(
            spaceID: input.spaceID, userID: device.userID, on: req.sql
        )

        // Removed on purpose, and this is the backup engine sweeping rather than
        // the user asking. Declining here is what stops a deleted photo coming
        // straight back on the next run while it still sits in the camera roll.
        //
        // Only for automatic backup: a deliberate re-add is allowed to undo a
        // deletion, which is what someone means when they pick the photo again.
        if input.isAutomaticBackup {
            if try await Self.removedOnPurpose(
                sha256: sha, spaceID: input.spaceID, userID: device.userID, on: req.sql
            ) {
                return UploadProbeResponse(
                    status: .removed, assetID: nil, uploadID: nil,
                    chunkSize: Self.chunkSize, chunkCount: 0, missingChunks: []
                )
            }
        }

        // Already stored *and already visible to this user* — skip the transfer.
        // This is what makes re-uploads and interrupted retries nearly free.
        //
        // Scoped to the caller's own spaces deliberately. A global lookup is a
        // "does this exact file exist on this NAS?" oracle: anyone holding a
        // copy of a photo could confirm a family member also has it, and the
        // returned asset id was enough to link it into their own library.
        // Identical bytes still share one blob — the store is content-addressed
        // and `assemble` keeps the file already there — so only the transfer
        // saving is lost, and only across users.
        if let existing = try await Self.visibleAsset(
            sha256: sha, userID: device.userID, on: req.sql
        ) {
            return UploadProbeResponse(
                status: .have,
                assetID: existing,
                uploadID: nil,
                chunkSize: Self.chunkSize,
                chunkCount: 0,
                missingChunks: []
            )
        }

        let wantedSize = UploadChunkSize.agreed(input.chunkSize)
        let wantedCount = Int((input.byteSize + Int64(wantedSize) - 1) / Int64(wantedSize))
        // Bound as bytea directly rather than built in SQL: Swift Ints bind as
        // bigint and Postgres has no repeat(text, bigint) overload. It must be a
        // ByteBuffer — [UInt8] binds as a Postgres array, not bytea.
        let emptyMask = ByteBuffer(bytes: [UInt8](repeating: 0, count: (wantedCount + 7) / 8))
        // Kept so the NAS can commit the file the moment its last chunk lands
        // (`autoCommit`). A re-probe replaces it, nil included: the latest
        // prober's word is the one that counts, and an older app that probes
        // again commits for itself, as it always has.
        let pendingCommit = try input.commit.map(PendingCommit.encode)

        // Without waiting for the disk to confirm it, the way `uploadChunk`
        // notes a chunk. Waiting made every file's first request wait on hard
        // drives busy taking in videos and writing thumbnails: 0.7 to 1.8 s per
        // file in a phone's log of an eight-file burst, for a row that is only
        // a promise of chunks to come. Losing it to a power cut costs nothing.
        // The phone's next request finds no session, and it starts the file
        // again. The commit that records the photo still waits, and its wait
        // makes this row durable too, since the log is written in order.
        //
        // An upload already open keeps the chunks it began with, whatever this
        // probe asked for: iOS may still be sending some of them, cut to that
        // size. So what the answer says comes from the row, not the request.
        struct OpenedRow: Decodable {
            let id: UUID
            let chunkSize: Int
            let chunkCount: Int
            /// Opened by this probe, so nothing has been written for it yet.
            let isNew: Bool
        }
        let sourceLocalID = input.commit?.sourceLocalID
        let (session, continued) = try await req.withPinnedConnection { sql -> (OpenedRow, Int64) in
            try await sql.raw("BEGIN").run()
            do {
                try await sql.raw("SET LOCAL synchronous_commit TO OFF").run()
                guard let row = try await sql.raw("""
                    INSERT INTO upload_sessions
                        (user_id, space_id, device_id, sha256, byte_size, filename,
                         chunk_size, chunk_count, received_mask, commit_request)
                    VALUES
                        (\(bind: device.userID), \(bind: input.spaceID), \(bind: device.deviceID),
                         \(bind: sha), \(bind: input.byteSize), \(bind: input.filename),
                         \(bind: wantedSize), \(bind: wantedCount),
                         \(bind: emptyMask), \(bind: pendingCommit)::jsonb)
                    ON CONFLICT (user_id, sha256) WHERE committed_at IS NULL
                    DO UPDATE SET updated_at = now(), space_id = EXCLUDED.space_id,
                                  commit_request = EXCLUDED.commit_request
                    RETURNING id, chunk_size AS "chunkSize", chunk_count AS "chunkCount",
                              (xmax = 0) AS "isNew"
                    """).first(decoding: OpenedRow.self) else {
                    throw Abort(.internalServerError, reason: "Could not open upload session.")
                }
                // iOS may have been cut off partway through sending this very
                // file with the app closed. What it got here is the start of
                // this upload. See `InterruptedUploads`.
                var received: Int64 = 0
                if row.isNew, let sourceLocalID {
                    received = try await InterruptedUploads.take(
                        for: row.id, sourceLocalID: sourceLocalID, byteSize: input.byteSize,
                        chunkSize: row.chunkSize, device: device, on: sql, req: req
                    )
                    if received > 0 {
                        let mask = Self.mask(
                            ofFirst: Self.wholeChunks(
                                in: received, byteSize: input.byteSize,
                                chunkSize: row.chunkSize, chunkCount: row.chunkCount
                            ),
                            of: row.chunkCount
                        )
                        try await sql.raw("""
                            UPDATE upload_sessions SET received_mask = \(bind: mask)
                            WHERE id = \(bind: row.id)
                            """).run()
                    }
                }
                try await sql.raw("COMMIT").run()
                return (row, received)
            } catch {
                try? await sql.raw("ROLLBACK").run()
                throw error
            }
        }

        let missing = try await missingChunks(
            uploadID: session.id, chunkCount: session.chunkCount, on: req.sql
        )
        if continued > 0 {
            req.logger.info(
                "upload of \(input.filename) continues from an interrupted background upload: \(session.chunkCount - missing.count) of \(session.chunkCount) chunks already here"
            )
        }

        return UploadProbeResponse(
            status: missing.count == session.chunkCount ? .need : .partial,
            assetID: nil,
            uploadID: session.id,
            chunkSize: session.chunkSize,
            chunkCount: session.chunkCount,
            missingChunks: missing
        )
    }

    /// How many of a file's chunks its first `received` bytes hold whole. The
    /// last chunk is whatever length is left, so it's whole only when every
    /// byte is there.
    private static func wholeChunks(
        in received: Int64, byteSize: Int64, chunkSize: Int, chunkCount: Int
    ) -> Int {
        received >= byteSize ? chunkCount : Int(received / Int64(chunkSize))
    }

    /// `received_mask` with the first `whole` of `count` chunks marked, the way
    /// Postgres numbers bits in `set_bit`: from the right within each byte.
    private static func mask(ofFirst whole: Int, of count: Int) -> ByteBuffer {
        var bytes = [UInt8](repeating: 0, count: (count + 7) / 8)
        for index in 0..<whole { bytes[index / 8] |= 1 << (index % 8) }
        return ByteBuffer(bytes: bytes)
    }

    /// Whether the person removed these bytes from this library on purpose.
    /// Backup declines to send them again, or a deleted photo would come
    /// straight back on the next run while it still sits in the camera roll.
    static func removedOnPurpose(
        sha256: String, spaceID: UUID, userID: UUID, on sql: any SQLDatabase
    ) async throws -> Bool {
        struct RemovedRow: Decodable { let id: UUID }
        return try await sql.raw("""
            SELECT sa.id FROM space_assets sa
            JOIN assets a ON a.id = sa.asset_id
            WHERE sa.space_id = \(bind: spaceID)
              AND sa.uploaded_by_user_id = \(bind: userID)
              AND sa.deleted_at IS NOT NULL
              AND a.sha256 = \(bind: sha256)
            LIMIT 1
            """).first(decoding: RemovedRow.self) != nil
    }

    /// The asset holding these bytes in any library this person can see, so
    /// they can be linked rather than sent again. Scoped to the person's own
    /// libraries: see `probe` for why a lookup across the whole NAS would leak.
    static func visibleAsset(
        sha256: String, userID: UUID, on sql: any SQLDatabase
    ) async throws -> UUID? {
        try await sql.raw("""
            SELECT a.id FROM assets a
            WHERE a.sha256 = \(bind: sha256)
              AND EXISTS (
                  SELECT 1 FROM space_assets sa
                  JOIN space_members m ON m.space_id = sa.space_id
                  WHERE sa.asset_id = a.id AND sa.deleted_at IS NULL
                    AND m.user_id = \(bind: userID)
              )
            """).first(decoding: IDRow.self)?.id
    }

    // MARK: - Chunk

    @Sendable
    func uploadChunk(req: Request) async throws -> ChunkAcceptedResponse {
        // From the start, so the log line of a file committed here counts the
        // time its last chunk took to be written as well.
        var timing = CommitTiming()
        let device = try req.auth.require(AuthenticatedDevice.self)
        let uploadID = try req.parameters.require("uploadID", as: UUID.self)
        let index = try req.parameters.require("index", as: Int.self)

        let session = try await loadSession(uploadID: uploadID, userID: device.userID, on: req.sql)
        // Finished, or being finished, so there's nothing for this chunk to
        // add. The phone hands iOS a whole file's chunks at once and the NAS
        // commits the file when the last one lands, so iOS can still deliver
        // one it had queued after the file is done. Refusing it only made the
        // phone retry a chunk the file no longer needs. While it's being
        // finished every chunk is in by definition, and writing this one again
        // would write into a file that is being hashed and moved.
        if session.committed || session.finishing {
            return ChunkAcceptedResponse(
                receivedChunks: session.chunkCount, chunkCount: session.chunkCount,
                missingChunks: []
            )
        }
        guard index >= 0, index < session.chunkCount else {
            throw Abort(.badRequest, reason: "Chunk index out of range.")
        }

        guard let buffer = req.body.data, buffer.readableBytes > 0 else {
            throw Abort(.badRequest, reason: "Empty chunk body.")
        }

        // Catch a truncated transfer here rather than at hash verification, so
        // the client learns which specific chunk to retry.
        let isLast = index == session.chunkCount - 1
        let expected = isLast
            ? Int(session.byteSize) - index * session.chunkSize
            : session.chunkSize
        guard buffer.readableBytes == expected else {
            throw Abort(.badRequest,
                        reason: "Chunk \(index) should be \(expected) bytes, got \(buffer.readableBytes).")
        }

        // On the thread pool, not the task running this handler. Sixteen
        // megabytes to a busy disk can take a while, and Swift's concurrency
        // pool has one thread per core — four on the NAS — so a few chunk writes
        // at once were enough to leave every other request waiting for a thread.
        let store = req.blobStore
        let bytes = Data(buffer.readableBytesView)
        try await req.application.threadPool.runIfActive {
            try store.writeChunk(
                uploadID: uploadID, index: index, chunkSize: session.chunkSize, bytes: bytes
            )
        }

        // Without waiting for the disk to confirm it. This is only a note of
        // which chunks have arrived, and it is the one write here that can be
        // lost without harm: after a power cut the chunk simply reads as
        // missing, the phone sends it again, and the file is still checked
        // against its SHA-256 before it is kept. Waiting cost every chunk — and
        // so every photo — a trip to hard drives that were busy writing
        // thumbnails. The commit that records the photo still waits, as it must.
        //
        // The arrival goes in with it (`upload_chunk_arrivals`), under the same
        // terms: a record of when each chunk came, so a past upload can show
        // whether the phone sent steadily or in bursts. Only if the session is
        // still there, as the note of the chunk is.
        let chunkBytes = buffer.readableBytes
        try await req.withPinnedConnection { sql in
            try await sql.raw("BEGIN").run()
            do {
                try await sql.raw("SET LOCAL synchronous_commit TO OFF").run()
                try await sql.raw("""
                    WITH noted AS (
                        UPDATE upload_sessions
                        SET received_mask = set_bit(received_mask, \(bind: index), 1),
                            updated_at = now()
                        WHERE id = \(bind: uploadID)
                        RETURNING id
                    )
                    INSERT INTO upload_chunk_arrivals (upload_id, idx, bytes)
                    SELECT id, \(bind: index)::int, \(bind: chunkBytes)::int FROM noted
                    """).run()
                try await sql.raw("COMMIT").run()
            } catch {
                try? await sql.raw("ROLLBACK").run()
                throw error
            }
        }

        let missing = try await missingChunks(
            uploadID: uploadID, chunkCount: session.chunkCount, on: req.sql
        )

        let accepted = ChunkAcceptedResponse(
            receivedChunks: session.chunkCount - missing.count,
            chunkCount: session.chunkCount,
            missingChunks: missing
        )
        if missing.isEmpty {
            timing.mark("chunk")
            await autoCommit(session: session, device: device, req: req, timing: timing)
        }
        return accepted
    }

    /// Commits a file whose last chunk just landed, with the commit its probe
    /// sent ahead (`UploadProbeRequest.commit`), so the phone needn't be awake
    /// for it. Does nothing for an upload whose probe sent none, as from an
    /// older app, which commits for itself.
    ///
    /// The reason is cellular. The phone hands iOS a whole file's chunks at
    /// once so they keep going at full speed after the app is suspended, and
    /// the app may well be asleep when the last one lands. On 11-26 a 1.74 GB
    /// video took five hours because the app had to be woken for every step.
    ///
    /// Never throws: the chunk itself was accepted either way, and the phone's
    /// own commit, or its next probe, brings any real problem to light. Nor does
    /// it wait when another request already holds the file (`finish`); that
    /// one reports for both.
    private func autoCommit(
        session: SessionRow, device: AuthenticatedDevice, req: Request, timing: CommitTiming
    ) async {
        struct PendingRow: Decodable { let commitRequest: String? }
        var timing = timing
        do {
            guard let text = try await req.sql.raw("""
                SELECT commit_request::text AS "commitRequest" FROM upload_sessions
                WHERE id = \(bind: session.id) AND committed_at IS NULL
                """).first(decoding: PendingRow.self)?.commitRequest
            else { return }
            let input = try PendingCommit.decode(text)

            // Checked at the probe, but access can be taken away while a file
            // is on its way, and the phone isn't here to be told.
            try await SpaceAccess.requireContributor(
                spaceID: input.spaceID, userID: session.userID, on: req.sql
            )
            timing.mark("checks")

            switch try await finish(
                session: session, input: input, device: device,
                waitForOthers: false, req: req, timing: &timing
            ) {
            case .here(let result):
                let summary = timing.summary
                req.logger.info(
                    "auto-committed \(session.filename) (\(session.byteSize) bytes, dedup: \(result.deduplicated)) when its last chunk landed in \(summary)"
                )
            case .elsewhere, .busy:
                break
            }
        } catch {
            req.logger.warning(
                "auto-commit of \(session.filename) (upload \(session.id)) failed, left to the phone: \(String(reflecting: error))"
            )
        }
    }

    // MARK: - Commit

    @Sendable
    func commit(req: Request) async throws -> CommitUploadResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let uploadID = try req.parameters.require("uploadID", as: UUID.self)
        let input = try req.content.decode(CommitUploadRequest.self)
        // Where a commit's time goes, for the log line at the end. A phone saw
        // commits of one to two seconds and nothing said which part was slow.
        var timing = CommitTiming()

        let session = try await loadSession(uploadID: uploadID, userID: device.userID, on: req.sql)
        if session.committed {
            // Most often the NAS committed it when its last chunk landed
            // (`autoCommit`) and this is the phone catching up, so it gets
            // what that commit made. One committed before migration 0044,
            // which kept no result, gets the refusal it always got.
            guard let earlier = session.result else {
                throw Abort(.conflict, reason: "This upload was already committed.")
            }
            req.logger.debug("commit of \(session.filename) answered with its earlier result")
            return earlier
        }

        try await SpaceAccess.requireContributor(
            spaceID: input.spaceID, userID: device.userID, on: req.sql
        )

        let missing = try await missingChunks(
            uploadID: uploadID, chunkCount: session.chunkCount, on: req.sql
        )
        guard missing.isEmpty else {
            throw Abort(.badRequest, reason: "Still missing chunks: \(missing.prefix(10)).")
        }

        timing.mark("checks")

        switch try await finish(
            session: session, input: input, device: device,
            waitForOthers: true, req: req, timing: &timing
        ) {
        case .here(let result):
            let summary = timing.summary
            req.logger.info(
                "committed \(session.filename) (\(session.byteSize) bytes, dedup: \(result.deduplicated)) in \(summary)"
            )
            return result
        case .elsewhere(let result):
            let summary = timing.summary
            req.logger.info(
                "commit of \(session.filename) answered with the result of the one already under way, in \(summary)"
            )
            return result
        case .busy:
            // Only without waiting, which this doesn't ask for.
            throw Abort(.conflict, reason: "This upload is already being committed.")
        }
    }

    // MARK: - Finish

    /// How long a claim to finish an upload holds before another request may
    /// take it over: far past the slowest real finish, a large video's hash
    /// and move, so only a server that died partway leaves one this old.
    static let finishClaimSeconds = 600

    /// How long a commit waits for another request's finish before giving up.
    static let finishWait: Duration = .seconds(120)

    /// How a `finish` ended for the request that asked for it.
    private enum Finish {
        /// This request put the file together and recorded it.
        case here(CommitUploadResponse)
        /// Another request did, and this is what it made.
        case elsewhere(CommitUploadResponse)
        /// Another request has it, finished or under way, and this one was
        /// told not to wait.
        case busy
    }

    /// Puts an upload's file together and records it, once, however many
    /// requests ask. The phone's commit and the chunk that completes the file
    /// (`autoCommit`) both come here.
    ///
    /// One finisher per upload, by claim. Two at once used to break the file:
    /// the first discards staging when it's done, so the second found nothing,
    /// failed with a `BlobStoreError` and deleted the session, and the phone
    /// was told its finished upload had failed. Now the first to claim the
    /// upload finishes it; a later one waits, when `waitForOthers`, and
    /// answers with what the first made. A finish that fails without deleting
    /// the upload lets go, so a waiting commit takes it up itself.
    private func finish(
        session: SessionRow, input: CommitUploadRequest, device: AuthenticatedDevice,
        waitForOthers: Bool, req: Request, timing: inout CommitTiming
    ) async throws -> Finish {
        let deadline = ContinuousClock.now + Self.finishWait
        while true {
            if try await claimFinish(uploadID: session.id, req: req) {
                return .here(try await finishClaimed(
                    session: session, input: input, device: device, req: req, timing: &timing
                ))
            }
            guard waitForOthers else { return .busy }
            if let result = try await awaitFinish(
                uploadID: session.id, userID: session.userID, until: deadline, on: req.sql
            ) {
                timing.mark("waited")
                return .elsewhere(result)
            }
            // Let go without finishing, and the upload is still here: try it
            // here, unless the wait has already run out.
            guard ContinuousClock.now < deadline else {
                throw Abort(.conflict, reason: "This upload is still being committed.")
            }
        }
    }

    /// Takes the claim to finish an upload. False when it's committed already
    /// or another request holds a claim younger than `finishClaimSeconds`.
    ///
    /// One statement, so two requests can't both take it: the second's update
    /// waits on the first's row lock, then finds the claim set and matches
    /// nothing. Without waiting for the disk, like a chunk's note: a claim lost
    /// to a power cut was held by a server that is gone too, and the commit
    /// that follows waits for the disk, which makes this durable with it.
    private func claimFinish(uploadID: UUID, req: Request) async throws -> Bool {
        let lifetime = Self.finishClaimSeconds
        return try await req.withPinnedConnection { sql -> Bool in
            try await sql.raw("BEGIN").run()
            do {
                try await sql.raw("SET LOCAL synchronous_commit TO OFF").run()
                let claimed = try await sql.raw("""
                    UPDATE upload_sessions SET commit_claimed_at = now()
                    WHERE id = \(bind: uploadID) AND committed_at IS NULL
                      AND (commit_claimed_at IS NULL
                           OR commit_claimed_at < now() - (\(bind: lifetime) * interval '1 second'))
                    RETURNING id
                    """).first(decoding: IDRow.self) != nil
                try await sql.raw("COMMIT").run()
                return claimed
            } catch {
                try? await sql.raw("ROLLBACK").run()
                throw error
            }
        }
    }

    /// Waits for another request's finish, reading the session every 250 ms.
    /// Returns what it made, or nil if it let go without finishing and the
    /// upload is still there to try again.
    ///
    /// Throws 404 when the session goes, which is how a failed finish ends
    /// (`finishClaimed`), and what the phone gets for that upload from then
    /// on; 409 when the wait runs out.
    private func awaitFinish(
        uploadID: UUID, userID: UUID, until deadline: ContinuousClock.Instant,
        on sql: any SQLDatabase
    ) async throws -> CommitUploadResponse? {
        while true {
            let session = try await loadSession(uploadID: uploadID, userID: userID, on: sql)
            if session.committed {
                guard let result = session.result else {
                    throw Abort(.conflict, reason: "This upload was already committed.")
                }
                return result
            }
            guard session.finishing else { return nil }
            guard ContinuousClock.now < deadline else {
                throw Abort(.conflict, reason: "This upload is still being committed.")
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// The finish itself, under the claim `claimFinish` took: checks the file
    /// against its hash, moves it into the blob store, reads it, and records
    /// it, which clears the claim with the rest. Any failure lets go of the
    /// claim, so a later commit can try again.
    private func finishClaimed(
        session: SessionRow, input: CommitUploadRequest, device: AuthenticatedDevice,
        req: Request, timing: inout CommitTiming
    ) async throws -> CommitUploadResponse {
        let uploadID = session.id
        do {
            return try await assembleAndRecord(
                session: session, input: input, device: device, req: req, timing: &timing
            )
        } catch {
            // Let go, so a waiting commit or a later one can try again. A
            // failure that deleted the session leaves no row, and this matches
            // nothing.
            try? await req.sql.raw("""
                UPDATE upload_sessions SET commit_claimed_at = NULL
                WHERE id = \(bind: uploadID) AND committed_at IS NULL
                """).run()
            throw error
        }
    }

    private func assembleAndRecord(
        session: SessionRow, input: CommitUploadRequest, device: AuthenticatedDevice,
        req: Request, timing: inout CommitTiming
    ) async throws -> CommitUploadResponse {
        let uploadID = session.id
        let fileExtension = BlobStore.fileExtension(for: session.filename)
        let stored: BlobStore.Stored
        do {
            // On the thread pool — see `uploadChunk`. This reads the whole
            // upload back to hash it: for a large video, seconds of disk that
            // used to hold one of the four threads every other request was
            // waiting on.
            let store = req.blobStore
            let sha256 = session.sha256
            stored = try await req.application.threadPool.runIfActive {
                try store.assemble(
                    uploadID: uploadID,
                    expectedSHA256: sha256,
                    fileExtension: fileExtension
                )
            }
        } catch let error as BlobStoreError {
            // Staging is already discarded; clear the session so the client can
            // start clean rather than resuming into the same failure.
            try? await req.sql.raw("DELETE FROM upload_sessions WHERE id = \(bind: uploadID)").run()
            req.logger.error("upload \(uploadID) failed to assemble: \(error)")
            throw Abort(.unprocessableEntity, reason: String(describing: error))
        }

        let blob = stored.url
        timing.mark("assemble")
        timing.note("of it waiting for the disk", stored.waitedForDisk)

        // Read before the photo is recorded rather than after, so that what it
        // finds is recorded with it — see the transaction below. Lean on
        // purpose — `dumpExif: false`. The timeline needs captured_at and
        // dimensions at once (a Mac upload sends no dimensions, so the grid
        // can't lay it out until this fills them), but the full exif dump is a
        // second exiftool run whose only reader is the Information panel; it
        // goes to the queue.
        //
        // A read that fails costs the photo nothing: it is recorded with what
        // the phone said about it, and the queued metadata job reads it again.
        var metadata: MediaProbe.Metadata?
        do {
            metadata = try await MediaProbe.probe(
                url: blob, mediaType: input.mediaType, dumpExif: false
            )
        } catch {
            req.logger.warning("inline metadata probe failed for \(session.filename): \(error)")
        }
        let probed = metadata

        timing.mark("probe")

        let result = try await Self.record(
            sha256: session.sha256, byteSize: session.byteSize, filename: session.filename,
            fileExtension: fileExtension, input: input, probed: probed,
            device: device, uploadID: uploadID, req: req
        )

        timing.mark("record")
        req.blobStore.discardStaging(uploadID: uploadID)
        // Anything still kept of iOS's own try at this photo isn't needed now.
        await InterruptedUploads.forget(
            sourceLocalID: input.sourceLocalID, device: device, req: req
        )
        return result
    }

    /// Records a stored file as a photo in a space: the asset, its placement,
    /// the change, the activity, what the file says, and the jobs that render
    /// it. Shared by `commit` and `BackgroundUploadController`, which differ only
    /// in how the bytes arrived.
    ///
    /// With an `uploadID`, it also marks that upload committed in the same
    /// transaction, with what the commit made (`markCommitted`).
    ///
    /// One copy per library. Two uploads of the same file can race: the app's
    /// own and the one iOS sends in the background, or two of the person's
    /// devices. Both pass their checks before either has recorded anything, and
    /// both used to be recorded, the same photo twice in the grid. Taken in turn
    /// on the file's hash, the second finds the first's photo and joins it.
    static func record(
        sha256: String, byteSize: Int64, filename: String, fileExtension: String,
        input: CommitUploadRequest, probed: MediaProbe.Metadata?,
        device: AuthenticatedDevice, uploadID: UUID?, req: Request
    ) async throws -> CommitUploadResponse {
        // The blob store is where the file lives; the browsable tree is a
        // mirror, and `BrowseTreeWorker` is now the only thing that writes it.
        //
        // Placing eagerly here used to save the twenty seconds until the next
        // sweep, and it was worth it while a photo went to exactly one folder.
        // A shared photograph now goes to one folder per member, and that set
        // changes as people join and leave — so there is a reconciler for it,
        // and a second implementation racing the reconciler at commit time
        // would only be a way for the two to disagree.
        let storagePath: String? = nil

        // What the device says it is, if that's a picture or a video, and
        // otherwise what its name says.
        let mime = UntrustedMedia.contentType(input.mime)
            ?? LibraryScanner.mimeType(for: fileExtension)

        // To the millisecond when the phone sent it that finely, so photos
        // taken within one second keep the order they were taken in.
        let capturedAt = input.preciseCapturedAt
        let geocoder = req.application.geocoder
        let logger = req.logger

        // Everything the upload writes, in one transaction and so one wait for
        // the disk.
        //
        // It used to be six: the photo, then two statements of metadata, then
        // three jobs for the background worker, each its own commit — and
        // Postgres holds every commit until the disk confirms it. On the NAS's
        // hard drives, busy writing thumbnails at the same time, each of those
        // waits ran from a few hundredths of a second to over one, and a
        // phone's log showed commits of one and a half to four seconds, almost
        // all of it waiting. One commit waits once.
        //
        // It is also the right shape. A photo is never on the timeline without
        // its capture time and place, or without the job that makes its
        // thumbnails: all of it becomes visible at the same moment, or none.
        return try await req.withPinnedConnection { sql -> CommitUploadResponse in
            try await sql.raw("BEGIN").run()
            do {
                try await sql.raw("""
                    SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "\(input.spaceID)/\(sha256)"), 0))
                    """).run()
                struct PlacedRow: Decodable { let id: UUID; let assetID: UUID }
                if let placed = try await sql.raw("""
                    SELECT sa.id, sa.asset_id AS "assetID"
                    FROM space_assets sa JOIN assets a ON a.id = sa.asset_id
                    WHERE sa.space_id = \(bind: input.spaceID) AND sa.deleted_at IS NULL
                      AND a.sha256 = \(bind: sha256)
                    LIMIT 1
                    """).first(decoding: PlacedRow.self) {
                    let result = CommitUploadResponse(
                        assetID: placed.assetID, spaceAssetID: placed.id,
                        deduplicated: true, changeSeq: 0
                    )
                    if let uploadID {
                        try await Self.markCommitted(uploadID: uploadID, result: result, on: sql)
                    }
                    try await sql.raw("COMMIT").run()
                    return result
                }

                let alreadyStored = try await sql.raw("""
                    SELECT id FROM assets WHERE sha256 = \(bind: sha256)
                    """).first(decoding: IDRow.self) != nil

                guard let asset = try await sql.raw("""
                    INSERT INTO assets
                        (sha256, byte_size, media_type, mime, blob_ext, width, height, duration_ms,
                         captured_at, captured_tz_off, tz_off_fallback, captured_at_fallback,
                         local_captured_at, lat, lon, is_raw,
                         live_group_id, burst_id, burst_pick, media_subtypes, storage_path)
                    VALUES
                        (\(bind: sha256), \(bind: byteSize),
                         \(bind: input.mediaType.rawValue), \(bind: mime),
                         \(bind: fileExtension),
                         \(bind: input.width), \(bind: input.height), \(bind: input.durationMs),
                         \(bind: capturedAt), \(bind: input.capturedTZOffset),
                         \(bind: input.capturedTZOffsetFallback), \(bind: input.capturedAtFallback),
                         (\(bind: capturedAt)
                            + COALESCE(\(bind: input.capturedTZOffset), 0) * interval '1 second')
                            AT TIME ZONE 'UTC',
                         \(bind: input.latitude), \(bind: input.longitude), \(bind: input.isRaw),
                         \(bind: input.liveGroupID), \(bind: input.burstID),
                         \(bind: input.burstPick),
                         \(bind: input.subtypes.map(\.rawValue)), \(bind: storagePath))
                    RETURNING id
                    """).first(decoding: IDRow.self) else {
                    throw Abort(.internalServerError, reason: "Could not record asset.")
                }

                guard let placement = try await sql.raw("""
                    INSERT INTO space_assets
                        (space_id, asset_id, uploaded_by_user_id, source_device_id,
                         source_local_id, filename)
                    VALUES
                        (\(bind: input.spaceID), \(bind: asset.id), \(bind: device.userID),
                         \(bind: device.deviceID), \(bind: input.sourceLocalID),
                         \(bind: filename))
                    ON CONFLICT (space_id, asset_id)
                    DO UPDATE SET deleted_at = NULL
                    RETURNING id
                    """).first(decoding: IDRow.self) else {
                    throw Abort(.internalServerError, reason: "Could not place asset in space.")
                }

                let seq = try await ChangeLog.append(
                    spaceID: input.spaceID,
                    entity: "space_asset",
                    entityID: placement.id,
                    op: "insert",
                    on: sql
                )

                try await ActivityTracker.record(
                    spaceID: input.spaceID,
                    userID: device.userID,
                    mediaType: input.mediaType,
                    on: sql
                )

                // What the file itself says, filling what the phone didn't.
                if let probed {
                    try await Self.bestEffort("metadata", on: sql, logger: logger) {
                        try await DerivationWorker.applyMetadata(
                            probed, assetID: asset.id, on: sql, geocoder: geocoder
                        )
                    }
                }

                // Derivation is keyed on what this row actually has, not on the
                // dedup flag. `deduplicated` means the *bytes* were seen before —
                // not that the thumbnails still exist (purge deletes
                // content-addressed derivatives while leaving the asset row) and
                // never that this fresh row carries its own derived_at/thumbhash.
                // Keying the work on dedup left a re-upload of purged content gray
                // forever, with no derivation job at all. So this runs for every
                // commit; a genuine duplicate just regenerates identical
                // thumbnails, which is rare because the .have fast path links
                // instead.
                //
                // The exif dump and the thumbnails. Thumbnails outrank metadata in
                // the worker's claim, so the tiles a person is watching fill
                // before the deep metadata does. The thumbnails are not optional:
                // a photo recorded without the job that makes them would stay
                // gray, so if queuing them fails, the whole commit does.
                try await Self.bestEffort("metadata_job", on: sql, logger: logger) {
                    try await DerivationWorker.enqueue(
                        assetID: asset.id, kind: "metadata", on: sql
                    )
                }
                try await DerivationWorker.enqueue(
                    assetID: asset.id, kind: "thumbnails", on: sql
                )
                // And, for a video, its stream ladder: the sizes it plays in
                // away from home. Queued at upload rather than built on demand:
                // a 4K transcode takes minutes on this box, so waiting until
                // someone presses play on mobile data would mean waiting
                // through it. The job no-ops for a Live Photo's motion and for
                // clips already lean enough to stream as they are. It sits
                // behind thumbnails in the worker's order, which is right —
                // nobody is watching a transcode, but they are watching the grid
                // fill — and ahead of every older video still waiting for one.
                //
                // Non-fatal, but *logged*. This was once a bare `try?`, and when
                // the job kind turned out to violate a CHECK constraint the
                // failure went nowhere at all: uploads succeeded, no rendition
                // was ever queued, and the only way to find out was to read the
                // queue by hand.
                if input.mediaType == .video {
                    try await Self.bestEffort("ladder_job", on: sql, logger: logger) {
                        try await DerivationWorker.enqueue(
                            assetID: asset.id, kind: StreamLadder.jobKind, on: sql
                        )
                    }
                }

                let result = CommitUploadResponse(
                    assetID: asset.id,
                    spaceAssetID: placement.id,
                    deduplicated: alreadyStored,
                    changeSeq: seq
                )
                if let uploadID {
                    try await Self.markCommitted(uploadID: uploadID, result: result, on: sql)
                }

                try await sql.raw("COMMIT").run()

                return result
            } catch {
                try? await sql.raw("ROLLBACK").run()
                throw error
            }
        }
    }

    /// Marks an upload committed, inside `record`'s transaction, with what the
    /// commit made, and lets go of the claim to finish it.
    ///
    /// The result is kept so a second commit of the same upload answers with
    /// it rather than a refusal: the NAS commits a file when its last chunk
    /// lands (`autoCommit`), and the phone, when it next wakes, commits it too
    /// and needs to learn what it became.
    private static func markCommitted(
        uploadID: UUID, result: CommitUploadResponse, on sql: any SQLDatabase
    ) async throws {
        try await sql.raw("""
            UPDATE upload_sessions
            SET committed_at = now(),
                commit_claimed_at = NULL,
                asset_id = \(bind: result.assetID),
                space_asset_id = \(bind: result.spaceAssetID),
                change_seq = \(bind: result.changeSeq),
                deduplicated = \(bind: result.deduplicated)
            WHERE id = \(bind: uploadID)
            """).run()
    }

    /// Runs `body` inside a savepoint, so a failure in it undoes only its own
    /// statements and the transaction around it carries on.
    ///
    /// What a write that is allowed to fail needs once it shares a transaction
    /// with ones that aren't: in Postgres a failed statement otherwise aborts
    /// the whole transaction, and a job that couldn't be queued would take the
    /// photo down with it. Logged, because a failure nobody hears about is how
    /// the playback queue once went empty for weeks.
    private static func bestEffort(
        _ name: String,
        on sql: any SQLDatabase,
        logger: Logger,
        _ body: () async throws -> Void
    ) async throws {
        try await sql.raw("SAVEPOINT \(unsafeRaw: name)").run()
        do {
            try await body()
            try await sql.raw("RELEASE SAVEPOINT \(unsafeRaw: name)").run()
        } catch {
            logger.warning("commit went on without \(name): \(String(reflecting: error))")
            try await sql.raw("ROLLBACK TO SAVEPOINT \(unsafeRaw: name)").run()
        }
    }

    /// Split times for one commit, logged with it: "1.84s — checks 0.03s,
    /// assemble 0.12s, record 0.20s, …". Wall-clock from the handler's start,
    /// so waiting for the CPU or a disk shows up in whichever step waited.
    struct CommitTiming {
        private let start = ContinuousClock.now
        private var last = ContinuousClock.now
        private var steps: [(String, Duration)] = []

        mutating func mark(_ step: String) {
            let now = ContinuousClock.now
            steps.append((step, now - last))
            last = now
        }

        /// A part of the step just marked, worth naming on its own.
        mutating func note(_ part: String, _ duration: Duration) {
            steps.append((part, duration))
        }

        var summary: String {
            let total = Self.seconds(ContinuousClock.now - start)
            let parts = steps.map { "\($0.0) \(Self.seconds($0.1))" }
            return "\(total) — " + parts.joined(separator: ", ")
        }

        private static func seconds(_ duration: Duration) -> String {
            let (whole, fraction) = duration.components
            let value = Double(whole) + Double(fraction) / 1e18
            return String(format: "%.2fs", value)
        }
    }


    /// Copies a photo into a space and returns the new asset row's id.
    ///
    /// Adding to a shared library copies the file, the way Synology Photos
    /// copies into its Shared Space. A row pointing at someone else's file
    /// would mean the shared library's contents live inside a personal home
    /// directory — the folder would look right in File Station and be a lie.
    ///
    /// Metadata and `derived_at` are copied with it, and derivatives are keyed
    /// by content hash, so the copy needs no re-probe and no new thumbnails.
    ///
    /// Returns nil when the library layout is off, in which case the caller
    /// falls back to sharing the asset row — the pre-§3a behavior.
    /// Internal rather than private: the batch share endpoint in
    /// `MediaEditController` is the same operation done fifty times, and two
    /// implementations of "copy a photo into a space" would drift.
    ///
    /// Where the copy lands is not decided here. The new row starts with no
    /// `storage_path`, and `BrowseTreeWorker` files it into every folder the
    /// caller's placement entitles it to — so the only question for this
    /// function is whether there is a file to copy at all.
    static func copyIntoSpace(assetID: UUID, req: Request) async throws -> UUID? {
        let configuration = BrowseTree.Configuration.fromEnvironment()
        guard configuration.enabled else { return nil }

        // Nothing to copy from: this row still lives in the blob store.
        struct SourceRow: Decodable { let storagePath: String? }
        guard let source = try await req.sql.raw("""
            SELECT storage_path AS "storagePath" FROM assets WHERE id = \(bind: assetID)
            """).first(decoding: SourceRow.self),
              let sourcePath = source.storagePath,
              FileManager.default.fileExists(atPath: sourcePath)
        else { return nil }

        // A copy of the row to go with the copy of the file. derived_at comes
        // along so the worker doesn't redo work whose output is already on disk
        // under the shared content hash.
        struct NewID: Decodable { let id: UUID }
        guard let created = try await req.sql.raw("""
            INSERT INTO assets
                (sha256, byte_size, media_type, mime, blob_ext, width, height, duration_ms,
                 captured_at, captured_tz_off, tz_off_fallback, local_captured_at,
                 lat, lon, place_name, place_version, destination, destination_version,
                 camera_make, camera_model, lens, iso, aperture,
                 shutter, focal_len, exposure_bias, dynamic_range, orientation,
                 is_raw, live_group_id, burst_id, burst_pick, media_subtypes, thumbhash, exif,
                 thumb_version, derived_at, storage_path)
            SELECT sha256, byte_size, media_type, mime, blob_ext, width, height, duration_ms,
                   captured_at, captured_tz_off, tz_off_fallback, local_captured_at,
                   lat, lon, place_name, place_version, destination, destination_version,
                   camera_make, camera_model, lens, iso, aperture,
                   shutter, focal_len, exposure_bias, dynamic_range, orientation,
                   is_raw, live_group_id, burst_id, burst_pick, media_subtypes, thumbhash, exif,
                   thumb_version, derived_at, NULL
            FROM assets WHERE id = \(bind: assetID)
            RETURNING id
            """).first(decoding: NewID.self) else { return nil }
        return created.id
    }

    // MARK: - Link an existing blob into a space

    /// The `.have` path, and how a photo moves from Personal to Family Shared:
    /// a row, not a copy.
    @Sendable
    func link(req: Request) async throws -> CommitUploadResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let spaceID = try req.parameters.require("spaceID", as: UUID.self)
        let assetID = try req.parameters.require("assetID", as: UUID.self)
        let input = try req.content.decode(LinkAssetRequest.self)

        try await SpaceAccess.requireContributor(
            spaceID: spaceID, userID: device.userID, on: req.sql
        )

        // Linking is a read of the source as much as a write to the target: you
        // may only place an asset you can already see. Without this, holding an
        // asset id is enough to pull any file in the household into your own
        // library — and ids leak far more easily than blobs do.
        //
        // 404 rather than 403, so this doesn't confirm the asset exists.
        struct MediaRow: Decodable { let mediaType: String }
        guard let media = try await req.sql.raw("""
            SELECT a.media_type AS "mediaType" FROM assets a
            WHERE a.id = \(bind: assetID)
              AND EXISTS (
                  SELECT 1 FROM space_assets sa
                  JOIN space_members m ON m.space_id = sa.space_id
                  WHERE sa.asset_id = a.id AND sa.deleted_at IS NULL
                    AND m.user_id = \(bind: device.userID)
              )
            """).first(decoding: MediaRow.self) else {
            throw Abort(.notFound, reason: "No such asset.")
        }

        return try await Self.place(
            assetID: assetID, in: spaceID, sourceLocalID: input.sourceLocalID,
            mediaType: MediaType(rawValue: media.mediaType) ?? .photo,
            device: device, req: req
        )
    }

    /// Puts an asset the person can already see into a space, copying its file
    /// where the library layout calls for one. The second half of `link`, and
    /// how a background upload of a photo the NAS already has ends.
    static func place(
        assetID: UUID, in spaceID: UUID, sourceLocalID: String?, mediaType: MediaType,
        device: AuthenticatedDevice, req: Request
    ) async throws -> CommitUploadResponse {
        // Already here: nothing to copy, nothing to insert.
        let alreadyPlaced = try await req.sql.raw("""
            SELECT id FROM space_assets
            WHERE space_id = \(bind: spaceID) AND asset_id = \(bind: assetID)
              AND deleted_at IS NULL
            """).first(decoding: IDRow.self)

        // Sharing copies the file. Falls back to sharing the row when the
        // library layout is off, which is the pre-§3a behavior.
        let targetAssetID: UUID
        if alreadyPlaced != nil {
            targetAssetID = assetID
        } else {
            targetAssetID = try await copyIntoSpace(
                assetID: assetID, req: req
            ) ?? assetID
        }

        return try await req.withPinnedConnection { sql -> CommitUploadResponse in
            try await sql.raw("BEGIN").run()
            do {
                let existing = alreadyPlaced

                // Under the name it has where the person can already see it,
                // in Info and for its File Station copy (`PlacementName`).
                guard let placement = try await sql.raw("""
                    INSERT INTO space_assets
                        (space_id, asset_id, uploaded_by_user_id, source_device_id, source_local_id,
                         filename)
                    VALUES
                        (\(bind: spaceID), \(bind: targetAssetID), \(bind: device.userID),
                         \(bind: device.deviceID), \(bind: sourceLocalID),
                         \(PlacementName.from(asset: assetID, seenBy: device.userID, preferring: nil)))
                    ON CONFLICT (space_id, asset_id)
                    DO UPDATE SET deleted_at = NULL,
                                  filename = COALESCE(space_assets.filename, EXCLUDED.filename)
                    RETURNING id
                    """).first(decoding: IDRow.self) else {
                    throw Abort(.internalServerError, reason: "Could not place asset in space.")
                }

                var seq: Int64 = 0
                if existing == nil {
                    seq = try await ChangeLog.append(
                        spaceID: spaceID,
                        entity: "space_asset",
                        entityID: placement.id,
                        op: "insert",
                        on: sql
                    )
                    try await ActivityTracker.record(
                        spaceID: spaceID,
                        userID: device.userID,
                        mediaType: mediaType,
                        on: sql
                    )
                }

                try await sql.raw("COMMIT").run()

                return CommitUploadResponse(
                    assetID: targetAssetID,
                    spaceAssetID: placement.id,
                    deduplicated: true,
                    changeSeq: seq
                )
            } catch {
                try? await sql.raw("ROLLBACK").run()
                throw error
            }
        }
    }

    // MARK: - Helpers

    private func loadSession(
        uploadID: UUID,
        userID: UUID,
        on sql: any SQLDatabase
    ) async throws -> SessionRow {
        guard let session = try await sql.raw("""
            SELECT id,
                   user_id     AS "userID",
                   space_id    AS "spaceID",
                   sha256,
                   byte_size   AS "byteSize",
                   filename,
                   chunk_size  AS "chunkSize",
                   chunk_count AS "chunkCount",
                   (committed_at IS NOT NULL) AS committed,
                   (commit_claimed_at IS NOT NULL
                    AND commit_claimed_at >= now() - (\(bind: Self.finishClaimSeconds) * interval '1 second'))
                       AS finishing,
                   asset_id       AS "assetID",
                   space_asset_id AS "spaceAssetID",
                   change_seq     AS "changeSeq",
                   deduplicated
            FROM upload_sessions
            WHERE id = \(bind: uploadID)
            """).first(decoding: SessionRow.self) else {
            throw Abort(.notFound, reason: "No such upload session.")
        }
        // 404 rather than 403 — another user's session shouldn't be discoverable.
        guard session.userID == userID else {
            throw Abort(.notFound, reason: "No such upload session.")
        }
        return session
    }

    private func missingChunks(
        uploadID: UUID,
        chunkCount: Int,
        on sql: any SQLDatabase
    ) async throws -> [Int] {
        try await sql.raw("""
            SELECT i::int AS idx
            FROM upload_sessions s, generate_series(0, \(bind: chunkCount - 1)) AS i
            WHERE s.id = \(bind: uploadID) AND get_bit(s.received_mask, i) = 0
            ORDER BY i
            """).all(decoding: IndexRow.self).map(\.idx)
    }
}
