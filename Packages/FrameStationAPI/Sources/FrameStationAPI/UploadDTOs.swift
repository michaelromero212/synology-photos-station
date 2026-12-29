import Foundation

// Upload wire types. See ARCHITECTURE.md §6 "Upload protocol".
//
// The flow is hash-first:
//   1. Client hashes the original, calls `probe`.
//   2. `have`    → the blob is already on the NAS. Skip transfer entirely and
//                  link it into the space. This makes duplicate family photos
//                  and retries nearly free.
//      `need`    → upload every chunk.
//      `partial` → upload only the chunks listed as missing.
//   3. `commit`  → server re-verifies the hash and creates the asset.

public enum MediaType: String, Codable, Sendable {
    case photo, video
}

public enum UploadProbeStatus: String, Codable, Sendable {
    case have, need, partial
    /// The uploader removed this photo from this library before. Automatic
    /// backup must not put it back; a deliberate re-add still may.
    case removed
}

/// How large the pieces of a file sent in chunks are.
public enum UploadChunkSize {
    /// What every upload used before a phone could ask, and still the size on
    /// Wi-Fi: fewer, larger requests are what iOS sends fastest.
    public static let standard = 16 * 1024 * 1024
    /// For a connection that costs data, which is usually the slow one.
    ///
    /// Over HTTP/2 iOS starts about seven of a file's chunks at once and feeds
    /// a couple at a time. The proxy in front of the NAS gives up on one that
    /// has sent nothing for a minute, and on a few megabits a second the last
    /// of seven 16 MB chunks waits longer than that.
    ///
    /// And a chunk that's cut off starts over, so nothing lands at all unless
    /// one can get across between two breaks. In a simulation of 3 Mbps with
    /// the connection dropping every 45 seconds, 4 MB chunks delivered the
    /// file, and 8 MB and 16 MB ones never delivered a single chunk. On a
    /// steady connection the size made no difference to the time.
    public static let metered = 4 * 1024 * 1024
    /// The smallest a server will agree to. Each chunk is a request, a file on
    /// the phone and a row on the NAS, so there's a floor to how many make
    /// sense.
    public static let smallest = 4 * 1024 * 1024

    /// The size an upload is given when a phone asks for `wanted`: within
    /// bounds, and a whole number of megabytes.
    public static func agreed(_ wanted: Int?) -> Int {
        guard let wanted else { return standard }
        let bounded = min(max(wanted, smallest), standard)
        return bounded - bounded % (1024 * 1024)
    }
}

public struct UploadProbeRequest: Codable, Sendable {
    public let spaceID: UUID
    /// Lowercase hex SHA-256 of the original bytes, exactly as they will be stored.
    public let sha256: String
    public let byteSize: Int64
    public let filename: String
    /// True when this is the backup engine sweeping the camera roll, false when
    /// the user deliberately picked this photo.
    ///
    /// The distinction is the whole point of the removal record: a photo you
    /// deleted should not come back on its own, but should come back if you ask
    /// for it. Defaults to false so a deliberate action is never refused.
    public let isAutomaticBackup: Bool
    /// What the commit will say, sent ahead so the NAS can commit the file
    /// itself when its last chunk arrives. See `ServerCapability.uploadAutoCommit`.
    ///
    /// The reason is cellular. iOS only sends a suspended app's chunks at full
    /// speed if they were queued while the app was in front, so the app hands
    /// over a whole file's chunks at once and may well be asleep when the last
    /// one lands. Without this the photo waited, uploaded but not in the
    /// library, until something woke the app to commit it.
    ///
    /// Its `spaceID` must be this request's. Nil, as from an older app, means
    /// the phone commits as it always has.
    public let commit: CommitUploadRequest?
    /// How large the phone would like the file's chunks to be, for one being
    /// started now. Nil for the usual size, as from an older app.
    ///
    /// Only a wish. `UploadProbeResponse.chunkSize` says what the upload has,
    /// which is what every app has always gone by: an upload already under way
    /// keeps the size it began with, and an older server doesn't read this at
    /// all.
    public let chunkSize: Int?

    public init(
        spaceID: UUID, sha256: String, byteSize: Int64, filename: String,
        isAutomaticBackup: Bool = false, commit: CommitUploadRequest? = nil,
        chunkSize: Int? = nil
    ) {
        self.spaceID = spaceID
        self.sha256 = sha256
        self.byteSize = byteSize
        self.filename = filename
        self.isAutomaticBackup = isAutomaticBackup
        self.commit = commit
        self.chunkSize = chunkSize
    }

    /// Decoded with a default rather than as a required key.
    ///
    /// A client built before this field existed sends no such key, and a
    /// synthesised decoder would reject the whole request. The app and the
    /// server ship separately — someone will always be running last month's
    /// build — so a new request field has to be optional on the wire even when
    /// it isn't optional in Swift.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        spaceID = try container.decode(UUID.self, forKey: .spaceID)
        sha256 = try container.decode(String.self, forKey: .sha256)
        byteSize = try container.decode(Int64.self, forKey: .byteSize)
        filename = try container.decode(String.self, forKey: .filename)
        isAutomaticBackup =
            try container.decodeIfPresent(Bool.self, forKey: .isAutomaticBackup) ?? false
        commit = try container.decodeIfPresent(CommitUploadRequest.self, forKey: .commit)
        chunkSize = try container.decodeIfPresent(Int.self, forKey: .chunkSize)
    }
}

public struct UploadProbeResponse: Codable, Sendable, Hashable {
    public let status: UploadProbeStatus
    /// Set when `status == .have` — link this asset instead of uploading.
    public let assetID: UUID?
    /// Set when `status == .need` or `.partial`.
    public let uploadID: UUID?
    public let chunkSize: Int
    public let chunkCount: Int
    /// Chunk indices still outstanding. Empty when `status == .have`.
    public let missingChunks: [Int]

    public init(
        status: UploadProbeStatus,
        assetID: UUID?,
        uploadID: UUID?,
        chunkSize: Int,
        chunkCount: Int,
        missingChunks: [Int]
    ) {
        self.status = status
        self.assetID = assetID
        self.uploadID = uploadID
        self.chunkSize = chunkSize
        self.chunkCount = chunkCount
        self.missingChunks = missingChunks
    }
}

public struct ChunkAcceptedResponse: Codable, Sendable, Hashable {
    public let receivedChunks: Int
    public let chunkCount: Int
    public let missingChunks: [Int]

    public init(receivedChunks: Int, chunkCount: Int, missingChunks: [Int]) {
        self.receivedChunks = receivedChunks
        self.chunkCount = chunkCount
        self.missingChunks = missingChunks
    }
}

/// Metadata the *client* knows from `PHAsset` at commit time.
///
/// The server enriches this with its own EXIF/ffprobe extraction in M1b, but
/// the device is authoritative for capture time and timezone — EXIF is often
/// missing or wrong, and `PHAsset.creationDate` is not.
public struct CommitUploadRequest: Codable, Sendable {
    public let spaceID: UUID
    public let mediaType: MediaType
    public let mime: String
    public let width: Int?
    public let height: Int?
    public let durationMs: Int?
    public let capturedAt: Date?
    /// `capturedAt` to the millisecond, as milliseconds since 1970.
    ///
    /// A field of its own rather than a finer `capturedAt`, because dates go
    /// over the wire as whole-second ISO 8601 and a strict decoder refuses
    /// anything finer: a phone sending "…:04.098Z" to a server that predates
    /// this would fail every commit. An unknown key is simply ignored, so this
    /// is safe in both directions. Nil from a client with nothing finer to say.
    public let capturedAtMs: Int64?

    /// The capture instant as finely as the client sent it.
    public var preciseCapturedAt: Date? {
        capturedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? capturedAt
    }

    /// The photographer's UTC offset, when the file actually records one.
    public let capturedTZOffset: Int?
    /// The uploading device's offset. Used only if the file records none — see
    /// migration 0007. Never overrides `capturedTZOffset`.
    public let capturedTZOffsetFallback: Int?
    /// The file's own creation date, sent by a client with no authoritative
    /// capture time (a Mac dragging in a screenshot). The server uses it only
    /// when EXIF yields nothing — see migration 0021 — so it never overrides a
    /// real photo's date.
    public let capturedAtFallback: Date?
    public let latitude: Double?
    public let longitude: Double?
    public let isRaw: Bool
    /// Shared by a Live Photo's still and its paired video.
    public let liveGroupID: UUID?
    /// `PHAsset.burstIdentifier`, drives grid stacks.
    public let burstID: String?
    public let burstPick: Bool
    /// `PHAsset.mediaSubtypes`, normalized. Screenshot, panorama, slo-mo and
    /// the rest — facts the device recorded at capture, which the server used
    /// to infer from pixel dimensions and the absence of a camera make.
    ///
    /// Optional because Swift's synthesized `Decodable` does not fall back to a
    /// property's default value for a missing key: it throws. A build that
    /// predates this field would fail every upload commit with a 400, which is
    /// exactly the silent-on-device failure `CodingContractTests` exists to
    /// catch. Read it through `subtypes`.
    public let mediaSubtypes: [MediaSubtype]?

    /// `mediaSubtypes`, with a missing value read as "none recorded".
    public var subtypes: [MediaSubtype] { mediaSubtypes ?? [] }
    /// `PHAsset.localIdentifier` — a device-local hint only. Not stable across
    /// restores or migrations, so it is never used as identity.
    public let sourceLocalID: String?

    public init(
        spaceID: UUID,
        mediaType: MediaType,
        mime: String,
        width: Int? = nil,
        height: Int? = nil,
        durationMs: Int? = nil,
        capturedAt: Date? = nil,
        capturedAtMs: Int64? = nil,
        capturedTZOffset: Int? = nil,
        capturedTZOffsetFallback: Int? = nil,
        capturedAtFallback: Date? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        isRaw: Bool = false,
        liveGroupID: UUID? = nil,
        burstID: String? = nil,
        burstPick: Bool = false,
        mediaSubtypes: [MediaSubtype] = [],
        sourceLocalID: String? = nil
    ) {
        self.spaceID = spaceID
        self.mediaType = mediaType
        self.mime = mime
        self.width = width
        self.height = height
        self.durationMs = durationMs
        self.capturedAt = capturedAt
        self.capturedAtMs = capturedAtMs
        self.capturedTZOffset = capturedTZOffset
        self.capturedTZOffsetFallback = capturedTZOffsetFallback
        self.capturedAtFallback = capturedAtFallback
        self.latitude = latitude
        self.longitude = longitude
        self.isRaw = isRaw
        self.liveGroupID = liveGroupID
        self.burstID = burstID
        self.burstPick = burstPick
        self.mediaSubtypes = mediaSubtypes
        self.sourceLocalID = sourceLocalID
    }
}

public struct CommitUploadResponse: Codable, Sendable, Hashable {
    public let assetID: UUID
    public let spaceAssetID: UUID
    /// True when the bytes were already on the NAS and no storage was consumed.
    public let deduplicated: Bool
    /// `change_log.seq` of this placement, so a client can advance its cursor
    /// without waiting for the next delta poll.
    public let changeSeq: Int64

    public init(assetID: UUID, spaceAssetID: UUID, deduplicated: Bool, changeSeq: Int64) {
        self.assetID = assetID
        self.spaceAssetID = spaceAssetID
        self.deduplicated = deduplicated
        self.changeSeq = changeSeq
    }
}

/// One file sent in a single request, by iOS on the app's behalf while the app
/// isn't running. See `UploadController.background` on the server, and the
/// app's background upload extension.
///
/// iOS sends the photo itself as the request body and nothing else, so what
/// the server needs to know about it travels in a header: this, as JSON,
/// base64url-encoded. It says everything a commit says, because it ends the
/// same way one does.
public struct BackgroundUploadRequest: Codable, Sendable {
    /// The request header this travels in.
    public static let header = "X-FrameStation-Upload"
    /// The response header carrying the asset the file became, or already was.
    public static let assetIDHeader = "X-FrameStation-Asset-ID"
    /// The response header saying which: see `BackgroundUploadResult`.
    public static let resultHeader = "X-FrameStation-Result"
    /// The capability `/health` lists when the server takes these.
    public static let capability = "background-upload"

    public let filename: String
    /// How long the body is meant to be, when the phone knows. A body that
    /// arrives another length is refused rather than stored.
    public let byteSize: Int64?
    /// The backup's own upload, which never brings back a photo removed on
    /// purpose, as in `UploadProbeRequest.isAutomaticBackup`.
    public let isAutomaticBackup: Bool
    public let commit: CommitUploadRequest

    public init(
        filename: String, byteSize: Int64?, isAutomaticBackup: Bool, commit: CommitUploadRequest
    ) {
        self.filename = filename
        self.byteSize = byteSize
        self.isAutomaticBackup = isAutomaticBackup
        self.commit = commit
    }

    /// The header's value: the request as JSON, base64url without padding.
    public func headerValue() throws -> String {
        try FrameStationCoding.encoder.encode(self).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The request a header's value carries, or nil when it isn't one.
    public init?(headerValue: String) {
        var base64 = headerValue
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
              let decoded = try? FrameStationCoding.decoder.decode(Self.self, from: data)
        else { return nil }
        self = decoded
    }
}

/// What became of a background upload, in `BackgroundUploadRequest.resultHeader`.
public enum BackgroundUploadResult: String, Codable, Sendable {
    /// Stored as a new photo.
    case stored
    /// Already in the library, or in another of the person's libraries and
    /// now in this one as well. Nothing new was stored.
    case have
    /// Removed from this library on purpose, so not brought back.
    case removed
}

/// Links an already-stored blob into a space — the `.have` path, and how a
/// photo moves from Personal to Family Shared without copying bytes.
public struct LinkAssetRequest: Codable, Sendable {
    public let sourceLocalID: String?

    public init(sourceLocalID: String? = nil) {
        self.sourceLocalID = sourceLocalID
    }
}

/// A thumbnail the uploading device made, handed over so nobody has to wait for
/// the NAS to make one.
///
/// The gap this closes: a committed asset has no thumbnail and no ThumbHash
/// until the derivation queue reaches it, so every client — not only the one
/// that uploaded — draws a gray square until then. On a NAS with a modest CPU
/// and a backup of several thousand items, "until then" is a long time, and it
/// is precisely when people are watching to see their photographs arrive.
///
/// The device that just uploaded already has the pixels and had to decode them
/// anyway, so it renders a thumbnail and a ThumbHash and sends both. The server
/// stores them as though it had derived them itself and announces the change,
/// which is what makes the picture appear on everyone's phone rather than only
/// on the uploader's.
///
/// Full derivation still runs afterward and overwrites this with the server's
/// own rendering, so the handed-over copy is a head start rather than a
/// permanent substitute — and a client that sends a poor one is corrected
/// rather than believed forever.
public struct UploadThumbnailRequest: Codable, Sendable {
    /// JPEG bytes, sized for the grid. Rejected above `maxBytes`.
    public let jpeg: Data
    /// The ThumbHash for the same image, encoded by the device. Optional
    /// because it is a nicety — without it the tile still gets the real
    /// thumbnail, just no blurred stand-in in the instant before it loads.
    public let thumbHash: Data?
    /// What the thumbnail's longest edge is, so the server files it under the
    /// size the grid asks for rather than guessing.
    public let size: Int

    /// A generous ceiling for a grid thumbnail and a cheap guard against a
    /// client sending a full-resolution image up a second time.
    public static let maxBytes = 512 * 1024

    public init(jpeg: Data, thumbHash: Data?, size: Int) {
        self.jpeg = jpeg
        self.thumbHash = thumbHash
        self.size = size
    }
}
