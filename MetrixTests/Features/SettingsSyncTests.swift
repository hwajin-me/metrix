// SettingsSyncTests.swift

import Foundation
import Testing
@testable import Metrix
@testable import RelayKit

private final class FakeCloud: SettingsCloud {
    var values: [String: Any] = [:]
    func value(_ key: String) -> Any? { values[key] }
    func put(_ value: Any, _ key: String) { values[key] = value }
    func delete(_ key: String) { values[key] = nil }
    func flush() -> Bool { true }
    var keys: [String] { Array(values.keys) }
}

struct SettingsSyncTests {
    private let cloud = FakeCloud()
    private let alice = KnownAccount(userId: "@alice:example.org", homeserver: "https://matrix.example.org")

    private func device(on: Bool = true) -> (SettingsSync, UserDefaults) {
        let defaults = UserDefaults(suiteName: "sync-\(UUID().uuidString)")!
        defaults.set(on, forKey: SettingsSync.enabledKey)
        return (SettingsSync(cloud: cloud, defaults: defaults), defaults)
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
        #expect(first.string(forKey: "appearance.mode") == "system")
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
