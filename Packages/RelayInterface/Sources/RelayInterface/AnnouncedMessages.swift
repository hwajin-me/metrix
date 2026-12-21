import Foundation

/// The messages of one room announced so far, by Matrix event ID.
///
/// The sync's notification handler is the source: it gives each event with
/// its ID once the homeserver's push rules say it notifies. The room's latest
/// event carries no ID (the SDK's `LatestEventValue` has only time, sender
/// and content), so it is used only for an event the sync could not decrypt
/// yet, matched by that event's time and sender.
public struct AnnouncedMessages: Sendable {
    private var eventIDs: Set<String> = []
    /// Encrypted events the sync brought before their keys: "time|sender" to ID.
    private var undecrypted: [String: String] = [:]

    nonisolated public init() {}

    /// Whether to announce a message the sync brought.
    nonisolated public mutating func admitSynced(eventID: String) -> Bool {
        trim()
        undecrypted = undecrypted.filter { $0.value != eventID }
        return eventIDs.insert(eventID).inserted
    }

    /// Remembers a notifying event the sync could not read yet.
    nonisolated public mutating func noteUndecrypted(eventID: String, timestamp: UInt64, sender: String) {
        trim()
        guard !eventIDs.contains(eventID) else { return }
        undecrypted["\(timestamp)|\(sender)"] = eventID
    }

    /// Whether a latest event, now readable, is one of those and still unannounced.
    nonisolated public mutating func admitDecrypted(timestamp: UInt64, sender: String) -> Bool {
        guard let eventID = undecrypted.removeValue(forKey: "\(timestamp)|\(sender)") else { return false }
        return eventIDs.insert(eventID).inserted
    }

    /// Only recent messages can still come a second time.
    private nonisolated mutating func trim() {
        if eventIDs.count > 2_000 { eventIDs = [] }
        if undecrypted.count > 200 { undecrypted = [:] }
    }
}
