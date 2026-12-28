import FrameStationAPI
import FrameStationKit
import Foundation
import Observation
import SwiftUI

/// Recent shared-space contributions, and the read watermark.
@Observable
@MainActor
final class ActivityStore {
    private(set) var items: [ActivityItemDTO] = []
    private(set) var unreadCount = 0
    private(set) var isLoading = false
    private(set) var lastError: String?

    private weak var session: AppSession?

    init(session: AppSession) { self.session = session }

    func refresh() async {
        guard let client = session?.client else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let feed = try await client.activityFeed()
            items = feed.items
            unreadCount = feed.unreadCount
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Clears the badge because the list has been seen, without un-marking the
    /// rows themselves.
    ///
    /// Opening the inbox *is* reading it — leaving a red dot on the bell after
    /// someone has looked is how a badge stops meaning anything. But clearing
    /// the rows at the same moment would strip the "new" markers out from under
    /// them mid-glance, so those stay for this viewing and are simply not new
    /// the next time the feed is fetched.
    func markSeen() async {
        guard unreadCount > 0, let client = session?.client else { return }
        let previous = unreadCount
        unreadCount = 0
        do {
            try await client.markActivityRead()
        } catch {
            unreadCount = previous
        }
    }

    /// Clears the badge immediately, then tells the server. The optimistic
    /// update matters: tapping "Clear All" and watching the badge sit there
    /// while a round-trip completes reads as a broken button.
    func markAllRead() async {
        guard let client = session?.client else { return }
        let previous = items
        items = items.map {
            ActivityItemDTO(
                id: $0.id, spaceID: $0.spaceID, spaceName: $0.spaceName, user: $0.user,
                photoCount: $0.photoCount, videoCount: $0.videoCount, isBulk: $0.isBulk,
                at: $0.at, isUnread: false
            )
        }
        unreadCount = 0
        do {
            try await client.markActivityRead()
        } catch {
            // Put the dots back rather than claim it worked.
            items = previous
            unreadCount = previous.filter(\.isUnread).count
            lastError = error.localizedDescription
        }
    }
}

struct ActivityInboxView: View {
    @Bindable var session: AppSession
    let store: ActivityStore
    let onOpen: (ActivityItemDTO) -> Void
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if store.items.isEmpty {
                    ContentUnavailableView(
                        "Nothing new",
                        systemImage: "bell.slash",
                        description: Text("When someone adds photos or videos to a shared library or album, it shows up here.")
                    )
                    .remoteStop()
                } else {
                    List(store.items) { item in
                        Button { onOpen(item) } label: { row(item) }
                            .contentButton(.row)
                    }
                    .listStyle(.plain)
                }
            }
            .sheetTitle("Recent Activity")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            // Back closes it on a television, where the two buttons squeezed the
            // title out and Clear All was what the remote landed on.
            #if !os(tvOS)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear All") { Task { await store.markAllRead() } }
                        .disabled(store.unreadCount == 0)
                }
            }
            #endif
            // Seen on arrival. The refresh runs first so the count being
            // cleared is the one actually on screen, not a stale one.
            .task {
                await store.refresh()
                await store.markSeen()
            }
            .refreshable { await store.refresh() }
            .overlay(alignment: .bottom) {
                if let error = store.lastError {
                    Text(error)
                        .font(.caption).foregroundStyle(.red)
                        .padding(8)
                }
            }
        }
        // A Mac sheet is as big as what it holds asks to be, and a list asks
        // for next to nothing: the inbox opened as a strip with its title and
        // its two buttons, and the activity that lit the bell was in there,
        // with no room to show it. The empty state has a size of its own,
        // which is why "Nothing new" always showed and the rows never did.
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
        #endif
    }

    private func row(_ item: ActivityItemDTO) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(item.isUnread ? Color.accentColor : .clear)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.summary)
                    .font(.subheadline)
                    .fontWeight(item.isUnread ? .semibold : .regular)
                HStack(spacing: 4) {
                    Image(systemName: "person.2").font(.caption2)
                    Text(item.spaceName)
                    Text("·")
                    Text(item.at, format: .relative(presentation: .named))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}
