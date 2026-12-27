/// The state to show while the queue, transfer tasks and device conditions change.
public enum BackupStatus: Equatable, Sendable {
    case off, paused, complete, backingUp, waitingForWiFi, waitingForCharger, unreachable, waiting

    public init(
        enabled: Bool, paused: Bool, running: Bool, pending: Int,
        networkAllowed: Bool, powerAllowed: Bool, serverReachable: Bool
    ) {
        if !enabled { self = .off }
        else if paused { self = .paused }
        else if pending == 0 { self = .complete }
        else if !networkAllowed { self = .waitingForWiFi }
        else if !powerAllowed { self = .waitingForCharger }
        else if !serverReachable { self = .unreachable }
        else if running { self = .backingUp }
        else { self = .waiting }
    }
}
