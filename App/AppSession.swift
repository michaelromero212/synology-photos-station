import FrameStationAPI
import FrameStationKit
import Foundation
import Observation

/// Connection + identity for the running app.
///
/// The device token lives in the Keychain (`CredentialStore`); the last `/v1/me`
/// is remembered on disk (`SessionSnapshotStore`) so a signed-in person opens
/// straight into their library even when the NAS can't be reached.
@Observable
@MainActor
final class AppSession {
    enum Phase: Equatable {
        /// Before the stored credential has been read and checked.
        ///
        /// Distinct from `disconnected`, which is a *finding* — we looked, and
        /// nobody is signed in. Starting at `disconnected` made the sign-in
        /// screen the launch screen: a signed-in person saw the form until
        /// `/v1/me` answered, which is a network round trip, not a frame.
        case launching
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    /// Address, split the way Synology's own app asks for it: a name or IP,
    /// a port, and whether to speak TLS. A single URL field made people guess
    /// at a scheme, and `192.168.1.50` on its own parses as a *path*, not a
    /// host, which failed with nothing useful to say.
    var host: String = ""
    var port: String = String(AppSession.defaultPort)
    var useHTTPS: Bool = true

    /// The port FrameStation listens on. Not DSM's 5000/5001 — this is our own
    /// service, and it lives beside DSM rather than in front of it.
    static let defaultPort = 8443

    /// The three fields as one address, or nil if there's nothing usable yet.
    var composedURL: URL? {
        var name = host.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        // Tolerate a pasted URL: people paste what their browser shows them.
        for prefix in ["https://", "http://"] where name.lowercased().hasPrefix(prefix) {
            name = String(name.dropFirst(prefix.count))
        }
        if let slash = name.firstIndex(of: "/") { name = String(name[name.startIndex..<slash]) }
        // A pasted host:port wins over the port field, since it is what the
        // person just typed and they'd have to hunt for the other one.
        var chosenPort = port.trimmingCharacters(in: .whitespaces)
        if let colon = name.lastIndex(of: ":"), !name.contains("[") {
            chosenPort = String(name[name.index(after: colon)...])
            name = String(name[name.startIndex..<colon])
        }
        guard !name.isEmpty else { return nil }
        var text = "\(useHTTPS ? "https" : "http")://\(name)"
        if !chosenPort.isEmpty { text += ":\(chosenPort)" }
        return URL(string: text)
    }

    /// Fills the three fields back in from a URL — a restored credential, or a
    /// launch argument.
    func applyAddress(_ url: URL) {
        useHTTPS = url.scheme?.lowercased() == "https"
        host = url.host() ?? ""
        port = url.port.map(String.init) ?? ""
    }
    /// Set when the Keychain refused the token; the session won't outlive the app.
    var keychainWarning: String?
    /// From a launch argument only, for driving the app against a dev server.
    /// The sign-in screens take a Synology account and nothing else.
    var inviteCode: String = ""
    /// Shown in every "Added by" row, so it must be a person, not a device.
    var displayName: String = ""
    /// DSM credentials. Held only long enough to post them; never persisted —
    /// the Keychain stores the returned token instead.
    var dsmUsername: String = ""
    var dsmPassword: String = ""
    /// Six digits, and only asked for once DSM has said it wants them. Showing
    /// this field to everyone would be a question most people can't answer.
    var dsmOTPCode: String = ""
    var needsTwoFactor = false
    private(set) var phase: Phase = .launching

    private(set) var user: UserDTO?
    private(set) var spaces: [SpaceDTO] = []
    private(set) var client: FrameStationClient?

    /// What the NAS can do, as its `/health` lists it. Nil until it has said.
    ///
    /// A phone updates before its NAS does, often by weeks. Anything that
    /// needs a newer server asks here before showing itself, so an older NAS
    /// gets no button that can only fail.
    private(set) var serverCapabilities: Set<String>?

    func supports(_ capability: String) -> Bool {
        serverCapabilities?.contains(capability) == true
    }

    /// Asks the NAS what it can do, once per sign-in. Pages that need the
    /// answer call it on appearing; a launch that couldn't reach the NAS gets
    /// another try that way, rather than going without until the next launch.
    func loadCapabilities() async {
        guard let client, serverCapabilities == nil,
              let health = try? await client.health() else { return }
        // Signed out, or into another account, while it was asking.
        guard self.client === client else { return }
        serverCapabilities = Set(health.capabilities ?? [])
    }

    /// The tab structure asks for these by name rather than digging through
    /// `spaces` at each call site.
    var personalSpace: SpaceDTO? { spaces.first { $0.kind == .personal } }
    var serverHost: String? { host.isEmpty ? nil : host }
    private(set) var loader: ThumbnailLoader?
    private let credentials = CredentialStore()

    #if os(iOS)
    /// Photos on their way to a space, so the grid can draw them before they
    /// arrive. Lives here because an upload outlives the sheet that started it.
    let pendingUploads = PendingUploads()
    #endif

    #if os(macOS)
    /// Files on their way in from this Mac. Here rather than in the grid they
    /// were dropped on, which goes when you look at another library: the queue
    /// carried on, but how it was doing, and what had failed, went with it.
    private(set) var macUploads = MacUploads()
    #endif

    var selectedSpace: SpaceDTO?

    /// A `-FSServerURL` supplied at launch, if there was one.
    ///
    /// Only ever written by the DEBUG hook below; nil in a shipping build. Held
    /// rather than merely applied to the address fields, because `restore()`
    /// needs to know that the address it is about to read off the stored
    /// credential has been deliberately overridden.
    private var launchServerURL: URL?

    /// The app's one session. The App holds it, and so does a background
    /// wake-up that runs with no screen; see `BackupRuntime`.
    static let shared = AppSession()

    #if DEBUG
    /// Launch-argument hook so the app can be driven headlessly for screenshots
    /// and UI verification:
    ///
    ///     xcrun simctl launch <udid> com.michaelromero.FrameStation \
    ///       -FSServerURL http://127.0.0.1:8099 -FSInviteCode ABCD-1234 -FSAutoConnect YES
    ///
    /// `simctl` turns `-key value` pairs into UserDefaults. DEBUG only — this
    /// must never be a path in a shipping build.
    init() {
        let defaults = UserDefaults.standard
        // Before anything reads the Keychain.
        clearCredentialsIfReinstalled()
        displayName = Self.suggestedName
        loadRememberedSignInFields()
        // Launch arguments win: they exist to override whatever the last run
        // left behind.
        if let text = defaults.string(forKey: "FSServerURL"), let url = URL(string: text) {
            launchServerURL = url
            applyAddress(url)
        }
        if let code = defaults.string(forKey: "FSInviteCode") { inviteCode = code }
        if let name = defaults.string(forKey: "FSDisplayName") { displayName = name }
    }

    var shouldAutoConnect: Bool {
        UserDefaults.standard.bool(forKey: "FSAutoConnect")
    }
    #else
    init() {
        // Before anything reads the Keychain.
        clearCredentialsIfReinstalled()
        displayName = Self.suggestedName
        loadRememberedSignInFields()
    }
    var shouldAutoConnect: Bool { false }
    #endif

    /// A guess, not a default — the user is expected to correct it.
    private static var suggestedName: String {
        #if os(macOS)
        return NSFullUserName()
        #else
        return ""
        #endif
    }

    /// Writes the credential and says so if it doesn't stick.
    ///
    /// Silently discarding this failure is how a signed-in session turns into a
    /// sign-in screen on the next launch with nothing to explain it: the token
    /// only ever lives in the Keychain, so a rejected write means the session
    /// dies with the process.
    private func persist(_ credentials: CredentialStore.Credentials) {
        do {
            try self.credentials.save(credentials)
        } catch {
            keychainWarning = "This device couldn't save your sign-in, so you'll "
                + "have to sign in again next time you open FrameStation."
            #if DEBUG
            print("[FrameStation] keychain save failed: \(error)")
            #endif
        }
    }

    func restore() async -> Bool {
        guard let saved = credentials.load() else {
            // Resolve `launching` explicitly. Returning without setting it
            // would leave a first-run user staring at the splash forever.
            phase = .disconnected
            return false
        }
        // The stored address, unless launch arguments overrode it.
        //
        // `init()` says launch arguments win, and until now this line quietly
        // decided otherwise: it read the address back off the credential and put
        // the app straight back on whichever server it last signed in to. So the
        // documented `-FSServerURL` hook worked on a fresh install and silently
        // did nothing on every run after — which is precisely when you reach for
        // it, moving a test build between a laptop server and the NAS.
        //
        // The token travels with the override rather than being discarded.
        // Moving a dev server to a different port does not invalidate anyone's
        // session, and forcing a fresh invite code for a port change would make
        // the hook useless for the thing it exists to do. If the token really
        // doesn't belong to whatever is answering there, the `me()` below gets a
        // 401 and the existing path clears it.
        let baseURL = launchServerURL ?? saved.serverURL
        applyAddress(baseURL)
        // Deliberately *not* `.connecting`: that phase means "you tapped Sign
        // In and we're working on it", and the sign-in form renders for it. A
        // silent restore has no form to show progress in — it stays on the
        // launch screen until it knows the answer.

        let client = FrameStationClient(
            configuration: .init(baseURL: baseURL, token: saved.token),
            session: InstrumentedSession.shared
        )
        // Launch spends its wait here. Timed because it is visibly slower on
        // cellular than on wi-fi, and a number says where it went.
        Diagnostics.shared.log(.launch, "Restoring saved session")
        let began = Date()
        do {
            let me = try await client.me()
            Diagnostics.shared.log(.launch, String(
                format: "Signed in after %.2fs", Date().timeIntervalSince(began)
            ))
            adopt(client: client, me: me)
            return true
        } catch {
            // Only a refusal destroys the credential. A rejected token means the
            // device was removed server-side and will never work again — but an
            // unreachable server means the NAS is asleep, the phone is on mobile
            // data, or Wi-Fi hasn't come up yet, and none of those are a reason
            // to sign someone out.
            //
            // Clearing on every error is why relaunching the app dumped the user
            // back at the sign-in screen: one failed request at launch and the
            // token was gone for good.
            if case FrameStationClientError.http(let status, _) = error,
               status == 401 || status == 403 {
                #if os(iOS)
                BackgroundUploadShared.credentials?.clear()
                #endif
                // Everything a sign-out here clears, its pictures included, which
                // the loader knows where to find. The device may have been
                // signed out from another one because it's lost, and what it
                // kept of the library shouldn't outlast that.
                loader = ThumbnailLoader(client: client, diskLimitBytes: CacheSettings.limit.bytes)
                forgetAccount()
                phase = .disconnected
                return false
            }

            // Unreachable, and we know who this is. Going in with the last
            // known account beats showing a sign-in form to someone who never
            // signed out — the token is valid, the library is cached, and the
            // only thing missing is the network. The connection banner is
            // already saying so at the top of the grid.
            if TransferFailure.classify(error) == .unreachable,
               let remembered = SessionSnapshotStore.load() {
                adopt(client: client, me: remembered)
                return true
            }

            // Keep the credential and say what went wrong, so the next
            // launch — or a tap on Retry — can pick up where this left off.
            phase = .failed(error.localizedDescription)
            return false
        }
    }

    /// What the sign-in screen may remember between sessions.
    ///
    /// The address someone typed and the account they used — conveniences, not
    /// credentials. Never the password.
    ///
    /// These live in UserDefaults rather than the Keychain *because*
    /// UserDefaults is erased when the app is deleted and the Keychain is not.
    /// Storing a hostname somewhere it would outlive the app would be the
    /// wrong trade in the other direction.
    private enum Remembered {
        static let host = "signin.host"
        static let port = "signin.port"
        static let useHTTPS = "signin.useHTTPS"
        static let username = "signin.dsmUsername"
    }

    /// Called once a sign-in has actually worked, so what gets remembered is
    /// what got someone in — not the last thing they mistyped.
    private func rememberSignInFields() {
        let defaults = UserDefaults.standard
        defaults.set(host, forKey: Remembered.host)
        defaults.set(port, forKey: Remembered.port)
        defaults.set(useHTTPS, forKey: Remembered.useHTTPS)
        defaults.set(
            dsmUsername.trimmingCharacters(in: .whitespacesAndNewlines),
            forKey: Remembered.username
        )
    }

    fileprivate func loadRememberedSignInFields() {
        let defaults = UserDefaults.standard
        guard let savedHost = defaults.string(forKey: Remembered.host) else { return }
        host = savedHost
        if let savedPort = defaults.string(forKey: Remembered.port) { port = savedPort }
        if defaults.object(forKey: Remembered.useHTTPS) != nil {
            useHTTPS = defaults.bool(forKey: Remembered.useHTTPS)
        }
        dsmUsername = defaults.string(forKey: Remembered.username) ?? ""
    }

    /// The Keychain outlives the app; everything else doesn't.
    ///
    /// Deleting an iOS app erases its UserDefaults, its container and its
    /// SwiftData store — but Keychain items survive, so a reinstall would find
    /// the previous device token and sign straight back in as whoever last
    /// used the phone. Nobody expects a deleted app to remember them.
    ///
    /// The sentinel is the absence of UserDefaults: if the flag is gone, so is
    /// the container, so the app was deleted and the token goes with it.
    fileprivate func clearCredentialsIfReinstalled() {
        let defaults = UserDefaults.standard
        let key = "install.hasLaunchedBefore"
        guard !defaults.bool(forKey: key) else { return }
        credentials.clear()
        #if os(iOS)
        // And the copy made for backing up in the background, which outlives
        // the app the same way.
        BackgroundUploadShared.credentials?.clear()
        #endif
        defaults.set(true, forKey: key)
    }

    /// Run at the start of `signOut`, before the connection is dropped.
    ///
    /// For work owned somewhere the session can't see — the backup engine lives
    /// in the view tree — that has to finish talking to the NAS on the way out.
    @ObservationIgnored var willSignOut: (() -> Void)?

    /// Signs out without forgetting who you are.
    ///
    /// The token goes and the password was never stored, but the address and
    /// username stay — signing out of a family photo library is routine, and
    /// retyping a NAS hostname every time is a small punishment for it.
    func signOut() {
        // First, while the connection still exists — whatever is registered
        // here may need it one last time. See `BackupEngine.retire`.
        willSignOut?()
        willSignOut = nil
        if let client { Self.endSignIn(client) }
        forgetAccount()
        phase = .disconnected
    }

    /// Ends this device's sign-in on the NAS, which would otherwise go on
    /// accepting it from anybody who had a copy.
    ///
    /// Not waited for: the device is signed out here either way. If the NAS
    /// never hears of it, the sign-in is still listed in Signed-In Devices, to
    /// be ended from there.
    private static func endSignIn(_ client: FrameStationClient) {
        Task {
            // Nobody is signed in for its news to matter to.
            await client.observeOutcomes(nil)
            await client.observeRefusedSignIn(nil)
            for wait in [0, 5, 20] {
                try? await Task.sleep(for: .seconds(wait))
                do {
                    return try await client.signOutThisDevice()
                } catch {
                    // Refused is an answer: a NAS from before this, or one that
                    // had already ended it.
                    guard TransferFailure.classify(error) == .unreachable else { return }
                }
            }
        }
    }

    /// Whether the NAS is being asked about a refused sign-in already.
    @ObservationIgnored private var isCheckingSignIn = false

    /// A request was refused as coming from nobody the NAS knows.
    ///
    /// Asked again before it's believed, because of what signing out here
    /// clears. Every screen used to go on failing in its own way until the next
    /// launch asked this.
    private func checkSignIn() async {
        guard let client, !isCheckingSignIn else { return }
        isCheckingSignIn = true
        defer { isCheckingSignIn = false }
        do {
            _ = try await client.me()
        } catch FrameStationClientError.http(status: 401, reason: _) {
            // Signed out, or into another account, while it was asking.
            guard self.client === client else { return }
            willSignOut?()
            willSignOut = nil
            forgetAccount()
            phase = .failed("This device was signed out of FrameStation. Sign in to use it again.")
        } catch {}
    }

    /// Clears what this device holds of the account and its library.
    private func forgetAccount() {
        #if os(iOS)
        // Backup goes back to how a fresh install has it, and is offered again
        // after the next sign-in. See `BackupAccount`.
        BackupAccount.signedOut()
        #endif
        credentials.clear()
        // The cached timeline is this family's dates and places. It must not
        // outlive the session that fetched it, and it must not be sitting
        // there for whoever signs in next.
        TimelineSnapshotStore.clearAll()
        AlbumsSnapshotStore.clearAll()
        SessionSnapshotStore.clear()
        // What this account went looking for. Not for whoever signs in next.
        RecentSearches.forgetAll()
        if let loader { Task { await loader.clearDiskCache() } }
        dsmPassword = ""
        dsmOTPCode = ""
        needsTwoFactor = false
        client = nil
        loader = nil
        // Each one holds a family's photographs and a client that is about to
        // be invalid.
        timelineStores.removeAll()
        // And another account's albums and collections.
        albumStoreCache = nil
        collectionsStores.removeAll()
        sharedRecentlyDeleted = [:]
        sharedRecentlyDeletedAsked = nil
        sharedRecentlyDeletedChanges += 1
        #if os(iOS)
        // Which of this phone's photos are which of that account's assets. Of
        // no use to whoever signs in next, and not theirs to hold.
        LocalOriginals.shared.forget()
        #endif
        #if os(macOS)
        // A new one rather than an empty one: a file already being sent when
        // this happens finishes with the old.
        macUploads.stop()
        macUploads = MacUploads()
        #endif
        user = nil
        spaces = []
        selectedSpace = nil
        serverCapabilities = nil
    }

    private func adopt(client: FrameStationClient, me: MeResponse) {
        // Tied to the client they were built with, so they go when it does.
        // Today every route out of `.connected` runs through `signOut`, which
        // already clears them — but that is an argument about which paths
        // happen to exist, and the invariant belongs next to the assignment
        // that would break it.
        timelineStores.removeAll()
        albumStoreCache = nil
        collectionsStores.removeAll()
        sharedRecentlyDeleted = [:]
        sharedRecentlyDeletedAsked = nil
        sharedRecentlyDeletedChanges += 1
        serverCapabilities = nil
        self.client = client
        NetworkLocality.shared.ask = { [weak client] in _ = try? await client?.health() }
        // Weak at the outer hop, as `ConnectionMonitor.start` does: the
        // closure lives as long as the client.
        Task { [weak self] in
            await client.observeRefusedSignIn {
                Task { @MainActor in
                    await self?.checkSignIn()
                }
            }
            await client.observeWrites { path in
                Task { @MainActor in
                    guard let self else { return }
                    self.noteWrite(path)
                }
            }
            await client.observeRecentlyDeleted { spaceID, change in
                Task { @MainActor in
                    self?.collectionsStores[spaceID]?.recentlyDeletedChanged(by: change)
                    self?.sharedRecentlyDeletedChanged(in: spaceID, by: change)
                }
            }
        }
        self.loader = ThumbnailLoader(
            client: client, diskLimitBytes: CacheSettings.limit.bytes
        )
        self.user = me.user
        // The server is the authority on who you are; a restored session had
        // only whatever name was typed at onboarding, or none at all.
        self.displayName = me.user.displayName
        self.spaces = me.spaces
        self.selectedSpace = me.spaces.first { $0.kind == .personal } ?? me.spaces.first
        self.phase = .connected
        SessionSnapshotStore.save(me)
        // Covers the invite path and re-confirms on every restore, so the
        // remembered address stays whatever last actually worked.
        rememberSignInFields()
        Task { await loadCapabilities() }
    }

    /// Signs in with a DSM account. The password is sent once and then cleared
    /// from memory; only the returned token is kept.
    func signInWithDSM() async {
        guard let url = composedURL else {
            phase = .failed("Enter the address of your NAS.")
            return
        }
        let username = dsmUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty, !dsmPassword.isEmpty else {
            phase = .failed("Enter your DSM username and password.")
            return
        }

        phase = .connecting
        let client = FrameStationClient(
            configuration: .init(baseURL: url), session: InstrumentedSession.shared
        )
        do {
            let response = try await client.signInWithDSM(
                DSMLoginRequest(
                    username: username,
                    password: dsmPassword,
                    deviceName: deviceName,
                    platform: currentPlatform,
                    otpCode: dsmOTPCode.isEmpty ? nil : dsmOTPCode
                )
            )
            dsmPassword = ""
            dsmOTPCode = ""
            needsTwoFactor = false
            persist(.init(serverURL: url, token: response.token))

            // Through the same door as every other way in. This used to repeat
            // `adopt` by hand and had drifted from it: it never remembered the
            // session, so the first launch after signing in with DSM that
            // couldn't reach the NAS showed the sign-in form instead of the
            // library already on the phone — and its thumbnail cache ignored
            // the size chosen in Settings until the next launch.
            adopt(
                client: client,
                me: MeResponse(
                    user: response.user, deviceID: response.deviceID, spaces: response.spaces
                )
            )
        } catch {
            // DSM asking for a code isn't a failed sign-in, it's an unfinished
            // one — so the password survives and only the code is still needed.
            // Clearing it would make every retry a full re-type.
            let reason = error.localizedDescription
            if reason.localizedCaseInsensitiveContains("two-step") {
                needsTwoFactor = true
            } else {
                dsmPassword = ""
                dsmOTPCode = ""
            }
            phase = .failed(reason)
        }
    }

    func connect() async {
        guard let url = composedURL else {
            phase = .failed("Enter the address of your NAS.")
            return
        }

        phase = .connecting
        let client = FrameStationClient(
            configuration: .init(baseURL: url), session: InstrumentedSession.shared
        )

        do {
            let code = inviteCode.trimmingCharacters(in: .whitespaces).uppercased()
            if !code.isEmpty {
                let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else {
                    phase = .failed("Enter your name — it's what your family sees on photos you share.")
                    return
                }
                _ = try await client.redeemInvite(
                    RedeemInviteRequest(
                        code: code,
                        displayName: name,
                        deviceName: deviceName,
                        platform: currentPlatform
                    )
                )
            }

            let me = try await client.me()
            if let token = await client.currentToken {
                persist(.init(serverURL: url, token: token))
            }
            adopt(client: client, me: me)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Refresh library names and membership from /me.
    func refreshSpaces() async {
        guard let client else { return }
        do {
            let me = try await client.me()
            spaces = me.spaces
        } catch {
            // Leave the existing list alone — a transient failure shouldn't
            // empty the switcher.
        }
    }

    var sharedSpaces: [SpaceDTO] { spaces.filter { $0.kind == .shared } }

    /// One store per space, kept for as long as the session is.
    ///
    /// This used to build a fresh `TimelineStore` on every call, and
    /// `TimelineView` asks on every appearance — which inside a `TabView` means
    /// every single tab switch. So leaving Photos and coming back threw the
    /// whole library away and fetched it again: `items` to zero, every cell
    /// rebuilt, every thumbnail re-requested, the grid visibly reassembling
    /// itself. A log from his phone caught it happening **eight times in three
    /// minutes** of ordinary use, across his personal library and a shared one.
    ///
    /// Keeping them also keeps what the store has learned — which buckets are
    /// loaded, and the zoom the user chose — so returning to a tab returns you
    /// to the library you left rather than to a spinner.
    ///
    /// Cleared on `signOut`, with everything else that must not outlive the
    /// session that fetched it.
    ///
    /// Keyed by where the timeline comes from, so All Photos is a store of its
    /// own beside the personal library's: switching between them keeps each
    /// one's days, and switching back is instant.
    private var timelineStores: [TimelineSource: TimelineStore] = [:]

    func timelineStore(for space: SpaceDTO) -> TimelineStore? {
        timelineStore(for: .library(space.id))
    }

    /// `zoom` is the density a store made now opens at; one already made keeps
    /// its own.
    func timelineStore(for source: TimelineSource, zoom: TimelineZoom = .day) -> TimelineStore? {
        guard let client else { return nil }
        if let existing = timelineStores[source] { return existing }
        let store = TimelineStore(client: client, source: source, zoom: zoom)
        timelineStores[source] = store
        return store
    }

    /// Moves each time the NAS accepts a change made from this device that a
    /// grid shows or the Albums page counts: a photo trashed, restored or
    /// deleted for good, an album or its photos changed, an upload landed.
    /// See `FollowsOwnChanges`.
    ///
    /// `changeCursor` alone left those counts behind. It only moves while the
    /// Photos grid is on screen to follow the library, so restoring a photo
    /// from Recently Deleted, or taking one out of an album, came back to the
    /// old numbers. Some of these never reach the library's change log at all:
    /// an album's photos and a photo deleted for good are not the timeline's
    /// business.
    private(set) var libraryRevision = 0

    /// Moves with `libraryRevision` for every change but an upload landing:
    /// the ones somebody makes by hand. An album made, renamed or added to, a
    /// photo trashed or marked a favorite.
    ///
    /// The Albums page holds its covers still while it's on screen and takes
    /// what the NAS sends next once it isn't (`CollectionsStore.take`). A
    /// change made here is the exception, because whoever made it is waiting
    /// to see it. A backup isn't: its photos land one after another whether
    /// or not anyone is looking, and the page used to change in front of you
    /// with each one.
    ///
    /// Not observed. Only the stores read it, as they ask the NAS, and nothing
    /// should redraw because it moved.
    @ObservationIgnored private(set) var editRevision = 0

    /// Which writes count. Everything under a library or an album, and an
    /// upload once committed, but not what a curation pass reports about the
    /// photos it looked at: that arrives in batches all the time it runs, and
    /// changes nothing on the page until the NAS has decided something.
    ///
    /// Nor an answer to "Is this Emma?". Those come a second or two apart,
    /// and each one reloaded the page underneath; that page asks again once,
    /// when the questions close (`PersonView`).
    private func noteWrite(_ path: String) {
        let landed = path.contains("/v1/uploads/") && path.hasSuffix("/commit")
        let changesLibrary = (path.contains("/v1/spaces") && !path.contains("/curation/")
                && !(path.contains("/people/") && path.hasSuffix("/suggestions")))
            // An exclusion is a hand edit, unlike the automatic readings.
            || path.hasSuffix("/curation/social/exclusions")
            || path.contains("/v1/albums")
            || landed
        guard changesLibrary else { return }
        libraryRevision &+= 1
        if !landed { editRevision &+= 1 }
    }

    /// How far into a library's changes the grid has followed it. Nil until
    /// the library has a timeline.
    ///
    /// For the pages that draw from the same library and keep what they
    /// fetched: once this has moved past what they were answered at, they are
    /// behind the grid. A photo trashed, a favorite, a backup landing — each
    /// moves it.
    ///
    /// For your own library, All Photos counts too: its cursor is a point in
    /// the same sequence (the NAS numbers every library's changes in one), and
    /// while the Photos grid shows All, that is the store following along.
    /// The Albums page takes in the family's photos, so a change there is one
    /// it wants to hear about anyway.
    func changeCursor(for spaceID: UUID) -> Int64? {
        let own = timelineStores[.library(spaceID)]?.cursor
        guard let all = timelineStores[.allLibraries(personal: spaceID)]?.cursor else { return own }
        return max(own ?? all, all)
    }

    /// The Albums page's two stores, kept here for the reason `timelineStores`
    /// is.
    ///
    /// The page owned them itself and built new ones every time its tab was
    /// shown. So switching to Albums drew the page without the hero, the
    /// shelves, the trips and the occasions, and they arrived a moment later on
    /// top, pushing the rest down: the flicker. Kept here, they outlive the
    /// page, and they can be filled before it is first opened. See
    /// `RootTabView`'s prefetch.
    ///
    /// Kept also means kept between visits, so neither asks again on every
    /// one. They ask when the library has moved on since they were answered
    /// (`changeCursor`), when an album is edited, or after a minute.
    ///
    /// Not observed: nothing draws from the cache itself, and the page creates
    /// entries while it is being built, which must not count as a change.
    @ObservationIgnored private var albumStoreCache: AlbumStore?
    @ObservationIgnored private var collectionsStores: [UUID: CollectionsStore] = [:]

    func albumStore() -> AlbumStore {
        if let existing = albumStoreCache { return existing }
        let store = AlbumStore(session: self)
        albumStoreCache = store
        return store
    }

    /// The People page's list for a space, if a page has asked for it. Only
    /// reads: unlike `collectionsStore(for:)` it never makes a store, so a
    /// view body may ask.
    func everyoneKnown(in spaceID: UUID) -> [PersonSummary]? {
        collectionsStores[spaceID]?.everyone
    }

    func collectionsStore(for spaceID: UUID) -> CollectionsStore {
        if let existing = collectionsStores[spaceID] { return existing }
        let store = CollectionsStore(session: self, spaceID: spaceID)
        collectionsStores[spaceID] = store
        return store
    }

    /// How many deleted photos each shared library and shared album is holding.
    /// Recently Deleted shows them with your own library's, so its card counts
    /// them too. The NAS counts only your own library's on the Albums page.
    private(set) var sharedRecentlyDeleted: [UUID: Int] = [:]
    /// When they were last asked for, and how often this device has changed
    /// them, so an answer from before a change doesn't undo it.
    @ObservationIgnored private var sharedRecentlyDeletedAsked: Date?
    @ObservationIgnored private var sharedRecentlyDeletedChanges = 0

    /// Asks for them, behind an answer with the Albums page. Once a minute at
    /// the most unless someone pulled the page down: a backup landing while
    /// it's up asks for the page again and again.
    func countSharedRecentlyDeleted(explicit: Bool) {
        if !explicit, let asked = sharedRecentlyDeletedAsked, Date().timeIntervalSince(asked) < 60 {
            return
        }
        sharedRecentlyDeletedAsked = Date()
        let changes = sharedRecentlyDeletedChanges
        Task {
            // Which albums are shared with you, which the page asks for too.
            await albumStore().refreshIfStale()
            let libraries = recentlyDeletedLibraries.filter { $0.kind == .shared }
            let results = await recentlyDeleted(in: libraries)
            guard changes == sharedRecentlyDeletedChanges else {
                // Counted again with the page's next answer.
                sharedRecentlyDeletedAsked = nil
                return
            }
            var counts: [UUID: Int] = [:]
            for library in libraries {
                counts[library.id] = (try? results[library.id]?.get().count)
                    ?? sharedRecentlyDeleted[library.id]
            }
            if sharedRecentlyDeleted != counts { sharedRecentlyDeleted = counts }
        }
    }

    /// What Recently Deleted holds, for its card: `page`'s count, of your own
    /// library, and the shared ones'.
    func recentlyDeletedCount(on page: CollectionsResponse?) -> Int {
        (page?.recentlyDeleted?.count ?? 0) + sharedRecentlyDeleted.values.reduce(0, +)
    }

    /// The shared ones as Recently Deleted itself just found them.
    func counted(recentlyDeleted found: [UUID: [TimelineItem]]) {
        sharedRecentlyDeletedAsked = Date()
        sharedRecentlyDeletedChanges += 1
        let counts = found.filter { $0.key != personalSpace?.id }.mapValues(\.count)
        if sharedRecentlyDeleted != counts { sharedRecentlyDeleted = counts }
    }

    /// As `CollectionsStore.recentlyDeletedChanged`, for the shared ones.
    private func sharedRecentlyDeletedChanged(in spaceID: UUID, by change: Int) {
        guard spaceID != personalSpace?.id else { return }
        sharedRecentlyDeletedChanges += 1
        sharedRecentlyDeleted[spaceID] = max(0, (sharedRecentlyDeleted[spaceID] ?? 0) + change)
    }

    /// Whose analysis the Albums page and search are built from changed:
    /// the NAS preview went on or off. The library didn't change, so nothing
    /// in its change log says so; the Albums page asks again on its next
    /// visit.
    func albumsSourceChanged() {
        for store in collectionsStores.values { store.expire() }
    }

    /// A shared library, or an album shared with you, that a tapped
    /// notification asked to open. `RootTabView` opens it, in Albums where
    /// both live, and clears this.
    var pendingLibrary: UUID?

    /// Where a tapped notification or inbox row points: a shared library, or
    /// an album shared with you, opened in Albums. Your own library is the
    /// Photos tab already, so it's only chosen.
    func openShared(_ spaceID: UUID) async {
        await refreshSpaces()
        if let match = spaces.first(where: { $0.id == spaceID }) {
            selectedSpace = match
            if match.kind == .shared {
                pendingLibrary = spaceID
            }
            return
        }
        // An album shared with you keeps its photos in a space of its own,
        // which is never one of your libraries.
        let albums = albumStore()
        await albums.refresh()
        if albums.sharedWithPeople.contains(where: { $0.spaceID == spaceID }) {
            pendingLibrary = spaceID
        }
    }

    // MARK: - Device identity

    private var currentPlatform: Platform {
        #if os(tvOS)
        return .tvos
        #elseif os(macOS)
        return .macos
        #elseif os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? .ipados : .ios
        #endif
    }

    private var deviceName: String {
        #if os(iOS) || os(tvOS)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }

}

#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
