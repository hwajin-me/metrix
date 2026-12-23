import Foundation
import UserNotifications

/// Stable, content-free values for Apple's Focus filter predicate.
nonisolated enum MessageAlert: String, Sendable, CaseIterable {
    case group, direct, mention

    init(direct: Bool, mention: Bool) {
        self = mention ? .mention : (direct ? .direct : .group)
    }

    var criteria: String { "metrix.message." + rawValue }

    enum Filter: String, Sendable, CaseIterable, Codable {
        case standard, personal, mentions, quiet

        func allows(_ kind: MessageAlert) -> Bool {
            switch self {
            case .standard: true
            case .personal: kind != .group
            case .mentions: kind == .mention
            case .quiet: false
            }
        }

        static let key = "notifications.currentFocusFilter"

        static func restrictsPriority(in defaults: UserDefaults?) -> Bool {
            current(in: defaults) != .standard || !(defaults?.string(forKey: FocusAudience.activeKey) ?? "").isEmpty
        }

        static func current(in defaults: UserDefaults?) -> Self {
            defaults?.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .standard
        }
    }

    func allowsDelivery(in store: UserDefaults?, owner: String?, sender: String?, room: String, body: String? = nil, checkedRevision: String? = nil) -> Bool {
        Filter.current(in: store).allows(self)
            && FocusAudience.allows(in: store, owner: owner, sender: sender, room: room, body: body, checkedRevision: checkedRevision)
    }

    func apply(to content: UNMutableNotificationContent, filter: Filter, included: Bool = true) {
        content.filterCriteria = included ? criteria : FocusAudience.suppressed
        if !included || !filter.allows(self) {
            content.interruptionLevel = .passive
            content.sound = nil
            content.relevanceScore = 0
        }
    }
}

import CryptoKit
import Synchronization

/// The service extension cannot replace an APNs request. For gateway-grouped
/// alerts, keep the thread intact and quiet follow-ups within a fixed window.
/// Cross-process races can allow an extra alert. Never store message text or IDs.
nonisolated enum RemoteMessageBurst {
    static let key = "notifications.burstSeconds"
    static let focusEpoch = "notifications.burstFocusEpoch"
    static let windows = [5, 10, 30, 60]
    /// Off: a second message often is the one that matters.
    static let defaultWindow = 0
    private static let lock = Mutex<Void>(())

    static func followUp(owner: String, thread: String, store: UserDefaults?,
                         now: Double = Date.now.timeIntervalSince1970) -> Bool {
        guard let store, !owner.isEmpty, !thread.isEmpty else { return false }
        let seconds = store.object(forKey: key) as? Int ?? defaultWindow
        guard windows.contains(seconds) else { return false }
        // A burst before a Focus change must not quiet the first newly eligible message.
        let epoch = store.string(forKey: focusEpoch) ?? ""
        let digest = Data(SHA256.hash(data: Data((epoch + "\0" + owner + "\0" + thread).utf8)))
        let slot = "notifications.batch." + String(digest[0] % 64)
        let tag = Data(digest.prefix(16)).base64EncodedString()
        return lock.withLock { _ in
            if let start = store.dictionary(forKey: slot)?[tag] as? Double,
               start <= now, now - start < Double(seconds) { return true }
            store.set([tag: now], forKey: slot)
            return false
        }
    }
}
