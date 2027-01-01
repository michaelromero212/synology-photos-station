import Foundation
import NIOCore
import Vapor

/// How many wrong passwords, or wrong invite codes, the server will listen to.
///
/// The sign-in routes are the only ones that answer someone who isn't signed
/// in, and the reverse proxy puts them on the internet. DSM's Auto Block can't
/// stand in for this: every attempt reaches DSM from this server, so it sees
/// one address, and blocking that address would stop the whole family signing
/// in until somebody cleared it by hand. So the total let through stays under
/// Auto Block's own default, ten failures in five minutes.
///
/// Nobody already signed in is affected by any of it: a device's own token
/// never passes through here.
///
/// Kept in memory. What is counted is bounded by the limits themselves, since
/// a refused attempt isn't recorded, and a restart only forgives an hour.
actor SignInThrottle {
    struct Rule: Sendable {
        let limit: Int
        let window: Duration
        /// Whether an earlier failure counts against the one being made.
        let counts: @Sendable (_ earlier: Attempt, _ now: Attempt) -> Bool
        /// Whether the rule holds for the one being made at all.
        var applies: @Sendable (_ now: Attempt) -> Bool = { _ in true }
    }

    struct Attempt: Sendable {
        let id: UInt64
        let at: ContinuousClock.Instant
        let account: String
        let client: ClientAddress
    }

    struct Refusal: Error {
        let wait: Duration
    }

    /// Worst case first to last: one device getting one password wrong, one
    /// device trying several names, one name tried from many places, and
    /// everything together.
    ///
    /// The last two leave room for the house. Somebody on the internet can use
    /// up what the internet is allowed, for as long as they keep trying, and
    /// signing in from home still works. An address the proxy didn't give is
    /// never taken for home, and no address gets past the final rule.
    static let passwordRules: [Rule] = [
        Rule(limit: 5, window: .seconds(15 * 60)) {
            $0.account == $1.account && $0.client.isSame(as: $1.client)
        },
        Rule(limit: 8, window: .seconds(15 * 60)) { $0.client.isSame(as: $1.client) },
        Rule(
            limit: 20, window: .seconds(60 * 60),
            counts: { $0.account == $1.account && !$0.client.isHome },
            applies: { !$0.client.isHome }
        ),
        Rule(
            limit: 6, window: .seconds(5 * 60),
            counts: { earlier, _ in !earlier.client.isHome },
            applies: { !$0.client.isHome }
        ),
        Rule(limit: 9, window: .seconds(5 * 60)) { _, _ in true },
    ]

    /// Invite codes have no account to protect, only the code itself.
    static let inviteRules: [Rule] = [
        Rule(limit: 8, window: .seconds(15 * 60)) { $0.client.isSame(as: $1.client) },
        Rule(limit: 30, window: .seconds(60 * 60)) { _, _ in true },
    ]

    private let name: String
    private let rules: [Rule]
    private let logger: Logger
    private var attempts: [Attempt] = []
    private var nextID: UInt64 = 0
    private var lastLogged: ContinuousClock.Instant?

    init(name: String, rules: [Rule], logger: Logger) {
        self.name = name
        self.rules = rules
        self.logger = logger
    }

    /// Counts an attempt before it is made, or refuses it.
    ///
    /// Before rather than after, so that a hundred sent at once are a hundred
    /// counted, not a hundred that each found nothing counted yet. One that
    /// turns out not to have been a wrong guess is taken back: see `forget`
    /// and `succeeded`.
    func begin(
        account: String, from client: ClientAddress, now: ContinuousClock.Instant = .now
    ) throws -> Attempt {
        let longest = rules.map(\.window).max() ?? .zero
        attempts.removeAll { $0.at + longest <= now }

        nextID += 1
        let attempt = Attempt(
            id: nextID, at: now, account: account.lowercased(), client: client
        )
        var wait = Duration.zero
        for rule in rules where rule.applies(attempt) {
            let counted = attempts.filter { $0.at + rule.window > now && rule.counts($0, attempt) }
            guard counted.count >= rule.limit else { continue }
            // Free again once enough of them are old enough.
            wait = max(wait, counted[counted.count - rule.limit].at + rule.window - now)
        }
        guard wait <= .zero else {
            // Once every few minutes, not once a try: whoever is guessing
            // doesn't get to fill the log.
            if lastLogged.map({ $0 + .seconds(300) <= now }) ?? true {
                lastLogged = now
                logger.warning(
                    "\(name): too many wrong tries, refusing more for now. Latest: \(attempt.account) from \(client.label)"
                )
            }
            throw Refusal(wait: wait)
        }
        attempts.append(attempt)
        return attempt
    }

    /// It wasn't a wrong guess: DSM couldn't be reached, say.
    func forget(_ attempt: Attempt) {
        attempts.removeAll { $0.id == attempt.id }
    }

    /// Right this time, so the same device's earlier slips at the same account
    /// go too. Nobody else's do: a person with an account of their own can't
    /// sign in to it to go on guessing at another.
    func succeeded(_ attempt: Attempt) {
        attempts.removeAll {
            $0.id == attempt.id
                || ($0.account == attempt.account && $0.client.isSame(as: attempt.client))
        }
    }
}

extension SignInThrottle.Refusal {
    /// What the sign-in screen shows, an older app's included: it shows the
    /// reason as it comes.
    func abort(what: String) -> Abort {
        let seconds = max(1, Int(wait.components.seconds) + 1)
        let minutes = (seconds + 59) / 60
        return Abort(
            .tooManyRequests, headers: ["Retry-After": String(seconds)],
            reason: "Too many \(what). Try again in \(minutes == 1 ? "a minute" : "\(minutes) minutes")."
        )
    }
}

/// Where a request came from, as the reverse proxy tells it.
///
/// The connection itself always comes from the proxy, so its address says
/// nothing. The proxy adds the client's to the end of `X-Forwarded-For`;
/// anything before that is whatever the client cared to send, and isn't read.
struct ClientAddress: Sendable {
    /// Nil when the proxy gave no address that can be read.
    private let key: String?
    /// On the home network, by the address ranges set aside for one.
    let isHome: Bool

    var label: String { key ?? "an unknown address" }

    /// Two unknown addresses aren't known to be the same one, so a limit for
    /// one address leaves them alone, and the limits for everybody hold.
    func isSame(as other: ClientAddress) -> Bool {
        key != nil && key == other.key
    }

    init(of req: Request) {
        self.init(
            forwarded: req.headers[.xForwardedFor].last?
                .split(separator: ",").last.map(String.init)
        )
    }

    init(forwarded: String?) {
        let text = forwarded?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !text.isEmpty, let address = try? SocketAddress(ipAddress: text, port: 0) else {
            key = nil
            isHome = false
            return
        }
        switch address {
        case .v4(let v4):
            let bytes = withUnsafeBytes(of: v4.address.sin_addr) { Array($0) }
            key = bytes.map(String.init).joined(separator: ".")
            isHome = Self.isPrivate(v4: bytes)
        case .v6(let v6):
            let bytes = withUnsafeBytes(of: v6.address.sin6_addr) { Array($0) }
            // An IPv4 address in IPv6's clothes.
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
                let v4 = Array(bytes.suffix(4))
                key = v4.map(String.init).joined(separator: ".")
                isHome = Self.isPrivate(v4: v4)
            } else {
                // By its network, not itself: one connection is handed more
                // IPv6 addresses than anyone could count.
                key = bytes.prefix(8).map { String(format: "%02x", $0) }.joined() + "::/64"
                isHome = (bytes[0] & 0xFE) == 0xFC  // fc00::/7
                    || (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80)  // fe80::/10
                    || (bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] == 1)
            }
        default:
            key = nil
            isHome = false
        }
    }

    private static func isPrivate(v4 bytes: [UInt8]) -> Bool {
        switch (bytes[0], bytes[1]) {
        case (10, _), (127, _), (192, 168), (169, 254), (172, 16...31): return true
        default: return false
        }
    }
}

private struct SignInThrottleKey: StorageKey { typealias Value = SignInThrottle }
private struct InviteThrottleKey: StorageKey { typealias Value = SignInThrottle }

extension Application {
    /// Made in `configure`, before anything is served.
    func configureSignInThrottles() {
        storage[SignInThrottleKey.self] = SignInThrottle(
            name: "sign-in", rules: SignInThrottle.passwordRules, logger: logger
        )
        storage[InviteThrottleKey.self] = SignInThrottle(
            name: "invite codes", rules: SignInThrottle.inviteRules, logger: logger
        )
    }

    var signInThrottle: SignInThrottle {
        guard let throttle = storage[SignInThrottleKey.self] else {
            fatalError("Sign-in throttle accessed before configure(_:) ran.")
        }
        return throttle
    }

    var inviteThrottle: SignInThrottle {
        guard let throttle = storage[InviteThrottleKey.self] else {
            fatalError("Invite throttle accessed before configure(_:) ran.")
        }
        return throttle
    }
}
