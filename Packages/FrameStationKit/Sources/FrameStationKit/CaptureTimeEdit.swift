import FrameStationAPI
import Foundation

/// Works out what re-timing a selection actually means.
///
/// Synology's dialog asks for a "File Type" and then explains, in a paragraph,
/// that it will retain relative time intervals. The two things a person wants
/// are simpler than that wording: either these photos all happened at one
/// moment, or the camera's clock was wrong by a fixed amount and everything
/// should slide together. This is those two, named.
///
/// Pure arithmetic, and deliberately client-side. The server takes a list of
/// timestamps, so the sheet can show precisely what it is about to apply — and
/// neither side has to reimplement the other's idea of "shift".
///
/// Every time here is the photo's own clock, carried as UTC, because that's
/// what `TimelineItem.capturedAt` is: a photo taken at 3:00 PM in New York is
/// 15:00Z. The sheet shows and edits it in UTC so it reads 3:00 PM, and
/// `request` says how to send it. Until 12-01 the plan went out as moments,
/// so the picker opened four or five hours early and Apply moved the photo by
/// that much even when nothing was changed.
public enum CaptureTimeEdit {
    public enum Mode: String, CaseIterable, Sendable {
        /// Everything slides by the same amount, keeping the gaps between shots.
        /// The right answer for a camera set to the wrong time zone.
        case shift
        /// Everything lands on one timestamp. The right answer for a batch of
        /// scans that share a date and have no meaningful order.
        case setAll
    }

    /// The photo whose time the picker starts on, and the one a shift is
    /// measured from: the earliest in the selection.
    ///
    /// Earliest rather than "whichever was tapped first" so the same selection
    /// always produces the same edit, however it was assembled.
    public static func anchor(in items: [TimelineItem]) -> TimelineItem? {
        items.min { $0.capturedAt < $1.capturedAt }
    }

    /// - Parameter target: the time the anchor should end up at.
    public static func plan(
        items: [TimelineItem], mode: Mode, target: Date
    ) -> [EditCaptureTimeRequest.Item] {
        guard let anchor = anchor(in: items) else { return [] }

        switch mode {
        case .setAll:
            return items.map {
                EditCaptureTimeRequest.Item(assetID: $0.assetID, capturedAt: target)
            }
        case .shift:
            let delta = target.timeIntervalSince(anchor.capturedAt)
            return items.map {
                EditCaptureTimeRequest.Item(
                    assetID: $0.assetID,
                    capturedAt: $0.capturedAt.addingTimeInterval(delta)
                )
            }
        }
    }

    /// A plan, ready to send. To a NAS with `ServerCapability.wallClockDates`
    /// the clock goes as it is, and the NAS applies each photo's own UTC
    /// offset, so a photo from another time zone comes out right too. An
    /// older NAS takes a moment, so the clock is read in `zone`, this device's:
    /// right for every photo taken in the zone the device is in.
    public static func request(
        _ plan: [EditCaptureTimeRequest.Item], wallClock: Bool, zone: TimeZone = .current
    ) -> [EditCaptureTimeRequest.Item] {
        plan.map {
            wallClock
                ? EditCaptureTimeRequest.Item(assetID: $0.assetID, capturedAt: $0.capturedAt, isWallClock: true)
                : EditCaptureTimeRequest.Item(assetID: $0.assetID, capturedAt: moment(fromClock: $0.capturedAt, in: zone))
        }
    }

    /// The moment a clock reading carried as UTC means in `zone`: 15:00Z read
    /// in New York in October is 19:00Z.
    public static func moment(fromClock clock: Date, in zone: TimeZone) -> Date {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        var there = Calendar(identifier: .gregorian)
        there.timeZone = zone
        let parts = utc.dateComponents(
            [.year, .month, .day, .hour, .minute, .second, .nanosecond], from: clock
        )
        return there.date(from: parts) ?? clock
    }
}
