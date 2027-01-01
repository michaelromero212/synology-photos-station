import Crypto
import Foundation
import Vapor
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Content-addressed storage on the NAS filesystem.
///
/// Layout (ARCHITECTURE.md §4):
/// ```
/// /data/blobs/ab/cd/abcd….heic             SHA-256 named
/// /data/derivatives/ab/cd/abcd…/           thumbnails, preview, poster
/// /data/incoming/<uploadID>/upload.data    an upload in progress
/// ```
///
/// An upload that is never finished is cleared away by the retention pass,
/// its staging folder with it. See `RetentionWorker.sweepAbandonedUploads`.
///
/// The copies people browse in File Station live in their DSM homes and are
/// kept there by `BrowseTreeWorker`.
///
/// Originals are stored byte-for-byte. Nothing here ever rewrites an original —
/// re-encoding destroys HDR gain maps, ProRAW, depth data, and Live Photo
/// pairing.
struct BlobStore: Sendable {
    let root: URL

    private var fm: FileManager { .default }

    init(root: String) {
        self.root = URL(fileURLWithPath: root, isDirectory: true)
    }

    // MARK: - Paths

    /// Two levels of 256-way sharding keeps directory sizes sane: ~100k assets
    /// spread over 65,536 buckets is a couple of files each.
    func blobPath(sha256: String, fileExtension: String) -> URL {
        let shardA = String(sha256.prefix(2))
        let shardB = String(sha256.dropFirst(2).prefix(2))
        let name = fileExtension.isEmpty ? sha256 : "\(sha256).\(fileExtension)"
        return root
            .appendingPathComponent("blobs", isDirectory: true)
            .appendingPathComponent(shardA, isDirectory: true)
            .appendingPathComponent(shardB, isDirectory: true)
            .appendingPathComponent(name)
    }

    /// `derivatives/ab/cd/<sha256>/` — thumbnails, preview, poster, HLS.
    /// Sharded the same way as blobs so the two trees stay navigable together.
    func derivativeDirectory(sha256: String) -> URL {
        root
            .appendingPathComponent("derivatives", isDirectory: true)
            .appendingPathComponent(String(sha256.prefix(2)), isDirectory: true)
            .appendingPathComponent(String(sha256.dropFirst(2).prefix(2)), isDirectory: true)
            .appendingPathComponent(sha256, isDirectory: true)
    }

    func derivativePath(sha256: String, name: String) -> URL {
        derivativeDirectory(sha256: sha256).appendingPathComponent(name)
    }

    func stagingDirectory(uploadID: UUID) -> URL {
        root
            .appendingPathComponent("incoming", isDirectory: true)
            .appendingPathComponent(uploadID.uuidString, isDirectory: true)
    }

    /// The file an upload's chunks are written into, each at its own offset.
    /// At commit it becomes the blob itself.
    func uploadDataPath(uploadID: UUID) -> URL {
        stagingDirectory(uploadID: uploadID).appendingPathComponent("upload.data")
    }

    // MARK: - Chunks

    /// Writes one chunk where it belongs in the finished file.
    ///
    /// Straight into the one file the upload will become, at the chunk's own
    /// offset, so the commit has nothing to copy. Chunks used to land as files
    /// of their own, and the commit read them all back and wrote the whole
    /// upload out a second time. On the NAS's hard drives that copy was 25.4 s
    /// of a 25.8 s commit for a 1.7 GB video, and 15 to 19 s for 1.2 to 1.3 GB
    /// ones.
    ///
    /// Chunks arrive in any order, the phone sending two at once, and each
    /// lands at its offset regardless: a chunk not yet sent is a hole until it
    /// arrives. Nothing here is trusted. The commit checks the whole file
    /// against the SHA-256 the phone sent before keeping it.
    ///
    /// A chunk only gets here whole: Vapor collects the body before the
    /// handler runs, and `uploadChunk` checks its size first. A crash mid-write
    /// leaves the chunk unrecorded, so it's sent again, and anything torn that
    /// slips past is a hash mismatch at commit.
    func writeChunk(uploadID: UUID, index: Int, chunkSize: Int, bytes: Data) throws {
        let directory = stagingDirectory(uploadID: uploadID)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        // Created if missing and never truncated: two chunks can arrive at
        // once, and either may be the first. 0o666 is what Foundation's
        // `createFile` asks for, so the blob ends up with the same permissions
        // an assembled one had.
        let path = uploadDataPath(uploadID: uploadID).path
        let descriptor = open(path, O_WRONLY | O_CREAT, 0o666)
        guard descriptor >= 0 else { throw BlobStoreError.cannotCreate(path) }
        defer { close(descriptor) }

        let offset = off_t(index) * off_t(chunkSize)
        try bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var written = 0
            while written < buffer.count {
                let result = pwrite(
                    descriptor, base + written, buffer.count - written,
                    offset + off_t(written)
                )
                if result < 0 {
                    if errno == EINTR { continue }
                    throw BlobStoreError.cannotWrite(path, errno)
                }
                written += result
            }
        }
        Self.startWriting(descriptor, from: offset, count: bytes.count)
    }

    /// Asks the kernel to start putting freshly written bytes on the disk, and
    /// doesn't wait for it.
    ///
    /// Left to itself Linux holds them in memory for up to half a minute, and
    /// a commit now waits for the whole file to be on the disk (`sync`). Started
    /// as each piece arrives, most of a long video is there by the time its
    /// last one lands, and the wait at the end is short.
    static func startWriting(_ descriptor: Int32, from offset: off_t, count: Int) {
        #if canImport(Glibc)
        _ = syncFileRange?(descriptor, Int64(offset), Int64(count), 2 /* SYNC_FILE_RANGE_WRITE */)
        #endif
    }

    #if canImport(Glibc)
    /// Linux's own call for this, looked up by name: glibc has it, but its
    /// header offers it only to code compiled with GNU extensions, which
    /// Swift's import of glibc isn't. Without it nothing is lost but the head
    /// start.
    private static let syncFileRange = dlsym(nil, "sync_file_range").map {
        unsafeBitCast($0, to: (@convention(c) (Int32, Int64, Int64, UInt32) -> Int32).self)
    }
    #endif

    /// Makes one upload's staged file the start of another's, and says whether
    /// it could. A rename, so nothing is copied. See `InterruptedUploads`.
    func adoptStaging(from old: UUID, for uploadID: UUID) -> Bool {
        defer { discardStaging(uploadID: old) }
        do {
            try fm.createDirectory(
                at: stagingDirectory(uploadID: uploadID), withIntermediateDirectories: true
            )
            try fm.moveItem(at: uploadDataPath(uploadID: old), to: uploadDataPath(uploadID: uploadID))
            return true
        } catch {
            return false
        }
    }

    func discardStaging(uploadID: UUID) {
        try? fm.removeItem(at: stagingDirectory(uploadID: uploadID))
    }

    // MARK: - Commit

    /// Verifies the upload's hash and moves it into `blobs/`.
    ///
    /// Throws `BlobStoreError.hashMismatch` if the bytes don't match what the
    /// client claimed — the staged data is discarded in that case, so a
    /// corrupted transfer can never become a stored asset.
    ///
    /// One read and a rename. The chunks are already in place in one file (see
    /// `writeChunk`), so this reads it once to check it and moves it into
    /// `blobs/`, which is the same volume, so nothing is copied. On the disk
    /// before it returns: see `store`.
    ///
    /// Staging stays, all but empty, until the caller has recorded the photo
    /// and discards it. See `verifiedMark`.
    @discardableResult
    func assemble(
        uploadID: UUID,
        expectedSHA256: String,
        fileExtension: String
    ) throws -> Stored {
        let destination = blobPath(sha256: expectedSHA256, fileExtension: fileExtension)

        let staged = uploadDataPath(uploadID: uploadID)
        let mark = verifiedMark(uploadID: uploadID)
        guard fm.fileExists(atPath: staged.path) else {
            // Checked and moved by an earlier commit of this same upload, which
            // then got no further.
            if fm.fileExists(atPath: mark.path), fm.fileExists(atPath: destination.path) {
                return try alreadyStored(at: destination, uploadID: uploadID)
            }
            // Every chunk noted as received and still no file: the staging
            // folder went missing under the session. A `BlobStoreError`, so the
            // commit clears the session and the phone starts the file over.
            discardStaging(uploadID: uploadID)
            throw BlobStoreError.nothingStaged
        }

        let digest: String
        do {
            digest = try Self.sha256(of: staged)
        } catch {
            discardStaging(uploadID: uploadID)
            throw error
        }
        // The hash covers the length too: a missing tail or a stray byte past
        // the end hashes differently from what the phone sent.
        guard digest == expectedSHA256.lowercased() else {
            discardStaging(uploadID: uploadID)
            throw BlobStoreError.hashMismatch(expected: expectedSHA256, actual: digest)
        }
        fm.createFile(atPath: mark.path, contents: nil)

        // Here already, from another upload of the same file. Asked only now:
        // the hash is the client's claim until the bytes that came with it
        // have been read, and a claim alone mustn't be enough to be given the
        // file it names.
        if fm.fileExists(atPath: destination.path) {
            return try alreadyStored(at: destination, uploadID: uploadID)
        }

        return try store(staged, at: destination, uploadID: uploadID)
    }

    /// Left in an upload's staging folder once its bytes have been checked.
    ///
    /// The file leaves staging before the photo is recorded. A server restarted
    /// in between, or a database that was away, leaves an upload with nothing
    /// staged, and the next commit has to tell that from one whose bytes never
    /// came. The file being in `blobs/` can't say so: anyone who knows its hash
    /// can name it. This can, since only the server writes here.
    private func verifiedMark(uploadID: UUID) -> URL {
        stagingDirectory(uploadID: uploadID).appendingPathComponent("verified")
    }

    /// A file in the blob store, and how long the wait for the disk was.
    struct Stored {
        let url: URL
        let waitedForDisk: Duration
    }

    /// Moves a checked file into `blobs/`, on the disk before it returns.
    ///
    /// "Stored" used to mean written, and written means in the NAS's memory:
    /// Linux puts it on the disk when it gets round to it, up to half a minute
    /// later, while the database's record of the photo waits for the disk at
    /// once. A power cut in between left a photo the library listed and nobody
    /// had, on the NAS or, once the phone had been told it was safe, anywhere
    /// the family would think to look. So the file is waited for first, then
    /// the folders that name it, and only then is anything recorded.
    ///
    /// Synced before the move and not after: a name in `blobs/` is taken as
    /// proof of the whole file (`alreadyStored`), so it must never appear
    /// ahead of the bytes.
    ///
    /// Two copies of one file arriving together both find it missing and both
    /// come here. The second to finish finds the first's in its place, which is
    /// the same bytes, so it is as stored as if it had been there all along. It
    /// used to be refused, and what it had sent left behind.
    private func store(_ staged: URL, at destination: URL, uploadID: UUID) throws -> Stored {
        let started = ContinuousClock.now
        do {
            try Self.sync(staged)
        } catch {
            if fm.fileExists(atPath: destination.path) {
                return try alreadyStored(at: destination, uploadID: uploadID)
            }
            discardStaging(uploadID: uploadID)
            throw error
        }
        var waited = ContinuousClock.now - started

        let folder = destination.deletingLastPathComponent()
        let isNewFolder = !fm.fileExists(atPath: folder.path)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try fm.moveItem(at: staged, to: destination)
        } catch {
            guard fm.fileExists(atPath: destination.path) else { throw error }
            return try alreadyStored(at: destination, uploadID: uploadID)
        }

        let named = ContinuousClock.now
        try Self.sync(folder)
        if isNewFolder {
            // The folder's own name, and its parent's, which may be new too.
            let shard = folder.deletingLastPathComponent()
            try Self.sync(shard)
            try Self.sync(shard.deletingLastPathComponent())
        }
        waited += ContinuousClock.now - named
        return Stored(url: destination, waitedForDisk: waited)
    }

    /// The same bytes are already here, so the copy that just arrived goes.
    ///
    /// The upload that brought them may have moved them a moment ago and still
    /// be waiting for the folder to reach the disk, so this waits for it too.
    private func alreadyStored(at destination: URL, uploadID: UUID) throws -> Stored {
        try? fm.removeItem(at: uploadDataPath(uploadID: uploadID))
        let started = ContinuousClock.now
        try Self.sync(destination.deletingLastPathComponent())
        return Stored(url: destination, waitedForDisk: ContinuousClock.now - started)
    }

    /// Waits until a file, or a folder's list of names, is on the disk.
    private static func sync(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw BlobStoreError.cannotSync(url.path, errno) }
        defer { close(descriptor) }
        while fsync(descriptor) != 0 {
            if errno == EINTR { continue }
            // A file system that can't do this for folders says so, and there
            // is nothing more to ask of it. Btrfs and ext4 can.
            if errno == EINVAL || errno == ENOTSUP { return }
            throw BlobStoreError.cannotSync(url.path, errno)
        }
    }

    /// Streams a file through SHA-256.
    ///
    /// Each read is drained on Darwin, where the dev server runs: `FileHandle`
    /// returns reads autoreleased, and without the drain a loop like this held
    /// the whole file in memory in the app (see `FileUpload.hashFile`). Linux
    /// has no autorelease pools.
    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try drained({
            guard let chunk = try handle.read(upToCount: 8 * 1024 * 1024), !chunk.isEmpty
            else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func drained<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(Darwin)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    /// Keeps a file that arrived whole, already hashed as it came in: a
    /// background upload, which has no chunks to check. Moved into `blobs/`,
    /// the same volume, so nothing is copied. If the same bytes are already
    /// stored, the copy that just arrived is dropped and the stored one kept.
    /// On the disk before it returns, as `assemble`'s is.
    @discardableResult
    func keepStaged(uploadID: UUID, sha256: String, fileExtension: String) throws -> Stored {
        let destination = blobPath(sha256: sha256, fileExtension: fileExtension)
        defer { discardStaging(uploadID: uploadID) }
        if fm.fileExists(atPath: destination.path) {
            return try alreadyStored(at: destination, uploadID: uploadID)
        }
        return try store(uploadDataPath(uploadID: uploadID), at: destination, uploadID: uploadID)
    }

    static func fileExtension(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        // Guard against a hostile or malformed filename becoming a path segment.
        guard ext.count <= 8, ext.allSatisfy({ $0.isLetter || $0.isNumber }) else { return "" }
        return ext
    }
}

enum BlobStoreError: Error, CustomStringConvertible {
    case cannotCreate(String)
    case cannotWrite(String, Int32)
    case cannotSync(String, Int32)
    case nothingStaged
    case hashMismatch(expected: String, actual: String)

    var description: String {
        switch self {
        case .cannotCreate(let path):
            return "Could not create \(path)."
        case .cannotWrite(let path, let code):
            return "Could not write \(path): \(String(cString: strerror(code)))."
        case .cannotSync(let path, let code):
            return "Could not get \(path) onto the disk: \(String(cString: strerror(code)))."
        case .nothingStaged:
            return "None of this upload's bytes are on the server any more."
        case .hashMismatch(let expected, let actual):
            return "Hash mismatch: client claimed \(expected), assembled bytes are \(actual)."
        }
    }
}

private struct BlobStoreKey: StorageKey {
    typealias Value = BlobStore
}

extension Application {
    var blobStore: BlobStore {
        get {
            guard let store = storage[BlobStoreKey.self] else {
                fatalError("Blob store accessed before configure(_:) ran.")
            }
            return store
        }
        set { storage[BlobStoreKey.self] = newValue }
    }
}

extension Request {
    var blobStore: BlobStore { application.blobStore }
}
