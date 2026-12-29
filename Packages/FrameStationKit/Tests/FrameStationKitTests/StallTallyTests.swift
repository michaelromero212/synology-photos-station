import FrameStationKit
import XCTest

/// When a clip that keeps stopping gives up on the version it is playing.
final class StallTallyTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func after(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    func testOneStopIsAHiccup() {
        var tally = StallTally()
        XCTAssertFalse(tally.note(at: start))
    }

    func testASecondStopSoonAfterIsAPattern() {
        var tally = StallTally()
        _ = tally.note(at: start)
        XCTAssertTrue(tally.note(at: after(20)))
    }

    /// A long clip on a good connection may stop twice in half an hour, and
    /// that is no reason to take the original away.
    func testStopsFarApartNeverAddUp() {
        var tally = StallTally()
        for minute in 0..<30 {
            XCTAssertFalse(tally.note(at: after(Double(minute) * 120)))
        }
    }

    func testTheWindowEndsAtAMinute() {
        var inside = StallTally()
        _ = inside.note(at: start)
        XCTAssertTrue(inside.note(at: after(StallTally.window)))

        var outside = StallTally()
        _ = outside.note(at: start)
        XCTAssertFalse(outside.note(at: after(StallTally.window + 1)))
    }

    func testStartingOverForgetsWhatCameBefore() {
        var tally = StallTally()
        _ = tally.note(at: start)
        tally.reset()
        XCTAssertFalse(tally.note(at: after(1)))
    }
}
