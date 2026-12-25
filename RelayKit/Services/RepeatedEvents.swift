import Foundation
import RelayInterface

/// Matrix SDK 26.6.6 can list one event twice when several messages are sent
/// while a sync brings them back. Each is shown once, at its last place, which
/// is where the sync put it. Its store of the room is left alone: emptying it
/// can lose more than it repairs. See docs/contracts/TIMELINE-REPEATS-001.md.
nonisolated enum RepeatedEvents {
    /// Leaves out all but the last of the rows with one event ID.
    ///
    /// - Parameter note: Told of each event left out.
    /// - Returns: Whether there were any.
    static func drop(from messages: inout [TimelineMessage], note: (String) -> Void = { _ in }) -> Bool {
        var seen = Set<String>(minimumCapacity: messages.count)
        var repeated = IndexSet()
        for index in messages.indices.reversed() where messages[index].eventID.hasPrefix("$") {
            if !seen.insert(messages[index].eventID).inserted { repeated.insert(index) }
        }
        guard !repeated.isEmpty else { return false }
        for index in repeated { note(messages[index].eventID) }
        messages = messages.indices.filter { !repeated.contains($0) }.map { messages[$0] }
        return true
    }

    /// Puts one's own messages that follow each other into the order the
    /// server took them in, which the same fault can swap. All of them come
    /// from one server, so its times can be compared; those still on their
    /// way carry this device's time and are left where they are. Only the end
    /// of the list is looked at, where messages have just been sent.
    ///
    /// - Returns: Whether anything moved.
    static func order(_ messages: inout [TimelineMessage]) -> Bool {
        func isMine(_ row: TimelineMessage) -> Bool {
            row.isOutgoing && row.sendState == nil && row.eventID.hasPrefix("$")
        }
        var moved = false
        var end = messages.count
        let first = max(0, end - 60)
        while end > first {
            guard isMine(messages[end - 1]) else { end -= 1; continue }
            var start = end - 1
            while start > first, isMine(messages[start - 1]) { start -= 1 }
            let run = messages[start..<end]
            if zip(run, run.dropFirst()).contains(where: { $0.timestamp > $1.timestamp }) {
                let sorted = run.enumerated().sorted {
                    ($0.element.timestamp, $0.offset) < ($1.element.timestamp, $1.offset)
                }
                messages.replaceSubrange(start..<end, with: sorted.map(\.element))
                moved = true
            }
            end = start
        }
        return moved
    }
}
