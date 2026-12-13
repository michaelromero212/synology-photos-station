#if !os(tvOS)
import FrameStationAPI
import FrameStationKit
import Foundation
#if os(iOS)
import LinkPresentation
import os
import Photos
import SwiftData
import SwiftUI
import UIKit
#endif

/// An original fetched from the NAS to hand to the share sheet, and which photo
/// it is: what saving it back to the phone needs to know to keep backup from
/// sending it up again. See `PhotoLibrarySaver`.
struct DownloadedOriginal: Sendable {
    let url: URL
    let assetID: UUID
    let mediaType: MediaType
    let capturedAt: Date

    /// Fetches `item`'s original into `folder`, straight to disk, telling
    /// `progress` how much has arrived.
    static func fetch(
        _ item: TimelineItem, into folder: URL, client: FrameStationClient,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> DownloadedOriginal {
        // A real name matters: it is what the share sheet shows and what lands
        // in Files if the original is saved there.
        let url = try await client.downloadOriginal(
            assetID: item.assetID, to: folder,
            name: String(item.assetID.uuidString.prefix(8)),
            fallbackExtension: item.mediaType == .video ? "mov" : "jpg",
            progress: progress
        )
        return DownloadedOriginal(
            url: url, assetID: item.assetID, mediaType: item.mediaType,
            capturedAt: item.capturedAt
        )
    }

    /// A new folder for one share's originals, with any left by earlier shares
    /// cleared first. The share sheet may still be reading a share's files
    /// when it closes, so they're let go of at the next one rather than then —
    /// which also keeps a few gigabytes of video from sitting in the phone's
    /// storage until iOS gets round to clearing it.
    static func freshFolder() -> URL {
        let shares = FileManager.default.temporaryDirectory
            .appendingPathComponent("FrameStation Shares", isDirectory: true)
        try? FileManager.default.removeItem(at: shares)
        let folder = shares.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

#if os(iOS)
/// Puts originals from the NAS into this iPhone's photo library in a way
/// backup recognizes, so a photo saved back to the phone is never sent up again
/// as a new one.
///
/// It used to be: the share sheet's own Save Image rewrote a photo's metadata
/// on its way into Photos — fifty bytes, measured — and backup, seeing a new
/// photo with new bytes, sent it to the NAS, which kept it as a second copy.
/// Every photo re-downloaded became a duplicate.
///
/// Three things now stand in the way, each enough on its own for the case it
/// covers. The file goes into Photos as it came, byte for byte, so the NAS
/// recognizes it whoever sends it — this phone, or another of the family's
/// devices that iCloud brings it to. It's written into backup's ledger as
/// already on the NAS, in the same moment PhotoKit creates it, so backup never
/// reads it at all. And the background extension is told it's handled, so iOS
/// never uploads it while the app is closed.
@MainActor
enum PhotoLibrarySaver {
    enum Failure: LocalizedError {
        case notAllowed

        var errorDescription: String? {
            "FrameStation can't add to your photo library. Allow it in Settings, then try again."
        }
    }

    static func save(_ originals: [DownloadedOriginal]) async throws {
        guard !originals.isEmpty else { return }
        guard await mayAdd() else { throw Failure.notAllowed }

        let container = BackupStore.container
        let created = CreatedAssets()
        try await PHPhotoLibrary.shared().performChanges {
            // Inside the change, so the rows are in the ledger before the
            // library announces the photos. Written after it, backup's change
            // observer could reach a photo first and queue it.
            let ledger = ModelContext(container)
            for original in originals {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = original.url.lastPathComponent
                request.addResource(
                    with: original.mediaType == .video ? .video : .photo,
                    fileURL: original.url, options: options
                )
                guard let id = request.placeholderForCreatedAsset?.localIdentifier else { continue }
                created.append(id)
                ledger.insert(BackupItem(alreadyOnNAS: original, localIdentifier: id))
            }
            try? ledger.save()
        }

        // And the extension's list, read before it sends anything.
        let ids = created.identifiers
        BackgroundUploadShared.updateProgress { progress in
            for id in ids { progress.handled[id] = Date() }
        }
        Diagnostics.shared.log(
            .backup, "saved \(ids.count) original(s) to Photos, recorded as already on the NAS"
        )
    }

    /// Whether this app may add to the library, asking the first time.
    /// Full access, which backup asks for, includes adding.
    private static func mayAdd() async -> Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            return true
        case .notDetermined:
            let answer = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            return answer == .authorized || answer == .limited
        default:
            return false
        }
    }
}

/// The identifiers PhotoKit gives the photos it's creating, collected inside a
/// change block that runs on PhotoKit's own queue.
private final class CreatedAssets: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []

    func append(_ id: String) {
        lock.lock()
        ids.append(id)
        lock.unlock()
    }

    var identifiers: [String] {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }
}

extension BackupItem {
    /// A photo saved from the NAS, entered in the ledger as one backup has
    /// already sent: done, pointing at the NAS's copy, showing the version the
    /// camera made. An edit made to it later is still sent, as any edit is.
    convenience init(alreadyOnNAS original: DownloadedOriginal, localIdentifier: String) {
        let ext = original.url.pathExtension.lowercased()
        let size = (try? original.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        self.init(
            localIdentifier: localIdentifier,
            filename: original.url.lastPathComponent,
            byteSize: Int64(size),
            mediaType: original.mediaType.rawValue,
            mime: PhotoLibraryScanner.mimeType(for: ext, uti: ""),
            width: 0,
            height: 0,
            capturedAt: original.capturedAt
        )
        state = .done
        assetID = original.assetID
        sentVersion = localIdentifier
        completedAt = Date()
    }
}

/// The share sheet's Save, for originals from the NAS: "Save Image", "Save
/// Video", "Save 3 Items" — the system's own words, in the system's own place —
/// done through `PhotoLibrarySaver` so nothing saved comes back as a duplicate.
/// The system's Save is taken out of the sheet wherever this is offered.
final class SaveToPhotosActivity: UIActivity {
    static let type = UIActivity.ActivityType("com.michaelromero.FrameStation.saveToPhotos")

    private let pending: PendingOriginals
    private let onFailure: (String) -> Void

    init(pending: PendingOriginals, onFailure: @escaping (String) -> Void) {
        self.pending = pending
        self.onFailure = onFailure
        super.init()
    }

    override class var activityCategory: UIActivity.Category { .action }
    override var activityType: UIActivity.ActivityType? { Self.type }
    override var activityImage: UIImage? { UIImage(systemName: "square.and.arrow.down") }

    override var activityTitle: String? {
        let count = pending.items.count
        let videos = pending.items.filter { $0.mediaType == .video }.count
        if count == 1 { return videos == 1 ? "Save Video" : "Save Image" }
        if videos == 0 { return "Save \(count) Images" }
        if videos == count { return "Save \(count) Videos" }
        return "Save \(count) Items"
    }

    override func canPerform(withActivityItems activityItems: [Any]) -> Bool {
        !pending.items.isEmpty
    }

    override func perform() {
        let pending = pending
        Task { @MainActor in
            // The sheet has already closed — see `OriginalItemProvider.item` —
            // so a video still on its way says so, with a way out.
            let (originals, missing) = await ShareWaitIndicator.shared.showing(pending) {
                await pending.arrived()
            }
            if pending.wasStopped {
                activityDidFinish(false)
                return
            }
            do {
                try await PhotoLibrarySaver.save(originals)
            } catch {
                onFailure(error.localizedDescription)
                activityDidFinish(false)
                return
            }
            // Finishing as a success is what says "Saved to Photos", counting
            // every one asked for. Not true with some missing, so those say
            // how many made it instead.
            if missing > 0 {
                let total = pending.items.count
                onFailure(originals.isEmpty
                    ? PendingOriginals.failure
                    : "Saved \(originals.count) of \(total). The rest couldn't be downloaded from the NAS.")
                activityDidFinish(false)
            } else {
                activityDidFinish(true)
            }
        }
    }
}

/// The originals for one share, on their way down from the NAS.
///
/// The share sheet used to wait for them. Share fetched the original first and
/// put the sheet up only once it was here, with nothing on screen in between:
/// a 51 KB photo from the Mac's own dev server took three seconds, so a phone
/// fetching a full-size photo away from home, or any video, sat for much longer
/// looking as if the button did nothing, and the grid said "Preparing 1 of 1…"
/// over its bar until it was done.
///
/// Now the sheet comes up at once and the downloads start in the same moment,
/// so by the time someone has picked where a photo goes it is usually here. A
/// destination asks for its file through `OriginalItemProvider`, which waits
/// for it if it isn't.
///
/// Three at a time, in order, so a big selection keeps the connection busy
/// without opening a hundred requests at once.
final class PendingOriginals: Identifiable, Sendable {
    let id = UUID()
    let items: [TimelineItem]
    /// One per item, in the same order.
    let downloads: [Task<DownloadedOriginal, Error>]
    /// How far along each download is, 0 to 1, and whether it has ended.
    private let progress: OSAllocatedUnfairLock<[(fraction: Double, ended: Bool)]>
    private let flags = OSAllocatedUnfairLock(initialState: (failureShown: false, stopped: false))

    /// What a share says when an original wouldn't come down.
    static let failure = "Couldn't download this from the NAS. Try again in a moment."

    private static let lanes = 3

    init(_ items: [TimelineItem], client: FrameStationClient) {
        self.items = items
        let progress = OSAllocatedUnfairLock(
            initialState: Array(repeating: (fraction: 0.0, ended: false), count: items.count)
        )
        self.progress = progress
        let folder = DownloadedOriginal.freshFolder()
        var downloads: [Task<DownloadedOriginal, Error>] = []
        for (index, item) in items.enumerated() {
            // Each waits for the one three places before it, so no more than
            // three are ever running.
            let after = downloads.count >= Self.lanes ? downloads[downloads.count - Self.lanes] : nil
            downloads.append(Task {
                defer { progress.withLock { $0[index] = (1, true) } }
                _ = await after?.result
                try Task.checkCancellation()
                return try await DownloadedOriginal.fetch(item, into: folder, client: client) { fraction in
                    progress.withLock { $0[index].fraction = fraction }
                }
            })
        }
        self.downloads = downloads
    }

    /// How much of the whole share has arrived, 0 to 1. Zero until the NAS has
    /// said how big the files are.
    var fractionDone: Double {
        progress.withLock { all in
            all.isEmpty ? 1 : all.map(\.fraction).reduce(0, +) / Double(all.count)
        }
    }

    /// Whether every download has ended, one way or the other.
    var isFinished: Bool {
        progress.withLock { $0.allSatisfy(\.ended) }
    }

    /// Whether the person stopped the downloads themselves, from the card that
    /// shows while they wait. Nothing then says the share failed.
    var wasStopped: Bool { flags.withLock { $0.stopped } }

    /// Stops the downloads because the person asked to. See `ShareWaitIndicator`.
    func stop() {
        flags.withLock { $0.stopped = true }
        cancel()
    }

    /// Every original that came down, once they have all finished, and how
    /// many didn't.
    func arrived() async -> (originals: [DownloadedOriginal], missing: Int) {
        var originals: [DownloadedOriginal] = []
        for download in downloads {
            if let original = try? await download.value { originals.append(original) }
        }
        return (originals, downloads.count - originals.count)
    }

    /// Stops whatever hasn't finished: the sheet was closed without anything
    /// chosen, so nothing will ask for them, and a video left downloading would
    /// spend somebody's cellular data for nothing.
    func cancel() {
        for download in downloads { download.cancel() }
    }

    /// True the first time only, so a share with several failures says so once,
    /// and never after the person stopped it.
    func shouldReportFailure() -> Bool {
        flags.withLock { flags in
            defer { flags.failureShown = true }
            return !flags.failureShown && !flags.stopped
        }
    }
}

/// One original as the share sheet sees it: a file that will be there when a
/// destination asks for it.
///
/// The sheet decides what to offer from a placeholder, a file URL of the right
/// kind, then asks for the real file on a background thread once somebody picks
/// where it goes. That is when this waits for the download, if it hasn't already
/// finished.
final class OriginalItemProvider: UIActivityItemProvider, @unchecked Sendable {
    private let pending: PendingOriginals
    private let download: Task<DownloadedOriginal, Error>
    private let metadata: LPLinkMetadata
    private let onFailure: @Sendable () -> Void

    init(
        _ item: TimelineItem, download: Task<DownloadedOriginal, Error>,
        of pending: PendingOriginals,
        thumbnail: UIImage?, onFailure: @escaping @Sendable () -> Void
    ) {
        self.pending = pending
        self.download = download
        self.onFailure = onFailure
        // The header across the top of the sheet. With no file to look at
        // yet, the sheet would show a blank page icon and a made-up name.
        let metadata = LPLinkMetadata()
        metadata.title = item.mediaType == .video ? "Video" : "Photo"
        if let thumbnail {
            metadata.imageProvider = NSItemProvider(object: thumbnail)
            metadata.iconProvider = NSItemProvider(object: thumbnail)
        }
        self.metadata = metadata
        // Only its kind is read: a picture or a movie.
        let placeholder = FileManager.default.temporaryDirectory
            .appendingPathComponent(String(item.assetID.uuidString.prefix(8)))
            .appendingPathExtension(item.mediaType == .video ? "mov" : "jpg")
        super.init(placeholderItem: placeholder)
    }

    override var item: Any {
        // Save Image saves the originals itself once they're here (see
        // `SaveToPhotosActivity`), so the sheet can close at once rather than
        // sit unchanged until a video has come down.
        if activityType == SaveToPhotosActivity.type { return placeholderItem as Any }

        let outcome = OSAllocatedUnfairLock<Result<DownloadedOriginal, Error>?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        let download = download
        Task.detached {
            let result = await download.result
            outcome.withLock { $0 = result }
            done.signal()
        }
        // A background thread the sheet gave us, so waiting here holds up
        // nothing but the sheet itself, which shows nothing while it waits.
        // So past a moment, a card says what it is waiting for. Let go of the
        // download if the sheet gives up.
        let started = Date()
        var showing = false
        while done.wait(timeout: .now() + 0.1) == .timedOut {
            if isCancelled { download.cancel() }
            if !showing, Date().timeIntervalSince(started) > 0.3 {
                showing = true
                let pending = pending
                DispatchQueue.main.async { ShareWaitIndicator.shared.begin(pending) }
            }
        }
        if showing {
            DispatchQueue.main.async { ShareWaitIndicator.shared.end() }
        }
        if case .success(let original) = outcome.withLock({ $0 }) {
            return original.url
        }
        onFailure()
        return placeholderItem as Any
    }

    override func activityViewControllerLinkMetadata(
        _ activityViewController: UIActivityViewController
    ) -> LPLinkMetadata? {
        metadata
    }
}

/// A card over everything while a share waits for an original: what it is
/// waiting for, how far along, and a way to stop.
///
/// Only when there is a wait. The downloads start the moment Share is pressed,
/// so a photo has usually arrived before anyone has picked where it goes, and
/// this never appears. A video away from home can take minutes, and neither
/// the share sheet (which shows nothing while it waits) nor a sheet that has
/// already closed would say a thing in the meantime.
///
/// A window of its own, above the share sheet, because the sheet is drawn by
/// the system and nothing of ours can go inside it.
@MainActor
final class ShareWaitIndicator {
    static let shared = ShareWaitIndicator()

    private var window: UIWindow?
    private var waiting = 0
    /// The share sheet that's up, if one is, so Cancel can close it.
    weak var sheet: UIActivityViewController?

    func begin(_ pending: PendingOriginals) {
        waiting += 1
        // Inactive counts: the scene is, for as long as the share sheet (or
        // Files, or Messages) is up over it.
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard window == nil,
              let scene = scenes.first(where: { $0.activationState == .foregroundActive })
                  ?? scenes.first(where: { $0.activationState == .foregroundInactive })
        else { return }
        let host = UIHostingController(rootView: ShareWaitCard(pending: pending))
        host.view.backgroundColor = .clear
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = host
        window.isHidden = false
        self.window = window
    }

    func end() {
        waiting = max(0, waiting - 1)
        guard waiting == 0, let window else { return }
        window.isHidden = true
        window.rootViewController = nil
        self.window = nil
    }

    /// Cancel: the downloads stop, and the share sheet closes with them. The
    /// destination already picked would otherwise open anyway — Files did,
    /// offering to save a file that was never coming.
    func stop(_ pending: PendingOriginals) {
        pending.stop()
        if let sheet, sheet.presentingViewController != nil {
            sheet.dismiss(animated: true)
        }
    }

    /// `work`, with the card up for as long as it takes, if that's more than a
    /// moment.
    func showing<T>(_ pending: PendingOriginals, _ work: () async -> T) async -> T {
        let reveal = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, !pending.isFinished else { return false }
            begin(pending)
            return true
        }
        let result = await work()
        reveal.cancel()
        if await reveal.value { end() }
        return result
    }
}

private struct ShareWaitCard: View {
    let pending: PendingOriginals

    var body: some View {
        ZStack {
            // Taps go nowhere while it's up: the share sheet underneath can't
            // take them until the file is here either.
            Color.black.opacity(0.3).ignoresSafeArea()
            SwiftUI.TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let fraction = pending.fractionDone
                VStack(spacing: 14) {
                    Text(title)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    if fraction > 0 {
                        ProgressView(value: min(fraction, 1))
                            .progressViewStyle(.linear)
                        Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                    }
                    Button("Cancel", role: .cancel) { ShareWaitIndicator.shared.stop(pending) }
                        .buttonStyle(.bordered)
                }
                .padding(22)
                .frame(width: 270)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
        }
    }

    private var title: String {
        let items = pending.items
        let videos = items.filter { $0.mediaType == .video }.count
        if items.count == 1 {
            return videos == 1 ? "Downloading video from your NAS…" : "Downloading photo from your NAS…"
        }
        return "Downloading \(items.count) items from your NAS…"
    }
}
#endif
#endif
