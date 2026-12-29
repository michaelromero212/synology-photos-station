#if os(tvOS)
import FrameStationKit
import SwiftUI

/// Signing in on an Apple TV: the app's name on the left, the form on the
/// right, laid out as ReelStation's is so the two feel like one family.
///
/// Everything but the password is filled in from last time — the address, the
/// port, HTTPS and the username. See `AppSession.rememberSignInFields`.
///
/// The fields hold their own text and hand it to the session on Sign In. The
/// television's keyboard is a screen of its own, and it closes if the view
/// behind it is rebuilt while someone is typing.
struct TVSignInView: View {
    @Bindable var session: AppSession

    @State private var host = ""
    @State private var port = ""
    @State private var useHTTPS = true
    @State private var username = ""
    @State private var password = ""
    @State private var code = ""
    @State private var didSeed = false
    /// Somebody has signed in here before, so only the password is missing.
    @State private var isReturning = false

    @FocusState private var focus: Field?
    private enum Field: Hashable {
        case host, port, username, password, code, submit
    }

    var body: some View {
        HStack(spacing: 0) {
            branding
            form
        }
        // Across the whole screen. On the left half alone it stopped at a hard
        // edge down the middle.
        .background {
            LinearGradient(
                stops: [
                    .init(color: Color.accentColor.opacity(0.55), location: 0),
                    .init(color: .black, location: 0.7),
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .background(.black)
            .ignoresSafeArea()
        }
        // White type on black whatever the television is set to: the left half
        // is a dark picture either way.
        .environment(\.colorScheme, .dark)
        .onAppear(perform: seed)
        .onChange(of: session.phase) { _, phase in
            guard case .failed = phase else { return }
            // As the session does: a refused password is typed again, while
            // one that only needs its code is kept to go with it.
            password = session.dsmPassword
            focus = session.needsTwoFactor ? .code : .password
        }
    }

    private func seed() {
        guard !didSeed else { return }
        didSeed = true
        host = session.host
        port = session.port
        useHTTPS = session.useHTTPS
        username = session.dsmUsername
        isReturning = !host.isEmpty && !username.isEmpty
        focus = isReturning ? .password : .host
    }

    // MARK: Left

    private var branding: some View {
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Right

    private var form: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(isReturning ? "Welcome back" : "Connect your NAS")
                .font(.system(size: 48, weight: .bold))
            Text("Sign in with your Synology account.")
                .font(.title3)
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.bottom, 12)

            TVField("NAS name or IP", text: $host, placeholder: "NAS name or IP")
                .focused($focus, equals: .host)

            // The port did its job if DSM has got as far as asking for a code,
            // and the screen hasn't the height for both.
            if !session.needsTwoFactor {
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

            TVField("Username", text: $username, placeholder: "Username")
                .textContentType(.username)
                .focused($focus, equals: .username)
            TVField("Password", text: $password, placeholder: "Password", isSecure: true)
                .textContentType(.password)
                .focused($focus, equals: .password)
            // Only once DSM has asked, as on the other devices.
            if session.needsTwoFactor {
                TVField("Two-factor code", text: $code, placeholder: "Two-factor code")
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .focused($focus, equals: .code)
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

    private var isBusy: Bool { session.phase == .connecting }

    private var canSubmit: Bool {
        func filled(_ text: String) -> Bool {
            !text.trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard !isBusy, filled(host) else { return false }
        return filled(username) && !password.isEmpty
    }

    private func submit() {
        guard canSubmit else { return }
        session.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        session.port = typedPort.isEmpty ? String(AppSession.defaultPort) : typedPort
        session.useHTTPS = useHTTPS
        session.dsmUsername = username
        session.dsmPassword = password
        session.dsmOTPCode = code
        Task { await session.signInWithDSM() }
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
            // The shape the button beside them has. Without the remote on it a
            // field was only its words, with nothing to say it could be typed in.
            // One height for all of them: each came out its own, by what was in it.
            .frame(height: 66)
            .background(.white.opacity(0.1), in: .capsule)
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
