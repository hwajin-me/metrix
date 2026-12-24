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
    private var directRooms: Set<String> = []
    private var revision: String?
    private var audience: String?

    func add(roomID: String, direct: Bool = false) {
        let filter = MessageAlert.Filter.current(in: NotificationIcon.defaults)
        guard filter.allows(direct ? .direct : .group) else { return }
        let version = NotificationIcon.defaults?.string(forKey: FocusAudience.revisionKey)
        let active = NotificationIcon.defaults?.string(forKey: FocusAudience.activeKey)
        if revision != version || audience != active {
            reset()
            revision = version
            audience = active
        }
        if direct { directRooms.insert(roomID) }
        guard rooms.insert(roomID).inserted else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled,
                  self.revision == NotificationIcon.defaults?.string(forKey: FocusAudience.revisionKey),
                  self.audience == NotificationIcon.defaults?.string(forKey: FocusAudience.activeKey) else { return }
            let filter = MessageAlert.Filter.current(in: NotificationIcon.defaults)
            guard filter.allows(.direct) else { return }
            let count = filter.allows(.group) ? self.rooms.count : self.directRooms.count
            if count > 0 { await self.post(count) }
        }
    }

    func reset() {
        pending?.cancel()
        pending = nil
        rooms = []
        directRooms = []
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }

    private static func deliver(conversations: Int) async {
        let content = UNMutableNotificationContent()
        content.title = "Metrix"
        let filter = MessageAlert.Filter.current(in: NotificationIcon.defaults)
        guard filter.allows(.direct) else { return }
        content.filterCriteria = (filter == .personal ? MessageAlert.direct : .group).criteria
        content.body = NotificationPreview.current == .nothing
            ? String(localized: "New messages")
            : String(localized: "New messages in \(conversations) conversations")
        #if os(iOS)
        if InAppBanners.shared.presentDigest(body: content.body) { return }
        #endif
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        )
    }
}
