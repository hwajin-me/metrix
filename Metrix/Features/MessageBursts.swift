import Foundation
import UserNotifications

/// Retain only identifiers and counts. A busy room never postpones its deadline.
@MainActor
final class MessageBursts {
    static let key = RemoteMessageBurst.key
    static let windows = RemoteMessageBurst.windows
    static let defaultWindow = RemoteMessageBurst.defaultWindow
    static let shared = MessageBursts()
    static let capacity = 128

    struct Key: Hashable {
        let owner: String
        let room: String
    }
    private struct Batch {
        let kind: MessageAlert
        var extra = 0
        let timer: Task<Void, Never>
    }
    private var pending: [Key: Batch] = [:]
    var count: Int { pending.count }

    static var window: Int {
        NotificationIcon.defaults?.object(forKey: key) as? Int ?? defaultWindow
    }

    func collect(owner: String?, room: String, kind: MessageAlert, seconds: Int) -> Bool {
        guard let owner, !owner.isEmpty, !room.isEmpty, kind != .mention,
              Self.windows.contains(seconds) else { return false }
        let key = Key(owner: owner, room: room)
        // A DM can be reclassified without changing its room ID. Preserve
        // the existing deadline and counter across that transition.
        if pending[key] != nil {
            pending[key]?.extra += 1
            return true
        }
        guard pending.count < Self.capacity else { return false }
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, let content = self.finish(key, fromTimer: true) else { return }
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: UUID().uuidString, content: content, trigger: nil))
        }
        pending[key] = Batch(kind: kind, timer: timer)
        return false
    }

    func finish(_ key: Key, fromTimer: Bool = false) -> UNMutableNotificationContent? {
        guard let batch = pending.removeValue(forKey: key) else { return nil }
        if !fromTimer { batch.timer.cancel() }
        guard batch.extra > 0 else { return nil }
        let content = UNMutableNotificationContent()
        content.title = "Metrix"
        content.body = batch.extra == 1 ? String(localized: "1 more message")
            : String(localized: "\(batch.extra) more messages")
        content.threadIdentifier = key.room
        content.categoryIdentifier = "ROOM_MESSAGE"
        content.userInfo = ["roomId": key.room, "userId": key.owner, "burstSummary": true]
        content.filterCriteria = batch.kind.criteria
        content.interruptionLevel = .passive
        return content
    }

    /// The app is about to be suspended, and its timers with it.
    func flush() {
        for key in Array(pending.keys) {
            guard let content = finish(key) else { continue }
            UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    func remove(room: String) {
        for key in pending.keys.filter({ $0.room == room }) {
            pending.removeValue(forKey: key)?.timer.cancel()
        }
    }

    func clear() {
        for batch in pending.values { batch.timer.cancel() }
        pending.removeAll()
    }
}
