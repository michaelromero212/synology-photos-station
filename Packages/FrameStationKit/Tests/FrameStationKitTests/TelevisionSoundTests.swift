import FrameStationKit
import XCTest

/// The sound track an Apple TV plays, and telling its sound system going down
/// from a clip that won't play.
final class TelevisionSoundTests: XCTestCase {
    private let spatial: UInt32 = 0x6170_6163  // apac
    private let stereo: UInt32 = 0x6161_6320  // aac

    func testStereoIsPlayedWhicheverComesFirst() {
        XCTAssertEqual(TelevisionSound.ordinary(among: [[spatial], [stereo]]), 1)
        XCTAssertEqual(TelevisionSound.ordinary(among: [[stereo], [spatial]]), 0)
    }

    /// A film with two languages keeps the one the television would choose.
    func testWithoutSpatialAudioTheChoiceIsThePlayers() {
        XCTAssertNil(TelevisionSound.ordinary(among: []))
        XCTAssertNil(TelevisionSound.ordinary(among: [[stereo]]))
        XCTAssertNil(TelevisionSound.ordinary(among: [[stereo], [stereo]]))
    }

    /// Better the only sound there is than none.
    func testSpatialAudioAloneIsLeftAlone() {
        XCTAssertNil(TelevisionSound.ordinary(among: [[spatial]]))
        XCTAssertNil(TelevisionSound.ordinary(among: [[spatial], []]))
    }

    private func error(_ domain: String, _ code: Int, over cause: NSError? = nil) -> NSError {
        NSError(domain: domain, code: code, userInfo: cause.map { [NSUnderlyingErrorKey: $0] } ?? [:])
    }

    func testTheSoundSystemGoingDown() {
        let cause = error(NSOSStatusErrorDomain, -19221)
        XCTAssertTrue(TelevisionSound.wentDown(error("AVFoundationErrorDomain", -11800, over: cause)))
        XCTAssertTrue(TelevisionSound.wentDown(error("AVFoundationErrorDomain", -11800)))
        XCTAssertTrue(TelevisionSound.wentDown(error("AVFoundationErrorDomain", -11819)))
    }

    /// A lost connection and a bad file keep the handling they have.
    func testOtherFailuresAreNot() {
        XCTAssertFalse(TelevisionSound.wentDown(nil))
        XCTAssertFalse(TelevisionSound.wentDown(URLError(.networkConnectionLost)))
        let lost = error(NSURLErrorDomain, NSURLErrorTimedOut)
        XCTAssertFalse(TelevisionSound.wentDown(error("AVFoundationErrorDomain", -11800, over: lost)))
        let stream = error("CoreMediaErrorDomain", -12889)
        XCTAssertFalse(TelevisionSound.wentDown(error("AVFoundationErrorDomain", -11800, over: stream)))
        XCTAssertFalse(TelevisionSound.wentDown(error("AVFoundationErrorDomain", -11829)))
    }
}
