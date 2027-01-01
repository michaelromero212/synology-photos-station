import Foundation
import FrameStationAPI
import SQLKit
import Vapor

// Wire types are defined in FrameStationAPI, which knows nothing about Vapor.
// Content conformance is added here, server-side only.
extension HealthResponse: @retroactive Content {}
extension RedeemInviteRequest: @retroactive Content {}
extension RedeemInviteResponse: @retroactive Content {}
extension MeResponse: @retroactive Content {}
extension RegisterPushTokenRequest: @retroactive Content {}
extension ReportBackupStateRequest: @retroactive Content {}

// MARK: - Health

struct HealthController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        routes.get("health", use: health)
    }

    private struct CountRow: Decodable { let count: Int }

    @Sendable
    func health(req: Request) async throws -> HealthResponse {
        var database = "up"
        var migrations = 0
        do {
            let row = try await req.sql
                .raw("SELECT count(*)::int AS count FROM schema_migrations")
                .first(decoding: CountRow.self)
            migrations = row?.count ?? 0
        } catch {
            req.logger.error("health check database probe failed: \(error)")
            database = "down"
        }

        return HealthResponse(
            status: database == "up" ? "ok" : "degraded",
            version: Build.version,
            database: database,
            migrationsApplied: migrations,
            revision: Build.revision,
            capabilities: [
                BackgroundUploadRequest.capability,
                SubmitSocialReadingsRequest.capability,
                ServerCapability.peopleAlbums,
                ServerCapability.deletedPreview,
                ServerCapability.searchSuggestions,
                ServerCapability.largeFaces,
                ServerCapability.wallClockDates,
                ServerCapability.uploadAutoCommit,
                ServerCapability.hidePeople,
                ServerCapability.allLibraries,
                ServerCapability.signedInDevices,
            ]
        )
    }
}

// MARK: - Auth

struct AuthController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        // Small, as `DSMAuthController`'s is.
        routes.on(.POST, "auth", "redeem", body: .collect(maxSize: "16kb"), use: redeem)
    }

    private struct IDRow: Decodable { let id: UUID }

    @Sendable
    func redeem(req: Request) async throws -> RedeemInviteResponse {
        let input = try req.content.decode(RedeemInviteRequest.self)

        let displayName = input.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = input.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayName.isEmpty, !deviceName.isEmpty else {
            throw Abort(.badRequest, reason: "displayName and deviceName are required.")
        }

        let code = input.code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let throttle = req.application.inviteThrottle
        let attempt: SignInThrottle.Attempt
        do {
            attempt = try await throttle.begin(account: "", from: ClientAddress(of: req))
        } catch let refusal as SignInThrottle.Refusal {
            throw refusal.abort(what: "wrong invite codes")
        }
        let token = DeviceToken.generate()
        let tokenHash = DeviceToken.hash(token)

        // Pinned to one connection so BEGIN/COMMIT actually bracket the work —
        // a pooled SQLDatabase would scatter these across connections.
        let response = try await req.application.withPinnedConnection { sql in
            try await sql.raw("BEGIN").run()
            do {
                // FOR UPDATE closes the race where two devices redeem the same
                // code simultaneously.
                struct InviteRow: Decodable {
                    let code: String
                    /// A shared library the code joins its person to.
                    let spaceID: UUID?
                }
                let invite = try await sql.raw("""
                    SELECT code, space_id AS "spaceID" FROM invites
                    WHERE code = \(bind: code)
                      AND redeemed_at IS NULL
                      AND expires_at > now()
                    FOR UPDATE
                    """).first(decoding: InviteRow.self)

                guard invite != nil else {
                    try await sql.raw("ROLLBACK").run()
                    throw Abort(.unauthorized, reason: "That invite code is invalid, expired, or already used.")
                }

                guard let user = try await sql.raw("""
                    INSERT INTO users (display_name) VALUES (\(bind: displayName))
                    RETURNING id
                    """).first(decoding: IDRow.self) else {
                    throw Abort(.internalServerError, reason: "Could not create user.")
                }

                guard let space = try await sql.raw("""
                    INSERT INTO spaces (kind, name, created_by)
                    VALUES ('personal', 'Personal Space', \(bind: user.id))
                    RETURNING id
                    """).first(decoding: IDRow.self) else {
                    throw Abort(.internalServerError, reason: "Could not create personal space.")
                }

                try await sql.raw("""
                    INSERT INTO space_members (space_id, user_id, role)
                    VALUES (\(bind: space.id), \(bind: user.id), 'owner')
                    """).run()

                // Into the shared library the code was made for, if it was, and
                // if that library is still there. Joining as a contributor is
                // what an owner adding them by hand would do.
                if let shared = invite?.spaceID {
                    try await sql.raw("""
                        INSERT INTO space_members (space_id, user_id, role)
                        SELECT id, \(bind: user.id), 'contributor'
                        FROM spaces WHERE id = \(bind: shared) AND kind = 'shared'
                        ON CONFLICT DO NOTHING
                        """).run()
                }

                guard let device = try await sql.raw("""
                    INSERT INTO devices (user_id, name, platform, token_hash)
                    VALUES (\(bind: user.id), \(bind: deviceName),
                            \(bind: input.platform.rawValue), \(bind: tokenHash))
                    RETURNING id
                    """).first(decoding: IDRow.self) else {
                    throw Abort(.internalServerError, reason: "Could not register device.")
                }

                // One use. The last one closes the code; a code made for
                // several people stays open until they've all used it.
                try await sql.raw("""
                    UPDATE invites
                    SET uses_left = uses_left - 1,
                        redeemed_at = CASE WHEN uses_left <= 1 THEN now() END,
                        redeemed_by = \(bind: user.id)
                    WHERE code = \(bind: code)
                    """).run()

                try await sql.raw("COMMIT").run()

                req.logger.info("invite redeemed by \(displayName) on \(deviceName)")

                return RedeemInviteResponse(
                    token: token,
                    user: UserDTO(id: user.id, displayName: displayName),
                    deviceID: device.id,
                    personalSpace: SpaceDTO(
                        id: space.id,
                        kind: .personal,
                        name: "Personal Space",
                        role: .owner,
                        memberCount: 1
                    )
                )
            } catch {
                try? await sql.raw("ROLLBACK").run()
                throw error
            }
        }
        await throttle.succeeded(attempt)
        return response
    }
}

// MARK: - Session

struct SessionController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let protected = routes
            .grouped(DeviceTokenAuthenticator())
            .grouped(AuthenticatedDevice.guardMiddleware())

        protected.get("me", use: me)
    }

    private struct SpaceRow: Decodable {
        let id: UUID
        let kind: String
        let name: String
        let role: String
        let memberCount: Int
    }

    @Sendable
    func me(req: Request) async throws -> MeResponse {
        let device = try req.auth.require(AuthenticatedDevice.self)

        let rows = try await req.sql.raw("""
            SELECT s.id,
                   s.kind,
                   s.name,
                   m.role,
                   (SELECT count(*)::int FROM space_members WHERE space_id = s.id) AS "memberCount"
            FROM spaces s
            JOIN space_members m ON m.space_id = s.id
            WHERE m.user_id = \(bind: device.userID)
              -- Libraries only. An album's own space is reached through its
              -- album, and an app that predates them couldn't even read the
              -- kind. See `AlbumController`.
              AND s.kind <> 'album'
            ORDER BY s.kind, s.name
            """).all(decoding: SpaceRow.self)

        let spaces = rows.map {
            SpaceDTO(
                id: $0.id,
                kind: SpaceKind(rawValue: $0.kind) ?? .shared,
                name: $0.name,
                role: SpaceRole(rawValue: $0.role) ?? .contributor,
                memberCount: $0.memberCount
            )
        }

        return MeResponse(user: device.user, deviceID: device.deviceID, spaces: spaces)
    }
}
