import Foundation
import RelayInterface
import Testing
@testable import Metrix

struct CombinedSpacesTests {
    @Test("Phone normalization preserves countries and local digits")
    func numbersMatch() {
        #expect(CombinedSpaces.phoneNumber(in: "+82 10-1234-5678") == "821012345678")
        #expect(CombinedSpaces.phoneNumber(in: "010-1234-5678") == "01012345678")
        #expect(CombinedSpaces.phoneNumber(in: "(010) 1234 5678") == "01012345678")
        #expect(CombinedSpaces.bridgedNumber("sms_821012345678") == "821012345678")
        #expect(CombinedSpaces.bridgedNumber("gmessages_+821012345678") == "821012345678")
        #expect(CombinedSpaces.bridgedNumber("@rcs_01012345678") == "01012345678")
        #expect(CombinedSpaces.phoneNumber(in: "+1 212 555 1234") != CombinedSpaces.phoneNumber(in: "+44 212 555 1234"))
        #expect(CombinedSpaces.phoneNumber(in: "01012345678") != CombinedSpaces.phoneNumber(in: "+821012345678"))
        #expect(CombinedSpaces.phoneNumber(in: "01+012345678") == nil)
        #expect(CombinedSpaces.phoneNumber(in: "++821012345678") == nil)
    }

    @Test("Names and short numbers are not phone numbers")
    func namesAreNot() {
        #expect(CombinedSpaces.phoneNumber(in: "Alice") == nil)
        #expect(CombinedSpaces.phoneNumber(in: "1234") == nil)
        #expect(CombinedSpaces.phoneNumber(in: "Project room 2024 planning notes 12345678") == nil)
        #expect(CombinedSpaces.phoneNumber(in: nil) == nil)
        #expect(CombinedSpaces.phoneNumber(in: "Order 20261221") == nil)
        // Telegram and Discord name people by numbers that are not phones.
        #expect(CombinedSpaces.bridgedNumber("telegram_123456789012") == nil)
        #expect(CombinedSpaces.bridgedNumber("discord_987654321098765") == nil)
    }
}

@MainActor
struct CombinedGroupingTests {
    private func direct(_ id: String, with user: String, at minutes: Double) -> RoomSummary {
        let room = RoomSummary(id: id, name: id, lastMessageTimestamp: Date(timeIntervalSince1970: minutes * 60), isDirect: true)
        room.directUserId = user
        return room
    }

    @Test("The last displayed incoming message wins ties, ignoring notices and local echoes")
    func replyOrder() {
        let a = direct("a", with: "@a:example.org", at: 2)
        let b = direct("b", with: "@b:example.org", at: 1)
        func event(_ id: String, _ sender: String, _ time: Double, outgoing: Bool = false) -> TimelineMessage {
            TimelineMessage(id: id, eventID: id, senderID: sender, body: id,
                            timestamp: Date(timeIntervalSince1970: time), isOutgoing: outgoing)
        }
        let entries = CombinedConversationView.merge([
            "a": [event("a1", "@a:example.org", 1), event("notice", "@bridge:example.org", 2),
                  event("echo", "@a:example.org", 3, outgoing: true)],
            "b": [event("b1", "@b:example.org", 1)]
        ])
        #expect(CombinedConversationView.replyRoom(in: entries, rooms: [a, b])?.id == "b")
        #expect(CombinedConversationView.replyRoom(in: [], rooms: [a, b])?.id == "a")
    }

    @Test("One person's SMS and RCS conversations are one row, led by the newest")
    func groupsByNumber() {
        let rcs = direct("!rcs", with: "@rcs_01012345678:example.org", at: 2)
        let sms = direct("!sms", with: "@sms_01012345678:example.org", at: 1)
        let other = direct("!other", with: "@sms_01099998888:example.org", at: 0)
        let (shown, merged) = CombinedSpaces.group([rcs, sms, other], ownServer: nil)
        #expect(shown.map(\.id) == ["!rcs", "!other"])
        #expect(merged["!rcs"]?.map(\.id) == ["!sms"])
    }
}

@MainActor
struct CombinedCountryGroupingTests {
    @Test("Different countries and ambiguous local numbers remain separate")
    func separatesNumbers() {
        let users = ["@sms_+12125551234:example.org", "@rcs_+442125551234:example.org",
                     "@sms_01012345678:example.org", "@rcs_+821012345678:example.org"]
        let rooms = users.enumerated().map { index, user in
            let room = RoomSummary(id: "!room\(index)", name: "Phone", isDirect: true)
            room.directUserId = user
            return room
        }
        let (shown, merged) = CombinedSpaces.group(rooms, ownServer: nil)
        #expect(shown.count == rooms.count)
        #expect(merged.isEmpty)
    }
}

@MainActor
struct CombinedTimelineTests {
    private func message(_ id: String, _ seconds: Double) -> TimelineMessage {
        TimelineMessage(id: id, eventID: id, senderID: "@test:example.org", body: id,
                        timestamp: Date(timeIntervalSince1970: seconds), isOutgoing: false)
    }

    @Test("Ties preserve source order and use room ID across rooms")
    func sameInstant() {
        let a = [message("z", 1), message("a", 1)]
        let b = [message("z", 1)]
        for rooms in [["b": b, "a": a], ["a": a, "b": b]] {
            #expect(CombinedConversationView.merge(rooms).map(\.id) == ["a/z", "a/a", "b/z"])
        }
    }

    @Test("Older pages interleave without moving the original rows relative to each other")
    func interleavedHistory() {
        let a = [message("first", 1), message("last", 5)]
        let b = [message("recent", 4)]
        let original = CombinedConversationView.merge(["a": a, "b": b]).map(\.id)
        let result = CombinedConversationView.merge(["a": a, "b": [message("old", 0), message("middle", 2)] + b]).map(\.id)
        #expect(result == ["b/old", "a/first", "b/middle", "b/recent", "a/last"])
        #expect(result.filter { original.contains($0) } == original)
    }
}
