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

    /// Lists as the SDK gave them, seen in the server test.
    @Test(arguments: [["0", "1", "2", "3", "3", "4", "5", "4", "5"], ["0", "1", "2", "3", "4", "5", "4", "5"],
                      ["0", "1", "2", "3", "3", "4", "4", "5", "5"]])
    func theLastPlaceIsTheRightOne(bodies: [String]) {
        var rows = bodies.map { row("$" + $0, $0) }
        _ = RepeatedEvents.drop(from: &rows)
        #expect(rows.map(\.body) == ["0", "1", "2", "3", "4", "5"])
    }

    @Test func onesOwnMessagesFollowTheServersTimes() {
        func at(_ id: String, _ time: Double, mine: Bool = true, state: TimelineMessage.SendState? = nil) -> TimelineMessage {
            var row = TimelineMessage(id: id, senderID: mine ? "@a:x" : "@b:x", body: id,
                                      timestamp: Date(timeIntervalSince1970: time), isOutgoing: mine)
            row.sendState = state
            return row
        }
        var rows = [at("$1", 1), at("$3", 3), at("$2", 2), at("$4", 4)]
        let moved = RepeatedEvents.order(&rows)
        #expect(moved && rows.map(\.id) == ["$1", "$2", "$3", "$4"])
        let again = RepeatedEvents.order(&rows)
        #expect(!again)

        // Others' messages come from servers with clocks of their own: neither
        // they nor what stands on their other side is moved.
        rows = [at("$5", 5), at("$b", 1, mine: false), at("$4", 4), at("$c", 0, mine: false)]
        let others = RepeatedEvents.order(&rows)
        #expect(!others)

        // This device's clock may be behind.
        rows = [at("$1", 100), at("$2", 90, state: .sent), at("t3", 91, state: .notSentYet)]
        let local = RepeatedEvents.order(&rows)
        #expect(!local && rows.map(\.id) == ["$1", "$2", "t3"])

        // Sent within one millisecond: as the SDK has them.
        rows = [at("$2", 1), at("$1", 1)]
        let equal = RepeatedEvents.order(&rows)
        #expect(!equal)
    }
}
