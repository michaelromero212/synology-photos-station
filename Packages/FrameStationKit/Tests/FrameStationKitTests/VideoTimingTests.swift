import FrameStationKit
import XCTest

/// Transport arithmetic. Every case here is one that shows up on real footage
/// rather than one invented to pad a suite — an unknown duration while a stream
/// opens, a skip near either end, a clip long enough to grow an hours field.
final class VideoTimingTests: XCTestCase {

    // MARK: - Skipping

    func testSkipBackNearTheStartLandsAtZeroRatherThanRefusing() {
        // "Watch that bit again" four seconds in means "start again". A button
        // that declines to move reads as broken.
        XCTAssertEqual(
            VideoTiming.skipTarget(from: 4, by: -10, duration: 60), 0, accuracy: 0.001
        )
    }

    func testSkipForwardStopsShortOfTheVeryEnd() {
        let target = VideoTiming.skipTarget(from: 55, by: 10, duration: 60)
        XCTAssertLessThan(target, 60, "seeking to exactly the duration parks on a dead frame")
        XCTAssertGreaterThan(target, 59)
    }

    func testOrdinarySkipsAreExact() {
        XCTAssertEqual(
            VideoTiming.skipTarget(from: 30, by: -10, duration: 120), 20, accuracy: 0.001
        )
        XCTAssertEqual(
            VideoTiming.skipTarget(from: 30, by: 10, duration: 120), 40, accuracy: 0.001
        )
    }

    /// Repeatedly jumping back is the thing the controls exist for, so it has to
    /// stay stable rather than drift or stick.
    func testRepeatedSkipBackWalksToTheStartAndStays() {
        var position = 42.0
        for _ in 0..<10 {
            position = VideoTiming.skipTarget(
                from: position, by: -VideoTiming.skipInterval, duration: 60
            )
        }
        XCTAssertEqual(position, 0, accuracy: 0.001)
    }

    /// A stream whose duration hasn't arrived yet must still skip forward —
    /// only the start can be enforced.
    func testUnknownDurationStillAllowsSkipping() {
        XCTAssertEqual(
            VideoTiming.skipTarget(from: 5, by: 10, duration: 0), 15, accuracy: 0.001
        )
        XCTAssertEqual(
            VideoTiming.skipTarget(from: 5, by: -10, duration: 0), 0, accuracy: 0.001
        )
    }

    func testGarbageTimesDoNotEscape() {
        XCTAssertEqual(VideoTiming.skipTarget(from: .nan, by: 10, duration: 60), 0)
        XCTAssertEqual(VideoTiming.skipTarget(from: 10, by: .infinity, duration: 60), 0)
    }

    // MARK: - Scrub tolerance

    /// The whole point: never zero, or the decoder walks from the previous
    /// keyframe and the picture can't keep up with a thumb.
    func testScrubToleranceIsNeverZero() {
        for duration in [0.0, 0.5, 12, 90, 3600, 20000] {
            XCTAssertGreaterThan(VideoTiming.scrubTolerance(duration: duration), 0)
        }
    }

    func testShortClipsGetFinerToleranceThanLongOnes() {
        XCTAssertLessThan(
            VideoTiming.scrubTolerance(duration: 10),
            VideoTiming.scrubTolerance(duration: 3600)
        )
    }

    func testToleranceStaysWithinUsableBounds() {
        XCTAssertLessThanOrEqual(VideoTiming.scrubTolerance(duration: 100_000), 1.0)
        XCTAssertGreaterThanOrEqual(VideoTiming.scrubTolerance(duration: 0.1), 0.05)
    }

    // MARK: - Timecodes while scrubbing

    /// The pair Photos shows over the track: where you are, to the hundredth,
    /// and how long the clip is.
    func testPreciseTimecodeShowsHundredthsWithTwoDigitMinutes() {
        XCTAssertEqual(VideoTiming.preciseTimecode(0, duration: 233), "00:00.00")
        XCTAssertEqual(VideoTiming.preciseTimecode(10.39, duration: 233), "00:10.39")
        XCTAssertEqual(VideoTiming.preciseTimecode(233.07, duration: 233.5), "03:53.07")
        XCTAssertEqual(VideoTiming.preciseTimecode(599.5, duration: 900), "09:59.50")
    }

    /// 10.39 is 1038.9999… hundredths in binary; truncating it would read
    /// "00:10.38" for a playhead sitting at 10.39.
    func testPreciseTimecodeDoesNotLoseAHundredthToFloatingPoint() {
        XCTAssertEqual(VideoTiming.preciseTimecode(0.29, duration: 60), "00:00.29")
        XCTAssertEqual(VideoTiming.preciseTimecode(1.13, duration: 60), "00:01.13")
    }

    func testLengthTimecodeShowsWholeSecondsWithTwoDigitMinutes() {
        XCTAssertEqual(VideoTiming.lengthTimecode(7), "00:07")
        XCTAssertEqual(VideoTiming.lengthTimecode(233), "03:53")
        // Counted down: a clip of 3:53.9 doesn't reach 3:54.
        XCTAssertEqual(VideoTiming.lengthTimecode(233.9), "03:53")
    }

    /// The hours field keys off the clip length, not the position, so the
    /// label doesn't change width as the playhead moves.
    func testHoursFieldIsDecidedByTheClipNotThePosition() {
        XCTAssertEqual(VideoTiming.preciseTimecode(5.25, duration: 4000), "0:00:05.25")
        XCTAssertEqual(VideoTiming.preciseTimecode(3729.5, duration: 4000), "1:02:09.50")
        XCTAssertEqual(VideoTiming.preciseTimecode(5.25, duration: 100), "00:05.25")
        XCTAssertEqual(VideoTiming.lengthTimecode(3729), "1:02:09")
        XCTAssertEqual(VideoTiming.lengthTimecode(3599), "59:59")
    }

    /// A duration that hasn't arrived yet, or a position from a player in a
    /// bad state, still reads as a time rather than as "nan".
    func testTimecodesSurviveGarbage() {
        XCTAssertEqual(VideoTiming.preciseTimecode(.nan, duration: 60), "00:00.00")
        XCTAssertEqual(VideoTiming.preciseTimecode(-30, duration: 60), "00:00.00")
        XCTAssertEqual(VideoTiming.preciseTimecode(.infinity, duration: .nan), "00:00.00")
        XCTAssertEqual(VideoTiming.preciseTimecode(12, duration: 0), "00:12.00")
        XCTAssertEqual(VideoTiming.lengthTimecode(0), "00:00")
        XCTAssertEqual(VideoTiming.lengthTimecode(.nan), "00:00")
        XCTAssertEqual(VideoTiming.lengthTimecode(-5), "00:00")
    }

    // MARK: - Frame rate

    /// "Various frame rates" includes containers that report nonsense; a zero
    /// here would divide the player out of existence.
    func testFrameDurationHandlesEveryRate() {
        XCTAssertEqual(VideoTiming.frameDuration(nominalFrameRate: 30), 1.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(VideoTiming.frameDuration(nominalFrameRate: 59.94), 1.0 / 59.94, accuracy: 1e-9)
        XCTAssertEqual(VideoTiming.frameDuration(nominalFrameRate: 0), 1.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(VideoTiming.frameDuration(nominalFrameRate: -1), 1.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(VideoTiming.frameDuration(nominalFrameRate: .nan), 1.0 / 30, accuracy: 1e-9)
    }

    // MARK: - Scrubber mapping

    func testFractionAndTimeRoundTrip() {
        let duration = 137.0
        for fraction in [0.0, 0.25, 0.5, 0.999, 1.0] {
            let time = VideoTiming.time(forFraction: fraction, duration: duration)
            XCTAssertEqual(
                VideoTiming.fraction(forTime: time, duration: duration), fraction, accuracy: 1e-9
            )
        }
    }

    func testMappingClampsAndSurvivesUnknownDuration() {
        XCTAssertEqual(VideoTiming.time(forFraction: 2, duration: 60), 60, accuracy: 0.001)
        XCTAssertEqual(VideoTiming.time(forFraction: -1, duration: 60), 0, accuracy: 0.001)
        // Divide-by-zero territory: an unknown duration must give 0, not NaN.
        XCTAssertEqual(VideoTiming.fraction(forTime: 10, duration: 0), 0)
        XCTAssertEqual(VideoTiming.time(forFraction: 0.5, duration: 0), 0)
    }
}
