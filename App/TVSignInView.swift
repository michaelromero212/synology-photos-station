#if os(tvOS)
import FrameStationKit
import SwiftUI

/// Signing in on an Apple TV: the app's name on the left, the form on the
/// right, laid out as ReelStation's is so the two feel like one family.
///
/// Everything but the password is filled in from last time — the address, the
/// port, HTTPS, the username and which way you sign in. See
/// `AppSession.rememberSignInFields`.
///
/// The fields hold their own text and hand it to the session on Sign In. The
/// television's keyboard is a screen of its own, and it closes if the view
/// behind it is rebuilt while someone is typing.
struct TVSignInView: View {
    @Bindable var session: AppSession

    @State private var host = ""
    @State private var port = ""
    @State private var useHTTPS = true
    @State private var usesInvite = false
    @State private var username = ""
    @State private var password = ""
    @State private var code = ""
    @State private var name = ""
    @State private var invite = ""
    @State private var didSeed = false
    /// Somebody has signed in here before, so only the password is missing.
    @State private var isReturning = false

    @FocusState private var focus: Field?
    private enum Field: Hashable {
        case host, port, username, password, code, name, invite, submit
    }

    var body: some View {
        HStack(spacing: 0) {
            branding
            form
        }
        .background(Color.black.ignoresSafeArea())
        // White type on black whatever the television is set to: the left half
        // is a dark picture either way.
        .environment(\.colorScheme, .dark)
        .onAppear(perform: seed)
        .onChange(of: session.phase) { _, phase in
            guard case .failed = phase else { return }
            // As the session does: a refused password is typed again, while
            // one that only needs its code is kept to go with it.
            password = session.dsmPassword
            focus = asksForCode ? .code : (usesInvite ? .invite : .password)
        }
    }

    private func seed() {
        guard !didSeed else { return }
        didSeed = true
        host = session.host
        port = session.port
        useHTTPS = session.useHTTPS
        usesInvite = !session.useDSMLogin
        username = session.dsmUsername
        name = session.displayName
        isReturning = !host.isEmpty && (usesInvite || !username.isEmpty)
        focus = isReturning ? (usesInvite ? .invite : .password) : .host
    }

    // MARK: Left

    private var branding: some View {
        ZStack {
            LinearGradient(
                colors: [Color.accentColor.opacity(0.55), .black],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            VStack(spacing: 28) {
                AppMark(size: 180)
                    .shadow(radius: 24, y: 12)
                Text("FrameStation")
                    .font(.system(size: 64, weight: .bold))
                    .foregroundStyle(.white)
                Text("Your family's photo library,\nbeautifully on Apple TV.")
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
            }
            .padding(60)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Right

    private var form: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(isReturning ? "Welcome back" : "Connect your NAS")
                .font(.system(size: 48, weight: .bold))
            Text(usesInvite
                ? "Sign in with your invite code."
                : "Sign in with your Synology account.")
                .font(.title3)
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            TVField("NAS name or IP", text: $host, placeholder: "NAS name or IP")
                .focused($focus, equals: .host)

            // The port did its job if DSM has got as far as asking for a code,
            // and the screen hasn't the height for both.
            if !asksForCode {
                HStack(alignment: .bottom, spacing: 24) {
                    TVField("Port", text: $port, placeholder: "Port")
                        .focused($focus, equals: .port)
                        .frame(maxWidth: 260)
                    Button {
                        useHTTPS.toggle()
                    } label: {
                        Label("HTTPS", systemImage: useHTTPS ? "lock.fill" : "lock.open")
                        Text(useHTTPS ? "On" : "Off").foregroundStyle(.secondary)
                    }
                    .accessibilityValue(useHTTPS ? "On" : "Off")
                    Spacer(minLength: 0)
                }
            }

            if usesInvite {
                TVField("Your name", text: $name, placeholder: "Your name")
                    .focused($focus, equals: .name)
                TVField("Invite code", text: $invite, placeholder: "Invite code")
                    .focused($focus, equals: .invite)
            } else {
                TVField("Username", text: $username, placeholder: "Username")
                    .textContentType(.username)
                    .focused($focus, equals: .username)
                TVField("Password", text: $password, placeholder: "Password", isSecure: true)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                // Only once DSM has asked, as on the other devices.
                if asksForCode {
                    TVField("Two-factor code", text: $code, placeholder: "Two-factor code")
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .focused($focus, equals: .code)
                }
            }

            Button(action: submit) {
                HStack(spacing: 16) {
                    if isBusy { ProgressView() }
                    Text(isBusy ? "Signing in…" : "Sign In").font(.headline)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSubmit)
            .focused($focus, equals: .submit)
            .padding(.top, 8)

            if !asksForCode {
                Button(usesInvite ? "Use a Synology account" : "Use an invite code") {
                    usesInvite.toggle()
                    // To the first thing left to type; the focus otherwise
                    // went back up to the address.
                    focus = usesInvite
                        ? (name.isEmpty ? .name : .invite)
                        : (username.isEmpty ? .username : .password)
                }
                .font(.callout)
                .disabled(isBusy)
            }

            status
        }
        .frame(maxWidth: 760, alignment: .leading)
        .padding(.horizontal, 80)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
    }

    @ViewBuilder
    private var status: some View {
        if case .failed(let reason) = session.phase {
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .lineLimit(3)
        } else if session.phase == .disconnected, let notice = session.signedOutNotice {
            Label(notice, systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var asksForCode: Bool { session.needsTwoFactor && !usesInvite }

    private var isBusy: Bool { session.phase == .connecting }

    private var canSubmit: Bool {
        func filled(_ text: String) -> Bool {
            !text.trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard !isBusy, filled(host) else { return false }
        return usesInvite
            ? filled(name) && filled(invite)
            : filled(username) && !password.isEmpty
    }

    private func submit() {
        guard canSubmit else { return }
        session.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        session.port = typedPort.isEmpty ? String(AppSession.defaultPort) : typedPort
        session.useHTTPS = useHTTPS
        session.useDSMLogin = !usesInvite
        Task {
            if usesInvite {
                session.displayName = name
                session.inviteCode = invite
                await session.connect()
            } else {
                session.dsmUsername = username
                session.dsmPassword = password
                session.dsmOTPCode = code
                await session.signInWithDSM()
            }
        }
    }
}

/// A field with its name above it, big enough to read from the couch.
///
/// The placeholder is the field's name over again because the television's
/// keyboard, a screen of its own, shows it as the title.
private struct TVField: View {
    let label: String
    @Binding var text: String
    let placeholder: String
    let isSecure: Bool

    init(_ label: String, text: Binding<String>, placeholder: String, isSecure: Bool = false) {
        self.label = label
        self._text = text
        self.placeholder = placeholder
        self.isSecure = isSecure
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label.uppercased())
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Group {
                if isSecure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.plain)
            // Said outright: left to the default, what was typed came back from
            // the keyboard screen in tiny letters.
            .font(.body)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityLabel(label)
        }
    }
}
#endif
