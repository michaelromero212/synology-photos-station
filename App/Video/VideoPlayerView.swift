import AVKit
import FrameStationAPI
import FrameStationKit
import Foundation
import Observation
import SwiftUI

#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#else
import AppKit
typealias PlatformImage = NSImage
#endif

extension Image {
    init(platformImage: PlatformImage) {
        #if canImport(UIKit)
        self.init(uiImage: platformImage)
        #else
        self.init(nsImage: platformImage)
        #endif
    }
}

/// A clip the NAS still turns away with a fresh link: removed, or no longer
/// shared with this person. Said as that, not as a connection problem.
struct PlaybackRefused: LocalizedError {
    let status: Int
    var errorDescription: String? { "This video isn't available right now." }
}

/// A clip that stopped loading with the NAS answering, and did it again when it
/// was started afresh. See `VideoPlaybackModel.stuck`.
struct PlaybackStuck: LocalizedError {
    var errorDescription: String? { "This video stopped loading." }
}

#if os(tvOS)
/// A clip the television itself couldn't start, after several tries with time in
/// between. See `VideoPlaybackModel.soundWentDown`. The player's own words for
/// it are "The operation could not be completed".
struct TelevisionCouldNotPlay: LocalizedError {
    var errorDescription: String? {
        "The Apple TV couldn't start this video. Wait a moment, then try again."
    }
}
#endif

/// A player's clock, ten times a second, for as long as this is held.
///
/// The player keeps itself alive until its clock is taken away again, clip and
/// all. Closing the viewer drops its clips without stopping them, so every one
/// watched stayed open until the app was quit: a phone back in the app asked
/// the NAS for forty of them at once (2026-12-29).
private final class PlayerClock {
    private let player: AVPlayer
    private let token: Any

    init(_ player: AVPlayer, tick: @escaping (CMTime) -> Void) {
        self.player = player
        token = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main, using: tick
        )
    }

    deinit { player.removeTimeObserver(token) }
}

/// Something a clip watches for, for as long as this is held.
///
/// The system keeps what it is told to call until it is told to stop, and some
/// of these hold the clip. See `PlayerClock`.
private final class Watch {
    private let token: any NSObjectProtocol

    init(_ name: Notification.Name, of object: AnyObject?, act: @escaping (Notification) -> Void) {
        token = NotificationCenter.default.addObserver(
            forName: name, object: object, queue: .main, using: act
        )
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}

/// Fetches a signed URL and plays it.
///
/// Direct play: the stored file is streamed as-is over HTTP Range, so a 4K clip
/// costs nothing to "prepare" and scrubbing fetches only the part being watched.
/// The NAS is a J4125 — transcoding 4K on it is not on the table, and on a home
/// network it isn't needed.
///
/// The transport lives here rather than in the view because seeking has state
/// that must not be thrown away when a body re-evaluates: there is at most one
/// seek in flight at a time, and the newest requested position is remembered
/// while it completes.
@Observable
@MainActor
final class VideoPlaybackModel {
    private(set) var player: AVPlayer?
    /// The failure itself, not a sentence about it. The view decides the
    /// wording, because only the view knows whether the network is down.
    private(set) var lastError: (any Error)?
    private(set) var isLoading = false

    private(set) var duration: Double = 0
    private(set) var position: Double = 0
    private(set) var isPlaying = false
    private(set) var hasFinished = false
    /// Whether the page this clip belongs to has its picture on screen: its
    /// own layer, with a frame in it. `VideoHandoff` waits for this before it
    /// gets out of the way. Not observed — it is only ever asked.
    @ObservationIgnored var isShownOnPage = false
    /// Read off the video track. Used for stepping, and it is why odd rates —
    /// 23.976, 59.94, a slow-motion 240 — all behave.
    private(set) var nominalFrameRate: Float = 30

    /// True while a finger owns the track. Time observations are ignored,
    /// otherwise the bar fights the finger moving it. The viewer's other
    /// chrome steps aside meanwhile — see `ChromeYieldsToScrubber`.
    private(set) var isScrubbing = false

    /// Whether the sound is off. Kept here rather than in the bar, so the
    /// bar's button and a Mac's M key always agree, and so a player built
    /// after a reconnect starts the way it was left.
    private(set) var isMuted = false

    /// The player's clock, telling this clip where it is. See `PlayerClock`.
    @ObservationIgnored private var observer: PlayerClock?
    @ObservationIgnored private var endObserver: Watch?
    @ObservationIgnored private var statusObserver: NSKeyValueObservation?
    @ObservationIgnored private var stallObserver: Watch?
    /// Notes in the log that a stalled clip has enough to go on. See
    /// `trackItem`.
    @ObservationIgnored private var recoveryObserver: NSKeyValueObservation?
    /// Records each stutter for the exported report.
    @ObservationIgnored private var stalledObserver: Watch?
    /// The link the player holds, so a stall can be asked about. See
    /// `checkLinkWhileStalled`.
    @ObservationIgnored private var linkURL: URL?
    @ObservationIgnored private var linkCheck: Task<Void, Never>?
    /// Looks in on a clip a few seconds after it was told to play. See `start`.
    @ObservationIgnored private var startWatch: Task<Void, Never>?
    /// When the clip was last told to play while it wasn't, so the log can say
    /// how long the first frame took. See `noteStarted`.
    @ObservationIgnored private var waitingSince: Date?
    @ObservationIgnored private var startObserver: NSKeyValueObservation?
    /// Each size a stream ladder plays, as the player changes it.
    @ObservationIgnored private var accessLogObserver: Watch?
    /// Jumps made with a television's own controls. See `noteJump`.
    @ObservationIgnored private var jumpObserver: Watch?
    @ObservationIgnored private var loggedVariantBitrate: Double = 0
    #if DEBUG
    // Streaming diagnostics, console-only — see `diagnose`.
    @ObservationIgnored private var diagBufferEmpty: NSKeyValueObservation?
    @ObservationIgnored private var diagKeepUp: NSKeyValueObservation?
    @ObservationIgnored private var diagTimeControl: NSKeyValueObservation?
    @ObservationIgnored private var diagStalled: Watch?
    #endif
    /// The newest position asked for while a seek is already running.
    @ObservationIgnored private var pendingSeek: CMTime = .invalid
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var resumeAfterScrub = false
    /// Set while `prepare` is in flight, so two pages asking at once don't both
    /// build a player.
    @ObservationIgnored private var isPreparing = false
    /// Whether this video should be playing once it is ready. A page can become
    /// current before its buffer exists.
    @ObservationIgnored private var wantsPlayback = false

    /// Tell the viewer's preloader that this clip needs the connection, and
    /// when it no longer does, so the pages either side wait their turn on a
    /// weak link. See `VideoPreloader.isLinkBusy`. Nil wherever there is no
    /// preloader to tell.
    @ObservationIgnored var onNeedsLink: (() -> Void)?
    @ObservationIgnored var onLinkFree: (() -> Void)?
    /// Whether this watch has already reported itself far enough ahead.
    @ObservationIgnored private var isAhead = false
    /// Set when the clip's page is left, so coming back to it starts it again
    /// from the beginning. See `start`.
    @ObservationIgnored private var restartsOnReturn = false

    // MARK: Staying connected

    /// True while a fresh link is being fetched for a clip that lost its own.
    /// The view shows a spinner for it, not an error. See `reconnect`.
    private(set) var isReconnecting = false
    /// The player the clip had before a fresh link went in, paused on the
    /// frame it was showing. It stays on screen under the new one, which is
    /// up but invisible until it has the same moment to show; then this goes.
    /// See `install`.
    ///
    /// A fresh link used to go into the same player, and a player handed a
    /// new item has no picture until the new stream's first frame arrives.
    /// So pressing play on a clip left paused for a few minutes, whose link
    /// had run out, put up a second of black first (reported on the Mac,
    /// 2026-12-05). The NAS signs links for five minutes, so a clip longer
    /// than that went black for a moment partway through as well. (It signs
    /// them for the length of the clip now; an older one still doesn't.)
    private(set) var outgoing: AVPlayer?
    /// Whether the player that replaced `outgoing` is showing yet.
    private(set) var showsIncoming = false
    @ObservationIgnored private var incomingHasFrame = false
    @ObservationIgnored private var incomingSeekLanded = false
    @ObservationIgnored private var outgoingRelease: Task<Void, Never>?
    /// Shows the fresh player even if its layer never says it has a frame,
    /// so a clip can't play on behind the old one's still picture. At worst
    /// that's the brief black this replaced. See `incomingLanded`.
    @ObservationIgnored private var revealDeadline: Task<Void, Never>?
    /// Set while a fresh link is fetched for a paused clip nobody has asked
    /// to play yet, which shows no spinner and says nothing if it fails. See
    /// `freshenLink`.
    @ObservationIgnored private var renewingQuietly = false
    /// What `prepare` was asked for, kept so a fresh link can be fetched
    /// without the page having to ask again.
    @ObservationIgnored private var source: (
        assetID: UUID, client: FrameStationClient, quality: PlaybackQuality
    )?
    /// When the link the player holds stops working, and how long the NAS
    /// made it last. The NAS signs each one for minutes, not for the session
    /// (`PlaybackToken.lifetime`), and the player keeps fetching more of the
    /// clip as it plays — so a link can run out partway through a long clip,
    /// across a long pause, or before a neighbor got ready early is watched.
    @ObservationIgnored private var linkExpiresAt: Date?
    @ObservationIgnored private var linkLifetime: TimeInterval = 300
    @ObservationIgnored private var recovery: Task<Void, Never>?
    /// Failures since the clip last played properly. Reset by progress, so
    /// a clip that keeps failing stops trying and says so, and one that fails
    /// once an hour never runs out of tries.
    @ObservationIgnored private var failuresWithoutProgress = 0
    @ObservationIgnored private var positionAtInstall: Double = 0
    /// So one link running out mid-play is renewed once, not every tick.
    @ObservationIgnored private var renewingLink = false

    // MARK: Getting unstuck

    /// Set when the player itself may be what is wrong, so the fresh link goes
    /// into a new one even on a television. See `install`.
    @ObservationIgnored private var needsFreshPlayer = false
    /// Whether the clip has been started afresh for being stuck, and hasn't
    /// played properly since. Once is worth trying; twice says so. See `stuck`.
    @ObservationIgnored private var hasStartedAfresh = false
    /// Set once the clip is let go of for good, so that a link still on its way
    /// doesn't open a player nobody will ever close. See `stop`.
    @ObservationIgnored private var isClosed = false

    #if os(tvOS)
    // MARK: A television's sound

    /// Whether this is the clip on screen, playing or paused: the one with
    /// sound. See `TVItemSound`.
    @ObservationIgnored private var isOnScreen = false {
        didSet { sound?.isOn = isOnScreen }
    }
    @ObservationIgnored private var sound: TVItemSound?
    /// How often the sound system has gone down under this clip since it last
    /// played properly. See `soundWentDown`.
    @ObservationIgnored private var soundOutages = 0
    @ObservationIgnored private var installedAt = Date.distantPast
    /// Play and pause pressed on the remote. See `trackRemote`.
    @ObservationIgnored private var remoteObserver: Watch?

    /// Every clip the app holds, for what happens to all of them at once: the
    /// sound system going down, and the app being left.
    private static let held = NSHashTable<VideoPlaybackModel>.weakObjects()

    init() { Self.held.add(self) }
    #endif

    /// Seconds with nothing arriving before a waiting clip counts as stuck, and
    /// how many it is given after a fresh start: that one is the last, so it is
    /// surer before it says the clip can't be played.
    private static let stuckAfter = 10
    private static let stuckForGoodAfter = 15
    /// The same where the player finds the connection slow, below this many
    /// bits a second. It counts a piece only once it has all of it, and one can
    /// take most of a minute: on a tenth of a megabit, twenty seconds went by
    /// with three on their way and nothing to show for it.
    private static let stuckWhenSlowAfter = 45
    private static let slowConnection = 2_000_000.0
    /// Seconds an original may wait, with the NAS answering, before the
    /// adjustable version takes over.
    private static let originalMayWait = 4
    /// Seconds to learn a clip's length before playing it anyway.
    private static let describingMayTake = 2.0
    #if os(tvOS)
    /// Played this far since the sound system went down, the clip is over it.
    private static let soundIsBackAfter: Double = 10
    #endif

    // MARK: Fitting the connection

    /// How often the original has stopped for want of data. See `noteStall`.
    @ObservationIgnored private var stalls = StallTally()
    /// Set if the adjustable version won't open here: the original, stops and
    /// all, is better than a clip that won't play. See `itemFailed`.
    @ObservationIgnored private var keepsOriginal = false

    /// How long to wait before each attempt to reconnect: at once, then
    /// backing off. About half a minute in all — long enough to ride out a
    /// NAS restarting for an update or a phone moving between networks.
    private static let reconnectDelays: [Double] = [0, 1, 2, 4, 8, 15]
    /// Failed clips in a row, with no playing in between, before giving up.
    private static let maxFailuresWithoutProgress = 3
    /// Played this far on one link, the clip counts as working again.
    private static let progressThatCounts: Double = 3
    /// Seconds of a link's life kept in hand before it is relied on.
    private static let linkMargin: TimeInterval = 30

    /// How far past the playhead the buffer has to reach before this clip
    /// stops needing the connection to itself — or the end of the clip, if
    /// that comes first. Fifteen seconds of a 1080p rendition is a few seconds'
    /// download on a good link, so neighbors barely wait there; on a link that
    /// can't keep ahead of the stream at all it is never reached, which is
    /// exactly when they shouldn't be competing.
    private static let comfortablyAhead: Double = 15

    /// How far ahead a *preloaded* (not-yet-watched) video buffers. Small on
    /// purpose: enough for an instant start when you reach it, not so much that
    /// the two neighbours the pager warms starve the video actually on screen.
    /// `start` lifts it to `playingForwardBuffer` once a page becomes current.
    private static let preloadForwardBuffer: TimeInterval = 2

    /// How far ahead the clip *being watched* buffers.
    ///
    /// Zero means automatic — AVPlayer sizes it.
    ///
    /// This was twenty seconds, set when the buffer appeared unable to grow past
    /// four. That reading came from a link that was being hairpinned through the
    /// router; once that was fixed the same setting became actively harmful,
    /// because twenty seconds of a 51 Mbps clip is 127 MB, demanded up front and
    /// demanded again after every skip.
    private static let playingForwardBuffer: TimeInterval = 0

    /// Fetches the signed URL and starts buffering, without playing.
    ///
    /// Split from `start` so a video can be got ready before anyone is looking
    /// at it — see `VideoPreloader`. An `AVPlayer` holding an item buffers on
    /// its own, so by the time this page becomes current the first frames are
    /// usually already in hand and playback begins immediately rather than
    /// after a round trip.
    ///
    /// Idempotent: the pager rebuilds neighbours freely, and re-preparing a
    /// video that is already prepared would throw away its buffer.
    func prepare(
        assetID: UUID, client: FrameStationClient?, quality: PlaybackQuality = .default
    ) async {
        guard let client, player == nil, !isPreparing, recovery == nil else { return }
        source = (assetID, client, quality)
        isPreparing = true
        isLoading = true
        defer {
            isPreparing = false
            isLoading = false
        }
        do {
            let playback = try await client.playbackURL(
                assetID: assetID, quality: quality, adaptive: quality == .mobile
            )
            // The signed URL is deliberately not recorded — it carries a
            // signature, and this log gets shared. What matters is which
            // representation came back, not how to fetch it.
            Diagnostics.shared.log(
                .quality,
                "Asked for \(quality.rawValue); server served \(playback.kind)"
            )
            guard !isClosed else { return }
            noteLink(playback)
            let item = await item(for: playback)
            guard !isClosed else { return }
            // Preloaded, so buffer only a little ahead. Both pages either side
            // are warmed the moment the pager settles; left uncapped, each
            // greedily downloads its forward buffer and three streams fight over
            // one home link — which is what stutters the video on screen every
            // few seconds. `start` lifts the cap when this page becomes current.
            item.preferredForwardBufferDuration = Self.preloadForwardBuffer
            let player = newPlayer(for: item)
            self.player = player
            lastError = nil
            positionAtInstall = 0

            track(player)
            await describe(item, waitingAtMost: Self.describingMayTake)
            // A page that became current while this was in flight asked to
            // play before there was anything to play.
            if wantsPlayback { start() }
        } catch {
            Diagnostics.shared.log(
                .playback, "Couldn't get a link to play: \(Self.describe(error))"
            )
            // On screen, try again rather than give up on one failed request.
            // A neighbor just waits: it tries again when it's shown.
            if wantsPlayback {
                reconnect(because: "the link request failed", at: 0)
            } else {
                lastError = error
                // A clip that can't play doesn't need the connection.
                onLinkFree?()
            }
        }
    }

    private func noteLink(_ playback: PlaybackURLResponse) {
        linkURL = playback.url
        linkExpiresAt = playback.expiresAt
        linkLifetime = max(60, playback.expiresAt.timeIntervalSinceNow)
        renewingLink = false
        loggedVariantBitrate = 0
    }

    /// What a link opens. On a television with its sound seen to first, for a
    /// file; the adjustable version's is stereo already.
    private func item(for playback: PlaybackURLResponse) async -> AVPlayerItem {
        let item = AVPlayerItem(url: playback.url)
        fit(item, to: playback)
        #if os(tvOS)
        let sound = TVItemSound(item)
        self.sound = sound
        sound.isOn = isOnScreen
        if playback.kind != "adaptive" {
            await Self.atMost(Self.describingMayTake) { await sound.chooseStereo() }
        }
        #endif
        return item
    }

    private func newPlayer(for item: AVPlayerItem) -> AVPlayer {
        #if os(tvOS)
        let player = TVPlayers.take(for: item)
        #else
        let player = AVPlayer(playerItem: item)
        #endif
        player.isMuted = isMuted
        return player
    }

    /// A stream ladder plays whichever of its sizes the connection carries.
    /// Speed first holds it to 720p, the smaller version it promises, however
    /// fast the connection turns out to be.
    private func fit(_ item: AVPlayerItem, to playback: PlaybackURLResponse) {
        guard playback.kind == "adaptive", PlaybackSettings.videoQuality == .dataSaver else { return }
        item.preferredMaximumResolution = CGSize(width: 1280, height: 1280)
    }

    /// Whether the link in hand won't see this clip out but a fresh one would
    /// see it further — a neighbor got ready minutes ago, or a long pause.
    /// Replaced before playing, it never fails a few seconds in.
    private var linkNeedsRenewing: Bool {
        guard let linkExpiresAt else { return false }
        let left = linkExpiresAt.timeIntervalSinceNow
        let remaining = duration > 0 ? max(0, duration - position) : linkLifetime
        // What a fresh link could promise: the rest of the clip if it fits,
        // otherwise nearly all of the link's life.
        let wanted = min(remaining + Self.linkMargin, linkLifetime - Self.linkMargin)
        return left < wanted
    }

    /// Whether this is an original that `Auto` chose and may take back.
    private var mayStepDown: Bool {
        source?.quality == .original && PlaybackSettings.videoQuality == .auto && !keepsOriginal
    }

    /// Whether the clip is the original on a connection known not to be one
    /// for originals: the phone has left the house, or the Wi-Fi in it has
    /// shown it can't keep up. False while where the NAS is isn't known.
    private var outgrewConnection: Bool {
        mayStepDown && NetworkLocality.shared.carriesOriginals == false
    }

    /// The same, with some of the clip still to fetch. One that is all here
    /// already plays to its end as it is.
    private var needsSmallerVersion: Bool {
        guard outgrewConnection else { return false }
        guard let item = player?.currentItem else { return true }
        return !bufferReachesEnd(item)
    }

    /// Goes from the original to the adjustable version if the connection has
    /// stopped being one for originals. Only ever this way within a clip: one
    /// that comes home partway through finishes as it is, and the next gets
    /// the original.
    private func fitToConnection() {
        guard outgrewConnection else { return }
        source?.quality = .mobile
        stalls.reset()
        Diagnostics.shared.log(.quality, "From the original to the adjustable version")
    }

    /// The device has moved to a network the NAS isn't on, with this clip
    /// playing the original. It carries on from the same moment in the
    /// version for being away.
    ///
    /// It used to keep the version it was opened with to its end, whatever
    /// happened to the connection: started on Wi-Fi and carried out of the
    /// house, a clip asked for its 51 Mbps original over cellular, each fresh
    /// link was another to the same file, and it stopped every second or two.
    func movedAway() {
        guard needsSmallerVersion, player != nil, recovery == nil, wantsPlayback,
              !hasFinished, !isScrubbing, lastError == nil
        else { return }
        reconnect(because: "the NAS isn't on this network")
    }

    /// The original can't be kept up with here, though the NAS is on this
    /// network. True if the adjustable version is on its way instead.
    ///
    /// `afresh` for one that never got going, where it may be the player and not
    /// the connection that is stuck.
    private func giveWay(because reason: String, afresh: Bool = false) -> Bool {
        guard mayStepDown, recovery == nil, wantsPlayback, !isScrubbing else { return false }
        NetworkLocality.shared.noteStruggle()
        if afresh { needsFreshPlayer = true }
        reconnect(because: reason)
        return true
    }

    /// Picks the clip up again with a fresh link, from where it was.
    ///
    /// For any way the connection to the clip can be lost. The link ran out —
    /// the NAS signs them for minutes. The NAS restarted for an update, which
    /// throws every link it signed away. The phone moved between networks
    /// under a stream. The link request itself failed. Each used to leave
    /// "Can't Play This Video" on screen with nothing to press; now it gets a
    /// spinner, and the clip carries on from the same moment.
    ///
    /// Backs off over about half a minute, and gives up — showing the error,
    /// with Try Again — only when nothing in that time worked.
    ///
    /// `quietly` for a paused clip nobody has asked to play: no spinner, one
    /// try, and nothing said if it fails. Pressing play meanwhile makes it an
    /// ordinary reconnect. See `freshenLink`.
    ///
    /// `after` some seconds where trying at once is sure to fail.
    private func reconnect(
        because reason: String, at seconds: Double? = nil, quietly: Bool = false,
        after wait: Double = 0
    ) {
        guard let source, recovery == nil else { return }
        Diagnostics.shared.log(
            .playback, "Reconnecting at \(Self.mmss(seconds ?? position)): \(reason)"
        )
        renewingQuietly = quietly
        if !quietly {
            isReconnecting = true
            isPlaying = false
        }
        lastError = nil
        recovery = Task { [weak self] in
            var lastFailure: (any Error)?
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            for (attempt, delay) in Self.reconnectDelays.enumerated() {
                if attempt > 0, self?.renewingQuietly == true { break }
                if delay > 0 {
                    try? await Task.sleep(for: .seconds(delay))
                }
                guard !Task.isCancelled, let self else { return }
                // Often it is a change of network that cost the clip its link.
                // Which version to ask for depends on the one it is on now.
                if self.mayStepDown { await NetworkLocality.shared.settle(within: 2) }
                guard !Task.isCancelled else { return }
                self.fitToConnection()
                let quality = self.source?.quality ?? source.quality
                do {
                    let playback = try await source.client.playbackURL(
                        assetID: source.assetID, quality: quality,
                        adaptive: quality == .mobile
                    )
                    guard !Task.isCancelled else { return }
                    let item = await self.item(for: playback)
                    guard !Task.isCancelled else { return }
                    Diagnostics.shared.log(
                        .playback, "Reconnected on attempt \(attempt + 1)"
                    )
                    // Done before installing: `start`, which installing calls,
                    // stands back while a reconnect is under way, and would
                    // leave the clip running with the controls saying paused.
                    self.recovery = nil
                    self.isReconnecting = false
                    self.renewingQuietly = false
                    self.install(item, from: playback, at: seconds ?? self.livePosition)
                    return
                } catch {
                    lastFailure = error
                    Diagnostics.shared.log(
                        .playback,
                        "Reconnect attempt \(attempt + 1) failed: \(Self.describe(error))"
                    )
                }
            }
            guard let self else { return }
            self.recovery = nil
            self.isReconnecting = false
            // Nobody pressed play while it tried: the clip sits as it was, and
            // play asks again, out loud.
            if self.renewingQuietly {
                self.renewingQuietly = false
                Diagnostics.shared.log(.playback, "Couldn't renew the link ahead of play")
                return
            }
            Diagnostics.shared.log(.playback, "Gave up reconnecting")
            self.lastError = lastFailure ?? URLError(.cannotConnectToHost)
            self.onLinkFree?()
        }
    }

    /// Where the clip is by the player's own clock, for a reconnect that
    /// didn't say where to pick up. A link renewed mid-play goes on playing
    /// while the fresh one is fetched, and `position` is where it was when
    /// the fetch began: resumed there, the picture stepped back.
    private var livePosition: Double {
        guard !isSeeking, !isScrubbing,
              let now = player?.currentTime().seconds, now.isFinite, now > 0
        else { return position }
        return now
    }

    /// Puts a fresh link in at `seconds`, playing if the clip is wanted.
    ///
    /// In a player of its own, with the one it replaces kept on screen until
    /// the new one has a picture, so nothing on screen changes but the clip
    /// carrying on. See `outgoing`. The same player still on a television,
    /// whose player controller is built around one, and over AirPlay, whose
    /// route belongs to the player. Unless the player may be what is wrong: a
    /// clip that failed or got stuck has a new one on a television too, as it
    /// always did elsewhere.
    private func install(
        _ item: AVPlayerItem, from playback: PlaybackURLResponse, at seconds: Double
    ) {
        noteLink(playback)
        var isWatched = wantsPlayback
        #if os(tvOS)
        // On screen and paused, it is played with the remote, which goes
        // straight to the player and lifts no cap.
        isWatched = wantsPlayback || isOnScreen
        installedAt = Date()
        #endif
        item.preferredForwardBufferDuration = isWatched
            ? Self.playingForwardBuffer : Self.preloadForwardBuffer
        positionAtInstall = seconds
        let isSuspect = needsFreshPlayer
        needsFreshPlayer = false
        let previous = player
        let fresh: AVPlayer
        if let previous, Self.keepsPlayer(previous, isSuspect: isSuspect) {
            untrackItem()
            previous.replaceCurrentItem(with: item)
            trackItem(item, on: previous)
            fresh = previous
        } else {
            if let previous { handOver(from: previous) }
            fresh = newPlayer(for: item)
            player = fresh
            track(fresh)
            if previous == nil || duration == 0 { Task { await describe(item) } }
        }
        if seconds > 0 {
            position = seconds
            // Hopped rather than assumed on the main actor: a seek asked of an
            // item that isn't ready yet completes whenever it does.
            let landing = ObjectIdentifier(fresh)
            fresh.seek(
                to: CMTime(seconds: seconds, preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero
            ) { [weak self] _ in
                Task { @MainActor in self?.incomingLanded(landing) }
            }
        } else {
            incomingLanded(ObjectIdentifier(fresh))
        }
        if wantsPlayback { start() }
    }

    private static func keepsPlayer(_ player: AVPlayer, isSuspect: Bool) -> Bool {
        // One that has failed itself never plays again, whatever it is given.
        guard player.status != .failed else { return false }
        #if os(tvOS)
        return !isSuspect
        #else
        return player.isExternalPlaybackActive
        #endif
    }

    /// The player a fresh link replaces: stopped where it is, and kept on
    /// screen as `outgoing` if it has a picture there to keep. One already
    /// covering for an earlier link stays, and this one, never shown, goes.
    private func handOver(from previous: AVPlayer) {
        observer = nil
        startObserver?.invalidate()
        startObserver = nil
        #if os(tvOS)
        untrackRemote()
        #endif
        untrackItem()
        previous.pause()
        outgoingRelease?.cancel()
        outgoingRelease = nil
        revealDeadline?.cancel()
        revealDeadline = nil
        if outgoing == nil, isShownOnPage {
            outgoing = previous
        } else {
            previous.replaceCurrentItem(with: nil)
        }
        showsIncoming = false
        incomingHasFrame = false
        incomingSeekLanded = false
    }

    /// The players a page draws, bottom first: `outgoing`, while there is
    /// one, and the clip's own.
    var layeredPlayers: [AVPlayer] {
        [outgoing, player].compactMap { $0 }
    }

    /// Whether `shown`'s layer is up but not yet to be seen: the fresh
    /// player, until it has the picture `outgoing` is holding.
    func waitsToShow(_ shown: AVPlayer) -> Bool {
        outgoing != nil && shown === player && !showsIncoming
    }

    /// A layer drawing `shown` has a frame in it. See `outgoing`.
    func layerHasPicture(_ shown: AVPlayer) {
        guard shown === player, outgoing != nil else { return }
        incomingHasFrame = true
        revealIfReady()
    }

    /// The fresh player is where the clip was. Its layer has a frame then or
    /// a moment after; `revealDeadline` covers one that never says so.
    private func incomingLanded(_ fresh: ObjectIdentifier) {
        guard let player, ObjectIdentifier(player) == fresh, outgoing != nil else { return }
        incomingSeekLanded = true
        revealIfReady()
        guard !showsIncoming, outgoingRelease == nil else { return }
        revealDeadline?.cancel()
        revealDeadline = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, !Task.isCancelled, let player = self.player,
                  ObjectIdentifier(player) == fresh, self.outgoing != nil,
                  !self.showsIncoming, self.outgoingRelease == nil
            else { return }
            Diagnostics.shared.log(.playback, "Fresh link's picture shown without word of a frame")
            self.incomingHasFrame = true
            self.revealIfReady()
        }
    }

    /// The fresh player is shown once its layer has a frame and its seek to
    /// where the clip was has landed — a frame from the start, drawn first,
    /// would flash by otherwise — and a beat after, for the frame the seek
    /// landed on to reach the layer. Then `outgoing`, now covered, goes.
    private func revealIfReady() {
        guard outgoing != nil, !showsIncoming, outgoingRelease == nil,
              incomingHasFrame, incomingSeekLanded
        else { return }
        outgoingRelease = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !Task.isCancelled else { return }
            Self.withoutAnimation { self.showsIncoming = true }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self.outgoingRelease = nil
            self.releaseOutgoing()
        }
    }

    private func releaseOutgoing() {
        outgoingRelease?.cancel()
        outgoingRelease = nil
        revealDeadline?.cancel()
        revealDeadline = nil
        guard let outgoing else { return }
        outgoing.pause()
        outgoing.replaceCurrentItem(with: nil)
        Self.withoutAnimation {
            self.outgoing = nil
            showsIncoming = false
        }
        incomingHasFrame = false
        incomingSeekLanded = false
    }

    /// A cut, not a fade: the change has to land in one frame even inside a
    /// transaction the viewer is animating.
    private static func withoutAnimation(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }

    /// Back in the app with this clip paused on screen, and its link about
    /// to run out or already gone: a fresh one goes in now, quietly, so
    /// pressing play starts the clip at once rather than after a round trip.
    /// Nothing on screen changes (see `outgoing`), and a failure says
    /// nothing: play asks again.
    func freshenLink() {
        guard player != nil, recovery == nil, !isPreparing, !wantsPlayback, !isPlaying,
              !hasFinished, !restartsOnReturn, !isScrubbing, lastError == nil,
              isShownOnPage, linkNeedsRenewing || needsSmallerVersion
        else { return }
        reconnect(because: "came back to it after its link ran out", at: position, quietly: true)
    }

    /// Play, while a fresh link is being fetched quietly: it plays when the
    /// link is in, with the spinner up until then.
    private func joinQuietRenewal() {
        guard renewingQuietly else { return }
        renewingQuietly = false
        wantsPlayback = true
        isReconnecting = true
        needsLink()
    }

    /// Try Again, and the NAS coming back: a clip that gave up starts over
    /// from where it stopped, with all its attempts back.
    func retry() {
        guard lastError != nil || player == nil else { return }
        failuresWithoutProgress = 0
        hasStartedAfresh = false
        #if os(tvOS)
        soundOutages = 0
        #endif
        needsFreshPlayer = true
        wantsPlayback = true
        reconnect(because: "trying again", at: position)
    }

    /// What `itemFailed` calls a failure before the clip was ready to play.
    private static let loading = "loading"

    /// The player gave up on the link it had: refused, or cut off.
    private func itemFailed(_ item: AVPlayerItem, _ error: (any Error)?, while stage: String) {
        // A failure from an item already replaced is history. So is one from a
        // clip that has given up: it goes on loading behind the message, and
        // its last failure took the message away and started it all again.
        guard item === player?.currentItem, lastError == nil else { return }
        var details = Self.describe(error)
        // AVFoundation's own record says what the server answered, which the
        // error alone often doesn't: a refused link is a 404 here. The address
        // is left out — it carries the link's signature.
        if let event = item.errorLog()?.events.last {
            details += " — log: \(event.errorDomain) \(event.errorStatusCode)"
            // So is any remark that could hold one: this goes to the system's
            // log too.
            if let comment = event.errorComment, !comment.isEmpty, !comment.contains("/") {
                details += " \(comment)"
            }
        }
        Diagnostics.shared.log(
            .playback, "Playback failed \(stage) at \(Self.mmss(position)): \(details)"
        )
        #if os(tvOS)
        if TelevisionSound.wentDown(error), soundWentDown() { return }
        #endif
        isPlaying = false
        failuresWithoutProgress += 1
        needsFreshPlayer = true
        // The player says a clip is stuck by timing out. Counted as the same
        // thing: counted apart, each started the other over, and a clip that
        // was never going to play kept its spinner for a minute and a half.
        if wantsPlayback, Self.isTimeout(error), Self.arrived(item) == 0 {
            stuck(item, because: "the player timed out with none of it")
            return
        }
        if refusedByScreen(error) {
            source?.quality = .original
            keepsOriginal = true
            Diagnostics.shared.log(.quality, "The adjustable version doesn't suit this screen; the original instead")
        } else if stage == Self.loading, failuresWithoutProgress >= 2, source?.quality == .mobile,
                  PlaybackSettings.videoQuality == .auto, NetworkLocality.shared.isLocal == true {
            // The adjustable version twice, and it wouldn't open. At home there
            // is the original to go back to, whatever the Wi-Fi makes of it.
            // Away there isn't.
            source?.quality = .original
            keepsOriginal = true
            Diagnostics.shared.log(.quality, "The adjustable version won't open; back to the original")
        }
        guard failuresWithoutProgress <= Self.maxFailuresWithoutProgress else {
            Diagnostics.shared.log(.playback, "Failed too often without playing; stopping")
            player?.pause()
            lastError = error ?? URLError(.networkConnectionLost)
            #if os(tvOS)
            if TelevisionSound.wentDown(error) { lastError = TelevisionCouldNotPlay() }
            #endif
            onLinkFree?()
            return
        }
        reconnect(because: "the player lost its link \(stage)")
    }

    private static func isTimeout(_ error: (any Error)?) -> Bool {
        guard let error = error as NSError? else { return false }
        let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
        return [error, cause].contains {
            $0?.domain == NSURLErrorDomain && $0?.code == NSURLErrorTimedOut
        }
    }

    /// Whether the adjustable version was turned down for the screen it would
    /// be shown on: an HDR clip's has no size in standard range, which an Apple
    /// TV set to an SDR picture can ask for. The original is converted for the
    /// screen instead, so it plays there, away from home too.
    private func refusedByScreen(_ error: (any Error)?) -> Bool {
        #if os(tvOS)
        source?.quality == .mobile
            && (error as? AVError)?.code == .noCompatibleAlternatesForExternalDisplay
        #else
        false
        #endif
    }

    /// An error as the log should show it: where it came from and its code,
    /// and the same for what caused it. Codes rather than sentences — the
    /// sentence for a refused link and for a dead network can be the same.
    static func describe(_ error: (any Error)?) -> String {
        guard let error else { return "no error given" }
        let ns = error as NSError
        var text = "\(ns.domain) \(ns.code)"
        if let client = error as? FrameStationClientError, case .http(let status, _) = client {
            text += " (HTTP \(status))"
        }
        var cause = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        var depth = 0
        while let underlying = cause, depth < 3 {
            text += " ← \(underlying.domain) \(underlying.code)"
            cause = underlying.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return text
    }

    /// Claims the connection for this clip ahead of its first byte — see
    /// `onNeedsLink`. Called by the page it is on screen in, before the signed
    /// URL is even fetched, so the pages either side don't start first.
    func needsLink() {
        isAhead = false
        onNeedsLink?()
    }

    /// Begins, or resumes, playback of an already-prepared video.
    func start() {
        wantsPlayback = true
        #if os(tvOS)
        isOnScreen = true
        #endif
        needsLink()
        // It gave up while it was a neighbor, or before it was swiped away
        // from. Nobody has seen it try since, so it does before saying so.
        guard lastError == nil else {
            retry()
            return
        }
        // Back on a clip after swiping away from it: from the beginning, the
        // way Photos plays it. It carried on from where it had been left,
        // because leaving only pauses a clip so its buffer is still there to
        // come back to. Only leaving does this: `pause` sets it, and a pause
        // pressed on the clip itself doesn't go through `pause`, so play
        // carries on from there as it always did.
        if restartsOnReturn {
            restartsOnReturn = false
            if hasFinished || position > 0 { rewind() }
        }
        guard let player else {
            // Shown with nothing to play: the link request failed while this
            // was a neighbor. Ask again now that it's wanted.
            if !isPreparing, recovery == nil, source != nil {
                reconnect(because: "it was shown without a link", at: position)
            }
            return
        }
        guard recovery == nil else {
            joinQuietRenewal()
            return
        }
        if linkNeedsRenewing || needsSmallerVersion {
            reconnect(
                because: linkNeedsRenewing
                    ? "its link was about to run out" : "it was got ready on another network",
                at: hasFinished ? 0 : position
            )
            return
        }
        configureAudioSession()
        // On screen now: ask for a real cushion so the playing clip can get
        // ahead — the neighbours stay capped low, so it isn't fighting them for
        // the link — and let AVPlayer hold off starting until it has enough to
        // play through without an immediate stall.
        bufferFreely(true)
        // AVPlayer decides when there is enough to play. It is better at this
        // than we are, and the evidence is unambiguous.
        //
        // This was false, to make play and the skips answer instantly. The
        // measurements show what that actually bought: the player started with
        // almost nothing buffered, ran dry within a fraction of a second, and
        // the recovery below put it straight back — stall, resume, stall, twenty
        // times over, while it pulled 411 MB to advance the playhead two
        // seconds. Not starvation. Thrashing.
        //
        // The premise was that the link could barely carry the stream. It was
        // wrong: the diagnostics measured 117–675 Mbps against a 51 Mbps stream.
        // With that much headroom, waiting for a cushion costs almost nothing and
        // buys back the stability the override destroyed.
        player.automaticallyWaitsToMinimizeStalling = true
        if player.timeControlStatus != .playing { waitingSince = Date() }
        player.play()
        isPlaying = true
        startWatch?.cancel()
        startWatch = nil
        watchWait()
    }

    /// Looks in on a clip that is waiting to play, a few seconds from now.
    ///
    /// A clip that never gets going reports no stall — it was never playing
    /// to stall — so one still waiting a few seconds on is asked about the
    /// same way. A link the NAS stopped accepting while this sat ready as a
    /// neighbor is the case: it waits forever otherwise.
    ///
    /// For any wait, and not only the one `start` begins: play pressed again
    /// after a pause goes straight to the player, from here and from a
    /// television's own controls, and a skip can wait too. See `track`.
    private func watchWait() {
        guard startWatch == nil, linkCheck == nil, recovery == nil, wantsPlayback, lastError == nil
        else { return }
        startWatch = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled else { return }
            self.startWatch = nil
            guard self.wantsPlayback, let item = self.player?.currentItem,
                  self.player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
            else { return }
            // Said with what has arrived, which a clip stuck at the start had
            // no other way to say: a log from cellular showed two clips at
            // 0:00 for twelve seconds and not one number about why.
            Diagnostics.shared.log(
                .playback,
                "Still waiting at \(Self.mmss(self.position)) after 4s, " + self.state(of: item)
            )
            self.measure("waiting")
            self.checkLinkWhileStalled(item)
        }
    }

    /// What the player makes of a clip that isn't playing, for the log.
    private func state(of item: AVPlayerItem) -> String {
        var parts = [String(format: "%.1fs", Self.secondsBuffered(item)) + " buffered"]
        switch item.status {
        case .readyToPlay: parts.append("ready")
        case .failed: parts.append("item failed: \(Self.describe(item.error))")
        default: parts.append("not ready")
        }
        if let player {
            if player.status == .failed {
                parts.append("player failed: \(Self.describe(player.error))")
            }
            if let reason = player.reasonForWaitingToPlay { parts.append(reason.rawValue) }
        }
        if let event = item.errorLog()?.events.last {
            parts.append("log: \(event.errorDomain) \(event.errorStatusCode)")
        }
        return parts.joined(separator: ", ")
    }

    /// How much of the clip has reached the player: seconds of it loaded, and
    /// bytes, since a large original can bring many before it has a second.
    private static func arrived(_ item: AVPlayerItem) -> Double {
        let seconds = item.loadedTimeRanges
            .reduce(0) { $0 + $1.timeRangeValue.duration.seconds }
        let bytes = (item.accessLog()?.events ?? [])
            .reduce(0) { $0 + max(0, $1.numberOfBytesTransferred) }
        return (seconds.isFinite ? seconds : 0) + Double(bytes)
    }

    /// Whether the player has found the connection slow for this clip. It says
    /// so for the adjustable version, a second or two in; an original has
    /// nothing to say it with, and one that can't bring even its first piece in
    /// ten seconds isn't one this connection could play.
    private static func isSlow(_ item: AVPlayerItem) -> Bool {
        guard let rate = item.accessLog()?.events.last(where: { $0.observedBitrate > 0 })?
            .observedBitrate
        else { return false }
        return rate < slowConnection
    }

    /// How far past the playhead the clip is loaded.
    private static func secondsBuffered(_ item: AVPlayerItem) -> Double {
        let now = item.currentTime()
        guard let range = item.loadedTimeRanges.map(\.timeRangeValue)
            .first(where: { $0.containsTime(now) })
        else { return 0 }
        return max(0, range.end.seconds - now.seconds)
    }

    /// The first frame arriving after a play: how long it took, which is the
    /// number "speedy" is measured by.
    private func noteStarted() {
        guard let since = waitingSince else { return }
        waitingSince = nil
        Diagnostics.shared.log(
            .playback,
            String(format: "Playing after %.2fs", Date().timeIntervalSince(since))
                + " at \(Self.mmss(position))"
        )
    }

    /// Each size a stream ladder settles on, as the player changes it, with what
    /// the link was managing. A single file gets one line, when it starts.
    private func noteVariant(_ item: AVPlayerItem) {
        guard let event = item.accessLog()?.events.last, event.indicatedBitrate > 0,
              event.indicatedBitrate != loggedVariantBitrate
        else { return }
        loggedVariantBitrate = event.indicatedBitrate
        var text = "Size of \(Self.mbps(event.indicatedBitrate))"
        if event.observedBitrate > 0 { text += ", link \(Self.mbps(event.observedBitrate))" }
        Diagnostics.shared.log(.quality, text)
    }

    /// How far ahead this clip may read.
    ///
    /// The clip on screen gets `playingForwardBuffer`; a neighbour is held to
    /// `preloadForwardBuffer` so warmed pages don't fight the clip being watched
    /// over one home link.
    ///
    /// This has to be re-applied on *every* resume, not just in `start`. `pause`
    /// caps the item, and a clip resumed without lifting the cap again streams
    /// the rest of the video on a two-second buffer — which is the repeated
    /// `buffer EMPTY` / `PLAYBACK STALLED` the diagnostics caught.
    private func bufferFreely(_ freely: Bool) {
        let target = freely ? Self.playingForwardBuffer : Self.preloadForwardBuffer
        player?.currentItem?.preferredForwardBufferDuration = target
        #if DEBUG
        // Says plainly which clip got which policy, so "the cap is still on" is
        // a thing we can read rather than infer from the buffer's shape.
        if Self.verboseDiagnostics {
            print("🎬 forwardBuffer → \(Int(target))s (\(freely ? "playing" : "preload"))")
        }
        #endif
    }

    /// Back to the first frame, for a clip being returned to. See `start`.
    private func rewind() {
        position = 0
        hasFinished = false
        if player != nil { seek(to: 0, exact: true) }
    }

    /// Leaves the buffer intact — this is a page scrolling out of view, not a
    /// video being closed.
    func pause() {
        wantsPlayback = false
        #if os(tvOS)
        isOnScreen = false
        #endif
        waitingSince = nil
        restartsOnReturn = true
        player?.pause()
        // Re-cap: a clip scrolled off (or advanced past) must stop reading
        // ahead, or it keeps pulling bytes in the background and starves the one
        // now on screen. The buffer it already holds stays, so returning to it
        // is still instant.
        bufferFreely(false)
        isPlaying = false
        // Capped at a couple of seconds now, so it has stopped reading.
        onLinkFree?()
    }

    /// Playback belongs in the "playback" category, otherwise a video plays
    /// silently whenever the ringer switch is off — which looks like broken
    /// audio, not a deliberate mute.
    ///
    /// Done on a queue of its own, never the main thread. Switching the session
    /// on blocks for as long as the audio system takes, which is tens of
    /// milliseconds, on every play and every resume — Xcode flagged it as a hang
    /// risk, and it was most of the time starting a clip used to cost the main
    /// thread. The asynchronous `activate(options:)` would do the same, but only
    /// from iOS 27, and Apple's own advice for every version is to switch the
    /// session on from a thread that can afford to wait. Serial, so a quick
    /// play-pause-play still lands in order. The clip starts at once and is
    /// heard the moment the session is up.
    ///
    /// On an Apple TV too, as Apple asks of anything that plays video there,
    /// but as plain playback and not as a movie's, which is how Photos has it.
    /// Its sound system began running out of memory the day clips were called
    /// movies (2026-12-29). See `TelevisionSound`.
    private func configureAudioSession() {
        #if os(tvOS)
        Self.lastHeard = self
        #endif
        #if os(iOS) || os(tvOS)
        Self.audioSessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            #if os(tvOS)
            try? session.setCategory(.playback, mode: .default)
            #else
            try? session.setCategory(.playback, mode: .moviePlayback)
            #endif
            try? session.setActive(true)
        }
        #endif
    }

    #if os(iOS) || os(tvOS)
    private static let audioSessionQueue = DispatchQueue(
        label: "com.michaelromero.FrameStation.audio-session", qos: .userInitiated
    )
    #endif

    #if os(tvOS)
    /// Run once, as the app opens. Says what its sound is, which takes it from
    /// nobody: that happens when a clip plays. And watches for the two things
    /// that happen to every clip at once.
    static func watchTelevision() {
        func when(_ name: Notification.Name, _ act: @escaping @MainActor () -> Void) {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { act() }
            }
        }
        when(AVAudioSession.mediaServicesWereLostNotification) {
            Diagnostics.shared.log(.playback, "The television's sound system went down")
        }
        // Everything made before this is dead, and the session has to be set up
        // again (Apple's QA1749).
        when(AVAudioSession.mediaServicesWereResetNotification) {
            Diagnostics.shared.log(.playback, "The television's sound system is back")
            TVPlayers.discard()
            sayWhatItIs()
            for clip in held.allObjects { clip.soundCameBack() }
        }
        // Left, the app gives back everything its clips hold. Only paused, they
        // kept a hundred and fifty megabytes of the television's memory behind
        // whatever was opened next.
        when(UIApplication.didEnterBackgroundNotification) {
            for clip in held.allObjects { clip.putDown() }
            TVPlayers.discard()
        }
        when(UIApplication.willEnterForegroundNotification) {
            for clip in held.allObjects { clip.takeUp() }
        }
        sayWhatItIs()
    }

    private static func sayWhatItIs() {
        audioSessionQueue.async {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        }
    }

    /// The television's sound system went down, and the clip with it. Nothing is
    /// wrong with either the clip or its link, so it isn't counted against them:
    /// after a few seconds, which is how long the system takes to come back, it
    /// carries on from where it was. False once that has been tried enough.
    private func soundWentDown() -> Bool {
        guard recovery == nil else { return true }
        TVPlayers.discard()
        needsFreshPlayer = true
        // One getting ready starts over when it is wanted. See `start`.
        guard isOnScreen else {
            putDown()
            return true
        }
        guard soundOutages < TelevisionSound.waits.count else { return false }
        let wait = TelevisionSound.waits[soundOutages]
        soundOutages += 1
        carryOn(because: "the television's sound system went down", after: wait)
        return true
    }

    /// The sound system is back. A clip that failed is on its way already. One
    /// that said nothing is as dead, unless it was opened since.
    private func soundCameBack() {
        guard player != nil, recovery == nil, lastError == nil,
              Date().timeIntervalSince(installedAt) > 2
        else { return }
        needsFreshPlayer = true
        guard isOnScreen else {
            putDown()
            return
        }
        carryOn(because: "the television's sound system restarted", after: 0.5)
    }

    private func carryOn(because reason: String, after wait: Double) {
        // Over is over: it doesn't start again by itself.
        if hasFinished { wantsPlayback = false }
        reconnect(because: reason, at: hasFinished ? 0 : position, after: wait)
    }

    /// Lets go of the player and everything it holds, and keeps the clip's place.
    private func putDown() {
        guard player != nil || recovery != nil else { return }
        letGo()
    }

    /// Back in the app with this clip on screen: opened again where it was, and
    /// paused, which is how the television leaves a video.
    private func takeUp() {
        guard isOnScreen, player == nil, !isPreparing, recovery == nil, lastError == nil, !isClosed
        else { return }
        wantsPlayback = false
        reconnect(because: "back in the app", at: hasFinished ? 0 : position)
    }

    /// Play and pause pressed on the remote go straight to the player. Heard
    /// here, a clip paused with it stays paused when it has to be opened again,
    /// and one played with it is watched for getting stuck.
    private func trackRemote(_ player: AVPlayer) {
        remoteObserver = Watch(AVPlayer.rateDidChangeNotification, of: player) { [weak self] note in
            // A clip that stopped for any other reason still wants to play.
            let isPressed = note.userInfo?[AVPlayer.rateDidChangeReasonKey]
                as? AVPlayer.RateDidChangeReason == .setRateCalled
            MainActor.assumeIsolated {
                guard let self, isPressed, self.isOnScreen, player === self.player,
                      self.lastError == nil, self.recovery == nil
                else { return }
                self.wantsPlayback = player.rate != 0
                self.isPlaying = self.wantsPlayback
            }
        }
    }

    private func untrackRemote() {
        remoteObserver = nil
    }

    /// The clip that last had the sound, until the sound is given back.
    private static var lastHeard: VideoPlaybackModel?

    /// Gives the sound back once the viewer has closed, so that music a clip
    /// stopped is told it can carry on.
    ///
    /// Not between clips, and after they are paused, as Apple asks. On the
    /// queue that switches the sound on, so a clip opened right after this has
    /// the last word, and not at all if one is already playing. Not tried again
    /// if it fails: by then there may be a clip to silence.
    static func giveBackSound() {
        guard let last = lastHeard, !last.wantsPlayback else { return }
        lastHeard = nil
        audioSessionQueue.async {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                let reason = error.localizedDescription
                Task { @MainActor in
                    Diagnostics.shared.log(.playback, "Couldn't give the sound back: \(reason)")
                }
            }
        }
    }
    #endif

    /// Duration and frame rate, loaded rather than read.
    ///
    /// `currentItem.duration` is `indefinite` until enough of a streamed file
    /// has arrived, so reading it synchronously at load gives zero for exactly
    /// the formats that take longest to open — and a zero duration is a scrubber
    /// that can't be dragged.
    private func describe(_ item: AVPlayerItem) async {
        if let seconds = try? await item.asset.load(.duration).seconds, seconds.isFinite {
            duration = max(0, seconds)
        }
        if let track = try? await item.asset.loadTracks(withMediaType: .video).first,
           let rate = try? await track.load(.nominalFrameRate) {
            nominalFrameRate = rate
        }
    }

    /// `describe`, for as long as is worth holding up play for. It waits on
    /// the clip itself, so one that never arrives held it for good, or until
    /// the player timed out eighteen seconds later, and a clip that hasn't
    /// been asked to play isn't watched for being stuck. Whatever it learns
    /// later still lands.
    private func describe(_ item: AVPlayerItem, waitingAtMost limit: Double) async {
        await Self.atMost(limit) { await self.describe(item) }
    }

    /// Waits for `work`, but no longer than `limit`. It goes on without being
    /// waited for.
    private static func atMost(
        _ limit: Double, _ work: @escaping @MainActor () async -> Void
    ) async {
        let (finished, signal) = AsyncStream<Void>.makeStream()
        Task {
            await work()
            signal.finish()
        }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(limit))
            signal.finish()
        }
        for await _ in finished {}
        deadline.cancel()
    }

    private func track(_ player: AVPlayer) {
        observer = PlayerClock(player) { [weak self] time in
            MainActor.assumeIsolated {
                // Ignored while a seek is in flight, as well as while a finger
                // owns the scrubber. `skip` moves `position` to where it is
                // going immediately, and this fires every 100ms with where the
                // player still *is* — so without the second guard it stomps that
                // value back a tenth of a second later. Tap +10 twice quickly
                // and the second tap computed from the stale position, landing
                // you 10s on instead of 20, with the bar lurching both ways.
                guard let self, !self.isScrubbing, !self.isSeeking else { return }
                self.position = time.seconds.isFinite ? time.seconds : 0
                // Some containers only surface a usable duration once playback
                // has actually started.
                if self.duration == 0,
                   let known = player.currentItem?.duration.seconds, known.isFinite {
                    self.duration = known
                }
                if self.position > 0 { self.hasFinished = false }
                if !self.isAhead, let item = player.currentItem {
                    self.noteIfAhead(item, at: time)
                }
                self.noteProgress()
            }
        }
        if let item = player.currentItem { trackItem(item, on: player) }
        #if os(tvOS)
        trackRemote(player)
        #endif
        // Hopped to the main actor rather than assumed on it: this is a log
        // line and a look a few seconds from now, and not worth a crash if
        // AVFoundation ever reports the change from another thread.
        startObserver = player.observe(\.timeControlStatus, options: [.new]) {
            [weak self] player, _ in
            switch player.timeControlStatus {
            case .playing: Task { @MainActor in self?.noteStarted() }
            case .waitingToPlayAtSpecifiedRate: Task { @MainActor in self?.watchWait() }
            default: break
            }
        }
    }

    /// Everything watched on the item itself, so a fresh link — a new item in
    /// the same player — is watched the same way. See `install`.
    private func trackItem(_ item: AVPlayerItem, on player: AVPlayer) {
        untrackItem()
        endObserver = Watch(.AVPlayerItemDidPlayToEndTime, of: item) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPlaying = false
                self?.hasFinished = true
                self?.onLinkFree?()
            }
        }

        // The signed URL resolving is not the same as the video playing. If the
        // NAS goes away mid-stream — or was already gone when AVPlayer went for
        // the bytes — the fetch above has long since succeeded, and without
        // these the viewer sits on a frozen frame with no spinner and nothing
        // to explain itself. AVPlayer streams outside our URLSession, so this
        // is the only place that failure is visible.
        statusObserver = item.observe(\.status, options: [.new]) {
            [weak self] item, _ in
            guard item.status == .failed else { return }
            MainActor.assumeIsolated {
                self?.itemFailed(item, item.error, while: Self.loading)
            }
        }

        // Recorded, not acted on: the player goes on by itself once it has
        // enough. Told to play the instant this went true, on a very thin
        // buffer, it turned one stall into a loop of them.
        recoveryObserver = item.observe(
            \.isPlaybackLikelyToKeepUp, options: [.new]
        ) { [weak self] item, _ in
            MainActor.assumeIsolated {
                guard let self, item.isPlaybackLikelyToKeepUp, self.isPlaying,
                      self.player?.timeControlStatus != .playing
                else { return }
                Diagnostics.shared.log(
                    .playback, "Buffer refilled at \(Self.mmss(self.position))"
                )
                // What the connection was managing, on every refill and not
                // only on a stall. A log from a slow restaurant connection had
                // two long waits and not one number to say why, because neither
                // was a stall.
                self.measure("refilled")
            }
        }

        // Logged for the report, not the console. A stutter on cellular is the
        // thing still to be fixed and it happens where Xcode cannot watch, so
        // each one is recorded with what the connection was managing at the
        // time — `measure` reads AVFoundation's own accounting.
        stalledObserver = Watch(.AVPlayerItemPlaybackStalled, of: item) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Diagnostics.shared.log(.stall, "Stalled at \(Self.mmss(self.position))")
                self.measure("at stall")
                if self.stalls.note(at: Date()), self.giveWay(because: "it keeps stopping") {
                    return
                }
                self.checkLinkWhileStalled(item)
            }
        }

        jumpObserver = Watch(AVPlayerItem.timeJumpedNotification, of: item) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteJump() }
        }

        accessLogObserver = Watch(.AVPlayerItemNewAccessLogEntry, of: item) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteVariant(item) }
        }

        #if DEBUG
        diagnose(player)
        #endif

        stallObserver = Watch(.AVPlayerItemFailedToPlayToEndTime, of: item) { [weak self] note in
            let failure = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? (any Error)
            MainActor.assumeIsolated {
                self?.itemFailed(item, failure, while: "playing")
            }
        }

    }

    /// The clip was sent to another moment, which it has to fetch: a wait now
    /// isn't the connection's doing. See `StallTally`.
    private func noteJump() { stalls.jumped(at: Date()) }

    /// Asks the NAS, while the clip is stalled, whether it still accepts the
    /// link — and fetches a fresh one the moment it doesn't.
    ///
    /// A link that has run out, or one the NAS no longer knows because it
    /// restarted for an update, is refused with a 404, and the player does not
    /// fail over that. It asks again with the same dead link, a dozen times a
    /// second, and stalls for good: no error, no end, a frozen frame with a
    /// play button. Nothing it reports says why — not its status, not its
    /// error log. Measured on the dev server restarted mid-clip.
    ///
    /// So a stall is asked about directly: one byte of the clip, by the same
    /// link. Refused means renew. Answered means the network is merely slow,
    /// and the player rides that out itself, unless it is an original that is
    /// too much for it, or nothing is arriving at all (`waitItOut`). No answer
    /// means the NAS is still
    /// on its way back, and it is asked again a few seconds later, for as long
    /// as the clip stays stalled.
    private func checkLinkWhileStalled(_ item: AVPlayerItem) {
        guard linkCheck == nil, recovery == nil, let url = linkURL else { return }
        linkCheck = Task { [weak self] in
            defer { self?.linkCheck = nil }
            for attempt in 0..<20 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(3)) }
                guard !Task.isCancelled, let self, item === self.player?.currentItem,
                      self.recovery == nil,
                      self.player?.timeControlStatus != .playing
                else { return }
                var request = URLRequest(url: url, timeoutInterval: 10)
                request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
                let status = (try? await URLSession.shared.data(for: request))
                    .flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
                guard !Task.isCancelled else { return }
                Diagnostics.shared.log(
                    .playback,
                    "Link check while stalled at \(Self.mmss(self.position)): "
                        + (status.map { "HTTP \($0)" } ?? "no answer")
                )
                switch status {
                case .some(400..<500):
                    self.linkRefused(status: status ?? 404)
                    return
                case .some(200..<300):
                    await self.waitItOut(item)
                    return
                default:
                    continue
                }
            }
            // A minute without an answer. Rather than a frozen frame with no
            // explanation, stop asking and say so — with Try Again, and the NAS
            // answering again starts it by itself. See `connectionReturned`.
            guard let self, !Task.isCancelled, item === self.player?.currentItem,
                  self.player?.timeControlStatus != .playing
            else { return }
            Diagnostics.shared.log(.playback, "No answer from the NAS for a minute; stopping")
            self.player?.pause()
            self.isPlaying = false
            self.lastError = URLError(.cannotConnectToHost)
            self.onLinkFree?()
        }
    }

    /// The NAS has just answered, and the clip is waiting all the same. Given a
    /// few seconds more, an original still waiting is too much for this
    /// connection, and the adjustable version takes over.
    ///
    /// Counted from the answer, not from the start of the wait: a NAS whose
    /// disks were asleep takes ten seconds to say anything, and that says
    /// nothing about the network.
    ///
    /// Anything else is watched for as long as it waits. While some of it keeps
    /// arriving it is only slow. Once nothing does, it is stuck, and this used
    /// to be where the app stopped looking: an Apple TV had a clip load its
    /// playlists and never ask for the video, with a spinner over it for good
    /// (2026-12-29).
    private func waitItOut(_ item: AVPlayerItem) async {
        var watch = StuckWatch()
        var waited = 0
        var jumpedAt = stalls.jumpedAt
        while true {
            let patience = Self.isSlow(item) ? Self.stuckWhenSlowAfter
                : hasStartedAfresh ? Self.stuckForGoodAfter : Self.stuckAfter
            let isStuck = watch.look(arrived: Self.arrived(item), patience: patience)
            // Not while a finger has the scrubber: the picture is theirs.
            if isStuck, !isScrubbing {
                stuck(item, because: "nothing arriving, with the NAS answering")
                return
            }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, item === player?.currentItem, recovery == nil, wantsPlayback,
                  lastError == nil, player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
            else { return }
            waited += 1
            // Skipped again meanwhile, it is a new wait.
            if stalls.jumpedAt != jumpedAt {
                jumpedAt = stalls.jumpedAt
                waited = 0
            }
            if waited >= Self.originalMayWait, !isSeeking,
               giveWay(because: "it's still waiting, with the NAS answering", afresh: true) {
                // With none of it here, this is its fresh start: another player
                // and another version. One that was only slow still has its own.
                if Self.arrived(item) == 0 { hasStartedAfresh = true }
                return
            }
        }
    }

    /// Nothing of the clip is arriving, though the NAS answers. Started afresh
    /// once, in a new player with a new link. Stuck again without playing in
    /// between, it says so, with Try Again, rather than leave a spinner that
    /// nothing will ever take away.
    private func stuck(_ item: AVPlayerItem, because reason: String) {
        Diagnostics.shared.log(
            .playback, "Stuck at \(Self.mmss(position)): \(reason); \(state(of: item))"
        )
        guard !hasStartedAfresh else {
            Diagnostics.shared.log(.playback, "Stuck again after a fresh start; stopping")
            player?.pause()
            isPlaying = false
            lastError = PlaybackStuck()
            onLinkFree?()
            return
        }
        hasStartedAfresh = true
        needsFreshPlayer = true
        if giveWay(because: reason) { return }
        // At home the original is there to go back to, as it is for an
        // adjustable version that won't open. See `itemFailed`. Not where the
        // smaller one was already slow to come.
        if source?.quality == .mobile, PlaybackSettings.videoQuality == .auto,
           NetworkLocality.shared.isLocal == true, !Self.isSlow(item) {
            source?.quality = .original
            keepsOriginal = true
        }
        reconnect(because: reason)
    }

    /// The NAS answering again, as the connection monitor sees it. A clip that
    /// gave up starts again from where it stopped; one still stalled has its
    /// link asked about at once, rather than at its next three-second check.
    func connectionReturned() {
        if lastError != nil {
            retry()
        } else if wantsPlayback, let item = player?.currentItem,
                  player?.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            linkCheck?.cancel()
            linkCheck = nil
            checkLinkWhileStalled(item)
        }
    }

    /// The NAS turned the link down: renew it, unless it has been turned down
    /// over and over without the clip playing in between — then it isn't the
    /// link, and the clip says so.
    private func linkRefused(status: Int) {
        failuresWithoutProgress += 1
        guard failuresWithoutProgress <= Self.maxFailuresWithoutProgress else {
            Diagnostics.shared.log(.playback, "Refused too often without playing; stopping")
            player?.pause()
            isPlaying = false
            lastError = PlaybackRefused(status: status)
            onLinkFree?()
            return
        }
        reconnect(because: "the NAS refused its link (\(status))")
    }

    private func untrackItem() {
        statusObserver?.invalidate()
        recoveryObserver?.invalidate()
        linkCheck?.cancel()
        endObserver = nil
        stallObserver = nil
        stalledObserver = nil
        accessLogObserver = nil
        jumpObserver = nil
        statusObserver = nil
        recoveryObserver = nil
        linkCheck = nil
    }

    /// Called every tick of the clock while there's a player.
    ///
    /// A clip that has played a few seconds on its current link is working
    /// again, and earns back its tries. And a link about to run out in the
    /// middle of a clip with more still to fetch is renewed a little early,
    /// rather than left to fail and stall first.
    private func noteProgress() {
        #if os(tvOS)
        if soundOutages > 0, position - positionAtInstall >= Self.soundIsBackAfter { soundOutages = 0 }
        #endif
        if failuresWithoutProgress > 0 || hasStartedAfresh,
           position - positionAtInstall >= Self.progressThatCounts {
            failuresWithoutProgress = 0
            hasStartedAfresh = false
        }
        guard isPlaying, !renewingLink, recovery == nil,
              let linkExpiresAt, linkExpiresAt.timeIntervalSinceNow < 15,
              duration - position > 15,
              let item = player?.currentItem, !bufferReachesEnd(item)
        else { return }
        renewingLink = true
        reconnect(because: "its link was running out mid-play")
    }

    /// Whether everything left of the clip is already on the phone, so a link
    /// running out can't matter.
    private func bufferReachesEnd(_ item: AVPlayerItem) -> Bool {
        let now = item.currentTime()
        guard duration > 0,
              let range = item.loadedTimeRanges.map(\.timeRangeValue)
                .first(where: { $0.containsTime(now) })
        else { return false }
        return range.end.seconds >= duration - 0.5
    }

    /// Releases the connection once the buffer is well past the playhead, or
    /// holds everything that is left of the clip.
    ///
    /// Measured on the range the playhead is in: after a skip there can be a
    /// buffered stretch further back that says nothing about what is coming.
    private func noteIfAhead(_ item: AVPlayerItem, at time: CMTime) {
        let now = time.seconds
        guard now.isFinite else { return }
        let ahead = item.loadedTimeRanges
            .map(\.timeRangeValue)
            .first { $0.containsTime(time) }
            .map { $0.end.seconds - now } ?? 0
        let remaining = duration > 0 ? duration - now : .infinity
        guard ahead >= Self.comfortablyAhead || ahead >= remaining - 0.5 else { return }
        isAhead = true
        onLinkFree?()
    }

    // MARK: - Diagnostics

    /// `m:ss`, because a log is read by a person.
    static func mmss(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// AVFoundation's own accounting for this item, written to the log.
    ///
    /// `observedBitrate` is the number that settles arguments: it is what the
    /// connection actually delivered. Set beside the stream's own bitrate it
    /// says whether the link could ever have kept ahead of playback, which is
    /// the difference between a bug and arithmetic. The rest separates the two
    /// failure modes — stalls mean the bytes did not arrive in time, dropped
    /// frames mean they did and the device could not draw them.
    func measure(_ reason: String) {
        guard let event = player?.currentItem?.accessLog()?.events.last else { return }
        var parts: [String] = []
        if event.observedBitrate > 0 {
            parts.append("observed \(Self.mbps(event.observedBitrate))")
        }
        if event.indicatedBitrate > 0 {
            parts.append("stream \(Self.mbps(event.indicatedBitrate))")
        }
        if event.numberOfStalls > 0 { parts.append("stalls \(event.numberOfStalls)") }
        if event.numberOfDroppedVideoFrames > 0 {
            parts.append("dropped \(event.numberOfDroppedVideoFrames)")
        }
        if event.startupTime > 0 {
            parts.append(String(format: "startup %.2fs", event.startupTime))
        }
        if event.numberOfBytesTransferred > 0 {
            parts.append(String(
                format: "%.1f MB", Double(event.numberOfBytesTransferred) / 1_048_576
            ))
        }
        guard !parts.isEmpty else { return }
        Diagnostics.shared.log(.measurement, "\(reason) — " + parts.joined(separator: ", "))
    }

    private static func mbps(_ bitsPerSecond: Double) -> String {
        String(format: "%.1f Mbps", bitsPerSecond / 1_000_000)
    }

    // MARK: - Transport

    func togglePlayPause() {
        // Beside "Can't Play This Video", play means Try Again: the clip behind
        // it has given up, and playing that one does nothing.
        guard lastError == nil else {
            Diagnostics.shared.log(.action, "Play at \(Self.mmss(position)), after giving up")
            retry()
            return
        }
        guard let player else { return }
        // A fresh link on its way, fetched quietly as the app came back:
        // play waits for it, with the spinner up. See `freshenLink`.
        guard recovery == nil else {
            if renewingQuietly {
                Diagnostics.shared.log(.action, "Play at \(Self.mmss(position)), link on its way")
                joinQuietRenewal()
            }
            return
        }
        if isPlaying {
            Diagnostics.shared.log(.action, "Pause at \(Self.mmss(position))")
            measure("paused")
            waitingSince = nil
            player.pause()
            isPlaying = false
            // Paused by hand: a reconnect while it sits there mustn't start it.
            wantsPlayback = false
        } else {
            Diagnostics.shared.log(.action, "Play at \(Self.mmss(position))")
            wantsPlayback = true
            // Back after a long pause, the link may have run out. Renewed
            // before playing rather than failing a moment after.
            // So may the network it was opened on.
            if linkNeedsRenewing || needsSmallerVersion {
                reconnect(
                    because: linkNeedsRenewing
                        ? "resumed after its link ran out" : "resumed on another network",
                    at: hasFinished ? 0 : position
                )
                return
            }
            // Pressing play on a finished clip starts it again rather than
            // sitting on the last frame doing nothing.
            if hasFinished { seek(to: 0, exact: true) }
            // Lift the cap `pause` left on the item. Without this, pausing once
            // meant the rest of the clip streamed on a two-second buffer.
            bufferFreely(true)
            if player.timeControlStatus != .playing { waitingSince = Date() }
            player.play()
            isPlaying = true
            hasFinished = false
        }
    }

    func toggleMute() {
        isMuted.toggle()
        player?.isMuted = isMuted
    }

    /// Jumps by `delta` seconds: a double tap on the picture, J, L or an arrow
    /// key on a Mac. The one people repeat over and over.
    func skip(by delta: Double) {
        let target = VideoTiming.skipTarget(from: position, by: delta, duration: duration)
        Diagnostics.shared.log(
            .action,
            "Skip \(delta > 0 ? "+" : "")\(Int(delta))s "
                + "(\(Self.mmss(position)) → \(Self.mmss(target)))"
        )
        // Glide the playhead across rather than teleporting it. The bar snapping
        // ten seconds sideways reads as a glitch; traveling there reads as a
        // jump you asked for, which is the difference between our scrubber and
        // Apple's. Short enough not to lag the finger, and it runs on top of
        // repeated taps — hold down L and the bar sweeps rather than
        // stuttering, because each press re-targets an animation already moving.
        withAnimation(.easeOut(duration: 0.22)) { position = target }
        hasFinished = false
        // Tolerant, not exact. Skips are "roughly here" jumps you repeat over
        // and over, and a frame-exact seek has to decode from the nearest
        // keyframe forward to the precise frame — the pause you feel after a
        // skip. Snapping to that keyframe lands within a moment of the target
        // and returns instantly, which is what a skip should feel like.
        seek(to: target, exact: false)
    }

    /// One frame, for finding the exact moment something happens.
    func step(frames: Int) {
        guard let item = player?.currentItem else { return }
        player?.pause()
        isPlaying = false
        item.step(byCount: frames)
        position = item.currentTime().seconds
    }

    func beginScrub() {
        isScrubbing = true
        resumeAfterScrub = isPlaying
        // Paused while dragging: letting it run means the picture is chasing
        // both the finger and the clock, and lands somewhere neither asked for.
        player?.pause()
        isPlaying = false
    }

    /// Called continuously while dragging.
    func scrub(to seconds: Double) {
        position = min(max(0, seconds), duration > 0 ? duration : seconds)
        seek(to: position, exact: false)
    }

    func endScrub() {
        isScrubbing = false
        seek(to: position, exact: true)
        if resumeAfterScrub {
            player?.play()
            isPlaying = true
        }
        resumeAfterScrub = false
    }

    /// Seeks, with at most one request in flight.
    ///
    /// `AVPlayer.seek` does not queue: firing one per drag update leaves a long
    /// tail of stale seeks to work through, and the picture arrives somewhere
    /// the finger left several seconds ago. Holding the newest target and
    /// chasing it when the current seek completes keeps the frame with the thumb.
    private func seek(to seconds: Double, exact: Bool) {
        guard let player else { return }
        noteJump()
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        pendingSeek = target
        guard !isSeeking else { return }
        dispatchSeek(exact: exact, on: player)
    }

    private func dispatchSeek(exact: Bool, on player: AVPlayer) {
        guard pendingSeek.isValid else {
            isSeeking = false
            return
        }
        let target = pendingSeek
        pendingSeek = .invalid
        isSeeking = true

        let tolerance = exact
            ? CMTime.zero
            : CMTime(
                seconds: VideoTiming.scrubTolerance(duration: duration),
                preferredTimescale: 600
              )

        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.pendingSeek.isValid {
                    self.dispatchSeek(exact: exact, on: player)
                } else {
                    self.isSeeking = false
                }
            }
        }
    }

    #if DEBUG
    /// Streaming diagnostics, console-only — every line is prefixed 🎬 so you
    /// can filter the Xcode log to it. Prints each stall, each buffer-empty /
    /// likely-to-keep-up flip, and the reason the player is waiting, with how
    /// many seconds are buffered ahead of the playhead. A stutter that logs
    /// "buffer EMPTY" and "WAITING — evaluatingBufferingRate/toMinimizeStalls"
    /// is the network under-running the buffer (contention or plain bandwidth);
    /// a stutter with a healthy bufferedAhead points somewhere else.
    /// Set true to get the full play/pause/buffer trace while working on
    /// playback. Off by default: those fire constantly even when everything is
    /// healthy, and a console that always chatters is a console nobody reads.
    /// The two alarms below stay on regardless — they are silent unless
    /// something is actually wrong.
    private static let verboseDiagnostics = false

    private func diagnose(_ player: AVPlayer) {
        guard let item = player.currentItem else { return }

        // Kept unconditionally. Smooth playback depends on reaching the NAS over
        // the local path, and that rests on a DNS record rather than on any code
        // here — so it can regress from outside the app entirely (the AAAA
        // record going away, a new router, an ISP dropping IPv6). These two say
        // so immediately instead of leaving it to be rediscovered.
        diagBufferEmpty = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { item, _ in
            if item.isPlaybackBufferEmpty { print("🎬 buffer EMPTY (stalling)") }
        }
        diagStalled = Watch(.AVPlayerItemPlaybackStalled, of: item) { _ in
            print("🎬 PLAYBACK STALLED — buffer ran dry mid-play")
        }

        guard Self.verboseDiagnostics else { return }

        diagKeepUp = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { item, _ in
            print("🎬 likelyToKeepUp=\(item.isPlaybackLikelyToKeepUp) bufferedAhead=\(String(format: "%.1f", Self.bufferedAhead(item)))s")
        }
        diagTimeControl = player.observe(\.timeControlStatus, options: [.new]) { player, _ in
            let status: String
            switch player.timeControlStatus {
            case .paused: status = "paused"
            case .waitingToPlayAtSpecifiedRate:
                status = "WAITING — \(player.reasonForWaitingToPlay?.rawValue ?? "unknown")"
            case .playing: status = "playing"
            @unknown default: status = "unknown"
            }
            print("🎬 \(status)")
        }
    }

    // `nonisolated`: the KVO callback above runs off the main actor, and this
    // only reads the item handed to it — no main-actor state — so it is safe to
    // call from there.
    private nonisolated static func bufferedAhead(_ item: AVPlayerItem) -> Double {
        let now = item.currentTime()
        // The range *containing* the playhead, not simply the last one. After a
        // seek the loaded ranges are disjoint, and the last can sit entirely
        // behind the playhead — which is why this reported negative seconds.
        guard let range = item.loadedTimeRanges
            .map(\.timeRangeValue)
            .first(where: { $0.containsTime(now) })
        else { return 0 }
        return (range.start + range.duration).seconds - now.seconds
    }
    #endif

    /// Lets go of the clip for good.
    func stop() {
        isClosed = true
        wantsPlayback = false
        #if os(tvOS)
        isOnScreen = false
        #endif
        letGo()
    }

    private func letGo() {
        recovery?.cancel()
        recovery = nil
        renewingQuietly = false
        releaseOutgoing()
        startWatch?.cancel()
        startWatch = nil
        isReconnecting = false
        observer = nil
        startObserver?.invalidate()
        startObserver = nil
        waitingSince = nil
        untrackItem()
        #if DEBUG
        diagBufferEmpty = nil
        diagKeepUp = nil
        diagTimeControl = nil
        diagStalled = nil
        #endif
        pendingSeek = .invalid
        isSeeking = false
        #if os(tvOS)
        untrackRemote()
        sound = nil
        if let player { TVPlayers.putBack(player, isSound: lastError == nil && !needsFreshPlayer) }
        #else
        // Emptied, not only paused. Its page may still have the player, and a
        // player with a clip in it keeps the clip's place in memory and asks
        // the NAS for more of it whenever the app comes back.
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        #endif
        player = nil
        isShownOnPage = false
        isPlaying = false
        onLinkFree?()
    }
}

struct VideoPlayerView: View {
    let assetID: UUID
    let client: FrameStationClient?
    /// Shown behind the player while the signed URL is fetched, so the frame
    /// doesn't flash black between tapping and playing. Platform image rather
    /// than `Image` because that's what the thumbnail cache already holds.
    let poster: PlatformImage?
    /// Whether playback controls are showing. On iOS this is the viewer's
    /// chrome flag: AVKit's own controls would swallow the tap that hides
    /// them, so the video draws bare and the controls below are ours.
    var showsControls: Bool = true
    /// A single tap anywhere that isn't a control. Handled in here rather than
    /// by the caller because the double-tap skip zones have to win the
    /// disambiguation, and two gestures can only be ordered within one view.
    var onSingleTap: () -> Void = {}
    /// Fired when the clip reaches its end on its own. Not called for a pause,
    /// a swipe away, or a failure — only for "that one is over".
    var onFinished: () -> Void = {}
    /// Whether this is the page being looked at. False for a neighbour the
    /// pager has built ahead — those prepare but stay silent.
    var isActive: Bool = true
    /// The page being looked at, not playing yet: the clip is still growing
    /// out of its tile in the grid. It prepares, and claims the connection,
    /// but starts once it has arrived.
    ///
    /// Photos starts a clip once it is open, and so does this. It began as a
    /// fix for a stutter: starting was ninety milliseconds of main-thread work,
    /// most of it switching the audio session on, and the flight out of the
    /// grid was then drawn by SwiftUI on that same thread — started mid-flight,
    /// the clip stopped it dead for five frames. Both have moved since: the
    /// flight is Core Animation's (see `ViewerStage`) and the audio session is
    /// switched on off the main thread (see `configureAudioSession`).
    var holdsPlayback: Bool = false
    /// Supplied by the viewer so it survives this page scrolling out of view
    /// and back, and so a video can be prepared before it is watched.
    let model: VideoPlaybackModel
    /// Nil on macOS and tvOS, which have no monitor wired up yet; the wording
    /// falls back to classifying the error on its own.
    @Environment(\.connectionMonitor) private var connection
    @Environment(\.scenePhase) private var scenePhase
    #if os(tvOS)
    @Environment(\.tvTransportActions) private var transportActions
    #endif
    #if os(iOS) || os(macOS)
    /// Whether the layer has put this clip's first frame on screen. The poster
    /// is over it until then. See `body`.
    @State private var showsFirstFrame = false
    #endif

    var body: some View {
        ZStack {
            #if os(tvOS)
            // Gone while there is an error to read: it would keep the remote, and
            // Try Again could never be reached.
            if model.lastError == nil {
                // tvOS gets AVKit's own player controller, the control surface
                // people already know: the remote's click, skip and
                // swipe-to-scrub work natively, and it takes the viewer's
                // actions as transport-bar menu items, which SwiftUI's
                // `VideoPlayer` can't. Filling the screen keeps it the focus.
                //
                // Here before the clip has a player, and through each change of
                // clip. With nothing on the page to hold it, the remote stayed
                // with the tab bar behind, and one Back left the app.
                TVPlayerView(player: model.player, poster: poster, actions: transportActions)
                    .ignoresSafeArea()
            }
            #else
            if model.player != nil {
                #if os(iOS)
                // A bare layer, so a tap anywhere reaches the viewer and
                // toggles chrome instead of being eaten by AVKit.
                // The playback bar (`VideoControls`) doesn't live here. The
                // pager builds each page's hosting controller once and keeps it,
                // so controls baked into a page froze on the clip they were built
                // for and vanished when auto-play moved on. The bar hangs off the
                // viewer (see AssetDetailView), reading the *current* clip so it
                // follows every advance. The player keeps the double-tap skip
                // zones, which are tied to this layer and are how the phone
                // jumps ten seconds now that the bar has no skip buttons.
                // (`showsControls` is vestigial — kept only so the page's call
                // sites stay unchanged.)
                // Not rotated here. The whole viewer turns as one — pager,
                // chrome and picture together — so that a page transition and a
                // swipe run along the axis the viewer actually sees. Rotating
                // just this layer left the pager sliding the portrait way
                // underneath a turned picture. See `AssetDetailView`.
                pictures.overlay { skipZones }
                #else
                // A bare layer, as on the phone, with the same transport over
                // it (see `AssetDetailView.macVideoControls`). It used to be
                // SwiftUI's `VideoPlayer` — AVKit's Mac bar, a different set of
                // controls from the phone's — and that view says nothing about
                // when it has a picture, so the poster went as soon as there was
                // a player and every clip opened on black.
                pictures
                #endif
            }
            #endif
            #if os(iOS) || os(macOS)
            // Over the layer until the layer has a frame of its own to show, and
            // then faded out. The poster used to go the moment there was a
            // player, which is before AVPlayer has decoded anything, so the
            // screen went black for as long as the first frame took: a third of
            // a second opening a clip from the grid, measured on the simulator,
            // and a frame or two swiping to one. That was the flicker at the
            // start of a video, and only the first time it played, because a
            // layer that has drawn keeps its picture. Faded rather than cut,
            // because the poster is a frame from a second or so in (see
            // `Derivatives.extractPoster` on the server) and playing starts at
            // the first. Never in the way of a tap: the skip zones are under it.
            if let poster, !showsFirstFrame {
                Image(platformImage: poster).resizable().scaledToFit()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            #endif
            // Reconnecting is loading, as far as anyone watching can tell: a
            // spinner while the clip gets a fresh link, never an error for a
            // connection that is being put back. See `VideoPlaybackModel.reconnect`.
            if model.isLoading || model.isReconnecting {
                // `controlSize` doesn't exist on tvOS, where the system sizes
                // controls for the 10-foot layout itself.
                #if os(tvOS)
                ProgressView()
                #else
                ProgressView().controlSize(.large)
                #endif
            }
            if let error = model.lastError {
                #if os(iOS) || os(macOS)
                // The clip's picture is still behind this, and on a bright one
                // the words couldn't be read.
                Color.black.opacity(0.65)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                #endif
                ContentUnavailableView {
                    Label(
                        "Can't Play This Video",
                        systemImage: connection?.state == .online || connection == nil
                            ? "exclamationmark.triangle" : "wifi.slash"
                    )
                } description: {
                    Text(ConnectionMonitor.mediaMessage(for: error, state: connection?.state))
                } actions: {
                    // The message says "try again". There was nothing to press:
                    // trying again meant leaving the photo and coming back.
                    Button("Try Again") { model.retry() }
                        #if os(tvOS)
                        // Previous and Next are in the player's own bar, which
                        // isn't up. Left and right instead, as on a photo.
                        .onMoveCommand { direction in
                            switch direction {
                            case .left: transportActions?.previous?()
                            case .right: transportActions?.next?()
                            default: break
                            }
                        }
                        #endif
                }
            }
        }
        // Per clip. A television keeps one player on screen and hands it the
        // next clip, and run only once, this left that one on its poster.
        .task(id: assetID) {
            // On screen: claim the connection before the first request, so the
            // pages either side — built by the pager at the same moment — wait
            // behind this clip rather than racing it. See `VideoPreloader`.
            if isActive { model.needsLink() }
            // Just moved to another network: a moment to learn where the NAS is
            // from here, which decides the version.
            if model.player == nil { await NetworkLocality.shared.settle(within: 1) }
            // Resolved here rather than inside the model: the connection
            // monitor is an environment value, and the model has no view to
            // read it from.
            await model.prepare(
                assetID: assetID, client: client, quality: PlaybackSettings.currentQuality
            )
            // The values this task began with. A hold that has lifted since
            // started the clip from the `onChange` below, and a clip asked to
            // play before it was prepared starts itself — see `prepare`.
            if isActive, !holdsPlayback { model.start() }
        }
        .onChange(of: isActive) { _, active in
            // Paused rather than stopped: the buffer is what makes coming back
            // — or arriving from the previous clip — instant.
            active ? model.start() : model.pause()
        }
        .onChange(of: holdsPlayback) { _, held in
            if !held, isActive { model.start() }
        }
        // The NAS answering again is the moment to try, not the next tap. The
        // message for an outage has always said "This will play once it's
        // back"; until this, it didn't.
        .onChange(of: connection?.state) { _, state in
            guard state == .online, isActive else { return }
            model.connectionReturned()
        }
        // Off the network the NAS is on, partway through an original. See
        // `VideoPlaybackModel.movedAway`.
        .onChange(of: NetworkLocality.shared.isLocal) { _, isLocal in
            guard isLocal == false, isActive else { return }
            model.movedAway()
        }
        .onDisappear {
            model.isShownOnPage = false
            model.pause()
        }
        // The model already tracks this for the replay button; the viewer
        // above needs the same edge to decide whether anything follows.
        .onChange(of: model.hasFinished) { _, finished in
            if finished { onFinished() }
        }
        // Back in the app, with this clip paused on screen: a link that ran
        // out meanwhile is replaced now, so play doesn't wait on a fresh one.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, isActive else { return }
            model.freshenLink()
        }
    }

    #if os(iOS) || os(macOS)
    /// The clip's layer, and while a fresh link goes in, the player it
    /// replaces under it, holding the frame it stopped on until the new one
    /// has the same moment to show. See `VideoPlaybackModel.outgoing`.
    ///
    /// Keyed by player, so the layer already showing the frame stays that
    /// layer as the new one arrives over it: a layer built again, even for
    /// the same player, starts out empty.
    private var pictures: some View {
        ZStack {
            ForEach(model.layeredPlayers, id: \.self) { shown in
                layer(for: shown)
                    .opacity(model.waitsToShow(shown) ? 0 : 1)
            }
        }
    }

    @ViewBuilder
    private func layer(for shown: AVPlayer) -> some View {
        #if os(iOS)
        PlayerLayerView(player: shown) { firstFrame(of: shown) }
        #else
        MacPlayerView(player: shown) { firstFrame(of: shown) }
        #endif
    }

    private func firstFrame(of shown: AVPlayer) {
        model.isShownOnPage = true
        model.layerHasPicture(shown)
        withAnimation(.easeOut(duration: 0.2)) { showsFirstFrame = true }
    }
    #endif

    #if os(iOS)
    /// Double-tap either half to jump ten seconds, the way every video app now
    /// works. This is the "watch that bit again" gesture: no aiming at a small
    /// button, and it repeats as fast as you can tap.
    ///
    /// The single tap is declared alongside so SwiftUI disambiguates them here
    /// rather than letting a chrome toggle fire on the way to a skip.
    private var skipZones: some View {
        HStack(spacing: 0) {
            skipZone(by: -VideoTiming.skipInterval)
            skipZone(by: VideoTiming.skipInterval)
        }
    }

    private func skipZone(by delta: Double) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                model.skip(by: delta)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            .onTapGesture(count: 1, perform: onSingleTap)
    }
    #endif
}

#if os(iOS)
/// `AVPlayerLayer` with nothing on top of it.
///
/// `VideoPlayer` is AVKit's whole player, controls included, and those
/// controls consume every touch in the frame — which is why tapping a video
/// scrubbed or paused instead of hiding the chrome the way tapping a photo
/// does.
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    /// Told when the layer has a frame on screen. Until then it is clear, and
    /// whatever is drawn with it — the poster — is all there is to see.
    var onFirstFrame: () -> Void = {}

    func makeUIView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .clear
        view.onFirstFrame = onFirstFrame
        return view
    }

    func updateUIView(_ view: PlayerHostView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.onFirstFrame = onFirstFrame
    }

    final class PlayerHostView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var onFirstFrame: () -> Void = {}
        private var readiness: NSKeyValueObservation?

        override init(frame: CGRect) {
            super.init(frame: frame)
            watchReadiness()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            watchReadiness()
        }

        /// `isReadyForDisplay` is the layer saying it has a frame to draw,
        /// which a player existing — or even being ready to play — is not. It
        /// can change off the main thread, so it is passed back to it.
        private func watchReadiness() {
            readiness = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) {
                [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async { self?.onFirstFrame() }
            }
        }
    }
}

#endif

#if os(iOS) || os(macOS)
/// One clip giving way to the next: a clean cut from the last frame of the one
/// that has just ended to the first frame of the next, already playing.
///
/// Auto-play used to cut. The pager jumped to the next clip's page, which
/// drew that clip's poster — a frame from a second or so in — until the
/// player had a frame of its own, and then faded the poster away: the last
/// frame of one clip, a still from the middle of the next, then the next from
/// its beginning. Three pictures and two jumps, and between a wide clip and a
/// tall one the box changed shape in a single frame as well.
///
/// Now nothing moves until there is something to show. The clip that ended
/// stays where it stopped. The next one is put up over it, out of sight,
/// and started; the frame its first picture is ready, it is simply there —
/// black behind it, so a tall clip covers what is left of a wide one — and
/// the viewer goes to its page underneath, where nobody can see the page put
/// itself together. Once the page has the picture too, this goes.
///
/// A cut, not a dissolve. Build 33 faded the next clip in over 0.45 seconds;
/// he wanted the plain thing — one clip ends, the next begins — with nothing
/// overlapping.
///
/// A clip that isn't ready in `patience` isn't waited for: the viewer goes
/// to its page as it always did, where it waits behind its poster.
@Observable
@MainActor
final class VideoHandoff {
    /// The clip coming in, from the moment the one before it ends until its
    /// own page has it on screen.
    private(set) var incoming: VideoPlaybackModel?
    /// The item it belongs to.
    private(set) var incomingID: UUID?
    /// Whether it has been asked to play, which is when its layer goes up.
    /// Not before: a clip being come back to still holds the frame it was
    /// left on, and would show that first.
    private(set) var isRolling = false
    /// Whether it is on screen, over the clip it follows.
    private(set) var isShown = false

    @ObservationIgnored private var land: (() -> Void)?
    @ObservationIgnored private var hasLanded = false
    @ObservationIgnored private var sequence: Task<Void, Never>?

    /// How long the last frame is held for the next clip's first.
    static let patience: Double = 1.0

    /// Starts `model` and brings it in over whatever is on screen.
    ///
    /// - Parameters:
    ///   - prepare: gets the clip its link, if it hasn't one. Returns at once
    ///     for a clip warmed ahead, which is the usual case.
    ///   - land: takes the viewer to the clip's own page. Called once, when
    ///     the clip covers the screen — or when it has been waited for long
    ///     enough.
    func begin(
        to id: UUID, model: VideoPlaybackModel,
        prepare: @escaping @MainActor () async -> Void,
        land: @escaping () -> Void
    ) {
        cancel()
        incoming = model
        incomingID = id
        self.land = land
        sequence = Task { [weak self] in
            await prepare()
            guard let self, !Task.isCancelled else { return }
            model.start()
            self.isRolling = true
            try? await Task.sleep(for: .seconds(Self.patience))
            guard !Task.isCancelled, !self.isShown else { return }
            Diagnostics.shared.log(
                .playback, "Next clip not ready in time: going to its page"
            )
            self.landNow()
            self.clear()
        }
    }

    /// The layer over the viewer has the incoming clip's first frame.
    func firstFrame() {
        guard incoming != nil, isRolling, !isShown else { return }
        sequence?.cancel()
        // In one frame, with nothing animating it: the viewer animates other
        // things by value, and a change made inside one of those
        // transactions would fade instead of cut.
        Self.withoutAnimation { isShown = true }
        landNow()
        sequence = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            // Until the page underneath has the picture as well. Taken away
            // sooner, this uncovered the page's poster for the moment before
            // its layer drew.
            let model = self.incoming
            let deadline = ContinuousClock.now + .milliseconds(800)
            while model?.isShownOnPage != true, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
            }
            // And until the page's poster has finished fading off it.
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled else { return }
            // The same picture is under it by now; taken away without a
            // transition, nothing on screen changes.
            Self.withoutAnimation { self.clear() }
        }
    }

    private static func withoutAnimation(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }

    /// The viewer went somewhere else: a swipe, a close, another clip asked
    /// for. A clip that never reached its page is stopped where it is.
    func cancel() {
        guard incoming != nil else { return }
        sequence?.cancel()
        if !hasLanded { incoming?.pause() }
        clear()
    }

    private func landNow() {
        guard !hasLanded else { return }
        hasLanded = true
        land?()
    }

    private func clear() {
        sequence = nil
        incoming = nil
        incomingID = nil
        isRolling = false
        isShown = false
        hasLanded = false
        land = nil
    }
}

/// The incoming clip of a `VideoHandoff`, over the viewer: invisible until it
/// has a frame, then there all at once.
///
/// Reads the handoff itself, so that showing it redraws this and not the
/// viewer it is drawn over.
struct VideoHandoffLayer: View {
    let handoff: VideoHandoff

    var body: some View {
        if let model = handoff.incoming {
            ZStack {
                // Behind the clip, so one of another shape leaves nothing of
                // the last showing round its edges.
                Color.black
                if handoff.isRolling, let player = model.player {
                    #if os(iOS)
                    PlayerLayerView(player: player) { handoff.firstFrame() }
                    #else
                    MacPlayerView(player: player) { handoff.firstFrame() }
                    #endif
                }
            }
            // Shown or not, never in between: a cut. Kept in the view tree
            // while hidden, so its layer can decode the first frame unseen.
            .opacity(handoff.isShown ? 1 : 0)
            .allowsHitTesting(false)
        }
    }
}

/// Playback controls: one capsule of dark glass above the action bar, as
/// Photos draws its own — play or pause, the track, mute. Holding the track
/// grows the capsule into a scrubber with the time over it, and the viewer's
/// other chrome steps aside until it is let go (`ChromeYieldsToScrubber`).
///
/// Nothing over the picture itself. A big play ring flanked by ten-second
/// skips sat in the middle of every clip and was distracting, and dragging
/// the track does the skips' job better. The jumps outlive the buttons: a
/// double tap on either half of the picture on the phone
/// (`VideoPlayerView.skipZones`), J and L on a Mac.
struct VideoControls: View {
    let model: VideoPlaybackModel

    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// A phone on its side: turned landscape in the viewer's own window, which
    /// is short top to bottom, or a pushed viewer turned by hand.
    private var isSideways: Bool {
        verticalSizeClass == .compact || MediaTilt.shared.isSideways
    }
    #endif

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VideoBar(model: model)
                // Laid out at its scrubbing height and centered in it, so it
                // grows about its own middle rather than up from the bottom.
                .frame(height: VideoBar.tallHeight)
                .padding(.horizontal, Self.margin)
                .frame(maxWidth: Self.maxWidth)
                // Measured to the resting capsule's bottom edge, so half the
                // growth comes back out.
                .padding(.bottom, bottomGap - (VideoBar.tallHeight - VideoBar.height) / 2)
        }
        .foregroundStyle(.white)
        // Dark whatever the app's appearance, as the rest of the viewer's chrome
        // is: glass in the light scheme turns pale, and these glyphs are white.
        .viewerChromeScheme()
    }

    #if os(iOS)
    /// 384 points of capsule on a 440-point phone, as Photos has it.
    private static let margin: CGFloat = 28
    /// An iPad's capsule stops at 600 rather than running across a 13-inch
    /// screen.
    private static let maxWidth: CGFloat = 600 + 2 * margin
    /// Held clear of the viewer's action bar, which floats at the very
    /// bottom. Sideways there is far less height to spend — the rotated
    /// layer is only as tall as the screen is wide — so the portrait figure
    /// pushed the bar almost into the middle of the picture.
    private var bottomGap: CGFloat { isSideways ? 56 : 104 }
    #else
    private static let margin: CGFloat = 16
    private static let maxWidth: CGFloat = 720
    /// A window has no action bar along the bottom — its verbs are in the
    /// toolbar — so the capsule sits where Photos puts its own.
    private var bottomGap: CGFloat { 24 }
    #endif
}

#if os(iOS)
/// The viewer's other chrome, out of the way while the track is held, so the
/// bar and the picture are all there is — as in Photos — and back on release.
///
/// Faded, never taken out: the chrome is an overlay, and hiding the
/// navigation bar or changing insets for it would move the picture. A
/// modifier of its own so a scrub starting and ending redraws this and
/// nothing else.
struct ChromeYieldsToScrubber: ViewModifier {
    let model: VideoPlaybackModel?

    func body(content: Content) -> some View {
        let scrubbing = model?.isScrubbing ?? false
        content
            .opacity(scrubbing ? 0 : 1)
            .allowsHitTesting(!scrubbing)
            .animation(.easeInOut(duration: 0.2), value: scrubbing)
    }
}
#endif

/// The bar itself. At rest: play or pause, the track, mute. Scrubbing: a
/// taller capsule, the buttons gone, a thicker track with the time to the
/// hundredth over its start and the clip's length over its end.
///
/// The track is not a `Slider`. A slider reports its value on release, which
/// meant dragging it was blind — you guessed where the funny bit was, let go,
/// and looked. This seeks continuously as the finger moves, so the picture
/// follows the drag and you can actually find the moment you're after.
private struct VideoBar: View {
    let model: VideoPlaybackModel

    static let height: CGFloat = 48
    static let tallHeight: CGFloat = 70

    /// A button at either end, glyph and target.
    private static let buttonWidth: CGFloat = 44
    /// From the capsule's end to the track at rest: past a button.
    private static let restingInset: CGFloat = 4 + buttonWidth + 6
    #if os(iOS)
    /// From the capsule's end to the track while scrubbing: the whole width,
    /// less what the capsule's rounded ends take.
    private static let scrubbingInset: CGFloat = 20
    #else
    /// No wider on a Mac. A pointer scrubs absolutely — the playhead goes
    /// where it is — so the track mustn't move out from under it.
    private static let scrubbingInset: CGFloat = restingInset
    #endif

    /// The drag under way, if this bar started one.
    @State private var grab: Grab?
    /// True while the gesture lives. SwiftUI resets it when the gesture ends
    /// *or is cancelled* — a call coming in, the bar going away — and
    /// `onEnded` hears only about the first. A scrub left open would leave
    /// the clip paused and the chrome hidden.
    @GestureState private var isPressing = false

    private struct Grab {
        /// The clip being scrubbed: the one the drag began on, whatever the
        /// bar shows by the time it ends.
        let model: VideoPlaybackModel
        /// What a relative drag measures from: a time, and how far the finger
        /// had traveled when the playhead was there.
        var anchorTime: Double
        var anchorTravel: CGFloat = 0
        /// Whether the pointer has moved since it went down. See `isExpanded`.
        var hasMoved = false
    }

    private var isExpanded: Bool {
        #if os(macOS)
        // A click jumps without the capsule growing and shrinking under the
        // pointer; the times come up once it drags.
        model.isScrubbing && grab?.hasMoved == true
        #else
        model.isScrubbing
        #endif
    }

    var body: some View {
        let expanded = isExpanded
        ZStack {
            trackTarget

            VStack(spacing: 8) {
                if expanded {
                    times.transition(.opacity)
                }
                track(height: expanded ? 15 : 7)
            }
            .padding(.horizontal, expanded ? Self.scrubbingInset : Self.restingInset)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            HStack(spacing: 0) {
                playButton
                Spacer(minLength: 0)
                muteButton
            }
            .padding(.horizontal, 4)
            .opacity(expanded ? 0 : 1)
            .allowsHitTesting(!expanded)
        }
        .frame(height: expanded ? Self.tallHeight : Self.height)
        // Dark glass under the controls, so they read over a white frame as
        // well as a black one.
        //
        // The row used to sit straight on the picture, Synology's way, with a
        // shadow standing in for a background — and over a light video the
        // shadow lost: a white track on white, with nothing to say where the
        // clip had got to. Tinted — see `Color.viewerGlassTint`.
        .glassCapsule(tint: .viewerGlassTint, interactive: false)
        .animation(.spring(duration: 0.28, bounce: 0.15), value: expanded)
        .onChange(of: isPressing) { _, pressing in
            if !pressing { finish() }
        }
        .onDisappear { finish() }
    }

    // MARK: Track

    /// Flat, with no knob: white for what has played, over white at a third
    /// for what hasn't.
    private func track(height: CGFloat) -> some View {
        Capsule()
            .fill(.white.opacity(0.35))
            .overlay {
                TrackFill(
                    fraction: VideoTiming.fraction(
                        forTime: model.position, duration: model.duration
                    )
                )
                .fill(.white)
            }
            // Round at the track's own ends, flat where the playhead is.
            .clipShape(Capsule())
            .frame(height: height)
    }

    private var times: some View {
        HStack {
            Text(VideoTiming.preciseTimecode(model.position, duration: model.duration))
            Spacer(minLength: 8)
            Text(VideoTiming.lengthTimecode(model.duration))
        }
        .font(.system(size: 17, weight: .semibold).monospacedDigit())
        .lineLimit(1)
    }

    /// What the track answers to: the whole capsule, end to end and top to
    /// bottom, under the buttons, which take their own taps while they show.
    /// Seven points of track is nothing to aim at.
    private var trackTarget: some View {
        GeometryReader { proxy in
            Color.clear
                .contentShape(Rectangle())
                .gesture(scrub(width: proxy.size.width))
        }
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(Self.spoken(model.position)) of \(Self.spoken(model.duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: model.skip(by: VideoTiming.skipInterval)
            case .decrement: model.skip(by: -VideoTiming.skipInterval)
            @unknown default: break
            }
        }
    }

    private func scrub(width: CGFloat) -> some Gesture {
        // From the moment of touching, so the bar grows under the finger
        // rather than after it has started to move.
        DragGesture(minimumDistance: 0)
            .updating($isPressing) { _, pressing, _ in pressing = true }
            .onChanged { value in
                guard grab != nil else {
                    begin()
                    #if os(macOS)
                    follow(value, width: width)
                    #endif
                    return
                }
                follow(value, width: width)
            }
            .onEnded { _ in finish() }
    }

    private func begin() {
        grab = Grab(model: model, anchorTime: model.position)
        model.beginScrub()
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    private func follow(_ value: DragGesture.Value, width: CGFloat) {
        guard var grab else { return }
        let duration = grab.model.duration
        guard duration > 0 else { return }
        #if os(macOS)
        // Absolute: the playhead goes where the pointer is, on the click and
        // on every move after it. A pointer is precise enough to mean it.
        if !grab.hasMoved, abs(value.translation.width) > 2 || abs(value.translation.height) > 2 {
            grab.hasMoved = true
            self.grab = grab
        }
        let length = max(width - 2 * Self.restingInset, 1)
        grab.model.scrub(to: VideoTiming.time(
            forFraction: (value.location.x - Self.restingInset) / length, duration: duration
        ))
        #else
        // Relative: the playhead moves as far along the track as the finger
        // does, from wherever it was. Touching down doesn't move it — a thumb
        // landing on the bar isn't saying "go here", and it covers the very
        // spot it would be saying it about.
        let length = max(width - 2 * Self.scrubbingInset, 1)
        let travel = value.translation.width - grab.anchorTravel
        let target = grab.anchorTime + Double(travel / length) * duration
        // Held at either end, and measured from there, so coming back moves
        // the playhead at once rather than after making up the overshoot.
        if target < 0 || target > duration {
            grab.anchorTime = min(max(target, 0), duration)
            grab.anchorTravel = value.translation.width
            self.grab = grab
        }
        grab.model.scrub(to: min(max(target, 0), duration))
        #endif
    }

    private func finish() {
        guard let grab else { return }
        self.grab = nil
        grab.model.endScrub()
    }

    // MARK: Buttons

    private var playButton: some View {
        Button {
            model.togglePlayPause()
        } label: {
            Image(systemName: playSymbol)
                .font(.system(size: 22, weight: .semibold))
                .frame(width: Self.buttonWidth, height: Self.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(playLabel)
        #if os(macOS)
        .help("\(playLabel) (Space or K)")
        #endif
    }

    private var playSymbol: String {
        if model.hasFinished { return "arrow.clockwise" }
        return model.isPlaying ? "pause.fill" : "play.fill"
    }

    private var playLabel: String { model.isPlaying ? "Pause" : "Play" }

    private var muteButton: some View {
        let label = model.isMuted ? "Unmute" : "Mute"
        return Button {
            model.toggleMute()
        } label: {
            Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 19, weight: .semibold))
                .frame(width: Self.buttonWidth, height: Self.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        #if os(macOS)
        .help("\(label) (M)")
        #endif
    }

    /// "1 minute, 5 seconds", for VoiceOver, which reads "01:05" as digits.
    private static func spoken(_ seconds: Double) -> String {
        let whole = seconds.isFinite ? Int(max(seconds, 0)) : 0
        return Duration.seconds(whole).formatted(.units(width: .wide))
    }
}

/// What has played, as a plain rectangle from the track's start. The track's
/// capsule clips it, so it is round where the track begins and flat where
/// the playhead is. Animatable, so a skip glides it rather than jumping it.
private struct TrackFill: Shape {
    var fraction: Double

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: rect.minX, y: rect.minY, width: rect.width * fraction, height: rect.height
        ))
    }
}
#endif

#if os(iOS)
/// Turns a viewer by hand when the phone is held sideways, where nothing else
/// will.
///
/// Over a grid the viewer is in a window of its own that the system turns —
/// see `ViewerWindow` — and this does nothing. A viewer pushed inside the
/// app's own window is in one locked portrait, so filling the screen with a
/// landscape video is something we have to do ourselves: swap the box's width
/// and height, spin it, then drop it back into the portrait bounds centered,
/// so it pivots on the middle of the screen and lands on the glass rather than
/// being cropped to the portrait box it was drawn into.
private struct VideoTilt: ViewModifier {
    let isOn: Bool
    // Shared rather than passed in: the pager keeps each page's controller, so
    // a value handed to a page would freeze at what it was when the page was
    // built. See `MediaTilt`.
    private var tilt: MediaTilt { .shared }

    func body(content: Content) -> some View {
        if isOn {
            GeometryReader { geo in
                let sideways = tilt.isSideways
                content
                    .frame(
                        width: sideways ? geo.size.height : geo.size.width,
                        height: sideways ? geo.size.width : geo.size.height
                    )
                    .rotationEffect(.degrees(tilt.angle))
                    .frame(width: geo.size.width, height: geo.size.height)
                    .animation(.easeInOut(duration: 0.28), value: tilt.angle)
            }
        } else {
            content
        }
    }
}

extension View {
    /// Turns with the phone, by hand. For the player layer and for the chrome
    /// drawn over it — controls that stayed upright while the clip turned read
    /// as broken, so the two travel together.
    func videoTilt(_ isOn: Bool) -> some View { modifier(VideoTilt(isOn: isOn)) }
}
#endif

#if os(macOS)
/// `AVPlayerLayer` with nothing on top of it — the Mac's `PlayerLayerView`.
///
/// Bare, as on the phone, so the controls over it are this app's own and
/// the same on both: AVKit's Mac bar is a different set of buttons in a
/// different place. The poster is drawn over this until the layer says it
/// has a frame, so a clip opens on its own picture rather than on black.
struct MacPlayerView: NSViewRepresentable {
    let player: AVPlayer
    var onFirstFrame: () -> Void = {}

    func makeNSView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.playerLayer.player = player
        view.onFirstFrame = onFirstFrame
        return view
    }

    func updateNSView(_ view: PlayerHostView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.onFirstFrame = onFirstFrame
    }

    final class PlayerHostView: NSView {
        let playerLayer = AVPlayerLayer()
        var onFirstFrame: () -> Void = {}
        private var readiness: NSKeyValueObservation?

        override init(frame: NSRect) {
            super.init(frame: frame)
            setUp()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setUp()
        }

        override func makeBackingLayer() -> CALayer { playerLayer }

        private func setUp() {
            wantsLayer = true
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = NSColor.clear.cgColor
            // `isReadyForDisplay` can change off the main thread, so it is
            // passed back to it.
            readiness = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) {
                [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async { self?.onFirstFrame() }
            }
        }
    }
}

/// A Mac's playback keys, while a clip is on screen: Space or K plays and
/// pauses, J and L jump ten seconds, ← and → five, comma and period step a
/// frame, M mutes.
///
/// A key monitor rather than hidden buttons with shortcuts, because of the
/// arrows. SwiftUI hands a focused text field the space bar, letters and
/// punctuation before an unmodified shortcut sees them, but not the arrow
/// keys: tried with a field focused, a plain ← shortcut fired and the caret
/// never moved — so editing a caption in the Info inspector would have
/// scrubbed the clip. Watching the window's keys ourselves, every key passes
/// through untouched while text is being edited, and whenever ⌘, ⌃, ⌥ or ⇧
/// is held (⌘← and ⌘→ go between videos).
struct VideoKeys: NSViewRepresentable {
    let model: VideoPlaybackModel
    /// After every key this handles, so the bar shows what it did.
    let onKey: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.update(self)
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.update(self)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator {
        weak var view: NSView?
        private var keys: VideoKeys?
        private var monitor: Any?

        func update(_ keys: VideoKeys) { self.keys = keys }

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
                return handled ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let keys, let view, let window = view.window, event.window === window,
                  !view.isHiddenOrHasHiddenAncestor,
                  // Someone typing: a field's editor, or a text view, has it.
                  !(window.firstResponder is NSText),
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            else { return false }
            let model = keys.model
            switch event.specialKey {
            case .leftArrow?:
                model.skip(by: -VideoTiming.arrowSkipInterval)
            case .rightArrow?:
                model.skip(by: VideoTiming.arrowSkipInterval)
            default:
                switch event.charactersIgnoringModifiers?.lowercased() {
                // Held down, these would flicker on and off; once is meant.
                case " ", "k":
                    if !event.isARepeat { model.togglePlayPause() }
                case "m":
                    if !event.isARepeat { model.toggleMute() }
                case "j": model.skip(by: -VideoTiming.skipInterval)
                case "l": model.skip(by: VideoTiming.skipInterval)
                case ",": model.step(frames: -1)
                case ".": model.step(frames: 1)
                default: return false
                }
            }
            keys.onKey()
            return true
        }
    }
}
#endif
