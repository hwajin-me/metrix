import Foundation
import RelayInterface
import Testing
@testable import RelayKit

/// docs/contracts/TIMELINE-REPEATS-001.md
struct RepeatedEventsTests {
    private func row(_ id: String, _ body: String) -> TimelineMessage {
        TimelineMessage(id: id, senderID: "@a:x", body: body, timestamp: .distantPast, isOutgoing: true)
    }

    @Test func anEventIsShownOnce() {
        var rows = [row("$1", "a"), row("$2", "first"), row("$2", "second"), row("$3", "c")]
        let had = RepeatedEvents.drop(from: &rows)
        #expect(had)
        #expect(rows.map(\.body) == ["a", "second", "c"])
        let again = RepeatedEvents.drop(from: &rows)
        #expect(!again)
    }

    /// Two messages that say the same are two, and one being sent is its own.
    @Test func equalTextsStay() {
        var rows = [row("$1", "ok"), row("$2", "ok"), row("local", "ok"), row("local", "ok")]
        let had = RepeatedEvents.drop(from: &rows)
        #expect(!had && rows.count == 4)
    }

    @Test func repairsWaitLongerAndEnd() {
        var repeats = RepeatedEvents()
        let start = ContinuousClock.now
        let waits = (0..<6).map { _ in repeats.repairDelay(now: start) }
        #expect(waits == [.milliseconds(300), .milliseconds(1200), .milliseconds(4800), .milliseconds(19200), .milliseconds(76800), nil])
        // A new one much later starts over.
        #expect(repeats.repairDelay(now: start + .seconds(121)) == .milliseconds(300))
    }
}
