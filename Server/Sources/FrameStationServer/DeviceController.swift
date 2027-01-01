import FrameStationAPI
import Foundation
import SQLKit
import Vapor

extension SignedInDevicesResponse: @retroactive Content {}

/// Where an account is signed in, and ending it.
///
/// A device's token is good until something here ends it: DSM is asked only at
/// sign-in. So the app signs out here, and not only by forgetting its own copy.
///
/// Everyone sees and ends their own devices, and nobody else's.
struct DeviceController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let protected = routes
            .grouped(DeviceTokenAuthenticator())
            .grouped(AuthenticatedDevice.guardMiddleware())

        protected.get("devices", use: list)
        protected.delete("devices", "current", use: signOutThis)
        protected.delete("devices", "others", use: signOutOthers)
        protected.delete("devices", ":deviceID", use: signOut)
    }

    /// What a signed-out device's row holds in place of its token's hash.
    ///
    /// The row stays: uploads and observations point at it, and it is the
    /// record of where they came from. No token hashes to this, which is 64
    /// hex digits and never a word, so the sign-in is over for good, on a
    /// server from before this route too.
    private static let signedOut = "signed-out:"

    private struct Row: Decodable {
        let id: UUID
        let name: String
        let platform: String
        let signedInAt: Date
        let lastSeenAt: Date?
    }

    @Sendable
    private func list(req: Request) async throws -> SignedInDevicesResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let rows = try await req.sql.raw("""
            SELECT id, name, platform, created_at AS "signedInAt", last_seen_at AS "lastSeenAt"
            FROM devices
            WHERE user_id = \(bind: device.userID)
              AND token_hash NOT LIKE \(bind: Self.signedOut + "%")
            ORDER BY (id = \(bind: device.deviceID)) DESC,
                     COALESCE(last_seen_at, created_at) DESC, id
            """).all(decoding: Row.self)

        return SignedInDevicesResponse(devices: rows.map {
            SignedInDeviceDTO(
                id: $0.id, name: $0.name, platform: Platform(rawValue: $0.platform) ?? .ios,
                signedInAt: $0.signedInAt, lastSeenAt: $0.lastSeenAt,
                isCurrent: $0.id == device.deviceID
            )
        })
    }

    @Sendable
    private func signOutThis(req: Request) async throws -> HTTPStatus {
        let device = try req.auth.require(AuthenticatedDevice.self)
        _ = try await end("id = \(bind: device.deviceID)", of: device, req)
        return .noContent
    }

    @Sendable
    private func signOutOthers(req: Request) async throws -> HTTPStatus {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let ended = try await end("id <> \(bind: device.deviceID)", of: device, req)
        req.logger.notice("\(device.displayName) signed out \(ended) other device(s)")
        return .noContent
    }

    @Sendable
    private func signOut(req: Request) async throws -> HTTPStatus {
        let device = try req.auth.require(AuthenticatedDevice.self)
        let deviceID = try req.parameters.require("deviceID", as: UUID.self)
        // The same answer for somebody else's device as for none at all.
        guard try await end("id = \(bind: deviceID)", of: device, req) > 0 else {
            throw Abort(.notFound, reason: "That device is already signed out.")
        }
        return .noContent
    }

    /// Ends the sign-in of the caller's own devices that match, and returns how
    /// many it ended. With the token goes the reason to wake the device: no
    /// notifications, and no backup to be nudged about.
    private func end(
        _ which: SQLQueryString, of device: AuthenticatedDevice, _ req: Request
    ) async throws -> Int {
        struct Ended: Decodable { let id: UUID }
        return try await req.sql.raw("""
            UPDATE devices
            SET token_hash = \(bind: Self.signedOut) || id::text,
                apns_token = NULL, apns_env = NULL, backup_pending = 0
            WHERE user_id = \(bind: device.userID)
              AND token_hash NOT LIKE \(bind: Self.signedOut + "%")
              AND \(which)
            RETURNING id
            """).all(decoding: Ended.self).count
    }
}
