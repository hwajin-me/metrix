import Foundation

/// Bounded event-ID deduplication, independent of sender clocks.
public struct AnnouncedMessages: Sendable {
    private var eventIDs: Set<String> = []
    private var arrivalOrder: [String] = []
    private var undecryptedOrder: [String] = []
    private var undecrypted: [String: [String]] = [:]

    nonisolated public init() {}

    /// A message is still waiting for its keys.
    nonisolated public var hasUndecrypted: Bool { !undecrypted.isEmpty }

    nonisolated public mutating func admitSynced(eventID: String) -> Bool {
        undecrypted = undecrypted.mapValues { $0.filter { $0 != eventID } }.filter { !$0.value.isEmpty }
        undecryptedOrder.removeAll { undecrypted[$0] == nil }
        guard eventIDs.insert(eventID).inserted else { return false }
        arrivalOrder.append(eventID)
        if arrivalOrder.count > 2_000 {
            eventIDs.remove(arrivalOrder.removeFirst())
        }
        return true
    }

    @discardableResult
    nonisolated public mutating func noteUndecrypted(eventID: String, timestamp: UInt64, sender: String) -> Bool {
        guard !eventIDs.contains(eventID), !undecrypted.values.contains(where: { $0.contains(eventID) }) else { return false }
        let key = "\(timestamp)|\(sender)"
        if undecrypted[key] == nil {
            undecryptedOrder.append(key)
            if undecryptedOrder.count > 2_000 { undecrypted.removeValue(forKey: undecryptedOrder.removeFirst()) }
        }
        if !undecrypted[key, default: []].contains(eventID) {
            undecrypted[key, default: []].append(eventID)
            if undecrypted[key, default: []].count > 16 { undecrypted[key]?.removeFirst() }
        }
        return true
    }

    /// The text of the very event a placeholder was shown for.
    nonisolated public mutating func admitDecrypted(eventID: String) -> Bool {
        guard undecrypted.values.contains(where: { $0.contains(eventID) }) else { return false }
        return admitSynced(eventID: eventID)
    }

    /// As above, where only the time and the sender are known.
    nonisolated public mutating func admitDecrypted(timestamp: UInt64, sender: String) -> Bool {
        let key = "\(timestamp)|\(sender)"
        guard let eventID = undecrypted[key]?.first else { return false }
        return admitSynced(eventID: eventID)
    }
}

public enum NotificationOwnerPolicy {
    nonisolated public static func matches(_ owner: String?, currentUser: String?) -> Bool {
        guard let owner, !owner.isEmpty, let currentUser, !currentUser.isEmpty else { return false }
        return owner == currentUser
    }
}
