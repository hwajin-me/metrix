// CatchUpDigest.swift

import RelayInterface
import UserNotifications

/// One notification for the messages that came while the app was not running
/// and that the first sync brings in. What is sent from then on is announced
/// message by message, however many there are.
@MainActor
final class CatchUpDigest {
    nonisolated static let identifier = "message-burst-digest"

    private(set) var rooms: Set<String> = []
    private var pending: Task<Void, Never>?
    private let post: (Int) async -> Void

    init(post: @escaping (Int) async -> Void = CatchUpDigest.deliver) {
        self.post = post
    }

    /// Counts a room in, and posts once the sync has settled for a moment.
    func add(roomID: String) {
        rooms.insert(roomID)
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            await self.post(self.rooms.count)
        }
    }

    func reset() {
        pending?.cancel()
        pending = nil
        rooms = []
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }

    private static func deliver(conversations: Int) async {
        let content = UNMutableNotificationContent()
        content.title = "Metrix"
        content.body = NotificationPreview.current == .nothing
            ? String(localized: "New messages")
            : String(localized: "New messages in \(conversations) conversations")
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        )
    }
}
