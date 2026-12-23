import Foundation

/// Bounded event-ID deduplication, independent of sender clocks.
public struct AnnouncedMessages: Sendable {
    private var eventIDs: Set<String> = []
    private var arrivalOrder: [String] = []
    private var arrivalCursor = 0
    private var pendingKey: [String: String] = [:]
    private var undecryptedOrder: [String] = []
    private var undecrypted: [String: [String]] = [:]

    nonisolated public init() {}

    /// A message is still waiting for its keys.
    nonisolated public var hasUndecrypted: Bool { !undecrypted.isEmpty }

    nonisolated public mutating func admitSynced(eventID: String) -> Bool {
        // Most sync events never had a placeholder. Do not rebuild every
        // pending bucket on that hot path.
        if let key = pendingKey.removeValue(forKey: eventID) {
            undecrypted[key]?.removeAll { $0 == eventID }
            if undecrypted[key]?.isEmpty == true {
                undecrypted[key] = nil
                undecryptedOrder.removeAll { $0 == key }
            }
        }
        guard eventIDs.insert(eventID).inserted else { return false }
        if arrivalOrder.count < 2_000 {
            arrivalOrder.append(eventID)
        } else {
            eventIDs.remove(arrivalOrder[arrivalCursor])
            arrivalOrder[arrivalCursor] = eventID
            arrivalCursor = (arrivalCursor + 1) % arrivalOrder.count
        }
        return true
    }

    @discardableResult
    nonisolated public mutating func noteUndecrypted(eventID: String, timestamp: UInt64, sender: String) -> Bool {
        guard !eventIDs.contains(eventID), pendingKey[eventID] == nil else { return false }
        let key = "\(timestamp)|\(sender)"
        if undecrypted[key] == nil {
            undecryptedOrder.append(key)
            if undecryptedOrder.count > 2_000 {
                let oldest = undecryptedOrder.removeFirst()
                for id in undecrypted.removeValue(forKey: oldest) ?? [] { pendingKey[id] = nil }
            }
        }
        pendingKey[eventID] = key
        undecrypted[key, default: []].append(eventID)
        if undecrypted[key, default: []].count > 16 {
            let evicted = undecrypted[key, default: []].removeFirst()
            pendingKey[evicted] = nil
        }
        return true
    }

    /// The text of the very event a placeholder was shown for.
    nonisolated public mutating func admitDecrypted(eventID: String) -> Bool {
        guard pendingKey[eventID] != nil else { return false }
        return admitSynced(eventID: eventID)
    }

    /// As above, where only the time and the sender are known.
    nonisolated public mutating func admitDecrypted(timestamp: UInt64, sender: String) -> Bool {
        takeDecryptedID(timestamp: timestamp, sender: sender) != nil
    }

    /// The snapshot has no ID. Recover the original ID for sender routing
    /// only, never to claim a delivery receipt for an ambiguous snapshot.
    nonisolated public mutating func takeDecryptedID(timestamp: UInt64, sender: String) -> String? {
        let key = "\(timestamp)|\(sender)"
        guard let id = undecrypted[key]?.first, admitSynced(eventID: id) else { return nil }
        return id
    }
}

public enum NotificationOwnerPolicy {
    nonisolated public static func matches(_ owner: String?, currentUser: String?) -> Bool {
        guard let owner, !owner.isEmpty, let currentUser, !currentUser.isEmpty else { return false }
        return owner == currentUser
    }
}
