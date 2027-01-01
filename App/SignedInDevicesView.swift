import FrameStationAPI
import FrameStationKit
import SwiftUI

/// Where this account is signed in, and a way to end it anywhere else.
///
/// For the phone left in a taxi, mostly. Before this, the only thing that
/// stopped a device using the library was someone signing out on it.
///
/// Shown only where the NAS can do it: see `ServerCapability.signedInDevices`.
struct SignedInDevicesView: View {
    let session: AppSession

    /// Nil until the NAS has answered. This device is first.
    @State private var devices: [SignedInDeviceDTO]?
    @State private var loadError: String?
    @State private var confirming: Ending?
    @State private var isWorking = false
    @State private var failure: String?

    /// What's about to be signed out.
    private enum Ending {
        case device(SignedInDeviceDTO)
        case others
    }

    private var current: SignedInDeviceDTO? { devices?.first(where: \.isCurrent) }
    private var others: [SignedInDeviceDTO] { (devices ?? []).filter { !$0.isCurrent } }

    var body: some View {
        page
            .screenTitle("Signed-In Devices")
            // The floating tab bar is drawn over this — see `FloatingTabBar`.
            .floatingTabBarClearance()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await load() }
            #endif
            .task { await load() }
            .alert(
                confirmationTitle,
                isPresented: Binding(
                    get: { confirming != nil }, set: { if !$0 { confirming = nil } }
                ),
                presenting: confirming
            ) { ending in
                Button("Sign Out", role: .destructive) { Task { await end(ending) } }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("It will need your Synology password to use FrameStation again.")
            }
            .alert(
                "Couldn't Sign Out",
                isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
    }

    private var confirmationTitle: String {
        switch confirming {
        case .device(let device): "Sign out \(device.name)?"
        case .others: "Sign out all other devices?"
        case nil: ""
        }
    }

    #if os(tvOS)
    private enum Row: Hashable { case device(UUID), others }
    @FocusState private var focused: Row?

    private var page: some View {
        TVSettingsPage(hint: hint) {
            VStack(spacing: 20) {
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 120, weight: .light))
                    .foregroundStyle(.secondary)
                Text("Signed-In Devices")
                    .font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Text(session.displayName)
                    .foregroundStyle(.secondary)
            }
        } rows: {
            if devices == nil {
                if let loadError {
                    TVSettingsGroup(title: loadError) {
                        Button { Task { await load() } } label: { TVSettingsLabel(title: "Try Again") }
                            .contentButton(.setting)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity).remoteStop()
                }
            } else {
                // In the middle while they fit, like the other pages of
                // settings, and scrolled when there are more.
                GeometryReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 40) { rows }
                            .padding(.vertical, 40)
                            .frame(minHeight: proxy.size.height)
                    }
                    .scrollClipDisabled()
                }
            }
        }
    }

    @ViewBuilder
    private var rows: some View {
        if let current {
            TVSettingsGroup(title: "This Apple TV") {
                // Nothing to press. It's somewhere for the remote to be when
                // there are no others.
                Button {} label: {
                    TVSettingsLabel(title: current.name, symbol: "checkmark")
                }
                .contentButton(.setting)
                .focused($focused, equals: .device(current.id))
            }
        }
        if !others.isEmpty {
            TVSettingsGroup(title: "Other Devices") {
                ForEach(others) { device in
                    Button { confirming = .device(device) } label: {
                        TVSettingsLabel(title: device.name, value: device.lastUsed)
                    }
                    .contentButton(.setting)
                    .focused($focused, equals: .device(device.id))
                }
            }
        }
        if others.count > 1 {
            TVSettingsGroup {
                Button { confirming = .others } label: {
                    TVSettingsLabel(title: "Sign Out All Other Devices")
                }
                .contentButton(.setting)
                .focused($focused, equals: .others)
            }
        }
    }

    private var hint: String {
        switch focused {
        case .device(let id):
            guard let device = devices?.first(where: { $0.id == id }) else { return "" }
            return device.isCurrent
                ? "Signed in \(SignedInDeviceDTO.day(device.signedInAt)). To sign this one out, go back to More."
                : "\(device.kind), signed in \(SignedInDeviceDTO.day(device.signedInAt)). Select it to sign it out."
        case .others:
            return "Ends access to your library everywhere but this Apple TV. Nothing is deleted."
        case nil:
            return ""
        }
    }
    #else
    @ViewBuilder
    private var page: some View {
        if devices == nil {
            if let loadError {
                ContentUnavailableView {
                    Label("Couldn't Load Your Devices", systemImage: "exclamationmark.icloud")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            #if os(macOS)
            Form { sections }.formStyle(.grouped)
            #else
            List { sections }
            #endif
        }
    }

    @ViewBuilder
    private var sections: some View {
        if let current {
            Section("This Device") { row(current) }
        }
        Section {
            if others.isEmpty {
                Text("You aren't signed in anywhere else.").foregroundStyle(.secondary)
            }
            ForEach(others) { row($0) }
        } header: {
            Text("Other Devices")
        } footer: {
            Text(
                "Signing out a device ends its access to your library right away. "
                + "Nothing is deleted from the NAS."
            )
        }
        if others.count > 1 {
            Section {
                Button("Sign Out All Other Devices", role: .destructive) { confirming = .others }
                    .disabled(isWorking)
            }
        }
    }

    private func row(_ device: SignedInDeviceDTO) -> some View {
        HStack(spacing: 14) {
            Image(systemName: device.symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                // One width, so the names line up whatever the devices are.
                .frame(width: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                // One line where it fits. On an iPhone, two dates with their
                // years don't, and the dot was left at the end of the first.
                ViewThatFits(in: .horizontal) {
                    Text(device.isCurrent ? device.signedIn : "\(device.lastUsed) · \(device.signedIn)")
                    Text("\(device.lastUsed)\n\(device.signedIn)")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            if !device.isCurrent {
                // Borderless, so the button is what's pressed and not the row.
                Button("Sign Out") { confirming = .device(device) }
                    .buttonStyle(.borderless)
                    .tint(.red)
                    .disabled(isWorking)
                    .accessibilityLabel("Sign Out \(device.name)")
            }
        }
        .padding(.vertical, 4)
    }
    #endif

    private func load() async {
        guard let client = session.client else { return }
        loadError = nil
        do {
            devices = try await client.signedInDevices()
        } catch {
            // What's already listed stays. Only a first load has nothing to
            // show but this.
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func end(_ ending: Ending) async {
        guard let client = session.client, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            switch ending {
            case .device(let device): try await client.signOutDevice(device.id)
            case .others: try await client.signOutOtherDevices()
            }
        } catch FrameStationClientError.http(status: 404, reason: _) {
            // Signed out already, there or from a third device. The list below
            // says so.
        } catch {
            failure = error.localizedDescription
            return
        }
        withAnimation {
            switch ending {
            case .device(let device): devices?.removeAll { $0.id == device.id }
            case .others: devices?.removeAll { !$0.isCurrent }
            }
        }
        await load()
    }
}

private extension SignedInDeviceDTO {
    var symbol: String {
        switch platform {
        case .ios: "iphone"
        case .ipados: "ipad"
        case .macos: "laptopcomputer"
        case .tvos: "appletv"
        }
    }

    var kind: String {
        switch platform {
        case .ios: "iPhone"
        case .ipados: "iPad"
        case .macos: "Mac"
        case .tvos: "Apple TV"
        }
    }

    var signedIn: String { "Signed in \(Self.day(signedInAt))" }

    /// The NAS notes this every five minutes at most, so anything closer than
    /// two of those is now.
    var lastUsed: String {
        guard let lastSeenAt else { return "Not used yet" }
        if Date.now.timeIntervalSince(lastSeenAt) < 600 { return "Active now" }
        return "Last used \(Self.day(lastSeenAt))"
    }

    /// "today", "yesterday", "Dec 3", and with the year once it's another one.
    static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "today" }
        if calendar.isDateInYesterday(date) { return "yesterday" }
        let sameYear = calendar.isDate(date, equalTo: .now, toGranularity: .year)
        return date.formatted(
            sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year()
        )
    }
}
