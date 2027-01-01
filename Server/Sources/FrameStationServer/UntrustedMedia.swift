import Foundation

/// What the server lets its decoders do with a file someone uploaded.
///
/// Every photo and video that reaches the NAS is decoded by tools the server
/// shells out to (`Shell`), and those tools read far more kinds of file than
/// a family library holds. vips falls back to ImageMagick for any image it
/// has no loader of its own for, and to matio/HDF5 for MATLAB files; ffmpeg
/// probes a file against some 400 containers, game-music players among them.
/// Each of those is code a crafted file can reach just by being uploaded,
/// whatever its name says it is, and they are where fixes come slowest: on
/// Ubuntu, the image's base until 12-15, ImageMagick, libaec (HDF5's
/// compression), libgme and Mbed TLS were fixed only for Ubuntu Pro, and on
/// Debian 13 that day ImageMagick had 33 fixes waiting to reach stable.
/// Nothing in the library needs them: on 2026-12-15 its 71,731 originals
/// were PNG, JPEG, HEIC/HEIF, GIF, WebP, MOV, MP4 and 3GP, all read without
/// them.
///
/// So both tools are held to what the server actually reads:
///
/// - vips runs with `VIPS_BLOCK_UNTRUSTED` set, which refuses every loader
///   libvips marks untrusted: ImageMagick, libraw, PDF, SVG, JPEG XL, JPEG
///   2000, matio, FITS, OpenSlide, PPM and its own `.v` format among them.
///   JPEG (UltraHDR too), HEIF, PNG, GIF, WebP and TIFF load as before. A BMP
///   or a camera RAW file (an iPhone's ProRAW DNG included), which Debian's
///   vips reads only through ImageMagick (and ImageMagick through libraw),
///   now gets no thumbnail; it still uploads and its original is kept. The
///   library held neither. If ProRAW arrives, make its thumbnail from the
///   JPEG preview the DNG carries (exiftool extracts it) rather than
///   unblocking ImageMagick, which vips would then hand any file it can't
///   name, whatever the file is called. The in-between files the server
///   writes for itself are TIFF rather than `.v` for the same reason, which
///   changes no thumbnail or face by a byte (135 of 135 compared, 12-15).
///   vips 8.18.6 and later also count their HEIF loader as untrusted beside
///   a libheif older than 1.23.2, which would refuse every HEIC here; the
///   image's libheif is newer, and `Server/Dockerfile` fails the build if a
///   HEIC ever stops decoding under these rules.
/// - ffmpeg and ffprobe open an upload only as a local file, and only as one
///   of the containers `LibraryScanner.videoExtensions` names. A WAV, GIF or
///   FLV named `.mov` is refused by name ("Format not on whitelist") instead
///   of being decoded as what it really is.
///
/// Neither is a substitute for patched decoders; both narrow what an
/// unpatched one can be made to run. `Scripts/smoke-decoders.sh` checks both,
/// through the server, and `Scripts/smoke-image.sh` checks the shipped tools
/// honor them.
enum UntrustedMedia {
    /// Set for every command `Shell` runs. Only libvips reads it; anything
    /// else ignores it.
    static let environment = ["VIPS_BLOCK_UNTRUSTED": "1"]

    /// What a tool that opens uploads is started with: the server's
    /// environment without the server's own settings, the database password
    /// among them, and with `environment` laid over it.
    ///
    /// By name rather than a list of what may stay. The decoders find their
    /// plugins, drivers and scratch space through variables this can't
    /// foresee, and every secret the server is given has one of these names.
    static func childEnvironment(
        from server: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        server
            .filter { name, _ in !name.hasPrefix("FRAMESTATION_") && !name.hasPrefix("POSTGRES_") }
            .merging(environment) { _, enforced in enforced }
    }

    /// A file's type as the server may repeat it: kept with the photo, and
    /// sent as the `Content-Type` of its original.
    ///
    /// It starts as whatever the uploading device said. Passed on as it came,
    /// it could name a page rather than a picture, or carry a line break and
    /// add headers of its own to an answer somebody else receives. So only a
    /// plain `image/…` or `video/…` gets through. Not SVG, which is a document
    /// that can hold a script, and which nothing here draws.
    static func contentType(_ claimed: String) -> String? {
        let type = claimed.lowercased()
        let parts = type.split(separator: "/", omittingEmptySubsequences: false)
        guard type.utf8.count <= 100, parts.count == 2,
              parts[0] == "image" || parts[0] == "video",
              !parts[1].isEmpty,
              parts[1].utf8.allSatisfy({
                  (0x61...0x7A).contains($0) || (0x30...0x39).contains($0)
                      || $0 == 0x2D || $0 == 0x2E || $0 == 0x2B  // - . +
              }),
              parts[1] != "svg+xml"
        else { return nil }
        return type
    }

    /// The containers ffmpeg may open an upload as, by demuxer name: `mov`
    /// covers MOV, MP4, M4V and 3GP; `matroska` covers MKV and WebM; `mpeg` is
    /// MPG; `mpegts` is MTS and M2TS; `asf` is WMV. The server's own
    /// renditions are MP4, so they open as `mov` too. Widen this only together
    /// with `LibraryScanner.videoExtensions`.
    static let demuxers = ["mov", "avi", "matroska", "mpeg", "mpegts", "asf"]

    /// Goes right before `-i` in an ffmpeg command that reads an upload, and
    /// before the file in an ffprobe one. Not for the self-checks that read
    /// `-f lavfi` test patterns: the allowlist would refuse those too.
    static let ffmpegInput = [
        "-protocol_whitelist", "file",
        "-format_whitelist", demuxers.joined(separator: ","),
    ]
}
