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
