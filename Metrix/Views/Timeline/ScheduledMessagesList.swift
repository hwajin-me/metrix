#if os(iOS)
import RelayInterface
import RelayKit
import SwiftUI

/// The messages this device sends later, each with where it goes, what it says
/// and when.
struct ScheduledMessagesList: View {
    let account: String

    @Environment(\.matrixService) private var matrixService
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?

    private var items: [ScheduledMessage] {
        ScheduledMessages.shared.items.filter { $0.accountUserId == account }.sorted { $0.sendAt < $1.sendAt }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(items) { item in row(item) }
                } footer: {
                    if !items.isEmpty { Text("Kept on this device, and sent from it.") }
                }
            }
            .overlay {
                if items.isEmpty {
                    ContentUnavailableView("No Scheduled Messages", systemImage: "clock",
                                           description: Text("Hold the send button to send a message later."))
                }
            }
            .navigationTitle("Scheduled")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("Scheduled Messages", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK") { failure = nil }
            } message: { Text(failure ?? "") }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ item: ScheduledMessage) -> some View {
        Menu {
            Button(sendTitle(item), systemImage: "arrow.up") { send(item) }
                .disabled(item.nonRetryable == true)
            Button("Delete", systemImage: "trash", role: .destructive) { delete(item) }
        } label: {
            VStack(alignment: .leading, spacing: UIArea.message.gap(4)) {
                let heading = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: UIArea.message.gap(8)))
                heading {
                    Text(roomName(item)).font(.subheadline.weight(.semibold)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(item.sendAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text(item.text).font(.body).lineLimit(2).multilineTextAlignment(.leading)
                if let problem = problem(item) {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("scheduled.item")
        .swipeActions(edge: .trailing) {
            Button("Delete", systemImage: "trash", role: .destructive) { delete(item) }
        }
    }

    private func roomName(_ item: ScheduledMessage) -> String {
        matrixService.rooms.first { $0.id == item.roomId }?.name ?? "Conversation"
    }

    /// It may have gone out already, so that sending it is a decision.
    private func isUncertain(_ item: ScheduledMessage) -> Bool {
        item.queuedAt != nil || item.deliveryUncertain == true
    }

    private func problem(_ item: ScheduledMessage) -> String? {
        if isUncertain(item) { return "It may have been sent. Check the conversation." }
        if let reason = item.failureReason { return reason }
        return (item.attempts ?? 0) >= 5 ? "Delivery failed" : nil
    }

    private func sendTitle(_ item: ScheduledMessage) -> String {
        if isUncertain(item) { return "Send Again" }
        return (item.attempts ?? 0) >= 5 ? "Retry" : "Send Now"
    }

    private func send(_ item: ScheduledMessage) {
        guard let service = matrixService as? MatrixService else { return }
        Task {
            do {
                try ScheduledMessages.shared.prepareSendAgain(item.id)
                await ScheduledMessages.shared.sendDue(service: service, only: item.id)
            } catch { failure = error.localizedDescription }
        }
    }

    private func delete(_ item: ScheduledMessage) {
        do { try ScheduledMessages.shared.cancel(item.id) } catch { failure = error.localizedDescription }
    }
}
#endif
