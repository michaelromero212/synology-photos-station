import FrameStationKit
import Testing

struct BackupStatusTests {
    private func status(
        enabled: Bool = true, paused: Bool = false, running: Bool = false,
        pending: Int = 1, network: Bool = true, power: Bool = true, reachable: Bool = true
    ) -> BackupStatus {
        BackupStatus(
            enabled: enabled, paused: paused, running: running, pending: pending,
            networkAllowed: network, powerAllowed: power, serverReachable: reachable
        )
    }

    @Test func explicitChoicesTakePriority() {
        #expect(status(enabled: false, paused: true, running: true, pending: 0) == .off)
        #expect(status(paused: true, running: true, network: false) == .paused)
        #expect(status(paused: true, pending: 0) == .paused)
        #expect(status(running: true, pending: 0, power: false, reachable: false) == .complete)
    }

    @Test func showWhatBlocksTheQueueEvenWhileLanesWindDown() {
        for running in [false, true] {
            #expect(status(running: running, network: false, power: false) == .waitingForWiFi)
            #expect(status(running: running, power: false, reachable: false) == .waitingForCharger)
            #expect(status(running: running, reachable: false) == .unreachable)
        }
        #expect(status(running: true) == .backingUp)
        #expect(status() == .waiting)
    }
}
