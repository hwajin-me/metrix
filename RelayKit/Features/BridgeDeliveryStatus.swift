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

    static func parse(_ json: String) -> Update? {
        guard let data = json.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let content = event["content"] as? [String: Any],
              let id = event["event_id"] as? String else { return nil }
        let relation = (content["m.relates_to"] ?? content["relates_to"]) as? [String: Any]
        let status: BridgeStatus
        let target: String
        if event["type"] as? String == eventType {
            guard relation?["rel_type"] as? String == "m.reference",
                  let referenced = relation?["event_id"] as? String else { return nil }
            target = referenced
            let reason = content["message"] as? String ?? content["reason"] as? String ?? "Bridge delivery failed"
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
                  isBridgeBot(sender), let body = content["body"] as? String,
                  ["error", "failed", "failure", "unable", "could not", "not delivered"].contains(where: body.lowercased().contains),
                  let reply = relation?["m.in_reply_to"] as? [String: Any],
                  let referenced = reply["event_id"] as? String else { return nil }
            target = referenced
            status = .failedPermanent(body)
        }
        return Update(id: id, target: target,
                      timestamp: (event["origin_server_ts"] as? NSNumber)?.int64Value ?? 0,
                      status: status, network: content["network"] as? String)
    }

    private static func isBridgeBot(_ sender: String) -> Bool {
        let local = sender.drop(while: { $0 == "@" }).split(separator: ":").first.map(String.init)?.lowercased() ?? ""
        return local.hasSuffix("bot") || ["mautrix_", "mautrix-", "bridge_", "bridge-"].contains(where: local.hasPrefix)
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
        if let old = latest[update.target], old.timestamp > update.timestamp { return }
        latest[update.target] = update
        order.removeAll { $0 == update.target }
        order.append(update.target)
        if order.count > 500 { latest.removeValue(forKey: order.removeFirst()) }
    }
}
