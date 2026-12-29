import Foundation

/// Which of a clip's sound tracks a television plays, and how to tell that the
/// television's own sound system is what went wrong.
///
/// Every app on an Apple TV plays its sound through one process of the
/// system's, which tvOS ends if it takes more than a few dozen megabytes. Every
/// player the app has fails with it, and so does any new one until it is back,
/// about three seconds later. An iPhone's Spatial Audio track is the likeliest
/// thing to take it there. (2026-12-29)
public enum TelevisionSound {
    /// `apac`, the format of an iPhone's Spatial Audio track.
    public static let spatialAudio: UInt32 = 0x6170_6163

    public static func isSpatial(_ formats: [UInt32]) -> Bool {
        formats.contains(spatialAudio)
    }

    /// The one to play, given the formats in each of a clip's sound tracks: the
    /// first beside a Spatial Audio one that isn't. An iPhone always records an
    /// ordinary stereo track as well. Nil where there is nothing to decide, and
    /// the player's own choice stands: no Spatial Audio, or nothing but.
    public static func ordinary(among tracks: [[UInt32]]) -> Int? {
        guard tracks.contains(where: isSpatial) else { return nil }
        return tracks.firstIndex { !$0.isEmpty && !isSpatial($0) }
    }

    /// Seconds to wait before each try at opening a clip again once the sound
    /// system has gone down. Asked for sooner, the new player fails as well.
    public static let waits: [Double] = [3, 3, 4]

    /// Whether a player's error is the sound system going down.
    ///
    /// The player has two ways of saying so. One is plain: -11819, the media
    /// services were reset. The other is -11800, which only means "unknown",
    /// over a code of the sound system's own. One with a cause in the network
    /// or in the stream itself is what that says it is.
    public static func wentDown(_ error: (any Error)?) -> Bool {
        var chain: [NSError] = []
        var next = error as NSError?
        while let error = next, chain.count < 5 {
            chain.append(error)
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        if chain.contains(where: { $0.domain == playerErrors && $0.code == -11819 }) { return true }
        guard let first = chain.first, first.domain == playerErrors, first.code == -11800
        else { return false }
        return !chain.contains {
            $0.domain == NSURLErrorDomain || $0.domain == "CoreMediaErrorDomain"
        }
    }

    private static let playerErrors = "AVFoundationErrorDomain"
}
