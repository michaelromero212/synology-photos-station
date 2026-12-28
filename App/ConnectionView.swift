import FrameStationAPI
import FrameStationKit
import SwiftUI

/// First-run connection. Replaced by real onboarding (Bonjour discovery,
/// Keychain persistence, LAN/remote race) alongside the backup engine in M5.
struct ConnectionView: View {
    @Bindable var session: AppSession
    #if !os(tvOS)
    @State private var showAdvanced = false
    /// The field being typed in. See `firstEmptyField`.
    @FocusState private var focus: FieldKind?
    #endif

    var body: some View {
        #if os(tvOS)
        TVSignInView(session: session)
        #else
        form
        #endif
    }

    #if !os(tvOS)
    private var form: some View {
        VStack(spacing: 22) {
            VStack(spacing: 8) {
                AppMark(size: 88)
                Text("FrameStation")
                    .font(.largeTitle.weight(.semibold))
                Text("Your family's photo library, on your NAS.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            // One grouped block of rows with hairlines between them, the way
            // Synology's own sign-in reads, rather than a stack of separate
            // bordered boxes.
            VStack(spacing: 0) {
                field("Hostname or IP", text: $session.host, kind: .host)
                Divider().padding(.leading, 2)
                field("Username", text: $session.dsmUsername, kind: .username)
                Divider().padding(.leading, 2)
                secureField("Password", text: $session.dsmPassword)
                // Appears only after DSM has asked. Two-step is off for
                // most accounts, and a permanently visible code field reads
                // as something you've forgotten to fill in.
                if session.needsTwoFactor {
                    Divider().padding(.leading, 2)
                    field(
                        "Six-digit code", text: $session.dsmOTPCode, kind: .otp
                    )
                }
                Divider().padding(.leading, 2)

                Toggle("HTTPS", isOn: $session.useHTTPS)
                    .font(.body.weight(.semibold))
                    .padding(.vertical, 12)
            }
            .frame(maxWidth: 420)

            Button("Sign In") { submit() }
            .buttonStyle(SignInButtonStyle())
            .frame(maxWidth: 420)
            .disabled(session.phase == .connecting || session.host.trimmingCharacters(in: .whitespaces).isEmpty)

            status.frame(minHeight: 60)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The port lives behind the gear rather than on the front screen:
        // almost nobody changes it.
        .overlay(alignment: .bottomLeading) {
            Button { showAdvanced = true } label: {
                Image(systemName: "gearshape.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .padding(24)
        }
        .sheet(isPresented: $showAdvanced) {
            AdvancedConnectionSheet(session: session) { showAdvanced = false }
        }
        // Straight to the first field still to fill: the password, for anyone
        // signing in again, since the address and username are remembered
        // (`AppSession.Remembered`). A moment in, once the screen is in its
        // window; asked for sooner, the focus is dropped.
        //
        // Not over something to read. The keyboard covers the bottom of the
        // screen, where a failed sign-in says why and a deleted account says
        // so, and a reason you can't see is worse than a field you have to
        // tap. After a wrong password the keyboard stays down for the same
        // reason.
        .task {
            try? await Task.sleep(for: .milliseconds(450))
            guard focus == nil, session.phase == .disconnected,
                  session.signedOutNotice == nil else { return }
            focus = firstEmptyField
        }
        // The code field appears only once DSM asks for it, and the code is
        // all that's left to type.
        .onChange(of: session.needsTwoFactor) { _, needed in
            if needed { focus = .otp }
        }
    }

    /// Signs in, from the button or from Return in the last field.
    private func submit() {
        guard session.phase != .connecting,
              !session.host.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        focus = nil
        Task { await session.signInWithDSM() }
    }

    private enum FieldKind { case host, username, password, otp }

    /// Where typing should start: the first field that's empty.
    private var firstEmptyField: FieldKind {
        func blank(_ text: String) -> Bool {
            text.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if blank(session.host) { return .host }
        if blank(session.dsmUsername) { return .username }
        // A code was asked for and the password survived to send with it.
        if session.needsTwoFactor, !session.dsmPassword.isEmpty { return .otp }
        return .password
    }

    /// Return in one field moves to the next, and in the last one signs in.
    private func advance(from kind: FieldKind) {
        switch kind {
        case .host:
            focus = .username
        case .username:
            focus = .password
        case .password where session.needsTwoFactor:
            focus = .otp
        case .password, .otp:
            submit()
        }
    }

    @ViewBuilder
    private func field(
        _ title: String, text: Binding<String>, kind: FieldKind
    ) -> some View {
        TextField(title, text: text)
            .autocorrectionDisabled()
            .focused($focus, equals: kind)
            .submitLabel(kind == .otp ? .go : .next)
            .onSubmit { advance(from: kind) }
            .padding(.vertical, 12)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(kind == .host ? .URL : (kind == .otp ? .numberPad : .default))
            // `.oneTimeCode` is what makes iOS offer the code above the
            // keyboard instead of making someone switch apps to read it.
            .textContentType(
                kind == .username ? .username : (kind == .otp ? .oneTimeCode : nil)
            )
            #endif
    }

    private func secureField(_ title: String, text: Binding<String>) -> some View {
        SecureField(title, text: text)
            .focused($focus, equals: .password)
            .submitLabel(session.needsTwoFactor ? .next : .go)
            .onSubmit { advance(from: .password) }
            .padding(.vertical, 12)
            #if os(iOS)
            .textContentType(.password)
            #endif
    }

    @ViewBuilder
    private var status: some View {
        switch session.phase {
        case .disconnected where session.signedOutNotice != nil:
            Label(session.signedOutNotice ?? "", systemImage: "checkmark.circle.fill")
                .font(.headline)
                .foregroundStyle(.secondary)
        case .launching, .disconnected, .connected:
            EmptyView()
        case .connecting:
            ProgressView()
        case .failed(let reason):
            VStack(spacing: 6) {
                Label("Not connected", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.headline)
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }
    #endif
}

#if !os(tvOS)
/// Full-width capsule, matching the Sign In button on Synology's screen.
struct SignInButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(
                isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.gray),
                in: Capsule()
            )
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// The port.
///
/// Two layouts rather than one, because the iOS one does not survive the trip.
/// A `Form` in a `NavigationStack` is right on a phone, where it fills the
/// screen and the navigation bar carries the title and Done. Presented as a Mac
/// sheet the same code has no size to fill, so it collapses to a cramped box
/// with a navigation bar the platform doesn't draw — the title vanishes and the
/// rows sit in a strip. A Mac sheet has to state its own width, title itself,
/// and put its buttons along the bottom.
struct AdvancedConnectionSheet: View {
    @Bindable var session: AppSession
    let onDone: () -> Void

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 0) {
            Text("Connection Settings")
                .font(.title2.weight(.semibold))
                .padding(.horizontal, 24)
                .padding(.top, 22)
                .padding(.bottom, 16)

            Form {
                Section {
                    TextField("Port", text: $session.port)
                } footer: {
                    Text(
                        "FrameStation listens on port \(String(AppSession.defaultPort)) "
                        + "by default. This is its own port, not DSM's."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        // Stated, because a sheet has no parent to inherit a sensible size
        // from and will otherwise shrink to its tightest content.
        .frame(width: 460)
        #else
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Port") {
                        TextField("Port", text: $session.port)
                            .multilineTextAlignment(.trailing)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                    }
                } footer: {
                    Text("FrameStation listens on port \(String(AppSession.defaultPort)) by default. This is its own port, not DSM's.")
                }
            }
            .navigationTitle("Connection Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                }
            }
        }
        #endif
    }
}
#endif
