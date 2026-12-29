import FrameStationKit
import Testing

/// What happens to a file someone added when sending it fails. See `AddRetry`.
struct AddRetryTests {
    @Test func anOutageCostsNothingHoweverLongItLasts() {
        var retry = AddRetry()
        for _ in 0..<500 {
            #expect(retry.failed(.unreachable, serverAnswers: false, sent: 0) == .waitForServer)
        }
        #expect(retry.failures == 0)
    }

    @Test func aFileThatFailsWhileTheServerIsGoneIsntBlamed() {
        var retry = AddRetry(failures: AddRetry.failureLimit - 1)
        #expect(retry.failed(.itemFailed, serverAnswers: false, sent: 0) == .waitForServer)
        #expect(retry.failures == AddRetry.failureLimit - 1)
    }

    @Test func aBadFileIsGivenUpAfterThreeTries() {
        var retry = AddRetry()
        #expect(retry.failed(.itemFailed, serverAnswers: true, sent: 0) == .again(after: 2))
        #expect(retry.failed(.itemFailed, serverAnswers: true, sent: 0) == .again(after: 4))
        #expect(retry.failed(.itemFailed, serverAnswers: true, sent: 0) == .giveUp)
    }

    @Test func whatAnEarlierLaunchCountedStillCounts() {
        var retry = AddRetry(failures: 2)
        #expect(retry.failed(.itemFailed, serverAnswers: true, sent: 0) == .giveUp)
    }

    @Test func aVideoThatKeepsGettingFurtherIsNeverGivenUp() {
        var retry = AddRetry()
        for step in 1...200 {
            let next = retry.failed(.unreachable, serverAnswers: true, sent: Int64(step) * 16_000_000)
            #expect(next == .again(after: 2))
        }
        #expect(retry.failures == 0)
    }

    @Test func oneThatGetsNoFurtherIs() {
        var retry = AddRetry()
        var next: [AddRetry.Next] = []
        for _ in 0..<AddRetry.stuckLimit {
            next.append(retry.failed(.unreachable, serverAnswers: true, sent: 1_000))
        }
        #expect(next == [.again(after: 2), .again(after: 4), .again(after: 8), .again(after: 16), .giveUp])
    }

    @Test func anOutageInBetweenDoesntCountAsGettingNoFurther() {
        var retry = AddRetry()
        for _ in 0..<(AddRetry.stuckLimit - 1) {
            _ = retry.failed(.unreachable, serverAnswers: true, sent: 1_000)
            #expect(retry.failed(.unreachable, serverAnswers: false, sent: 1_000) == .waitForServer)
        }
        #expect(retry.failed(.unreachable, serverAnswers: true, sent: 2_000) == .again(after: 2))
    }

    @Test func aRefusedSignInStopsEverything() {
        var retry = AddRetry()
        #expect(retry.failed(.authentication, serverAnswers: true, sent: 0) == .signIn)
        #expect(retry.failures == 0)
    }

    @Test func theServerIsAskedAfterLessOftenAsTimeGoesOn() {
        #expect((0..<6).map(AddRetry.pauseBetweenChecks) == [2, 5, 10, 20, 30, 30])
    }
}
