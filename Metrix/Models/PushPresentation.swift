import Foundation
import UserNotifications

/// Optional gateway restrictions. The extension still applies local privacy choices.
nonisolated struct PushPresentation: Sendable {
    let showIcon: Bool
    let showImage: Bool
    let icon: String?
    let image: String?
    let silent: Bool
    let hideBadge: Bool

    init(_ info: [AnyHashable: Any]) {
        let media = info["com.tuwunel.media"] as? [String: Any]
        let flags = info["com.tuwunel.options"] as? [String: Any]
        func reference(_ field: String) -> String? {
            guard let value = media?[field] as? String, value.utf8.count <= 300,
                  value.hasPrefix("mxc://"), let url = URLComponents(string: value),
                  url.host != nil, url.path.count > 1, url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil else { return nil }
            return value
        }
        showIcon = media?["show_icon"] as? Bool ?? true
        showImage = media?["show_image"] as? Bool ?? true
        icon = showIcon ? reference("icon_mxc") : nil
        image = showImage ? reference("image_mxc") : nil
        silent = flags?["silent"] as? Bool ?? false
        hideBadge = flags?["hide_badge"] as? Bool ?? false
    }

    /// Prepare a usable, content-free alert before any suspension point.
    /// Preserve APNs grouping and the gateway's explicit sound and badge limits.
    func prepare(_ content: UNMutableNotificationContent) {
        content.categoryIdentifier = ""
        for key in ["metrixSender", MessageDelivery.provisionalKey, "metrixDuplicate", "metrixCall", "metrixThread", "metrixThreadRoot", "metrixReactionTarget", "metrixIncludesThread", "metrixNoReply", "metrixSent", "burstSummary", FocusAudience.matchedKey] { content.userInfo.removeValue(forKey: key) }
        content.userInfo.removeValue(forKey: "roomId")
        content.userInfo.removeValue(forKey: "userId")
        // Count-only gateway alerts can arrive without either Matrix identifier.
        let hasEvent = content.userInfo["room_id"] != nil || content.userInfo["event_id"] != nil
        let summary = hasEvent ? nil : content.body.wholeMatch(of: /^You have ([0-9]+) new Metrix notifications?\.?$/)
        if hasEvent || summary != nil {
            content.title = "Metrix"
            content.subtitle = ""
            if !hideBadge, let summary, let count = Int(summary.1), count > 1 {
                content.body = String(localized: "\(count) new messages")
            } else {
                content.body = String(localized: "New message")
            }
            content.attachments = []
        }
        restrict(content, quiet: false)
    }

    /// Only the extension's successful Matrix lookup establishes the owner.
    static func bind(_ content: UNMutableNotificationContent, room: String, owner: String) {
        guard !owner.isEmpty, !room.isEmpty else { return }
        content.categoryIdentifier = "ROOM_MESSAGE"
        content.userInfo["roomId"] = room
        content.userInfo["userId"] = owner
    }

    /// Apply after styling as well, since a call or mention can restore sound.
    func restrict(_ content: UNMutableNotificationContent, quiet: Bool) {
        if silent || quiet {
            content.sound = nil
            content.interruptionLevel = .passive
            content.relevanceScore = 0
        }
        if hideBadge { content.badge = nil }
    }
}
