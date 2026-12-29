import FrameStationKit
import XCTest

/// When a clip that is waiting is taken to have stopped loading.
final class StuckWatchTests: XCTestCase {
    func testNothingArrivingIsStuckOnceItsPatienceRunsOut() {
        var watch = StuckWatch()
        // The first look only says where it stands.
        XCTAssertFalse(watch.look(arrived: 0, patience: 3))
        XCTAssertFalse(watch.look(arrived: 0, patience: 3))
        XCTAssertFalse(watch.look(arrived: 0, patience: 3))
        XCTAssertTrue(watch.look(arrived: 0, patience: 3))
    }

    /// A weak connection that brings a little every few seconds is slow, and
    /// waited for however long it takes.
    func testALittleNowAndThenIsNeverStuck() {
        var watch = StuckWatch()
        for look in 0..<300 {
            XCTAssertFalse(watch.look(arrived: Double(look / 3), patience: 3))
        }
    }

    func testStoppingPartwayIsStuckToo() {
        var watch = StuckWatch()
        for amount in 0..<10 { XCTAssertFalse(watch.look(arrived: Double(amount), patience: 3)) }
        XCTAssertFalse(watch.look(arrived: 9, patience: 3))
        XCTAssertFalse(watch.look(arrived: 9, patience: 3))
        XCTAssertTrue(watch.look(arrived: 9, patience: 3))
    }

    /// A skip throws away what was loaded for the old spot, so less than
    /// before is still something happening.
    func testLessThanBeforeCountsAsAChange() {
        var watch = StuckWatch()
        XCTAssertFalse(watch.look(arrived: 12, patience: 2))
        XCTAssertFalse(watch.look(arrived: 12, patience: 2))
        XCTAssertFalse(watch.look(arrived: 0, patience: 2))
        XCTAssertFalse(watch.look(arrived: 0, patience: 2))
        XCTAssertTrue(watch.look(arrived: 0, patience: 2))
    }

    func testItStaysStuckUntilSomethingArrives() {
        var watch = StuckWatch()
        _ = watch.look(arrived: 5, patience: 1)
        XCTAssertTrue(watch.look(arrived: 5, patience: 1))
        XCTAssertTrue(watch.look(arrived: 5, patience: 1))
        XCTAssertFalse(watch.look(arrived: 6, patience: 1))
    }

    /// Nothing whole has come yet, and the player has just said the connection
    /// is slow: it is given longer from there, counting what it already waited.
    func testAConnectionFoundToBeSlowIsGivenLonger() {
        var watch = StuckWatch()
        for _ in 0..<3 { XCTAssertFalse(watch.look(arrived: 0, patience: 4)) }
        for _ in 0..<6 { XCTAssertFalse(watch.look(arrived: 0, patience: 9)) }
        XCTAssertTrue(watch.look(arrived: 0, patience: 9))
    }
}
