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

    /// Skipping as fast as the remote can, for as long as anyone likes.
    func testStopsFromSkippingNeverCount() {
        var tally = StallTally()
        for press in 0..<40 {
            tally.jumped(at: after(Double(press) * 0.15))
            XCTAssertFalse(tally.note(at: after(Double(press) * 0.15 + 0.05)))
        }
    }

    /// One that goes on stopping once it has settled is struggling after all.
    func testAJumpDoesNotExcuseWhatComesLater() {
        var tally = StallTally()
        tally.jumped(at: start)
        XCTAssertFalse(tally.note(at: after(1)))
        XCTAssertFalse(tally.note(at: after(8)))
        XCTAssertTrue(tally.note(at: after(15)))
    }

    /// What a weak connection looks like: it stops, goes on two seconds later,
    /// which the player calls a jump, and stops again soon after.
    func testGoingOnAfterAStopExcusesNothing() {
        var tally = StallTally()
        XCTAssertFalse(tally.note(at: start))
        tally.jumped(at: after(2))
        XCTAssertTrue(tally.note(at: after(4)))
    }

    func testStartingOverForgetsWhatCameBefore() {
        var tally = StallTally()
        _ = tally.note(at: start)
        tally.reset()
        XCTAssertFalse(tally.note(at: after(1)))
    }
}
