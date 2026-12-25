import Foundation
import RelayInterface
import Testing
@testable import Metrix
@testable import RelayKit

struct BridgeFinderTests {
    @MainActor @Test func defaultsPreserveManualRules() {
        var rule = BridgeNotificationDefaults.Rule(bot: "@smsbot:me.org", level: .mentions)
        #expect(rule.canUpdate(room: "!room", actual: nil))
        #expect(!rule.canUpdate(room: "!room", actual: .mute))
        rule.applied["!room"] = .mentions
        rule.level = .inherit
        #expect(rule.canUpdate(room: "!room", actual: .mentionsAndKeywordsOnly))
        #expect(!rule.canUpdate(room: "!room", actual: .allMessages))
        #expect(!rule.canUpdate(room: "!other", actual: nil))
    }

    /// Two devices with the same rule: turned off on one, the other must not
    /// set it again at its next launch.
    @MainActor @Test func releasedRoomsStayReleased() throws {
        var rule = BridgeNotificationDefaults.Rule(bot: "@smsbot:me.org", level: .mute)
        rule.applied["!room"] = .mute
        #expect(!rule.canUpdate(room: "!room", actual: nil))
        rule.applied["!room"] = nil
        rule.released = ["!room"]
        rule.others = ["!person"]
        #expect(!rule.canUpdate(room: "!room", actual: nil))
        #expect(!rule.canUpdate(room: "!person", actual: nil))
        #expect(rule.canUpdate(room: "!new", actual: nil))
        // Saved before these were kept.
        let old = Data(#"{"bot":"@smsbot:me.org","level":"mute","applied":{"!room":"mute"}}"#.utf8)
        #expect(try JSONDecoder().decode(BridgeNotificationDefaults.Rule.self, from: old).released == nil)
    }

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

struct AdminAndCatalogTests {
    @Test func advertisedWithoutRooms() {
        let room = BridgeInfo(id: "sms", name: "SMS", botID: "@smsbot:example.org", conversations: 2)
        let merged = BridgeFinder.merge([room], advertised: ["SMS", "chat_bridge", "chat_bridge", ""])
        #expect(merged.count == 2)
        #expect(merged.contains(room))
        #expect(merged.first { $0.id == "chat_bridge" }?.conversations == 0)
        #expect(BridgeFinder.merge([], advertised: (0..<32).map(String.init)).count == 32)
    }

    @Test func operationsHaveDistinctPaths() throws {
        #expect(Set(AdminOperation.all.map(\.id)).count == AdminOperation.all.count)
        for op in AdminOperation.all {
            let fields = Dictionary(uniqueKeysWithValues: op.fields.map { ($0, "example") })
            #expect(try op.path(fields).allSatisfy { !$0.hasPrefix(":") })
            if let field = op.fields.first {
                #expect(throws: AdminError.self) { try op.path([field: ".."]) }
            }
        }
    }

    @MainActor @Test func missingCreationDate() {
        #expect(MatrixService.adminUser(["name": "@a:example.org", "creation_ts": 0])?.createdAt == nil)
        #expect(MatrixService.adminUser(["name": "@a:example.org", "creation_ts": 1700000000])?.createdAt != nil)
    }
}
