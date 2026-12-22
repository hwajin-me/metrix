import Foundation
import RelayInterface
import Testing
@testable import Metrix
@testable import RelayKit

struct BridgeFinderTests {
    @Test("Only accounts of one's own server with a prefix are a bridge's")
    func prefixes() {
        #expect(BridgeFinder.prefix(of: "@whatsapp_4915:me.org", ownServer: "ME.org") == "whatsapp")
        #expect(BridgeFinder.prefix(of: "@whatsapp_4915:other.org", ownServer: "me.org") == nil)
        #expect(BridgeFinder.prefix(of: "@alice:me.org", ownServer: "me.org") == nil)
        #expect(BridgeFinder.prefix(of: "@a1_b:me.org", ownServer: "me.org") == nil)
        #expect(BridgeFinder.prefix(of: "@sms_:me.org", ownServer: "me.org") == nil)
        #expect(BridgeFinder.prefix(of: nil, ownServer: "me.org") == nil)
    }

    @Test("Conversations are counted by bridge, direct ones asked first")
    func finds() {
        var group = RoomSummary(id: "!g", name: "Group")
        group.lastSenderId = "@sms_1:me.org"
        group.lastMessageTimestamp = Date(timeIntervalSince1970: 100)
        var direct = RoomSummary(id: "!d", name: "Direct", isDirect: true)
        direct.directUserId = "@sms_2:me.org"
        direct.lastSenderId = "@me:me.org"
        direct.lastMessageTimestamp = Date(timeIntervalSince1970: 900)
        let found = BridgeFinder.find(in: [group, direct, RoomSummary(id: "!x", name: "X")], ownUser: "@me:me.org", ownServer: "me.org")
        #expect(found.count == 1)
        #expect(found.first?.bridge.conversations == 2)
        #expect(found.first?.samples == ["!d", "!g"])
        // One's own message says nothing of what the bridge brings in.
        #expect(found.first?.bridge.lastReceived == Date(timeIntervalSince1970: 100))
    }

    @Test("A bridge is named by its state event, with a bot of one's own server")
    func describes() {
        func state(_ bot: String) -> [[String: Any]] {
            [["type": "m.room.name", "content": ["name": "x"]],
             ["type": "uk.half-shot.bridge", "content": ["bridgebot": bot, "protocol": ["id": "signal", "displayname": "Signal"]]]]
        }
        #expect(BridgeFinder.describe(state("@signalbot:me.org"), ownServer: "me.org")?.network == "Signal")
        #expect(BridgeFinder.describe(state("@signalbot:me.org"), ownServer: "me.org")?.bot == "@signalbot:me.org")
        #expect(BridgeFinder.describe(state("@signalbot:evil.org"), ownServer: "me.org") == nil)
        #expect(BridgeFinder.describe([], ownServer: "me.org") == nil)
    }
}
