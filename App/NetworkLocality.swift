import Foundation
import Network
import os
#if canImport(Darwin)
import Darwin
#endif

/// Whether the server we are talking to is on this device's own network.
///
/// This is the question Synology Photos' `Auto` actually asks — the original
/// file on a local network, the smaller rendition when remote — and it is a far
/// better one than "is this connection metered". Metered was a guess at the same
/// thing and it guessed wrong: a wi-fi network away from home reported itself
/// unmetered, so `Auto` handed it a 51 Mbps file over a link with barely twice
/// the headroom, and it stuttered.
///
/// Answered from the address actually reached rather than from the interface
/// type, because the interface cannot tell you where the other end *is*. Home
/// here is a global IPv6 address that happens to share a prefix with the phone's
/// own — not a private address at all — so "is it a 192.168 address" would miss
/// it entirely.
///
/// An answer is about one network, so it goes when the device moves to another,
/// and the NAS is asked again from there. It used to stay until some request
/// happened to correct it: the first clip opened on the way out of the house
/// was the original, over cellular.
@MainActor
@Observable
final class NetworkLocality {
    static let shared = NetworkLocality()

    /// Nil until the first request completes. Treated as *not* local by
    /// `PlaybackSettings`: before there is evidence, the smaller stream is the
    /// safer guess — it plays everywhere, where the original does not.
    private(set) var isLocal: Bool?

    /// Until when this network is taken to be too weak for originals. See
    /// `noteStruggle`.
    private var strugglesUntil: Date?

    /// Whether originals should play here: the NAS is on this network, and the
    /// network hasn't just shown it can't keep up with one. Nil while where the
    /// NAS is isn't known.
    var carriesOriginals: Bool? {
        if let strugglesUntil, strugglesUntil > Date() { return false }
        return isLocal
    }

    /// Whether an answer is still wanted, for `ConnectionMetrics`: it reports
    /// only some requests, and after a move the next one to finish is the one
    /// that says where the NAS is.
    nonisolated static var wantsAddress: Bool { wanted.withLock { $0 } }
    private nonisolated static let wanted = OSAllocatedUnfairLock(initialState: true)

    /// Makes one small request, so the address it reached can be read. Set by
    /// whoever holds the client (`AppSession`).
    @ObservationIgnored var ask: (@Sendable () async -> Void)?
    @ObservationIgnored private var asking: Task<Void, Never>?

    /// The network the device is on, as far as telling it from another goes.
    private struct Place: Equatable, Sendable {
        let interface: String?
        let gateways: [String]

        /// Nil with no network at all.
        init?(_ path: NWPath) {
            guard path.status == .satisfied else { return nil }
            interface = path.availableInterfaces.first?.name
            gateways = path.gateways.map { "\($0)" }.sorted()
        }
    }

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var place: Place?
    @ObservationIgnored private var hasPlace = false
    @ObservationIgnored private var movedAt = Date.distantPast

    private init() {
        monitor.pathUpdateHandler = { path in
            let place = Place(path)
            let moment = Date()
            Task { @MainActor in NetworkLocality.shared.moved(to: place, at: moment) }
        }
        monitor.start(queue: DispatchQueue(label: "com.michaelromero.FrameStation.locality"))
    }

    /// A path update. Most aren't a move — the same Wi-Fi, described again —
    /// and those leave the answer alone.
    private func moved(to new: Place?, at moment: Date) {
        // The first is where the device already was. Requests are under way by
        // then, and one of them says where the NAS is.
        guard hasPlace else {
            hasPlace = true
            place = new
            return
        }
        guard new != place else { return }
        place = new
        movedAt = moment
        isLocal = nil
        strugglesUntil = nil
        Self.wanted.withLock { $0 = true }
        asking?.cancel()
        asking = nil
        guard new != nil else { return }
        // Asked rather than waited for: a clip playing from its buffer makes no
        // request that would say. A few tries, for a network still settling.
        asking = Task { [weak self] in
            for delay in [0.0, 1, 3, 8] {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled, let self, self.isLocal == nil, let ask = self.ask
                else { break }
                await ask()
            }
            guard !Task.isCancelled else { return }
            self?.asking = nil
        }
    }

    /// Waits a moment for the answer after a move, for a choice about to be
    /// made on it. Returns at once when there is one, or none is on its way.
    func settle(within seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while isLocal == nil, asking != nil, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Called from the connection metrics as requests finish.
    ///
    /// `askedAt` is when the request was made: one from before the device
    /// moved says where the NAS was, not where it is.
    func noteServerAddress(_ address: String, askedAt: Date?, overCellular: Bool) {
        if let askedAt, askedAt < movedAt { return }
        Self.wanted.withLock { $0 = false }
        let local = !overCellular && AddressLocality.isLocal(address)
        guard local != isLocal else { return }
        isLocal = local
        Diagnostics.shared.log(
            .network, "Server reached on a \(local ? "local" : "remote") network"
        )
    }

    /// An original kept stopping here, though the NAS is on this network: Wi-Fi
    /// at the far end of the house. Clips play the adjustable version for the
    /// next ten minutes, or until the device moves, so the next one doesn't
    /// have to stop to find out the same thing.
    func noteStruggle() {
        strugglesUntil = Date().addingTimeInterval(600)
        Diagnostics.shared.log(.network, "This network can't keep up with originals")
    }
}

/// Decides whether an address is on one of this device's own networks.
enum AddressLocality {
    static func isLocal(_ address: String) -> Bool {
        // A scope id ("fe80::1%en0") is not part of the address.
        let host = address.split(separator: "%").first.map(String.init) ?? address
        if host.contains(":") { return isOnOurIPv6Link(host) }
        return isPrivateIPv4(host)
    }

    /// Shares a /64 with one of our own addresses.
    ///
    /// Compared as bytes rather than as text: IPv6 may be written many ways for
    /// the same address, and `2600:4040:2e7e:2000::` versus
    /// `2600:4040:2e7e:2000:0:0:0:0` would not match as strings.
    private static func isOnOurIPv6Link(_ host: String) -> Bool {
        guard let theirs = ipv6Bytes(host) else { return false }
        return ourIPv6Prefixes().contains { $0 == Array(theirs.prefix(8)) }
    }

    private static func isPrivateIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _): return true
        case (192, 168): return true
        case (172, 16...31): return true
        // Link-local. Not a useful path, but it is certainly not remote.
        case (169, 254): return true
        default: return false
        }
    }

    private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var addr = in6_addr()
        guard inet_pton(AF_INET6, host, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    /// The /64 prefixes of every global IPv6 address this device holds.
    ///
    /// Link-local (`fe80::`) is skipped: everything shares that prefix, so
    /// including it would call every address on earth local.
    private static func ourIPv6Prefixes() -> [[UInt8]] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var prefixes: [[UInt8]] = []
        for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let raw = interface.pointee.ifa_addr,
                  raw.pointee.sa_family == UInt8(AF_INET6) else { continue }
            let bytes = raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin6_addr) { Array($0) }
            }
            guard bytes.count == 16 else { continue }
            // fe80::/10 — link-local, and useless as a discriminator.
            if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 { continue }
            let prefix = Array(bytes.prefix(8))
            if !prefixes.contains(prefix) { prefixes.append(prefix) }
        }
        return prefixes
    }
}
