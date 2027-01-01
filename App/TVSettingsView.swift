#if os(tvOS)
import FrameStationAPI
import FrameStationKit
import SwiftUI

/// A page of settings on a television, laid out as the Apple TV's own are:
/// what the page is on the left, and its settings down the right.
///
/// The phone's list was drawn here before. On a television it put a red symbol
/// against every name, ran each explanation under its row in small type, and
/// dropped the names of the two pickers altogether.
struct TVSettingsPage<About: View, Rows: View>: View {
    /// What the setting with the remote on it does.
    let hint: String
    @ViewBuilder let about: About
    @ViewBuilder let rows: Rows

    var body: some View {
        HStack(alignment: .center, spacing: 90) {
            VStack(spacing: 44) {
                about
                Text(hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    // Room for the longest, so that the page above it stays put
                    // as the remote goes down the settings.
                    .frame(height: 190, alignment: .top)
                    .animation(.easeOut(duration: 0.2), value: hint)
            }
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 40) { rows }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .focusSection()
        }
    }
}

/// A few settings under a name.
struct TVSettingsGroup<Rows: View>: View {
    var title: String?
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 32)
                    .accessibilityAddTraits(.isHeader)
            }
            rows
        }
    }
}

/// One setting: its name, and what it's set to.
struct TVSettingsLabel: View {
    let title: String
    var value: String?
    /// A chevron where it opens something, a check on the one chosen.
    var symbol: String?

    var body: some View {
        HStack(spacing: 18) {
            Text(title).lineLimit(1)
            Spacer(minLength: 24)
            if let value {
                Text(value).foregroundStyle(.secondary).lineLimit(1)
            }
            if let symbol {
                Image(systemName: symbol)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.body)
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity)
        .frame(height: 86)
        .contentShape(Rectangle())
    }
}

/// More, on a television.
struct TVMoreView: View {
    @Bindable var session: AppSession

    @State private var autoPlay = PlaybackSettings.autoPlayNextVideo
    @State private var quality = PlaybackSettings.videoQuality
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.default

    private enum Row: Hashable { case autoPlay, quality, appearance, cache, devices, signOut }
    @FocusState private var focused: Row?
    /// The setting the remote was on last. It's what the page explains while
    /// that setting's menu is up, which has the remote then.
    @State private var explained: Row?

    var body: some View {
        TVSettingsPage(hint: hint) {
            VStack(spacing: 34) {
                AppMark(size: 230)
                VStack(spacing: 8) {
                    Text(session.displayName).font(.title2.weight(.bold))
                    if let host = session.serverHost {
                        Text(host).foregroundStyle(.secondary)
                    }
                    Text("FrameStation \(Bundle.appVersion)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            }
        } rows: {
            TVSettingsGroup(title: "Playback") {
                Button {
                    autoPlay.toggle()
                    PlaybackSettings.autoPlayNextVideo = autoPlay
                } label: {
                    TVSettingsLabel(title: "Auto Play Next Video", value: autoPlay ? "On" : "Off")
                }
                .contentButton(.setting)
                .focused($focused, equals: .autoPlay)

                choice("Playback Quality", of: VideoQualityPreference.allCases, chosen: quality, title: \.title) {
                    quality = $0
                    PlaybackSettings.videoQuality = $0
                }
                .focused($focused, equals: .quality)
            }
            TVSettingsGroup(title: "App") {
                choice("Appearance", of: AppAppearance.allCases, chosen: appearance, title: \.title) {
                    appearance = $0
                }
                .focused($focused, equals: .appearance)

                NavigationLink {
                    CacheManagementView(session: session)
                } label: {
                    TVSettingsLabel(title: "Cache Management", symbol: "chevron.right")
                }
                .contentButton(.setting)
                .focused($focused, equals: .cache)
            }
            TVSettingsGroup(title: "Account") {
                if session.supports(ServerCapability.signedInDevices) {
                    NavigationLink {
                        SignedInDevicesView(session: session)
                    } label: {
                        TVSettingsLabel(title: "Signed-In Devices", symbol: "chevron.right")
                    }
                    .contentButton(.setting)
                    .focused($focused, equals: .devices)
                }
                Button { session.signOut() } label: { TVSettingsLabel(title: "Sign Out") }
                    .contentButton(.setting)
                    .focused($focused, equals: .signOut)
            }
        }
        .onChange(of: focused) { _, row in if let row { explained = row } }
    }

    private var hint: String {
        switch explained {
        case .autoPlay:
            "When a video ends, continue to the next one, even on another day. "
                + "Turn this off to play only the video you opened."
        case .quality: quality.detail
        case .appearance: "Dark keeps the interface out of the way of your photos."
        case .cache: "How much of your library this Apple TV keeps, so it opens quickly."
        case .devices: "Where your account is signed in. Sign out one you've lost or no longer use."
        case .signOut: "You'll need your Synology password to sign in again."
        case nil: ""
        }
    }

    private func choice<Option: Identifiable & Hashable>(
        _ name: String, of options: [Option], chosen: Option, title: KeyPath<Option, String>,
        choose: @escaping (Option) -> Void
    ) -> some View {
        Menu {
            Picker(name, selection: Binding(get: { chosen }, set: choose)) {
                ForEach(options) { Text($0[keyPath: title]).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            TVSettingsLabel(title: name, value: chosen[keyPath: title], symbol: "chevron.up.chevron.down")
        }
        .menuStyle(.button)
        .contentButton(.setting)
    }
}
#endif
