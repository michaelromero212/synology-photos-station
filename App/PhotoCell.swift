import FrameStationAPI
import FrameStationKit
import SwiftUI

/// One grid cell.
///
/// Paints the ThumbHash immediately — it ships inside the timeline payload, so
/// there is a recognizable image on screen before any network request — then
/// crossfades to the real thumbnail when it arrives. A cell that starts gray
/// and pops is the single most obvious way a photo grid feels cheap.
struct PhotoCell: View {
    let item: TimelineItem
    let loader: ThumbnailLoader?
    /// The frame this tile fills. Square on iPhone; on every other platform the
    /// justified grid hands it a width that follows the photo's own shape.
    var size: CGSize
    /// Marks one of the family's photos in All Photos, as Photos marks the
    /// Shared Library's: a small two-people glyph. Decided by the grid, which
    /// knows what it's showing, and handed in as a plain value so a tile reads
    /// nothing observable to draw itself.
    var familyBadge = false

    @State private var image: PlatformImage?
    @State private var placeholder: PlatformImage?
    /// Whether `image` is this phone's own copy, standing in until the NAS has
    /// one. A real picture, so it is not blurred like the ThumbHash — but still
    /// a stand-in, so it does not count as "already loaded" and must be
    /// replaced by the server's version when that arrives.
    @State private var isLocalOriginal = false
    /// The thumbnail version `image` came from, or nil when it didn't come from
    /// the NAS. One the NAS has since replaced is fetched again; see `load`.
    @State private var shownVersion: Int?

    /// Seeded from the decoded-image cache, so a tile whose picture is already
    /// in memory draws it in the very first frame rather than after two actor
    /// hops. That is what a tab switch costs otherwise: the grid is rebuilt, so
    /// every visible cell starts from nothing at the same moment and the whole
    /// screen grays before it fills.
    init(item: TimelineItem, loader: ThumbnailLoader?, size: CGSize, familyBadge: Bool = false) {
        self.item = item
        self.loader = loader
        self.size = size
        self.familyBadge = familyBadge
        let cached = loader?.cachedThumbnail(
            assetID: item.assetID, size: PhotoGridMetrics.thumbnailPixels,
            version: item.thumbnailVersion
        )
        _image = State(initialValue: cached)
        _shownVersion = State(initialValue: cached == nil ? nil : item.thumbnailVersion)
        // The ThumbHash preview too, so a tile with no cached picture opens on
        // its blur instead of a gray square. This is the whole of "thumbnails
        // appear instantly": the sharp image still arrives over the network in
        // `load`, but there is a recognizable picture from the first frame
        // rather than gray → blur → sharp.
        //
        // A *lookup*, not a decode. It was decoded here, on the reasoning that
        // thirty-two pixels on bytes already in the item is too cheap to bother
        // scheduling — and that is true of one tile and false of a screenful.
        // A fling builds thirty cells in a frame and this ran in every one of
        // them, on the main thread, which is where the stutter came from:
        // measured on a fling through cold content, eight dropped frames with
        // the tiles drawing and two with them stubbed out. The decode now
        // happens off the main thread in `load` and is kept, so a tile that has
        // been seen before still opens on its blur with no work at all — which
        // is the case that motivated doing this eagerly in the first place.
        _placeholder = State(
            initialValue: cached == nil
                ? loader?.cachedPlaceholder(assetID: item.assetID)
                : nil
        )
    }

    /// The picture is clipped to the tile *before* the overlay goes on.
    ///
    /// It used to be a `ZStack` of image and overlay with the frame applied to
    /// the pair. `scaledToFill` makes the image larger than the tile, so the
    /// stack sized itself to the *image*, and the overlay's bottom edge sat
    /// below the tile — outside the clip, thrown away. That is why no video in
    /// this grid has ever shown its duration: the label was being drawn
    /// offscreen, not styled badly.
    var body: some View {
        picture
            .frame(width: size.width, height: size.height)
            .clipped()
            // One overlay, and only on the tiles that have something to put in
            // it. It was two — a duration and a favorite — attached to every
            // tile whether or not either applied, and both empty for most of
            // them. That is two overlay layers built per tile, and a fling
            // builds thirty tiles in a frame. Measured on the same fling:
            // seven dropped frames with them, four with them gone.
            //
            // The gate is on the *data*, not on a `@ViewBuilder` branch inside
            // the overlay, because an empty branch still costs the layer. What
            // it cannot be is a conditional `.overlay` modifier: that changes
            // the tile's structural identity, so favoriting a photo would tear
            // the cell down and rebuild it instead of drawing a heart.
            .overlay { badges }
            .contentShape(Rectangle())
            // Keyed on the derivation state as well as the identity. Keyed on
            // the id alone, a tile drawn before its thumbnail existed never
            // asked again: the id doesn't change when the derivation lands, so
            // the task never re-ran and the cell sat gray until the app was
            // relaunched. The id still has to be in the key — cells are recycled
            // between photos and must reload when the photo changes.
            //
            // And on the thumbnail's version, for the same reason one step
            // later. A new upload counts as derived as soon as its phone sends
            // up a thumbnail, and the NAS replaces that with its own seconds
            // afterward; for a video, a different frame. Without the version
            // here, the tile kept the phone's until the next launch.
            .task(id: LoadKey(
                assetID: item.assetID, isDerived: item.isDerived,
                version: item.thumbnailVersion
            )) {
                await load()
            }
    }

    /// What makes a reload necessary: a different photo, the same photo
    /// finally having a picture to fetch, or the NAS replacing that picture.
    private struct LoadKey: Equatable {
        let assetID: UUID
        let isDerived: Bool
        let version: Int
    }

    @ViewBuilder
    private var picture: some View {
        if let image {
            // No transition. Crossing from the blurred placeholder to the sharp
            // image composites the two at partial opacity for the length of the
            // fade, which on one tile is a soft arrival and on a screenful of
            // them at cold start is the whole grid appearing to blink —
            // twenty-odd tiles each dipping in brightness, slightly out of step
            // with each other. Swapping outright is a single frame nobody
            // registers, which is what Photos and Synology's own app both look
            // like: the pictures are simply there.
            imageView(image)
        } else if let placeholder {
            imageView(placeholder)
                .blur(radius: 6, opaque: true)
        } else {
            Rectangle().fill(.quaternary)
        }
    }

    private func imageView(_ platformImage: PlatformImage) -> some View {
        #if canImport(UIKit)
        Image(uiImage: platformImage).resizable().scaledToFill()
        #else
        Image(nsImage: platformImage).resizable().scaledToFill()
        #endif
    }

    /// Nothing at all for an ordinary photograph, which is most of them.
    ///
    /// `hasBadge` is checked before either piece is built so that the common
    /// tile carries an empty overlay rather than two conditional ones — see the
    /// note on `body`.
    @ViewBuilder
    private var badges: some View {
        if hasBadge {
            ZStack {
                durationBadge.frame(maxHeight: .infinity, alignment: .top)
                bottomBadges.frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
    }

    private var hasBadge: Bool {
        (item.mediaType == .video && item.durationMs != nil) || item.isFavorite || familyBadge
    }

    /// Top-right, which is where Synology puts it and — more to the point —
    /// one of the two corners this tile has left. Top-left is the selection
    /// mark and bottom-right is the upload badge; a duration in either would
    /// sit under something.
    ///
    /// The scrim is what makes it readable. White text with a drop shadow
    /// disappears over a bright thumbnail, which is most of them: a snowy
    /// slope, a sunlit wall, a video whose first frame is a white title card.
    /// A darkened band reads over anything without being a box drawn on the
    /// picture.
    @ViewBuilder
    private var durationBadge: some View {
        if item.mediaType == .video, let duration = item.durationMs {
            ZStack(alignment: .topTrailing) {
                LinearGradient(
                    colors: [.black.opacity(0.5), .clear],
                    startPoint: .top, endPoint: .bottom
                )
                .allowsHitTesting(false)

                // No play triangle. The duration already says it's a video,
                // and the glyph is one more thing over the picture.
                Text(Self.formatDuration(duration))
                    .font(.system(size: Self.marks.duration, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, Self.marks.side)
                    .padding(.top, Self.marks.above)
            }
            .frame(height: Self.marks.topBand)
        }
    }

    /// The favorite bottom-left, where Photos keeps it, and the family's
    /// two-people glyph bottom-right, over one darkened band as the duration
    /// has. Bottom-right is the upload badge's corner too, but that is only
    /// ever on a photo of your own still on its way, never on one of the
    /// family's.
    @ViewBuilder
    private var bottomBadges: some View {
        if item.isFavorite || familyBadge {
            ZStack(alignment: .bottom) {
                LinearGradient(
                    colors: [.black.opacity(0.45), .clear],
                    startPoint: .bottom, endPoint: .top
                )
                .allowsHitTesting(false)

                HStack(spacing: 0) {
                    if item.isFavorite {
                        Image(systemName: "heart.fill")
                            .font(.system(size: Self.marks.heart))
                    }
                    Spacer(minLength: 0)
                    if familyBadge { Self.twoPeople }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, Self.marks.side)
                .padding(.bottom, Self.marks.below)
            }
            .frame(height: Self.marks.bottomBand)
        }
    }

    private static var twoPeople: some View {
        Image(systemName: "person.2.fill")
            .font(.system(size: marks.people))
            .accessibilityLabel("From a shared library")
    }

    /// The family's mark by itself, set in from a tile's bottom-right corner as
    /// this cell sets it. For a tile with a darkened band of its own, which
    /// would lie over the cell's mark and gray it: Recently Deleted's.
    static var familyMark: some View {
        twoPeople
            .foregroundStyle(.white)
            .padding(.horizontal, marks.side)
            .padding(.bottom, marks.below)
    }

    /// The marks' sizes. A television is read from across the room, and its
    /// focus ring covers the outer 10 points of the tile the remote is on.
    #if os(tvOS)
    private static let marks = Marks(
        duration: 24, heart: 24, people: 22, side: 18, above: 14, below: 16, topBand: 64, bottomBand: 64
    )
    #else
    private static let marks = Marks(
        duration: 12, heart: 11, people: 10, side: 6, above: 4, below: 5, topBand: 30, bottomBand: 28
    )
    #endif

    private struct Marks {
        let duration, heart, people, side, above, below, topBand, bottomBand: CGFloat
    }

    private func load() async {
        // The blur first, and off this thread — see `init`. Before the fetch
        // rather than after it, because its whole job is to stand in *while*
        // the fetch runs; and skipped outright when there is already a picture,
        // which keeps a re-scroll over warm content free.
        if image == nil, placeholder == nil,
           let hash = item.thumbHashBytes, let loader {
            let blur = await loader.placeholder(assetID: item.assetID, hash: hash)
            if image == nil { placeholder = blur }
        }

        // Already drawing the NAS's thumbnail, and its current one. A borrowed
        // local copy doesn't count, and neither does a thumbnail the NAS has
        // since replaced: either is fetched over, and stays on screen until the
        // new picture arrives.
        if image != nil, shownVersion == item.thumbnailVersion { return }

        // One picture per photo or video, and it's the NAS's.
        //
        // The copy in this phone's camera roll is the same photo but not always
        // the same picture. A video's thumbnail is the frame the NAS picked,
        // often not the one Photos shows, and a photo edited after its backup
        // is the edit in the camera roll and the earlier version on the NAS.
        // Painted first on every launch, the tile showed one and then swapped
        // to the other, every time. So a thumbnail this device has cached is
        // all a tile draws. The camera roll stands in only while a photo's is
        // on its way, before the NAS has one, or when the NAS can't be
        // reached, and never for a video the NAS has picked a frame for.
        if item.isDerived, let loader {
            // Already on this device, and so the picture: nothing else is drawn.
            if let stored = await loader.storedThumbnail(
                assetID: item.assetID, size: PhotoGridMetrics.thumbnailPixels,
                version: item.thumbnailVersion
            ) {
                show(stored)
                return
            }

            #if os(iOS)
            // Not here yet, so it comes from the NAS, which can take a while:
            // the first launch after a thousand-file backup found the NAS busy
            // filing them, and every new tile sat blurred. A photo this phone
            // took is drawn from the camera roll meanwhile. It's the same
            // picture, so the swap when the NAS's arrives doesn't show, and
            // once that one is cached this doesn't run again for the photo.
            // Never a video: its frame is the NAS's choice, and Photos shows a
            // different one. Alongside the fetch rather than before it, so the
            // NAS is asked at once.
            let standIn = item.mediaType == .video ? nil : Task { await paintLocalOriginal() }
            defer { standIn?.cancel() }
            #endif

            // A nil answer is a setback, not a verdict.
            //
            // It used to be final: one dropped connection, one request
            // canceled by navigating away mid-flight, or one coalesced caller
            // inheriting a failure, and that tile stayed gray for the life of
            // the cell. Nothing ever asked again, which is why thumbnails
            // "sometimes" didn't come back after leaving a tab and returning.
            //
            // Three tries with a widening gap, and only for photos the server
            // has already said it derived — so this retries a genuine failure
            // and never polls for work that hasn't been done yet.
            for attempt in 0..<3 {
                if let loaded = await loader.thumbnail(
                    assetID: item.assetID, size: PhotoGridMetrics.thumbnailPixels,
                    version: item.thumbnailVersion
                ) {
                    show(loaded)
                    return
                }
                guard !Task.isCancelled else { return }
                try? await Task.sleep(nanoseconds: 300_000_000 << UInt64(attempt))
                guard !Task.isCancelled else { return }
            }

            #if os(iOS)
            // Derived, asked three times, and still nothing to draw, so the
            // camera roll's copy beats a gray tile, a video's included. Whether
            // it covered it is also the fact that separates "the NAS is busy"
            // from "this shortcut doesn't reach these photographs".
            let local: ThumbnailWatch.Local
            if let standIn {
                local = await standIn.value
            } else {
                local = await paintLocalOriginal()
            }
            if image == nil {
                ThumbnailWatch.shared.blank(
                    assetID: item.assetID, isDerived: item.isDerived,
                    local: local, server: .refused
                )
            }
            #endif
            return
        }

        // Not derived, as far as this phone has heard, which can be out of
        // date (see below). A thumbnail it fetched from the NAS before still
        // beats the camera roll's copy.
        if let loader, let stored = await loader.storedThumbnail(
            assetID: item.assetID, size: PhotoGridMetrics.thumbnailPixels,
            version: item.thumbnailVersion
        ) {
            show(stored)
            return
        }

        #if os(iOS)
        // Then the copy on this phone, before asking the NAS for anything.
        //
        // This is the pause. While a photograph uploads, `PendingTile` draws it
        // from the camera roll, so it is on screen with its badge. The instant
        // the upload commits that tile retires and a `PhotoCell` takes its
        // place — a different view, starting from nothing, which then has to
        // ask the NAS for a picture the phone is still holding. The photograph
        // never changed. The view that draws it did, and the new one threw away
        // what the old one had.
        //
        // For one photo that is a blink. During a bulk backup it happens once
        // per photograph, continuously, which is what fills the grid with gray
        // squares that carry no badge — they are not "waiting to upload", they
        // are already uploaded and momentarily pictureless.
        //
        // Painting the local copy up front closes it. No network, same
        // photograph, and the server's own rendering replaces it below when it
        // arrives.
        let local = await paintLocalOriginal()
        #endif

        // Ask the server anyway, once.
        //
        // `isDerived` is what the *client* last heard, not what is true. A
        // delta that never arrived, or one applied to a copy later replaced by
        // a stale snapshot, leaves this false on an asset the NAS finished long
        // ago — and nothing re-asks, because the task is keyed on this very
        // flag. That is the difference between a tile that is briefly gray and
        // one that is gray for good.
        //
        // One request, and a 202 if it really isn't ready, which costs the NAS
        // almost nothing and cannot cache a miss. A 202 keeps what's on screen;
        // the grid is told when the NAS is done (see DerivationWorker), and
        // this task is keyed on it.
        var asked = false
        if let loader {
            asked = true
            if let loaded = await loader.thumbnail(
                assetID: item.assetID, size: PhotoGridMetrics.thumbnailPixels,
                version: item.thumbnailVersion
            ) {
                show(loaded)
            }
        }
        #if os(iOS)
        if image == nil {
            ThumbnailWatch.shared.blank(
                assetID: item.assetID, isDerived: item.isDerived,
                local: local, server: asked ? .refused : .notAsked
            )
        }
        #endif
    }

    /// Draws a thumbnail the NAS made, at the version the item names.
    private func show(_ thumbnail: PlatformImage) {
        image = thumbnail
        isLocalOriginal = false
        shownVersion = item.thumbnailVersion
    }

    #if os(iOS)
    /// Draws the copy still sitting in this phone's photo library.
    ///
    /// Into `image`, not `placeholder`, and the difference is visible: the
    /// placeholder slot is blurred six points because what normally goes there
    /// is a 32-pixel ThumbHash. Putting a real photograph through that blur was
    /// the first attempt, and it looked like a mistake rather than like a
    /// picture — soft in a grid where every neighbour is sharp.
    ///
    /// `isLocalOriginal` is what keeps it honest: `load` treats an image flagged
    /// that way as not-yet-loaded, so when the NAS finishes deriving and this
    /// task re-runs — it is keyed on `isDerived` — the server's thumbnail is
    /// fetched and takes over. Every device ends up showing the same picture;
    /// this one just doesn't have to wait to show *a* picture.
    ///
    /// The stream is two-phase — PhotoKit sends a fast degraded frame and then
    /// the full one — so the tile fills almost immediately and then sharpens.
    @discardableResult
    private func paintLocalOriginal() async -> ThumbnailWatch.Local {
        guard image == nil || isLocalOriginal else { return .painted }
        // The item's own answer first, and the registry only as a fallback.
        //
        // `sourceLocalID` travels *with* the photograph, so it cannot arrive
        // after the tile that needs it. The registry can and did: a commit takes
        // seconds, the asset exists on the server for most of that, and
        // `/changes` hands the item to the grid before the commit response gets
        // back to the phone — so the tile asked "is this one of mine" before
        // anything had said yes. Recording earlier narrowed that race; only
        // sending the answer alongside the question closes it.
        //
        // The registry stays for assets uploaded by a server that predates the
        // field, and costs nothing when the item already knows.
        guard let localIdentifier = item.sourceLocalID
            ?? LocalOriginals.shared.localIdentifier(for: item.assetID)
        else { return .noMapping }
        // A backup ledger key, which for an edit sent after its photo carries
        // more than the identifier. See `BackupKey`.
        guard let asset = PhotoLibraryScanner.asset(forKey: localIdentifier)
        else { return .notOnDevice }

        let pixels = CGFloat(PhotoGridMetrics.thumbnailPixels)
        for await thumbnail in PhotoLibraryScanner.thumbnails(
            for: asset, targetSize: CGSize(width: pixels, height: pixels)
        ) {
            guard !Task.isCancelled else { return .painted }
            // The server's rendering may have landed while this stream was
            // still delivering. It wins: stop, rather than paint over it with
            // the borrowed copy.
            guard image == nil || isLocalOriginal else { return .painted }
            image = thumbnail
            isLocalOriginal = true
        }
        return image == nil ? .empty : .painted
    }
    #endif

    /// `0:59`, `12:08`, `1:02:33` — the way Photos writes them.
    ///
    /// Hours matter for a family library: an hour of a school concert used to
    /// read as `71:14`, which is not a duration anybody writes.
    static func formatDuration(_ milliseconds: Int) -> String {
        let total = max(milliseconds / 1000, 0)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }
}
