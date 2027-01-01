import FrameStationAPI

/// Whether everything in a person's library has been looked at, for the line at
/// the top of the Curated Albums settings.
///
/// Two readers work through a library: the NAS, and the person's own iPhone and
/// iPad. "Up to date" is a promise about both, so it's only said when neither
/// has anything left. Where that can't be known, nothing is said.
public enum CurationProgress: Equatable, Sendable {
    case analyzing
    case upToDate

    /// What this device is doing about its own share.
    public enum Device: Equatable, Sendable {
        /// Reading photos, screenshots or the writing on a cake right now.
        case reading
        /// Looked, and found nothing left to read.
        case finished
        /// Held back, or not started yet.
        case idle
        /// Too old to analyze photos at all.
        case unsupported
    }

    /// Nil when there's nothing to analyze, when the NAS is too old to say how
    /// much it has left, and when only this device could tell and it hasn't
    /// looked yet.
    public init?(_ status: CurationStatus, device: Device) {
        let shared = status.nas?.sharedWaiting ?? 0
        guard status.total > 0 || shared > 0 else { return nil }

        if let nas = status.nas {
            let screenshots = (nas.screenshotsTotal ?? 0) - (nas.screenshotsRead ?? 0)
            if nas.analyzed < nas.total || screenshots > 0 || shared > 0 {
                self = .analyzing
                return
            }
        }
        if device == .reading {
            self = .analyzing
            return
        }
        if status.analyzed < status.total {
            // Nothing this device can do about it, so no promise that it will.
            guard device != .unsupported else { return nil }
            self = .analyzing
            return
        }
        // A NAS from before it counted these.
        if let nas = status.nas, nas.sharedWaiting == nil { return nil }
        // Screenshots the NAS doesn't read are this device's to read, and only
        // it knows whether any are left.
        if status.nas?.screenshotsTotal == nil, device != .finished { return nil }
        self = .upToDate
    }
}
