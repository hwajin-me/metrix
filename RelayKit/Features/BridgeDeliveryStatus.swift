import Foundation
import RelayInterface

/// Bridge acknowledgements are independent of Matrix read receipts.
struct BridgeDeliveryStatus: Sendable {
    nonisolated static let eventType = "com.beeper.message_send_status"

    struct Update: Sendable, Equatable {
        let id: String
        let target: String
        let timestamp: Int64
        let status: BridgeStatus
        let network: String?
    }

    nonisolated static func safeLabel(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) &&
            ![0x061C, 0x200E, 0x200F, 0x2028, 0x2029, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069].contains(Int($0.value))
        })).prefix(160).description
    }

    nonisolated static func boundedTimestamp(_ value: Int64, now: Int64) -> Int64 { min(value, now) }

    static func parse(_ json: String, trustedSenders: Set<String> = []) -> Update? {
        guard json.utf8.count <= 65_536, let data = json.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let content = event["content"] as? [String: Any],
              let id = event["event_id"] as? String,
              let sender = event["sender"] as? String, trustedSenders.contains(sender) else { return nil }
        let relation = (content["m.relates_to"] ?? content["relates_to"]) as? [String: Any]
        let status: BridgeStatus
        let target: String
        if event["type"] as? String == eventType {
            guard relation?["rel_type"] as? String == "m.reference",
                  let referenced = relation?["event_id"] as? String else { return nil }
            target = referenced
            let reason = safeLabel(content["message"] as? String ?? content["reason"] as? String ?? "Bridge delivery failed")
            switch content["status"] as? String {
            case "SUCCESS": status = .delivered
            case "PENDING": status = .pending
            case "FAIL_RETRIABLE": status = .failedRetriable(reason)
            case "FAIL_PERMANENT": status = .failedPermanent(reason)
            default: return nil
            }
        } else {
            guard event["type"] as? String == "m.room.message",
                  content["msgtype"] as? String == "m.notice",
                  let sender = event["sender"] as? String,
                  trustedSenders.contains(sender), let body = content["body"] as? String,
                  isFailureNotice(body),
                  let reply = relation?["m.in_reply_to"] as? [String: Any],
                  let referenced = reply["event_id"] as? String else { return nil }
            target = referenced
            status = .failedPermanent(safeLabel(noticeReason(body)))
        }
        return Update(id: id, target: target,
                      timestamp: boundedTimestamp((event["origin_server_ts"] as? NSNumber)?.int64Value ?? 0, now: Int64(Date.now.timeIntervalSince1970 * 1000)),
                      status: status, network: (content["network"] as? String).flatMap(knownNetwork))
    }

    /// Bridges that are not set to send status events, the default of the
    /// mautrix ones, answer the message with a notice instead:
    /// "⚠️ Your message was not bridged: reason", or "may not have been".
    static func isFailureNotice(_ body: String) -> Bool {
        let text = noticeText(body).lowercased()
        return ["your message was not bridged", "your message may not have been bridged",
                "bridge delivery failed:", "failed to bridge", "failed to send",
                "unable to bridge", "not delivered:"].contains(where: text.hasPrefix)
    }

    /// The part after the fixed words, which the row says itself.
    static func noticeReason(_ body: String) -> String {
        let text = noticeText(body)
        guard text.lowercased().hasPrefix("your message "), let colon = text.firstIndex(of: ":") else { return text }
        let reason = text[text.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return reason.isEmpty ? text : reason
    }

    private static func noticeText(_ body: String) -> String {
        String(body.drop { !$0.isLetter })
    }

    /// Only names known here, as the sender's own text would be shown as fact.
    static func knownNetwork(_ name: String) -> String? {
        ["Signal", "WhatsApp", "Telegram", "SMS", "RCS", "iMessage", "Discord", "Slack", "Messenger",
         "Instagram", "Google Messages", "Google Chat", "KakaoTalk", "LINE", "LinkedIn", "Twitter", "Bluesky", "IRC"]
            .first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Whether a sender not named as a service member may still be the room's
    /// bridge bot: it runs the room, from the user's own server.
    static func mayBeBridgeBot(_ sender: String, user: String?) -> Bool {
        guard let user, let server = user.firstIndex(of: ":"), let other = sender.firstIndex(of: ":"),
              sender[other...] == user[server...] else { return false }
        return sender[..<other].lowercased().contains("bot")
    }

    private(set) var latest: [String: Update] = [:]
    private var order: [String] = []
    // Bounded deduplication, including stale events, prevents replay from winning ties.
    private var seen: Set<String> = []
    private var seenOrder: [String] = []

    mutating func ingest(_ update: Update) {
        guard seen.insert(update.id).inserted else { return }
        seenOrder.append(update.id)
        if seenOrder.count > 1000 { seen.remove(seenOrder.removeFirst()) }
        if let old = latest[update.target], old.timestamp >= update.timestamp {
            // In the same millisecond, having arrived settles it.
            guard old.timestamp == update.timestamp, update.status == .delivered else { return }
        }
        latest[update.target] = update
        order.removeAll { $0 == update.target }
        order.append(update.target)
        if order.count > 500 { latest.removeValue(forKey: order.removeFirst()) }
    }
}
