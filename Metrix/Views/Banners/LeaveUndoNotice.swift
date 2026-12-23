import RelayInterface
import RelayKit
import SwiftUI

/// Says which conversations are about to be left, each with its Undo button.
struct LeaveUndoNotice: View {
    let onUndo: (String) -> Void
    @Environment(\.matrixService) private var matrixService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// More at once would cover the list they were in.
    private static let shown = 3

    var body: some View {
        let items = PendingRoomLeaves.shared.undoable(account: matrixService.userId())
        VStack(spacing: 0) {
            ForEach(items.prefix(Self.shown)) { item in
                row(item)
                    .floatingNotice()
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
            }
            let more = items.dropFirst(Self.shown)
            if !more.isEmpty {
                HStack(spacing: UIArea.banners.gap(10)) {
                    Text("\(more.count) more").font(.callout.weight(.medium))
                    Spacer(minLength: 2)
                    Button("Undo") { more.map(\.roomId).forEach(onUndo) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        .accessibilityLabel("Undo leaving \(more.count) more")
                }
                .floatingNotice()
            }
        }
        .animation(.smooth(duration: 0.25), value: items.map(\.id))
        .onChange(of: items.map(\.id)) { old, new in
            // Only one just added, not the next in line after an Undo.
            guard let item = items.first, !old.contains(item.id), new.contains(item.id), item.attempts == 0 else { return }
            AccessibilityNotification.Announcement(
                String(localized: "Leaving \(item.roomName). Undo is available for 10 seconds.")
            ).post()
        }
    }

    private func row(_ item: PendingRoomLeave) -> some View {
        HStack(spacing: UIArea.banners.gap(10)) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Leaving \(item.roomName)")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                SwiftUI.TimelineView(.periodic(from: item.leaveAt, by: 1)) { context in
                    Text(detail(item, now: context.date))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                // The seconds are said once, in the announcement.
                .accessibilityHidden(item.attempts == 0 && item.leaveAt > .now)
            }
            Spacer(minLength: 2)
            Button("Undo") { onUndo(item.roomId) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("Undo leaving \(item.roomName)")
                .accessibilityIdentifier("undo-leave")
        }
    }

    private func detail(_ item: PendingRoomLeave, now: Date) -> String {
        let left = Int(item.leaveAt.timeIntervalSince(now).rounded(.up))
        if item.attempts == 0, left > 0 { return String(localized: "In \(left) s") }
        return matrixService.syncState == .running
            ? String(localized: "Waiting for the server")
            : String(localized: "Waiting for a connection")
    }
}
