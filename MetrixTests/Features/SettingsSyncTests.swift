// SettingsSyncTests.swift

import Foundation
import Testing
@testable import Metrix
@testable import RelayKit

private final class FakeCloud: SettingsCloud {
    var values: [String: Any] = [:]
    var writes = 0
    func value(_ key: String) -> Any? { values[key] }
    func put(_ value: Any, _ key: String) { values[key] = value; writes += 1 }
    func delete(_ key: String) { values[key] = nil }
    func flush() -> Bool { true }
    var keys: [String] { Array(values.keys) }
}

struct SettingsSyncTests {
    private let cloud = FakeCloud()
    private let alice = KnownAccount(userId: "@alice:example.org", homeserver: "https://matrix.example.org")

    private func device(on: Bool = true, platform: String = "mac") -> (SettingsSync, UserDefaults) {
        let defaults = UserDefaults(suiteName: "sync-\(UUID().uuidString)")!
        defaults.set(on, forKey: SettingsSync.enabledKey)
        return (SettingsSync(cloud: cloud, defaults: defaults, platform: platform), defaults)
    }

    @Test func sizesStayOnTheirPlatform() {
        let key = LayoutValue.composeSize.key
        let (mac, macStore) = device()
        mac.begin(account: alice)
        let (phone, phoneStore) = device(platform: "ios")
        phone.begin(account: alice)
        let (pad, padStore) = device(platform: "ios")
        pad.begin(account: alice)
        macStore.set(1.2, forKey: key)
        mac.push()
        phoneStore.set(0.9, forKey: key)
        phone.push()
        for device in [mac, phone, pad] { device.pull() }
        #expect(macStore.double(forKey: key) == 1.2)
        #expect(phoneStore.double(forKey: key) == 0.9)
        #expect(padStore.double(forKey: key) == 0.9)
    }

    /// Up to build 34 both platforms wrote one key.
    @Test func sharedSizesAreKeptWhenTheySplit() throws {
        let key = LayoutValue.radius.key
        cloud.values[key] = 9.0
        let (updated, store) = device()
        store.set(9.0, forKey: key)
        store.set(["account": alice.userId, "values": [key: 9.0]] as [String: Any], forKey: "settingsSync.agreed")
        updated.begin(account: alice)
        #expect(store.double(forKey: key) == 9)
        #expect(cloud.values["mac." + key] as? Double == 9)
        let (fresh, freshStore) = device(platform: "ios")
        fresh.begin(account: alice)
        #expect(freshStore.double(forKey: key) == 9)
    }

    @Test func mergesRoomsAndKeepsDeletionAcrossRestart() throws {
        let key = RoomBehaviorStore.storageKey
        let (one, first) = device()
        first.set(try JSONEncoder().encode(["!a:x": RoomBehaviorOverrides(showMediaPreviews: false)]), forKey: key)
        one.begin(account: alice)
        let (two, second) = device()
        two.begin(account: alice)
        var rooms = try JSONDecoder().decode([String: RoomBehaviorOverrides].self, from: #require(second.data(forKey: key)))
        rooms["!b:x"] = RoomBehaviorOverrides(showURLPreviews: false)
        second.set(try JSONEncoder().encode(rooms), forKey: key)
        first.set(try JSONEncoder().encode([String: RoomBehaviorOverrides]()), forKey: key)
        one.push()
        two.push()
        one.pull()
        let merged = try JSONDecoder().decode([String: RoomBehaviorOverrides].self, from: #require(first.data(forKey: key)))
        #expect(merged["!a:x"] == nil)
        #expect(merged["!b:x"] != nil)
        let restarted = SettingsSync(cloud: cloud, defaults: second)
        restarted.begin(account: alice)
        let writes = cloud.writes
        restarted.push()
        one.push()
        #expect(cloud.writes == writes)
    }

    @Test func simpleDeletionAndSignOut() {
        let (one, first) = device()
        first.set("dark", forKey: "appearance.mode")
        one.begin(account: alice)
        let (two, second) = device()
        two.begin(account: alice)
        first.removeObject(forKey: "appearance.mode")
        one.push()
        two.pull()
        #expect(second.object(forKey: "appearance.mode") == nil)
        one.end()
        one.begin(account: alice)
        #expect(cloud.values["appearance.mode"] == nil)
    }

    @Test func carriesSettingsToAnotherDevice() {
        let (one, first) = device()
        first.set("name", forKey: "roomSortOrder")
        first.set("!a:x\n!b:x", forKey: PinnedOrder.storageKey)
        one.begin(account: alice)
        let (two, second) = device()
        second.set("lastMessage", forKey: "roomSortOrder")
        second.set("dark", forKey: "appearance.mode")
        two.begin(account: alice)
        #expect(second.string(forKey: "roomSortOrder") == "name")
        #expect(second.string(forKey: PinnedOrder.storageKey) == "!a:x\n!b:x")
        // What the first never chose comes from the second.
        one.changed(reason: 0, keys: ["appearance.mode"])
        #expect(first.string(forKey: "appearance.mode") == "dark")
        #expect(two.knownAccount() == alice)
    }

    @Test func whatChangedOnlyHereSurvivesARestart() {
        let (one, first) = device()
        first.set("name", forKey: "roomSortOrder")
        first.set("dark", forKey: "appearance.mode")
        one.begin(account: alice)
        // Changed, and closed before it was sent. Another device changed one too.
        first.set("lastMessage", forKey: "roomSortOrder")
        first.set("light", forKey: "appearance.mode")
        cloud.values["appearance.mode"] = "system"
        let again = SettingsSync(cloud: cloud, defaults: first)
        again.begin(account: alice)
        #expect(first.string(forKey: "roomSortOrder") == "lastMessage")
        #expect(cloud.values["roomSortOrder"] as? String == "lastMessage")
        #expect(first.string(forKey: "appearance.mode") == "light")
    }

    @Test func whatIsClearedAtSignOutIsNoChange() {
        let (one, first) = device()
        first.set("name", forKey: "roomSortOrder")
        one.begin(account: alice)
        one.end()
        first.set("lastMessage", forKey: "roomSortOrder")
        one.begin(account: alice)
        #expect(first.string(forKey: "roomSortOrder") == "name")
    }

    @Test func sendsNothingUntilTurnedOn() {
        let (sync, defaults) = device(on: false)
        defaults.set("name", forKey: "roomSortOrder")
        sync.begin(account: alice)
        sync.push()
        #expect(cloud.values.isEmpty)
    }

    @Test func signingOutClearsNothingElsewhere() {
        let (sync, defaults) = device()
        defaults.set("!a:x", forKey: PinnedOrder.storageKey)
        sync.begin(account: alice)
        let before = cloud.values.count
        sync.end()
        defaults.removeObject(forKey: PinnedOrder.storageKey)
        sync.push()
        #expect(cloud.values.count == before)
        sync.begin(account: alice)
        #expect(defaults.string(forKey: PinnedOrder.storageKey) == "!a:x")
    }

    @Test func keepsAccountsApartAndKeysShort() {
        let (sync, defaults) = device()
        defaults.set("!a:x", forKey: PinnedOrder.storageKey)
        sync.begin(account: alice)
        sync.end()
        defaults.removeObject(forKey: PinnedOrder.storageKey)
        sync.begin(account: KnownAccount(userId: "@" + String(repeating: "b", count: 200) + ":x", homeserver: "https://x"))
        #expect(defaults.string(forKey: PinnedOrder.storageKey) == nil)
        #expect(cloud.values.keys.allSatisfy { $0.utf8.count <= 64 })
    }

    @Test func stopsWhenTheICloudAccountChanges() {
        let (sync, defaults) = device()
        sync.begin(account: alice)
        cloud.values["appearance.mode"] = "light"
        sync.changed(reason: NSUbiquitousKeyValueStoreAccountChange, keys: ["appearance.mode"])
        #expect(!sync.isOn)
        #expect(defaults.string(forKey: "appearance.mode") == nil)
    }

    @Test func firstDownloadWinsAndLosesNothing() {
        let (sync, defaults) = device()
        defaults.set("name", forKey: "roomSortOrder")
        defaults.set("dark", forKey: "appearance.mode")
        sync.begin(account: alice)
        // iCloud threw away what was written, and has one setting of its own.
        cloud.values = ["roomSortOrder": "lastMessage"]
        sync.changed(reason: NSUbiquitousKeyValueStoreInitialSyncChange, keys: ["roomSortOrder"])
        #expect(defaults.string(forKey: "roomSortOrder") == "lastMessage")
        #expect(cloud.values["appearance.mode"] as? String == "dark")
    }

    @Test func eraseLeavesNothing() {
        let (sync, defaults) = device()
        defaults.set("!a:x", forKey: PinnedOrder.storageKey)
        sync.begin(account: KnownAccount(userId: "@old:x", homeserver: "https://x"))
        defaults.set("name", forKey: "roomSortOrder")
        sync.begin(account: alice)
        sync.erase()
        #expect(cloud.values.isEmpty)
    }
}

struct TuwunelTests {
    @Test func readsWhoKeepsTheKeys() {
        let status = MatrixService.managedEncryption(["state": "server_managed", "backup_version": "3", "sessions": 4])
        #expect(status?.state == .serverManaged && status?.backupVersion == "3" && status?.sessions == 4)
        #expect(MatrixService.managedEncryption(["errcode": "M_FORBIDDEN"]) == nil)
        #expect(MatrixService.disablesEncryption(["io.element.e2ee": ["default": false, "force_disable": true]]))
        #expect(!MatrixService.disablesEncryption(["io.element.e2ee": ["default": false]]))
    }

    @Test func sendsOnlyChangedRoomSettings() {
        let old = MatrixService.roomSettings(["name": "A", "join_rule": "restricted", "public": false])
        var new = old
        new.name = ""
        let body = MatrixService.changes(from: old, to: new)
        #expect(body.count == 1 && body["name"] as? String == "")
        #expect(MatrixService.changes(from: old, to: old).isEmpty)
    }

    @Test func readsProfileSourcesAndEvents() throws {
        let fields = MatrixService.profileFields(["enabled": true, "fields": ["displayname": [
            "lock": NSNull(), "published": "Kim", "effective": ["winner": ["kind": "source"], "value": "Kim"],
            "candidates": [["source": "imessage", "value": "Kim", "ts": 1, "listed": true]]
        ] as [String: Any]]])
        let field = try #require(fields?.first)
        #expect(!field.isLocked && field.effective == "Kim" && field.sources.map(\.name) == ["imessage"])
        let page = MatrixService.eventPage([
            "events": [["event_id": "$a", "sender": "@a:x", "type": "m.room.message", "content": ["body": "hi"], "origin_server_ts": 1000]],
            "next_token": "7", "encrypted_skipped": 2
        ])
        #expect(page.events.first?.text == "hi" && page.next == "7" && page.skipped == 2)
    }
}


extension SettingsSyncTests {
    @Test func missingCloudAndCorruptMetadataPreserveLocalValues() {
        let (sync, defaults) = device()
        defaults.set("dark", forKey: "appearance.mode")
        sync.begin(account: alice)
        cloud.values = [:]
        sync.pull()
        #expect(defaults.string(forKey: "appearance.mode") == "dark")
        #expect(cloud.values["appearance.mode"] as? String == "dark")
        cloud.values["settingsSync.times.v2"] = Data("broken".utf8)
        defaults.set("light", forKey: "appearance.mode")
        sync.push()
        #expect(defaults.string(forKey: "appearance.mode") == "light")
        defaults.removeObject(forKey: "appearance.mode")
        sync.push()
        defaults.set("light", forKey: "appearance.mode")
        sync.push()
        #expect(cloud.values["appearance.mode"] as? String == "light")
    }

    @Test func corruptRoomMapIsLeftAlone() throws {
        let (sync, defaults) = device()
        let key = RoomBehaviorStore.storageKey
        defaults.set(try JSONEncoder().encode(["!room:x": RoomBehaviorOverrides(showMediaPreviews: false)]), forKey: key)
        sync.begin(account: alice)
        let remote = try #require(cloud.keys.first { $0.hasSuffix("." + key) })
        let before = defaults.data(forKey: key)
        cloud.values[remote] = Data("broken".utf8)
        sync.pull()
        #expect(defaults.data(forKey: key) == before)
        #expect(cloud.values[remote] as? Data == Data("broken".utf8))
    }
}

extension SettingsSyncTests {
    @Test func combinedOrderValidationAndQuietRound() throws {
        let (one, first) = device()
        let key = CombinedSpaces.extraKey(alice.userId)
        let z = CombinedSpaces.Group(id: CombinedSpaces.selectionID + ".z", name: "Z", spaces: ["!z:x"])
        let a = CombinedSpaces.Group(id: CombinedSpaces.selectionID + ".a", name: "A", spaces: ["!a:x"])
        first.set(try JSONEncoder().encode(CombinedSpaces.Extra(time: 1, groups: [z, a])), forKey: key)
        one.begin(account: alice)
        let remote = try #require(cloud.keys.first { $0.hasSuffix("." + SettingsSync.moreSpacesKey) })
        let text = try #require(cloud.values[remote] as? String)
        let sent = try JSONDecoder().decode(CombinedSpaces.Extra.self, from: Data(text.utf8))
        #expect(sent.groups.map(\.id) == [z.id, a.id])
        #expect(sent.time > 1)
        let writes = cloud.writes
        one.push()
        #expect(cloud.writes == writes)
        let (two, second) = device()
        two.begin(account: alice)
        let received = try JSONDecoder().decode(CombinedSpaces.Extra.self, from: #require(second.data(forKey: key)))
        #expect(received.groups == [z, a])
        var bad = sent
        bad.groups[0].id = "invalid"
        cloud.values[remote] = String(decoding: try JSONEncoder().encode(bad), as: UTF8.self)
        two.pull()
        let kept = try JSONDecoder().decode(CombinedSpaces.Extra.self, from: #require(second.data(forKey: key)))
        #expect(kept.groups == [z, a])
    }

    @Test func alertsMergeIndependentPaths() throws {
        let (one, first) = device()
        var alerts = AlertChoices()
        alerts.rooms["!a:x"] = AlertChoice(tone: .bell)
        first.set(try JSONEncoder().encode(alerts), forKey: AlertChoices.key)
        one.begin(account: alice)
        let (two, second) = device()
        two.begin(account: alice)
        var other = alerts
        other.people["@b:x"] = AlertChoice(tone: .chime)
        second.set(try JSONEncoder().encode(other), forKey: AlertChoices.key)
        alerts.rooms["!a:x"] = nil
        first.set(try JSONEncoder().encode(alerts), forKey: AlertChoices.key)
        one.push()
        two.push()
        one.pull()
        let merged = try JSONDecoder().decode(AlertChoices.self, from: #require(first.data(forKey: AlertChoices.key)))
        #expect(merged.rooms.isEmpty)
        #expect(merged.people["@b:x"]?.tone == .chime)
    }
}

extension SettingsSyncTests {
    @Test func anotherAccountDoesNotReuseClocks() throws {
        let (one, first) = device()
        first.set("dark", forKey: "appearance.mode")
        one.begin(account: alice)
        first.set("system", forKey: "appearance.mode")
        one.push()
        let other = KnownAccount(userId: "@other:example.org", homeserver: alice.homeserver)
        let (two, second) = device()
        two.begin(account: alice)
        second.set("light", forKey: "appearance.mode")
        two.push()
        let restarted = SettingsSync(cloud: cloud, defaults: first)
        restarted.begin(account: other)
        #expect(first.string(forKey: "appearance.mode") == "light")
        #expect(cloud.values["appearance.mode"] as? String == "light")
    }

    @Test func groupsMadeOnTwoDevicesShowInOneOrder() throws {
        let key = CombinedSpaces.extraKey(alice.userId)
        func extra(_ names: String...) throws -> Data {
            try JSONEncoder().encode(CombinedSpaces.Extra(groups: names.map {
                CombinedSpaces.Group(id: CombinedSpaces.selectionID + "." + $0, name: $0, spaces: ["!\($0):x"])
            }))
        }
        let (one, first) = device()
        let (two, second) = device()
        one.begin(account: alice)
        two.begin(account: alice)
        first.set(try extra("z", "a"), forKey: key)
        second.set(try extra("m"), forKey: key)
        one.push()
        two.push()
        one.pull()
        two.pull()
        let a = try JSONDecoder().decode(CombinedSpaces.Extra.self, from: #require(first.data(forKey: key)))
        let b = try JSONDecoder().decode(CombinedSpaces.Extra.self, from: #require(second.data(forKey: key)))
        #expect(a.groups == b.groups)
        #expect(a.groups.count == 3)
        let writes = cloud.writes
        one.push()
        two.push()
        #expect(cloud.writes == writes)
    }

    @Test func missingValueAllowsOtherRoomToUpload() throws {
        let (sync, defaults) = device()
        let key = RoomBehaviorStore.storageKey
        let rooms = ["!missing:x": RoomBehaviorOverrides(showMediaPreviews: false)]
        defaults.set(try JSONEncoder().encode(rooms), forKey: key)
        sync.begin(account: alice)
        let remote = try #require(cloud.keys.first { $0.hasSuffix("." + key) })
        let metadataKey = try #require(cloud.keys.first { $0.hasSuffix(".settingsSync.times.v2") })
        var metadata = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: #require(cloud.values[metadataKey] as? Data))
        let stamp = SettingsMerge.Stamp(time: Date.now.timeIntervalSince1970 + 3600, deleted: false)
        metadata[remote]?["!missing:x"] = stamp
        cloud.values[metadataKey] = try JSONEncoder().encode(metadata)
        cloud.values[remote] = try JSONEncoder().encode([String: RoomBehaviorOverrides]())
        var edited = rooms
        edited["!new:x"] = RoomBehaviorOverrides(showURLPreviews: false)
        defaults.set(try JSONEncoder().encode(edited), forKey: key)
        sync.push()
        let sent = try JSONDecoder().decode([String: RoomBehaviorOverrides].self, from: #require(cloud.values[remote] as? Data))
        #expect(sent["!new:x"] != nil)
        #expect(sent["!missing:x"] == nil)
        let kept = try JSONDecoder().decode([String: RoomBehaviorOverrides].self, from: #require(defaults.data(forKey: key)))
        #expect(kept["!missing:x"] != nil)
        let after = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: #require(cloud.values[metadataKey] as? Data))
        #expect(after[remote]?["!missing:x"] == stamp)
    }

    @Test func quotaSurvivesQuietRoundAndClearsAfterShrink() {
        let (sync, defaults) = device()
        defaults.set(String(repeating: "x", count: 20_000), forKey: "appearance.mode")
        sync.begin(account: alice)
        sync.changed(reason: NSUbiquitousKeyValueStoreQuotaViolationChange, keys: nil)
        sync.push()
        #expect(sync.isFull)
        defaults.set("dark", forKey: "appearance.mode")
        sync.push()
        #expect(!sync.isFull)
    }

    @Test func oversizedMetadataDoesNotPublishMapOrClock() throws {
        let (sync, defaults) = device()
        sync.begin(account: alice)
        let key = RoomBehaviorStore.storageKey
        let remote = try #require(cloud.keys.first { $0.hasSuffix(".settingsSync.times.v2") }).replacingOccurrences(of: "settingsSync.times.v2", with: key)
        let metadataKey = try #require(cloud.keys.first { $0.hasSuffix(".settingsSync.times.v2") })
        let oversized = ["unused": Dictionary(uniqueKeysWithValues: (0..<4000).map {
            ("entry-\($0)-" + String(repeating: "x", count: 50), SettingsMerge.Stamp(time: 1, deleted: false))
        })]
        let metadata = try JSONEncoder().encode(oversized)
        cloud.values[metadataKey] = metadata
        defaults.set(try JSONEncoder().encode(["!new:x": RoomBehaviorOverrides(showMediaPreviews: false)]), forKey: key)
        sync.push()
        #expect(cloud.values[remote] == nil)
        #expect(cloud.values[metadataKey] as? Data == metadata)
        #expect(sync.isFull)
    }
}

extension SettingsSyncTests {
    @Test func tooManyMergedGroupsKeepNewestAndSettle() throws {
        let (one, first) = device()
        let (two, second) = device()
        let key = CombinedSpaces.extraKey(alice.userId)
        func groups(_ prefix: String) -> [CombinedSpaces.Group] {
            (0..<15).map { CombinedSpaces.Group(id: CombinedSpaces.selectionID + ".\(prefix)\($0)", name: prefix, spaces: ["!\(prefix)\($0):x"]) }
        }
        first.set(try JSONEncoder().encode(CombinedSpaces.Extra(groups: groups("a"))), forKey: key)
        second.set(try JSONEncoder().encode(CombinedSpaces.Extra(groups: groups("b"))), forKey: key)
        one.begin(account: alice)
        two.begin(account: alice)
        one.pull()
        two.pull()
        let a = try JSONDecoder().decode(CombinedSpaces.Extra.self, from: #require(first.data(forKey: key)))
        let b = try JSONDecoder().decode(CombinedSpaces.Extra.self, from: #require(second.data(forKey: key)))
        #expect(a.groups == b.groups)
        #expect(a.groups.count == CombinedSpaces.mostGroups)
        #expect(!one.isFull && !two.isFull)
        let writes = cloud.writes
        one.push()
        two.push()
        #expect(cloud.writes == writes)
    }

    @Test func oversizedMapDoesNotAdvanceItsMetadata() throws {
        let (sync, defaults) = device()
        sync.begin(account: alice)
        let metadataKey = "settingsSync.times.v2"
        let before = cloud.values[metadataKey] as? Data
        defaults.set(String(repeating: "x", count: 210000), forKey: "appearance.mode")
        sync.push()
        #expect(cloud.values["appearance.mode"] == nil)
        #expect(cloud.values[metadataKey] as? Data == before)
        #expect(sync.isFull)
    }
}

extension SettingsSyncTests {
    @Test func futureCombinedFieldsSurvive() throws {
        let (sync, _) = device()
        let key = CombinedSpaces.extraKey(alice.userId)
        let group = CombinedSpaces.Group(id: CombinedSpaces.selectionID + ".future", name: "A", spaces: ["!b:x", "!a:x"])
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(CombinedSpaces.Extra(time: 1, groups: [group]))) as? [String: Any])
        var groups = try #require(object["groups"] as? [[String: Any]])
        groups[0]["future"] = ["enabled": true]
        object["groups"] = groups
        object["futureTop"] = [1, 2]
        let entries = try #require(sync.entries(JSONSerialization.data(withJSONObject: object) as NSData, key: key))
        groups[0]["spaces"] = ["!a:x", "!b:x"]
        object["groups"] = groups
        #expect(sync.entries(try JSONSerialization.data(withJSONObject: object) as NSData, key: key) == entries)
        let packed = try #require(sync.packed(entries, key: key) as? Data)
        let result = try #require(JSONSerialization.jsonObject(with: packed) as? [String: Any])
        #expect(result["futureTop"] as? [Int] == [1, 2])
        #expect((result["groups"] as? [[String: Any]])?.first?["future"] != nil)
        #expect(sync.entries(packed as NSData, key: key) == entries)
    }

    @Test func mapPackingRoundTrips() throws {
        let (sync, _) = device()
        let group = CombinedSpaces.Group(id: CombinedSpaces.selectionID + ".a", name: "A", spaces: ["!a:x"])
        let extra = CombinedSpaces.Extra(time: 123, firstName: "First", groups: [group])
        let cases: [(String, Data)] = [
            (RoomBehaviorStore.storageKey, try JSONEncoder().encode(["!a:x": RoomBehaviorOverrides(showMediaPreviews: false)])),
            (AlertChoices.key, try JSONEncoder().encode(AlertChoices())),
            (CombinedSpaces.extraKey(alice.userId), try JSONEncoder().encode(extra))
        ]
        for (key, data) in cases {
            let entries = try #require(sync.entries(data as NSData, key: key))
            let packed = try #require(sync.packed(entries, key: key))
            #expect(sync.entries(packed, key: key) == entries)
            let empty = try #require(sync.packed([:], key: key))
            #expect(sync.entries(empty, key: key) == [:])
        }
        var alerts = AlertChoices()
        alerts.everything = AlertChoice(tone: .bell)
        alerts.rooms["!a:x"] = AlertChoice(tone: .bell)
        let entries = try #require(sync.entries(try JSONEncoder().encode(alerts) as NSData, key: AlertChoices.key))
        #expect(sync.entries(sync.packed(entries, key: AlertChoices.key), key: AlertChoices.key) == entries)
    }

    @Test func unsetAlertChoicesSettleAcrossDevices() {
        let (one, _) = device()
        let (two, _) = device()
        one.begin(account: alice)
        two.begin(account: alice)
        one.pull()
        two.pull()
        let writes = cloud.writes
        for _ in 0..<3 {
            one.push()
            two.pull()
            two.push()
            one.pull()
        }
        #expect(cloud.writes == writes)
    }
}


extension SettingsSyncTests {
    @Test func waitingSimpleValueIsNotOverwritten() throws {
        let (sync, defaults) = device()
        defaults.set("dark", forKey: "appearance.mode")
        sync.begin(account: alice)
        var metadata = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: #require(cloud.values["settingsSync.times.v2"] as? Data))
        metadata["appearance.mode"] = ["value": .init(time: Date.now.timeIntervalSince1970 + 100, deleted: false, hash: SettingsMerge.valueHash("light" as NSString))]
        cloud.values["settingsSync.times.v2"] = try JSONEncoder().encode(metadata)
        sync.pull()
        #expect(cloud.values["appearance.mode"] as? String == "dark")
        sync.pull()
        #expect(cloud.values["appearance.mode"] as? String == "dark")
    }
}


extension SettingsSyncTests {
    @Test func unchangedAwaitedKeyRetriesAfterDeadlineAndRestart() throws {
        var now = 1000.0
        let defaults = UserDefaults(suiteName: "sync-\(UUID().uuidString)")!
        defaults.set(true, forKey: SettingsSync.enabledKey)
        defaults.set("dark", forKey: "appearance.mode")
        let sync = SettingsSync(cloud: cloud, defaults: defaults, currentTime: { now })
        sync.begin(account: alice)
        var metadata = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: #require(cloud.values["settingsSync.times.v2"] as? Data))
        metadata["appearance.mode"] = ["value": .init(time: 1100, deleted: false, hash: SettingsMerge.valueHash("light" as NSString))]
        cloud.values["settingsSync.times.v2"] = try JSONEncoder().encode(metadata)
        cloud.values["appearance.mode"] = nil
        sync.pull()
        let kept = try #require(defaults.dictionary(forKey: "settingsSync.agreed"))
        let persisted = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: #require(kept["times"] as? Data))
        #expect(persisted["appearance.mode"]?["value"]?.awaitedSince == 1000)
        let restarted = SettingsSync(cloud: cloud, defaults: defaults, currentTime: { now })
        restarted.begin(account: alice)
        now += 86401
        restarted.pull()
        #expect(cloud.values["appearance.mode"] as? String == "dark")
        let recovered = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: #require(cloud.values["settingsSync.times.v2"] as? Data))
        #expect(recovered["appearance.mode"]?["value"]?.time == 1100.001)
        let writes = cloud.writes
        restarted.pull()
        #expect(cloud.writes == writes)
    }
}
