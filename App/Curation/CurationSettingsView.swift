#if os(iOS)
import FrameStationAPI
import FrameStationKit
import SwiftUI

/// Curated albums: the two switches, how far along the library is, and the
/// way to take it all back.
///
/// Two bars, because two readers work through a library: the NAS, around the
/// clock, and the person's own iPhone and iPad, which only get to it while the
/// app is open or overnight on the charger. On a big library the second looks
/// stuck beside the first, so each says what it's for and when it moves, and a
/// line above them says whether there's anything left (`CurationProgress`).
///
/// The settings live on the NAS, so flipping one here flips it on every one of
/// this person's devices. The screen says plainly what leaves the phone,
/// because "AI" on a photo app reads as "uploaded somewhere" until it's told
/// otherwise.
struct CurationSettingsView: View {
    let session: AppSession
    let runner: CurationRunner?

    @State private var settings: CurationSettings?
    /// The NAS's own analysis, for someone it analyzes. Nil hides its section.
    @State private var nas: NASAnalysisStatus?
    @State private var isSaving = false
    @State private var confirmDelete = false
    @State private var confirmPeopleOff = false
    @State private var failure: String?

    var body: some View {
        List {
            Section {
                Toggle("Curate Albums", isOn: binding(for: \.enabled))
                Toggle("Holiday Albums", isOn: binding(for: \.holidays))
            } footer: {
                Text(
                    "This iPhone looks at your photos to find birthdays, beach days, "
                    + "games and holidays for the Albums page. Only what it recognizes, "
                    + "such as \u{201C}beach\u{201D} or \u{201C}cake,\u{201D} goes to your NAS. "
                    + "This iPhone reads the text in your screenshots to find social media posts "
                    + "and sends only the app’s name to your NAS, never the text. "
                    + "Your photos aren't sent anywhere for this, and nothing goes "
                    + "anywhere but your NAS."
                )
            }
            .disabled(settings == nil || isSaving)

            if settings?.enabled == true, let status = runner?.status {
                Section("Progress") {
                    if let progress = CurationProgress(status, device: device) {
                        headline(progress)
                    }
                    if let nas = status.nas {
                        nasRow(nas)
                    }
                    deviceRow(status)
                }
            }

            if let nas, settings?.enabled == true {
                Section {
                    Toggle("Preview Albums from Your NAS", isOn: Binding(
                        get: { nas.preview },
                        set: { value in Task { await setPreview(value) } }
                    ))
                    // From a NAS that has the switch.
                    if let people = nas.people {
                        Toggle("People", isOn: Binding(
                            get: { people },
                            set: { value in
                                if value { Task { await setPeople(true) } } else { confirmPeopleOff = true }
                            }
                        ))
                    }
                } header: {
                    Text("On Your NAS")
                } footer: {
                    Text(
                        "Your NAS also looks at your photos and videos itself, with no "
                        + "internet connection, and puts the people it finds under People "
                        + "on the Albums page. Turn on the preview to see the Albums page "
                        + "and search built only from what it found. Nothing is saved while you "
                        + "preview, and turning it off puts everything back as it was. "
                        + "Turn off People and your NAS stops recognizing faces for you. "
                        + "Faces in photos you add to a shared library can still be "
                        + "recognized for the others in it."
                        + (nas.screenshots == true
                            ? " Your NAS reads the text in your screenshots too, to find social "
                                + "media posts. It keeps only the app’s name, never the text."
                            : "")
                    )
                }
                .disabled(isSaving)
            }

            Section {
                Button("Delete AI Data", role: .destructive) {
                    confirmDelete = true
                }
                .disabled(settings == nil || isSaving)
            } footer: {
                Text(deleteFooter)
            }

            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
        }
        .navigationTitle("Curated Albums")
        // Pushed from More, under the floating tab bar.
        .floatingTabBarClearance()
        .task {
            await load()
            // Both bars move while someone watches: this device's as it reads,
            // and the NAS's by asking again.
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.refreshDelay)
                guard !Task.isCancelled else { break }
                await refresh()
            }
        }
        .alert("Turn Off People?", isPresented: $confirmPeopleOff) {
            Button("Turn Off", role: .destructive) {
                Task { await setPeople(false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Your NAS will forget the people it found, the names and relationships "
                + "you gave them, and what it knows of each face. Turn People back on "
                + "and it looks through your photos again. Faces in photos you add to "
                + "a shared library can still be recognized for the others in it."
            )
        }
        .alert("Delete AI Data?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                Task { await deleteData() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleteMessage)
        }
    }

    /// What Delete AI Data takes, said for whoever is reading. Someone the
    /// NAS analyzes loses the people it found too, and the names they gave
    /// them, so the screen says so.
    private var deleteFooter: String {
        if nas != nil {
            return "Removes everything your devices and your NAS recognized, including "
                + "People and the names you gave them, and turns Curate Albums off. "
                + "Your photos, your albums and any names you gave occasions stay "
                + "as they are."
        }
        return "Removes everything your devices recognized and turns Curate "
            + "Albums off. Your photos, your albums and any names you gave "
            + "occasions stay as they are."
    }

    private var deleteMessage: String {
        if nas != nil {
            return "Everything your devices and your NAS recognized in your photos will "
                + "be removed, including People and the names you gave them, and "
                + "Curate Albums will be turned off."
        }
        return "Everything your devices recognized in your photos will be removed, "
            + "and Curate Albums will be turned off."
    }

    // MARK: - Progress

    /// How often the page asks the NAS again while it's open.
    private static let refreshDelay: Duration = .seconds(30)

    private var device: CurationProgress.Device {
        switch runner?.state ?? .idle {
        case .analyzing: .reading
        case .finished: .finished
        case .unsupported: .unsupported
        case .idle, .waiting, .off: .idle
        }
    }

    private func headline(_ progress: CurationProgress) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            switch progress {
            case .upToDate:
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text("Up to date")
                }
                .font(.headline)
                caption("Everything in your library has been analyzed. New photos are added by themselves.")
            case .analyzing:
                Text("Still analyzing").font(.headline)
                caption("Albums and search already use everything read so far.")
            }
        }
        .padding(.vertical, 4)
        // The line under it starts at the edge, not at the words after the mark.
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        .accessibilityElement(children: .combine)
    }

    /// The NAS's own reading. Its bar is the person's library. What else it has
    /// to get through, which a full bar would hide, is said under it.
    private func nasRow(_ nas: NASAnalysisStatus) -> some View {
        let screenshots = nas.screenshotsTotal ?? 0
        let read = nas.screenshotsRead ?? 0
        let shared = nas.sharedWaiting ?? 0
        return bar("Your NAS", nas.analyzed, of: nas.total) {
            if read < screenshots {
                caption("Screenshots: \(read.formatted()) of \(screenshots.formatted()) read.")
            }
            if shared > 0 {
                caption("Shared with you: \(shared.formatted()) still to read.")
            }
            if nas.analyzed < nas.total || read < screenshots || shared > 0 {
                caption("Works day and night, even with the app closed.")
            }
        }
    }

    /// What the person's own devices have read between them, and what that's
    /// for: the looks scores behind covers and Featured come only from here.
    private func deviceRow(_ status: CurationStatus) -> some View {
        bar("Your iPhone and iPad", status.analyzed, of: status.total) {
            if runner?.state == .unsupported {
                caption(
                    "This device needs iOS 18 or later to analyze photos. "
                    + "Albums found by your other devices still appear here."
                )
            } else if status.analyzed < status.total {
                caption(
                    "Picks your best photos for covers and Featured. Moves while FrameStation "
                    + "is open on Wi-Fi, or overnight while charging."
                )
                if case .waiting(let reason) = runner?.state {
                    caption(reason + ".")
                }
            } else if runner?.state == .analyzing {
                caption("Finishing up: birthday photos and screenshots.")
            }
        }
    }

    private func bar(
        _ title: String, _ done: Int, of total: Int, @ViewBuilder detail: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            if total > 0 {
                ProgressView(value: Double(min(done, total)), total: Double(total))
                    .accessibilityHidden(true)
            }
            Text("\(done.formatted()) of \(total.formatted()) photos and videos")
                .font(.subheadline)
                .monospacedDigit()
            detail()
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private func binding(for key: WritableKeyPath<Toggles, Bool>) -> Binding<Bool> {
        Binding(
            get: { settings.map(Toggles.init)?[keyPath: key] ?? false },
            set: { value in
                guard let current = settings else { return }
                var toggles = Toggles(current)
                toggles[keyPath: key] = value
                Task { await save(toggles) }
            }
        )
    }

    /// The switches as one editable value.
    struct Toggles {
        var enabled: Bool
        var holidays: Bool

        init(_ settings: CurationSettings) {
            enabled = settings.enabled
            holidays = settings.holidays
        }
    }

    private func load() async {
        await runner?.refreshStatus()
        if let status = runner?.status {
            settings = status.settings
            nas = status.nas
        } else if let client = session.client, let status = try? await client.curationStatus() {
            settings = status.settings
            nas = status.nas
        }
        if settings == nil {
            failure = "Your NAS needs updating before curated albums can be turned on."
        }
    }

    /// The counts again, leaving the switches alone while one is being saved.
    private func refresh() async {
        guard !isSaving else { return }
        await runner?.refreshStatus()
        guard !isSaving, let status = runner?.status else { return }
        // The first try said the NAS needs updating. It has answered since.
        if settings == nil { failure = nil }
        settings = status.settings
        nas = status.nas
    }

    private func save(_ toggles: Toggles) async {
        guard let client = session.client else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            settings = try await client.updateCurationSettings(
                enabled: toggles.enabled, holidays: toggles.holidays
            )
            failure = nil
            await runner?.refreshStatus()
            if settings?.enabled == true { runner?.start() } else { runner?.stop() }
        } catch {
            failure = "Couldn't save: \(error.localizedDescription)"
        }
    }

    /// On every device at once, since the setting lives on the NAS. The
    /// Albums page asks again on its next visit.
    private func setPreview(_ on: Bool) async {
        guard let client = session.client else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            try await client.updateCurationSettings(nasPreview: on)
            nas = try await client.curationStatus().nas
            await runner?.refreshStatus()
            session.albumsSourceChanged()
            failure = nil
        } catch {
            failure = "Couldn't save: \(error.localizedDescription)"
        }
    }

    /// On every device at once. Off forgets everyone, so the Albums page
    /// asks again on its next visit.
    private func setPeople(_ on: Bool) async {
        guard let client = session.client else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            try await client.updateCurationSettings(people: on)
            nas = try await client.curationStatus().nas
            await runner?.refreshStatus()
            session.albumsSourceChanged()
            failure = nil
        } catch {
            failure = "Couldn't save: \(error.localizedDescription)"
        }
    }

    private func deleteData() async {
        guard let client = session.client else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            // Off first, so nothing analyzes what's being deleted.
            runner?.stop()
            settings = try await client.updateCurationSettings(enabled: false)
            try await client.deleteCurationData()
            failure = nil
            // People go with it; the Albums page asks again on its next visit.
            session.albumsSourceChanged()
            await runner?.refreshStatus()
        } catch {
            failure = "Couldn't delete: \(error.localizedDescription)"
        }
    }
}
#endif
