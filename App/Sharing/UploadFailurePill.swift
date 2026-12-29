#if os(iOS)
import FrameStationKit
import SwiftUI

/// Photos and videos added with + that couldn't be sent, and what to do about
/// them: try again, or let them go.
///
/// They used to vanish. The tile left the grid when the last try failed and
/// nothing said so, which looks exactly like having arrived and then gone
/// missing. This is in the strip where `ConnectionPill` speaks, drawn the same
/// way, and gives way to it: while the NAS can't be reached there's no use
/// trying again, and nothing is given up on because of it.
struct UploadFailurePill: View {
    let uploads: PendingUploads
    let connection: ConnectionMonitor?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isShown: Bool {
        !uploads.failures.isEmpty && connection?.notice == nil && !GridChrome.shared.hidesTabBar
    }

    var body: some View {
        ZStack {
            if isShown {
                pill.transition(
                    reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity)
                )
            }
        }
        .animation(.spring(duration: 0.4), value: isShown)
        .onChange(of: uploads.failures.count) { before, now in
            guard now > before else { return }
            AccessibilityNotification.Announcement(title).post()
        }
    }

    private var pill: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(.orange)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                if let reason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .accessibilityElement(children: .combine)
            Button { uploads.tryAgain() } label: {
                Text("Try Again")
                    .font(.footnote.weight(.semibold))
                    .fixedSize()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.tint.opacity(0.18), in: Capsule())
                    .foregroundStyle(.tint)
            }
            .buttonStyle(.plain)
            Button { uploads.dismissFailures() } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 9)
        // As on `ConnectionPill`: glass alone lets a pale photograph through.
        .background(Color(uiColor: .systemBackground).opacity(0.78), in: Capsule())
        .glassCapsule(interactive: false, fallback: .regularMaterial)
        .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
        .padding(.horizontal, 16)
    }

    private var title: String {
        uploads.failures.count == 1
            ? "1 Item Wasn't Added" : "\(uploads.failures.count) Items Weren't Added"
    }

    /// What went wrong, when it's the same for all of them.
    private var reason: String? {
        let reasons = Set(uploads.failures.map(\.reason)).subtracting([""])
        return reasons.count == 1 ? reasons.first : nil
    }
}
#endif
