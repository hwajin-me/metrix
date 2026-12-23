import Foundation
import CoreFoundation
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
        var retryUntil: Int64? = nil

        var usesAppleRetry: Bool { network == "iMessage" || network == "SMS" || network == "RCS" }

        func reactionContent() throws -> String {
            let relation = ["rel_type": "m.annotation", "event_id": target, "key": "🔁"]
            return String(decoding: try JSONSerialization.data(withJSONObject: ["m.relates_to": relation]), as: UTF8.self)
        }

        var precedence: Int {
            switch status {
            case .delivered: 4
            case .failedPermanent: 3
            case .failedResent: 2
            case .failedRetriable: 1
            case .pending: 0
            }
        }
    }

    nonisolated static func safeLabel(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) &&
            ![0x061C, 0x200E, 0x200F, 0x2028, 0x2029, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069].contains(Int($0.value))
        })).prefix(160).description
    }

    nonisolated static func boundedTimestamp(_ value: Int64, now: Int64) -> Int64 { min(value, now) }

    // Tuwunel expiry and an unencrypted Apple bridge may speak as the
    // signed-in sender. This exception is only for a structured reference.
    static func parse(_ json: String, trustedSenders: Set<String> = [],
                      owner: String? = nil, expectedSender: String? = nil) -> Update? {
        guard json.utf8.count <= 65_536, let data = json.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let content = event["content"] as? [String: Any],
              let id = event["event_id"] as? String,
              let sender = event["sender"] as? String, !sender.isEmpty,
              expectedSender == nil || expectedSender == sender else { return nil }
        let relation = (content["m.relates_to"] ?? content["relates_to"]) as? [String: Any]
        let status: BridgeStatus
        let target: String
        if event["type"] as? String == eventType {
            guard trustedSenders.contains(sender) || sender == owner,
                  relation?["rel_type"] as? String == "m.reference",
                  let referenced = relation?["event_id"] as? String else { return nil }
            target = referenced
            let reason = safeLabel(content["message"] as? String ?? content["reason"] as? String ?? "Bridge delivery failed")
            switch content["status"] as? String {
            case "SUCCESS": status = .delivered
            case "PENDING": status = .pending
            case "FAIL_RETRIABLE":
                // Older bridges omit can_retry. Explicit denial, invalid flags
                // and uncertain or expired sends must never create a new send.
                let allowed = content["can_retry"].map { value in
                    guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
                    return flag.boolValue
                } ?? true
                let terminal = ["delivery_unknown", "delivery_expired"].contains(content["error"] as? String ?? "")
                status = allowed && !terminal ? .failedRetriable(reason) : .failedPermanent(reason)
            case "FAIL_PERMANENT": status = .failedPermanent(reason)
            default: return nil
            }
        } else {
            guard event["type"] as? String == "m.room.message",
                  content["msgtype"] as? String == "m.notice",
                  trustedSenders.contains(sender), let body = content["body"] as? String,
                  isFailureNotice(body),
                  let reply = relation?["m.in_reply_to"] as? [String: Any],
                  let referenced = reply["event_id"] as? String else { return nil }
            target = referenced
            status = .failedPermanent(safeLabel(noticeReason(body)))
        }
        guard !id.isEmpty, !target.isEmpty, id != target else { return nil }
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        let timestamp = boundedTimestamp((event["origin_server_ts"] as? NSNumber)?.int64Value ?? 0, now: now)
        let network = (content["network"] as? String).flatMap(knownNetwork)
        let update = Update(id: id, target: target, timestamp: timestamp, status: status, network: network)
        guard case .failedRetriable(let reason) = status, update.usesAppleRetry else { return update }
        // Older Apple bridges omit the deadline. Their report cannot extend the retry window.
        let limit = max(0, timestamp) + 600_000
        let deadline = min(limit, content["retry_until_ms"].map { $0 as? Int64 ?? 0 } ?? limit)
        return Update(id: id, target: target, timestamp: timestamp,
                      status: deadline > now ? status : .failedPermanent(reason),
                      network: network, retryUntil: deadline)
    }

    /// Bridges that are not set to send status events, the default of the
    /// mautrix ones, answer the message with a notice instead:
    /// "⚠️ Your message was not bridged: reason", or "may not have been".
    static func isFailureNotice(_ body: String) -> Bool {
        let text = noticeText(body).lowercased()
        if text.hasPrefix("브리지(") && text.contains("서버가 이 메시지의 전달을 중단했습니다.") { return true }
        return ["전송 실패:", "수정 실패:", "삭제 실패:",
                "메시지가 너무 늦게 브리지에 도착해 카카오톡으로 보내지 않았습니다.",
                "카카오톡 발신 요청의 큐 id가 확인되지 않아 전달 여부를 알 수 없습니다.",
                "카카오톡 서버 메시지 id가 확인되지 않아 전달 여부를 알 수 없습니다.",
                "your message was not bridged", "your message may not have been bridged",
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

    // Local UI state never changes the ordering of server acknowledgements.
    private var local: [String: BridgeStatus] = [:]
    private var evicted: [String: Int64] = [:]
    private var oldestSafeRetry = Int64.min

    func display(_ update: Update, now: Int64) -> BridgeStatus {
        if case .failedRetriable(let reason) = update.status, let end = update.retryUntil, now >= end {
            return .failedPermanent(reason)
        }
        return local[update.target] ?? update.status
    }

    mutating func beginRetry(_ target: String, now: Int64) -> Update? {
        guard let update = latest[target], case .failedRetriable = display(update, now: now) else { return nil }
        local[target] = .pending
        return update
    }

    mutating func finishRetry(_ update: Update, sent: Bool) {
        guard latest[update.target]?.id == update.id, local[update.target] == .pending,
              case .failedRetriable(let reason) = update.status else { return }
        // Apple will acknowledge the original event. Other bridges send a separate message.
        local[update.target] = sent ? (update.usesAppleRetry ? .pending : .failedResent(reason)) : nil
    }

    mutating func ingest(_ update: Update) {
        guard seen.insert(update.id).inserted else { return }
        seenOrder.append(update.id)
        if seenOrder.count > 1000 { seen.remove(seenOrder.removeFirst()) }
        if let old = latest[update.target] {
            guard old.status != .delivered, update.timestamp > old.timestamp ||
                (update.timestamp == old.timestamp && update.precedence > old.precedence) else { return }
        } else if update.status != .delivered {
            if let previous = evicted[update.target], update.timestamp <= previous { return }
            if case .failedRetriable = update.status, update.timestamp <= oldestSafeRetry { return }
        }
        evicted[update.target] = nil
        local[update.target] = nil
        latest[update.target] = update
        order.removeAll { $0 == update.target }
        order.append(update.target)
        if order.count > 500, let old = latest.removeValue(forKey: order.removeFirst()) {
            local[old.target] = nil
            // Keep compact, exact watermarks beyond the full-status cache. When
            // rotating a generation, never offer unverified historical retries.
            if evicted.count >= 4096 {
                oldestSafeRetry = max(oldestSafeRetry, evicted.values.max() ?? .min)
                evicted.removeAll(keepingCapacity: true)
            }
            evicted[old.target] = old.timestamp
        }
    }
}
