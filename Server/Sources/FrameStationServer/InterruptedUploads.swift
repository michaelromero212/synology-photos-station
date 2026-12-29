import Foundation
import NIOCore
import SQLKit
import Vapor

/// The part of a file that arrived before iOS's transfer of it was cut off.
///
/// iOS sends a photo whole while the app is closed, in one request it can't
/// resume (`BackgroundUploadController`). A long video that dropped near the
/// end, or that was still on its way when the app was opened and took over,
/// used to start again from its first byte. Now what arrived stays in the
/// staging area, and when the app's own upload of the same photo begins, the
/// whole chunks in it are marked as received (`take`), so only the rest is sent.
///
/// Matched by the device and the photo's identifier on it, because the hash of
/// a file isn't known until all of it is here. That's enough to go on, and
/// never trusted: the commit checks the finished file against the hash the app
/// sent, and a file put together from the wrong beginning fails it and is sent
/// again from the start.
enum InterruptedUploads {
    /// Less than one chunk of what an app sends on Wi-Fi isn't worth keeping:
    /// a file that small goes in a single chunk, and starts over in seconds.
    static let worthKeeping = Int64(UploadController.chunkSize)

    private struct IDRow: Decodable { let id: UUID }

    /// Keeps what arrived of an interrupted upload, unless more of the same
    /// photo is here already. Its staging folder goes when it isn't kept.
    static func keep(
        stagingID: UUID, receivedBytes: Int64, byteSize: Int64?, sourceLocalID: String?,
        device: AuthenticatedDevice, req: Request
    ) async {
        let store = req.blobStore
        guard let sourceLocalID, receivedBytes >= worthKeeping else {
            store.discardStaging(uploadID: stagingID)
            return
        }
        do {
            // Taken out and put back rather than updated in place, so the
            // folder of the one it replaces is known and can go.
            let dropped = try await req.withPinnedConnection { sql -> UUID? in
                try await sql.raw("BEGIN").run()
                do {
                    try await sql.raw("""
                        SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "interrupted/\(device.deviceID)/\(sourceLocalID)"), 0))
                        """).run()
                    let longer = try await sql.raw("""
                        SELECT id FROM interrupted_uploads
                        WHERE device_id = \(bind: device.deviceID)
                          AND source_local_id = \(bind: sourceLocalID)
                          AND received_bytes >= \(bind: receivedBytes)
                        """).first(decoding: IDRow.self) != nil
                    if longer {
                        try await sql.raw("COMMIT").run()
                        return stagingID
                    }
                    let replaced = try await sql.raw("""
                        DELETE FROM interrupted_uploads
                        WHERE device_id = \(bind: device.deviceID)
                          AND source_local_id = \(bind: sourceLocalID)
                        RETURNING id
                        """).first(decoding: IDRow.self)
                    try await sql.raw("""
                        INSERT INTO interrupted_uploads
                            (id, user_id, device_id, source_local_id, byte_size, received_bytes)
                        VALUES
                            (\(bind: stagingID), \(bind: device.userID), \(bind: device.deviceID),
                             \(bind: sourceLocalID), \(bind: byteSize), \(bind: receivedBytes))
                        """).run()
                    try await sql.raw("COMMIT").run()
                    return replaced?.id
                } catch {
                    try? await sql.raw("ROLLBACK").run()
                    throw error
                }
            }
            if let dropped { store.discardStaging(uploadID: dropped) }
            if dropped != stagingID {
                req.logger.info(
                    "background upload cut off after \(receivedBytes) of \(byteSize.map(String.init) ?? "unknown") bytes, kept for the app to continue from"
                )
            }
        } catch {
            store.discardStaging(uploadID: stagingID)
            req.logger.warning("couldn't keep an interrupted upload: \(String(reflecting: error))")
        }
    }

    /// Gives what arrived of this photo to an upload that has just been opened
    /// for it, as the start of its file, and returns how many bytes that is.
    ///
    /// Inside the probe's transaction, holding the row it takes, so two probes
    /// can't both have it. Only for an upload opened by this probe: one from
    /// before may have a chunk being written at this moment.
    static func take(
        for uploadID: UUID, sourceLocalID: String, byteSize: Int64, chunkSize: Int,
        device: AuthenticatedDevice, on sql: any SQLDatabase, req: Request
    ) async throws -> Int64 {
        struct Row: Decodable { let id: UUID; let receivedBytes: Int64 }
        guard let found = try await sql.raw("""
            DELETE FROM interrupted_uploads
            WHERE device_id = \(bind: device.deviceID) AND user_id = \(bind: device.userID)
              AND source_local_id = \(bind: sourceLocalID)
              AND received_bytes >= \(bind: chunkSize) AND received_bytes <= \(bind: byteSize)
              AND (byte_size IS NULL OR byte_size = \(bind: byteSize))
            RETURNING id, received_bytes AS "receivedBytes"
            """).first(decoding: Row.self)
        else { return 0 }
        let store = req.blobStore
        return try await req.application.threadPool.runIfActive {
            store.adoptStaging(from: found.id, for: uploadID) ? found.receivedBytes : 0
        }
    }

    /// Lets go of what's kept for a photo that has now arrived whole.
    static func forget(
        sourceLocalID: String?, device: AuthenticatedDevice, req: Request
    ) async {
        guard let sourceLocalID else { return }
        do {
            let gone = try await req.sql.raw("""
                DELETE FROM interrupted_uploads
                WHERE device_id = \(bind: device.deviceID)
                  AND source_local_id = \(bind: sourceLocalID)
                RETURNING id
                """).all(decoding: IDRow.self)
            for row in gone { req.blobStore.discardStaging(uploadID: row.id) }
        } catch {
            // The retention pass takes it in the end.
            req.logger.warning("couldn't clear an interrupted upload: \(String(reflecting: error))")
        }
    }
}
