import Foundation

/// The messages of one room announced so far. A message is learned of twice,
/// from the sync and as the room's latest event, in either order.
public struct AnnouncedMessages: Sendable {
    private var eventIDs: Set<String> = []
    /// By time and sender: the latest event comes without its ID, and after
    /// an edit with another text.
    private var synced: Set<String> = []
    private var latest: Set<String> = []

    nonisolated public init() {}

    /// Whether to announce a message the sync brought.
    nonisolated public mutating func admitSynced(
        eventID: String, timestamp: UInt64, sender: String, body: String
    ) -> Bool {
        trim()
        guard eventIDs.insert(eventID).inserted else { return false }
        synced.insert("\(timestamp)|\(sender)")
        return !latest.contains("\(timestamp)|\(sender)|\(body)")
    }

    /// Whether to announce a message seen as the latest event.
    nonisolated public mutating func admitLatest(timestamp: UInt64, sender: String, body: String) -> Bool {
        trim()
        latest.insert("\(timestamp)|\(sender)|\(body)")
        return !synced.contains("\(timestamp)|\(sender)")
    }

    /// Only recent messages can still come a second time.
    private nonisolated mutating func trim() {
        if eventIDs.count > 2_000 { (eventIDs, synced) = ([], []) }
        if latest.count > 2_000 { latest = [] }
    }
}
