import Foundation

/// One device signed in to the caller's own account: a row of Signed-In
/// Devices. See `ServerCapability.signedInDevices`.
public struct SignedInDeviceDTO: Codable, Sendable, Identifiable, Hashable {
    public let id: UUID
    /// As the device gave it when it signed in. iOS answers "iPhone" for every
    /// iPhone, so the dates are what tell two of them apart.
    public let name: String
    public let platform: Platform
    public let signedInAt: Date
    /// When it last asked the NAS for anything, to within a few minutes. Nil
    /// for one that never has since signing in.
    public let lastSeenAt: Date?
    /// The one asking.
    public let isCurrent: Bool

    public init(
        id: UUID, name: String, platform: Platform,
        signedInAt: Date, lastSeenAt: Date?, isCurrent: Bool
    ) {
        self.id = id
        self.name = name
        self.platform = platform
        self.signedInAt = signedInAt
        self.lastSeenAt = lastSeenAt
        self.isCurrent = isCurrent
    }
}

/// `GET /v1/devices`: this one first, then the most recently used.
public struct SignedInDevicesResponse: Codable, Sendable, Hashable {
    public let devices: [SignedInDeviceDTO]

    public init(devices: [SignedInDeviceDTO]) {
        self.devices = devices
    }
}
