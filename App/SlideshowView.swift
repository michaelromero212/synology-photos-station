#if os(iOS)
import AVKit
import FrameStationAPI
import FrameStationKit
import Foundation
import Observation
import SwiftUI

/// There used to be a second mode here, "Play All Videos", which played a
/// day's clips back to back. It is gone: watching the videos from a day is not
/// a *mode* you pick up front, it is what you want the moment you tap the
/// first one. That behavior now lives in the viewer, governed by the Auto
/// Play setting — see `PlaybackSettings`. One slideshow, and videos that
/// simply continue.
@Observable
@MainActor
final class SlideshowModel {
    private(set) var items: [TimelineItem] = []
    private(set) var index = 0
    /// The clip on screen, played by what plays one in the viewer. A plain
    /// `AVPlayer` here asked for the original whatever the connection and the
    /// Playback Quality setting said, so a slideshow over cellular fetched
    /// 4K files, and one that failed or lost its link held the show for good.
    private(set) var clip: VideoPlaybackModel?
    private(set) var isFinished = false

    /// How long a still photo holds before moving on. Videos run to their end
    /// instead — cutting a clip off at five seconds would be worse than useless.
    static let photoDuration: TimeInterval = 5

    /// How many seconds a clip may wait on the connection before the show goes
    /// on without it. Past what it takes to find out that an original is too
    /// much for the Wi-Fi and start the smaller version.
    private static let longestWait = 25

    private var advanceTask: Task<Void, Never>?
    private weak var session: AppSession?

    init(session: AppSession) { self.session = session }

    var current: TimelineItem? {
        items.indices.contains(index) ? items[index] : nil
    }

    func start(with all: [TimelineItem], from item: TimelineItem?) {
        items = all
        // Begin where the user was looking, not at the top of the day.
        index = item.flatMap { current in all.firstIndex { $0.id == current.id } } ?? 0
        isFinished = items.isEmpty
        advance(to: index)
    }

    func stop() {
        advanceTask?.cancel()
        advanceTask = nil
        clip?.stop()
        clip = nil
    }

    func next() { advance(to: index + 1) }
    func previous() { advance(to: max(index - 1, 0)) }

    private func advance(to target: Int) {
        stop()

        guard items.indices.contains(target) else {
            isFinished = true
            return
        }
        index = target
        guard let item = current else { return }

        if item.mediaType == .video {
            advanceTask = Task { [weak self] in await self?.playVideo(item) }
        } else {
            advanceTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.photoDuration))
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.next() }
            }
        }
    }

    /// Plays a clip to its end, which `SlideshowView` watches for: cutting one
    /// off after a fixed interval would miss the point of watching it.
    private func playVideo(_ item: TimelineItem) async {
        guard let client = session?.client else { next(); return }
        let clip = VideoPlaybackModel()
        self.clip = clip
        // Beside the watch below rather than before it: opening the clip is
        // also something the connection can leave hanging.
        Task {
            await clip.prepare(
                assetID: item.assetID, client: client, quality: PlaybackSettings.currentQuality
            )
            // The show moved on while it was opening.
            guard self.clip === clip else {
                clip.stop()
                return
            }
            // No link, no clip: a video that won't load shouldn't strand the
            // slideshow. `moveOnIfStuck` sees to it.
            guard clip.lastError == nil else { return }
            clip.start()
        }
        await moveOnIfStuck(clip)
    }

    /// Goes on to the next one when a clip won't play, or has waited too long
    /// for the connection. Paused by hand isn't waiting, and holds for as long as it
    /// likes.
    private func moveOnIfStuck(_ clip: VideoPlaybackModel) async {
        var waited = 0
        while !Task.isCancelled, self.clip === clip {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, self.clip === clip else { return }
            // It gave up. Looked for here rather than by the view, which would
            // miss the second of two in a row that failed as fast as each other.
            if clip.lastError != nil {
                next()
                return
            }
            let isWaiting = clip.isLoading || clip.isReconnecting
                || clip.player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
            waited = isWaiting ? waited + 1 : 0
            guard waited >= Self.longestWait else { continue }
            Diagnostics.shared.log(.playback, "Slideshow: skipped a clip that kept waiting")
            next()
            return
        }
    }
}

struct SlideshowView: View {
    @Bindable var session: AppSession
    let items: [TimelineItem]
    let startingAt: TimelineItem?
    let onDone: () -> Void

    @State private var model: SlideshowModel?
    @State private var showChrome = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let model {
                if let item = model.current {
                    if item.mediaType == .video, let player = model.clip?.player {
                        VideoPlayer(player: player)
                            .ignoresSafeArea()
                    } else {
                        SlidePhoto(item: item, loader: session.loader, client: session.client)
                            .id(item.id)
                            .transition(.opacity)
                    }
                } else if model.isFinished {
                    ContentUnavailableView {
                        Label("Nothing to play", systemImage: "play.rectangle")
                    }
                    .foregroundStyle(.white)
                }
            }

            if showChrome { chrome }
        }
        .statusBarHidden()
        .onTapGesture { withAnimation { showChrome.toggle() } }
        .task {
            let created = SlideshowModel(session: session)
            model = created
            created.start(with: items, from: startingAt)
        }
        .onDisappear { model?.stop() }
        .onChange(of: model?.clip?.hasFinished) { _, finished in
            if finished == true { model?.next() }
        }
        // As in the viewer: carried out of the house, a clip playing the
        // original changes to the version for being away.
        .onChange(of: NetworkLocality.shared.isLocal) { _, isLocal in
            if isLocal == false { model?.clip?.movedAway() }
        }
        .onChange(of: model?.isFinished) { _, finished in
            if finished == true { onDone() }
        }
    }

    private var chrome: some View {
        VStack {
            HStack {
                Button { onDone() } label: {
                    Image(systemName: "xmark")
                        .font(.title3).padding(12)
                        .background(.black.opacity(0.5), in: Circle())
                }
                Spacer()
                if let model, !model.items.isEmpty {
                    Text("\(model.index + 1) of \(model.items.count)")
                        .font(.subheadline)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.black.opacity(0.5), in: Capsule())
                }
            }
            .padding()
            Spacer()
        }
        .foregroundStyle(.white)
        .transition(.opacity)
    }
}

/// A still, held for its few seconds. The preview first, for something on
/// screen at once, then the original sized to this screen: a slideshow is
/// what a television mostly shows, and 2048 px stretched across 4K is soft.
private struct SlidePhoto: View {
    let item: TimelineItem
    let loader: ThumbnailLoader?
    let client: FrameStationClient?

    @State private var image: PlatformImage?

    var body: some View {
        ZStack {
            if let image {
                Image(platformImage: image).resizable().scaledToFit()
                    .allowedDynamicRange(.high)
            } else {
                ProgressView().tint(.white)
            }
        }
        .task(id: item.assetID) {
            image = await loader?.preview(assetID: item.assetID, version: item.thumbnailVersion)
            // Nor for a clip, whose preview is up only until it plays: its
            // original is the whole video.
            guard item.mediaType != .video, SharpPhoto.isAllowed, let client else { return }
            // No size known here, so the limit is the NAS's to refuse: a RAW
            // past it simply stays on its preview.
            if let sharp = await SharpPhoto.load(
                assetID: item.assetID, byteSize: nil, client: client,
                maxPixels: SharpPhoto.screenLongEdge
            ), !Task.isCancelled {
                image = sharp
            }
        }
    }
}
#endif

