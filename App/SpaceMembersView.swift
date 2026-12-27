import FrameStationAPI
import FrameStationKit
import Observation
import SwiftUI

#if !os(tvOS)
@Observable
@MainActor
final class SpacesModel {
    var household: [UserDTO] = []
    var members: SpaceMembersResponse?
    var error: String?

    private let client: FrameStationClient

    init(client: FrameStationClient) {
        self.client = client
    }

    @discardableResult
    private func perform(_ action: () async throws -> Void) async -> Bool {
        error = nil
        do {
            try await action()
            return true
        } catch {
            if !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                self.error = error.localizedDescription
            }
            return false
        }
    }

    func loadHousehold() async {
        await perform { household = try await client.household().users }
    }

    func loadMembers(spaceID: UUID) async {
        await perform { members = try await client.members(spaceID: spaceID) }
    }

    func add(_ userID: UUID, to spaceID: UUID, as role: SpaceRole = .contributor) async {
        await perform {
            try await client.addMember(spaceID: spaceID, userID: userID, role: role)
            members = try await client.members(spaceID: spaceID)
        }
    }

    /// Changing a role and adding a member are the same call.
    ///
    /// The server's insert is an upsert — `ON CONFLICT … DO UPDATE SET role`,
    /// refusing to touch an owner — so there is one endpoint and no separate
    /// "promote" to keep in step with it.
    func setRole(_ role: SpaceRole, for userID: UUID, in spaceID: UUID) async {
        await add(userID, to: spaceID, as: role)
    }

    func remove(_ userID: UUID, from spaceID: UUID) async {
        await perform {
            try await client.removeMember(spaceID: spaceID, userID: userID)
            members = try await client.members(spaceID: spaceID)
        }
    }

    /// Removing yourself. The server allows it without owner rights — see its
    /// `removeMember` — and refuses it for the owner, who has to delete the
    /// space instead.
    func leave(_ spaceID: UUID, as userID: UUID) async -> Bool {
        await perform {
            try await client.removeMember(spaceID: spaceID, userID: userID)
        }
    }

    func rename(_ spaceID: UUID, to name: String) async -> Bool {
        await perform {
            _ = try await client.renameSpace(spaceID, to: name)
        }
    }
}

/// Opened from Edit in a shared library. Owners manage the name and people.
/// Other members can leave.
struct SpaceMembersView: View {
    let space: SpaceDTO
    let model: SpacesModel
    let session: AppSession
    let onDone: () -> Void
    let onMembershipChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    /// The name as it stands, which is not `space.name`.
    ///
    /// `space` is a value copied when Edit was tapped and it never changes
    /// again, so renaming left the title showing the old name until you backed
    /// out — and, worse, `commitRename` compared the draft against it, so
    /// renaming A to B and back to A decided nothing had changed and silently
    /// dropped the second rename. The server's members response carries the
    /// current name, which is what this tracks.
    @State private var currentName = ""
    @State private var draftName = ""
    @State private var savingName = false
    @State private var confirmingRemoval: SpaceMemberDTO?
    @State private var confirmingLeave = false
    /// Someone about to be added, while that's confirmed.
    @State private var confirmingAdd: UserDTO?
    /// Whether the household is being asked for, so the list of people to add
    /// shows it's coming rather than that there's no one.
    @State private var loadingHousehold = false

    /// So the caller can find itself in the roster — "Leave" is the same call as
    /// "Remove", pointed at yourself, and the row has to know which one it is.
    private var currentUserID: UUID? { session.user?.id }

    var body: some View {
        List {
            if let error = model.error {
                Section { Text(error).font(.caption).foregroundStyle(.red) }
            }
            if let members = model.members {
                if members.callerIsOwner { nameSection }
                membersSection(members)
                if members.callerIsOwner { addSection(members) }
                if !members.callerIsOwner { leaveSection }
            } else if model.error == nil {
                ProgressView()
            }
        }
        .navigationTitle(currentName)
        // Keep Edit open until a pending rename succeeds so its error is visible.
        .interactiveDismissDisabled(savingName || draftName != currentName)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { commitRename(closeOnSuccess: true) }
                    .disabled(savingName)
            }
        }
        .task {
            currentName = space.name
            draftName = space.name
            await model.loadMembers(spaceID: space.id)
            // The response is authoritative and `space` may already be stale —
            // someone else can have renamed it since this list was drawn.
            if let fresh = model.members?.name, fresh != currentName {
                currentName = fresh
                draftName = fresh
            }
            // Add People needs the whole household, including nonmembers.
            if model.members?.callerIsOwner == true, model.household.isEmpty {
                loadingHousehold = true
                await model.loadHousehold()
                loadingHousehold = false
            }
        }
        // One source of truth, not two. The presented flag is *derived* from the
        // member being confirmed rather than stored beside it, so there is no
        // second piece of state to fall out of step — which is the shape of race
        // that made the log export button do nothing at all.
        .confirmationDialog(
            "Remove \(confirmingRemoval?.user.displayName ?? "")?",
            isPresented: .init(
                get: { confirmingRemoval != nil },
                set: { if !$0 { confirmingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                guard let target = confirmingRemoval else { return }
                confirmingRemoval = nil
                Task {
                    await model.remove(target.user.id, from: space.id)
                    onMembershipChanged()
                }
            }
            Button("Cancel", role: .cancel) { confirmingRemoval = nil }
        } message: {
            Text(Self.removalWarning(for: confirmingRemoval))
        }
        // Asked, because it opens the whole library to them, everything already
        // in it as well as what comes next — not a tap to make by accident.
        .confirmationDialog(
            "Add \(confirmingAdd?.displayName ?? "") to \(currentName)?",
            isPresented: .init(
                get: { confirmingAdd != nil },
                set: { if !$0 { confirmingAdd = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Add") {
                guard let person = confirmingAdd else { return }
                confirmingAdd = nil
                Task {
                    await model.add(person.id, to: space.id)
                    onMembershipChanged()
                }
            }
            Button("Cancel", role: .cancel) { confirmingAdd = nil }
        } message: {
            Text("They'll see everything in \(currentName), including what's already here, "
                + "and can add their own.")
        }
        .confirmationDialog(
            "Leave \(currentName)?", isPresented: $confirmingLeave, titleVisibility: .visible
        ) {
            Button("Leave", role: .destructive) {
                guard let me = currentUserID else { return }
                Task {
                    if await model.leave(space.id, as: me) {
                        // Dismiss before the refresh removes this library from Albums.
                        dismiss()
                        onMembershipChanged()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "You lose access to everything in it, including anything you added. "
                    + "Only the owner can let you back in."
            )
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var nameSection: some View {
        Section("Name") {
            TextField("Name", text: $draftName)
                .disabled(savingName)
                .submitLabel(.done)
                .onSubmit { commitRename() }
        }
    }

    @ViewBuilder
    private func membersSection(_ members: SpaceMembersResponse) -> some View {
        Section {
            ForEach(members.members) { member in
                let isYou = member.user.id == currentUserID
                MemberRow(
                    member: member,
                    isYou: isYou,
                    canManage: members.callerIsOwner && member.role != .owner,
                    onRole: { role in
                        Task { await model.setRole(role, for: member.user.id, in: space.id) }
                    },
                    onRemove: { confirmingRemoval = member }
                )
            }
        } header: {
            Text("Members")
        } footer: {
            if members.callerIsOwner {
                // Said out loud because the row above shows "240 added" right
                // beside Remove, and the obvious reading is that the 240 leave
                // with the person. They don't, and that is the right policy —
                // shared memories shouldn't evaporate when someone goes — but it
                // is not something to discover afterward.
                Text("Viewers can see everything here but can't add, edit or delete.")
            }
        }
    }

    /// Everyone else on the NAS, to bring in: the same people an album's Share
    /// With lists. Added as contributors, and moved to viewer from the ⋯ beside
    /// their name once they're in.
    ///
    /// Always there for the owner, saying why when there's no one to add,
    /// rather than missing — a section that only sometimes exists reads as a
    /// feature that doesn't.
    @ViewBuilder
    private func addSection(_ members: SpaceMembersResponse) -> some View {
        let current = Set(members.members.map(\.user.id))
        let candidates = model.household.filter { !current.contains($0.id) }
        Section {
            if loadingHousehold {
                ProgressView().frame(maxWidth: .infinity)
            } else if model.household.isEmpty {
                Text("Couldn't load who's on this NAS. Try again in a moment.")
                    .foregroundStyle(.secondary)
            } else if candidates.isEmpty {
                Text(model.household.count > 1
                    ? "Everyone with an account on this NAS is already here."
                    : "No one else has an account on this NAS yet. Once someone signs in "
                        + "to FrameStation on their own device, they'll be here to add.")
                    .foregroundStyle(.secondary)
            }
            ForEach(candidates) { user in
                Button {
                    confirmingAdd = user
                } label: {
                    HStack {
                        // `Color`, not the hierarchical styles: inside a button
                        // those resolve against the accent tint.
                        Text(user.displayName)
                            .foregroundStyle(Color.primary)
                        Spacer()
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Add \(user.displayName)")
            }
        } header: {
            Text("Add People")
        } footer: {
            if !candidates.isEmpty {
                Text("They'll see everything here and can add their own. Make someone a "
                    + "viewer from the ⋯ beside their name.")
            }
        }
    }

    /// The server has always allowed this — its `removeMember` requires owner
    /// rights only when the target isn't you — and nothing in the app ever
    /// offered it, so a contributor was in a space permanently and had to ask
    /// the owner to be let out.
    @ViewBuilder
    private var leaveSection: some View {
        Section {
            Button("Leave Library", role: .destructive) { confirmingLeave = true }
                .disabled(currentUserID == nil)
        }
    }

    /// What removing this person actually does.
    ///
    /// The sentence about their contributions is only worth saying when there
    /// are some — "the 0 items they added stay here" is both noise and slightly
    /// absurd. When there are, it needs saying: the row shows "240 added" an
    /// inch from the Remove button and the natural reading is that the 240 go
    /// with them.
    private static func removalWarning(for member: SpaceMemberDTO?) -> String {
        let base = "They lose access to this library."
        guard let count = member?.contributedCount, count > 0 else { return base }
        return base + " The \(count) item\(count == 1 ? "" : "s") they added stay here."
    }

    private func commitRename(closeOnSuccess: Bool = false) {
        guard !savingName else { return }
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard model.members?.callerIsOwner == true, !trimmed.isEmpty, trimmed != currentName else {
            draftName = currentName
            if closeOnSuccess { onDone() }
            return
        }
        savingName = true
        Task {
            defer { savingName = false }
            if await model.rename(space.id, to: trimmed) {
                currentName = trimmed
                draftName = trimmed
                onMembershipChanged()
                if closeOnSuccess { onDone() }
            } else {
                // Put the field back rather than leaving a name on screen that
                // the server rejected.
                draftName = currentName
            }
        }
    }
}
#endif

/// One person in the roster.
///
/// Lifted out of the list rather than inlined: the row carries a menu whose
/// contents depend on three booleans, and leaving that inside the `ForEach`
/// inside the `Section` inside the `List` is how this file starts failing to
/// type-check in reasonable time.
///
/// A shared library's Edit and a shared album's draw their people with this,
/// so the two read alike.
struct MemberRow: View {
    let member: SpaceMemberDTO
    let isYou: Bool
    let canManage: Bool
    /// Nil where there's no role to choose: everyone in a shared album adds
    /// to it, so its menu offers Remove alone.
    let onRole: ((SpaceRole) -> Void)?
    let onRemove: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(member.user.displayName + (isYou ? " (You)" : ""))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if canManage { menu }
        }
    }

    private var subtitle: String {
        let count = member.contributedCount
        return "\(member.role.rawValue.capitalized) · \(count) added"
    }

    @ViewBuilder
    private var menu: some View {
        Menu {
            // Both offered, with the current one ticked, so the menu says
            // where this person stands as well as where they could be
            // moved to.
            if let onRole {
                Button {
                    onRole(.contributor)
                } label: {
                    if member.role == .contributor {
                        Label("Contributor", systemImage: "checkmark")
                    } else {
                        Text("Contributor")
                    }
                }
                Button {
                    onRole(.viewer)
                } label: {
                    if member.role == .viewer {
                        Label("Viewer", systemImage: "checkmark")
                    } else {
                        Text("Viewer")
                    }
                }
                Divider()
            }
            Button("Remove", role: .destructive, action: onRemove)
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(Color.secondary)
        }
        .accessibilityLabel("Manage \(member.user.displayName)")
    }
}
