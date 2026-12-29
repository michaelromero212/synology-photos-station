#if os(tvOS)
import AVFoundation
import FrameStationKit

/// One clip's sound on a television, the way Photos keeps it there.
///
/// Off until the clip is the one being watched: its sound tracks are switched
/// off in the player, which asks nothing of the television's sound system for a
/// clip that is only getting ready. And the ordinary stereo track where the clip
/// has Spatial Audio beside it. See `TelevisionSound`.
@MainActor
final class TVItemSound {
    private let item: AVPlayerItem
    private var watcher: NSKeyValueObservation?
    /// Tracks switched off here, and not by the player's own choice of one.
    private var silenced: Set<CMPersistentTrackID> = []
    /// Never played while there is another. Known even in a clip that doesn't
    /// say its tracks are alternatives, where both would play.
    private var spatial: Set<CMPersistentTrackID> = []

    /// Whether this is the clip being watched.
    var isOn = false {
        didSet { if isOn != oldValue { apply() } }
    }

    init(_ item: AVPlayerItem) {
        self.item = item
        // Hopped to the main actor, as the player's other changes are: the
        // tracks turn up once the clip's description has arrived.
        watcher = item.observe(\.tracks, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.apply() }
        }
    }

    private func apply() {
        for track in item.tracks {
            guard let source = track.assetTrack, source.mediaType == .audio else { continue }
            let id = source.trackID
            if spatial.contains(id) {
                if track.isEnabled { track.isEnabled = false }
            } else if isOn {
                if silenced.remove(id) != nil { track.isEnabled = true }
            } else if track.isEnabled {
                silenced.insert(id)
                track.isEnabled = false
            }
        }
    }

    /// Chooses the stereo track of a clip that has Spatial Audio too. Before the
    /// clip goes in a player, which starts on the other the moment it does.
    func chooseStereo() async {
        guard let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
              tracks.count > 1
        else { return }
        var formats: [[UInt32]] = []
        for track in tracks {
            let described = (try? await track.load(.formatDescriptions)) ?? []
            formats.append(described.map { $0.mediaSubType.rawValue })
        }
        guard TelevisionSound.ordinary(among: formats) != nil else { return }
        spatial = Set(zip(tracks, formats).filter { TelevisionSound.isSpatial($1) }.map(\.0.trackID))
        if let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
           let stereo = TelevisionSound.ordinary(
               among: group.options.map { $0.mediaSubTypes.map(\.uint32Value) }
           ) {
            item.select(group.options[stereo], in: group)
        }
        apply()
        Diagnostics.shared.log(.playback, "Stereo rather than Spatial Audio")
    }
}

/// The players a television's clips play in, used again rather than made for
/// each clip, as Photos does: a player holds on to a share of the television's
/// video and sound systems for as long as it lives.
@MainActor
enum TVPlayers {
    /// One for the clip on screen, and one for the next.
    static let capacity = 2
    private static var idle: [AVPlayer] = []

    static func take(for item: AVPlayerItem) -> AVPlayer {
        let player = idle.popLast() ?? AVPlayer()
        player.replaceCurrentItem(with: item)
        return player
    }

    /// Emptied, which is what lets go of the clip: a player that is only paused
    /// keeps its video and its place in the sound system.
    static func putBack(_ player: AVPlayer, isSound: Bool) {
        player.pause()
        player.replaceCurrentItem(with: nil)
        guard isSound, player.status != .failed, idle.count < capacity,
              !idle.contains(where: { $0 === player })
        else { return }
        player.defaultRate = 1
        idle.append(player)
    }

    /// None of them plays again once the sound system has gone down.
    static func discard() { idle.removeAll() }
}
#endif
