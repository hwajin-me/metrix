import Foundation
import RelayInterface

/// Matrix SDK 26.6.6 can list one event twice, and drop another, when several
/// messages are sent while a sync brings them back: its store of the room gets
/// out of step. A repeated event is the sign of it. It is never shown twice,
/// and the room's store is emptied, after which the SDK loads it again.
nonisolated struct RepeatedEvents {
    /// Leaves out all but the last of the rows with one event ID.
    ///
    /// - Returns: Whether there were any.
    static func drop(from messages: inout [TimelineMessage]) -> Bool {
        var seen = Set<String>(minimumCapacity: messages.count)
        var repeated = IndexSet()
        for index in messages.indices.reversed() where messages[index].eventID.hasPrefix("$") {
            if !seen.insert(messages[index].eventID).inserted { repeated.insert(index) }
        }
        guard !repeated.isEmpty else { return false }
        messages = messages.indices.filter { !repeated.contains($0) }.map { messages[$0] }
        return true
    }

    private var last: ContinuousClock.Instant?
    private var inARow = 0

    /// How long to wait before the store is emptied. Soon, as the server
    /// has just answered; later each time it did not help, and not for ever.
    mutating func repairDelay(now: ContinuousClock.Instant = .now) -> Duration? {
        if let last, now - last > .seconds(120) { inARow = 0 }
        guard inARow < 5 else { return nil }
        last = now
        inARow += 1
        return .milliseconds(300) * (1 << (2 * (inARow - 1)))
    }
}
