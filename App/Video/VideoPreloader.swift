import FrameStationAPI
import FrameStationKit
import Foundation
import Observation

/// Keeps a few playback models alive so a video that is about to be watched has
/// already fetched its URL and started buffering.
///
/// The pager builds the pages either side of the current one as soon as it
/// settles, which is the whole reason it replaced `TabView` — that build is the
/// moment a neighbouring video can start preparing. Without this the model
/// lives in the player view's own `@State`, so it is born when the page becomes
/// visible and every arrival pays for a signed URL, an `AVPlayerItem`, and a
/// first buffer while the viewer shows a poster frame.
///
/// Bounded on purpose. Each live model owns an `AVPlayer`, and a library where
/// you can swipe for an hour would otherwise accumulate one per video watched.
@Observable
@MainActor
final class VideoPreloader {
    #if os(tvOS)
    /// The clip on screen and the next. See `playOnly`.
    static let capacity = TVPlayers.capacity
    #else
    /// Current, plus one either side. Anything further is a guess that costs a
    /// player to hold.
    static let capacity = 3
    #endif

    private var models: [UUID: VideoPlaybackModel] = [:]
    /// Most recently asked for last.
    ///
    /// Not observed: nothing on screen depends on the order. Observed, every
    /// claim was a change, and a view watching for one could set itself off
    /// just by asking for its clip — see `AssetPage.clip`.
    @ObservationIgnored private var recency: [UUID] = []

    /// Whether the clip on screen needs the connection to itself right now.
    ///
    /// True away from home while the clip being watched is still getting ahead
    /// of its playhead. The pages either side read it and wait: their video
    /// isn't warmed and their full-size picture isn't fetched until it is false
    /// again — once the clip is well ahead, paused, finished or gone.
    ///
    /// On a weak connection this was the whole difference. Opening a clip on
    /// cellular started it downloading alongside two neighbors' first seconds
    /// of video and three full-size pictures — several megabytes, on a link
    /// managing a couple of megabits — and the clip you had actually tapped got
    /// what was left.
    ///
    /// Never true at home, unless the Wi-Fi there has shown it can't keep up:
    /// the network carries everything at once, and warm neighbors are what
    /// make swiping to the next clip instant.
    private(set) var isLinkBusy = false
    /// The clip holding the connection, so a neighbor pausing can't release a
    /// claim that was never its own.
    private var linkOwner: UUID?
    /// The clip being watched, which is never the one let go of to make room.
    ///
    /// Room is made for the least recently asked for, and the clip on screen
    /// is asked for once, as it opens — before its neighbors, and before the
    /// next clip of the day is warmed for auto-play. With four wanted and room
    /// for three, the one playing was the oldest.
    @ObservationIgnored private var onScreen: UUID?

    /// Claims a model, creating one if this is the first ask.
    ///
    /// This *mutates* — it reorders the recency list and can evict, which tears
    /// down another clip's player. Never call it from a view body; see
    /// `existing(_:)` for the read-only lookup a body wants.
    func model(for assetID: UUID) -> VideoPlaybackModel {
        touch(assetID)
        if let existing = models[assetID] { return existing }
        let created = VideoPlaybackModel()
        created.onNeedsLink = { [weak self] in self?.claimLink(for: assetID) }
        created.onLinkFree = { [weak self] in self?.releaseLink(from: assetID) }
        models[assetID] = created
        evictIfNeeded()
        return created
    }

    private func claimLink(for assetID: UUID) {
        guard NetworkLocality.shared.carriesOriginals != true else { return }
        linkOwner = assetID
        guard !isLinkBusy else { return }
        isLinkBusy = true
        Diagnostics.shared.log(.playback, "Neighbors wait: this clip has the connection")
    }

    private func releaseLink(from assetID: UUID) {
        guard linkOwner == assetID else { return }
        linkOwner = nil
        guard isLinkBusy else { return }
        isLinkBusy = false
        Diagnostics.shared.log(.playback, "Connection free: neighbors may load")
    }

    /// The model for a clip that has already been claimed, or nil.
    ///
    /// Exists because a view body must not mutate this cache. The viewer draws
    /// the transport for whatever video is on screen, and reaching for it with
    /// `model(for:)` made every body pass reorder the recency list — with the
    /// viewer competing against the pager's own pages for `capacity` slots, the
    /// two evicted each other in a loop, each eviction tearing down an
    /// `AVPlayer` and the next pass rebuilding it. That pinned the main thread
    /// the moment a video opened. The page owns claiming; the viewer only looks.
    func existing(_ assetID: UUID) -> VideoPlaybackModel? {
        models[assetID]
    }

    /// Fetches the URL and starts buffering, without playing.
    ///
    /// Safe to call repeatedly — `prepare` returns immediately once a model has
    /// its player, so the pager rebuilding a neighbour costs nothing.
    func warm(
        assetID: UUID, client: FrameStationClient?, quality: PlaybackQuality = .default
    ) {
        let model = model(for: assetID)
        Task { await model.prepare(assetID: assetID, client: client, quality: quality) }
    }

    /// Exactly one video plays at a time, and it is the one on screen.
    ///
    /// Relying on the player view disappearing is not enough: the pages are
    /// hosted in view controllers that are built once and kept, so a page
    /// scrolling away does not reliably tear its player down. A clip left
    /// running off-screen keeps its audio going and, worse, quietly plays
    /// itself to the end — so arriving back at it, or auto-advancing into it,
    /// lands on a black frame at `-0:00`.
    ///
    /// Pass nil when the current item is a photo.
    ///
    /// The new clip claims the connection *before* the others are paused:
    /// pausing is what releases a claim, and in the other order the clip just
    /// left would free the link for a moment and the pages around the new one
    /// would start loading straight into it.
    ///
    /// On a television the others are closed, not paused. A paused clip keeps
    /// its share of the television's memory and of its sound system, and with
    /// too little of either every clip fails together. Going back to one opens
    /// it again. See `TelevisionSound`.
    func playOnly(_ assetID: UUID?) {
        onScreen = assetID
        if let assetID {
            claimLink(for: assetID)
        } else if let owner = linkOwner {
            releaseLink(from: owner)
        }
        #if os(tvOS)
        recency.removeAll { $0 != assetID }
        for id in Array(models.keys) where id != assetID {
            models.removeValue(forKey: id)?.stop()
        }
        #else
        for (id, model) in models where id != assetID {
            model.pause()
        }
        #endif
    }

    /// Says which clip is on screen without stopping the others — for a viewer
    /// opening on one, before anything has been left.
    func watching(_ assetID: UUID?) {
        onScreen = assetID
    }

    private func touch(_ assetID: UUID) {
        recency.removeAll { $0 == assetID }
        recency.append(assetID)
    }

    private func evictIfNeeded() {
        while recency.count > Self.capacity {
            guard let index = recency.firstIndex(where: { $0 != onScreen }) else { return }
            let oldest = recency.remove(at: index)
            // Tearing the player down rather than dropping the reference: an
            // AVPlayer left holding a buffered item keeps memory and, on a
            // stream, a connection.
            models.removeValue(forKey: oldest)?.stop()
        }
    }
}
