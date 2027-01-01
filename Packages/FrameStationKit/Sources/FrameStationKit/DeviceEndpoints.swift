import FrameStationAPI
import Foundation

// MARK: - Signed-in devices
//
// Where this account is signed in, and ending any of it. A sign-in the NAS has
// ended is refused from the next request on, which that device hears through
// `observeRefusedSignIn`.
//
// A NAS from before `ServerCapability.signedInDevices` answers 404 to each.

extension FrameStationClient {
    /// This device first, then the most recently used.
    public func signedInDevices() async throws -> [SignedInDeviceDTO] {
        let response: SignedInDevicesResponse = try await get("v1/devices")
        return response.devices
    }

    /// Signs out another of this account's devices.
    public func signOutDevice(_ deviceID: UUID) async throws {
        try await sendEmpty(.delete, "v1/devices/\(deviceID)")
    }

    /// Signs out every one of them but this.
    public func signOutOtherDevices() async throws {
        try await sendEmpty(.delete, "v1/devices/others")
    }

    /// Ends this device's own sign-in, so its token is no good to anybody who
    /// has a copy of it. Every request after this is refused.
    public func signOutThisDevice() async throws {
        try await sendEmpty(.delete, "v1/devices/current")
    }
}
