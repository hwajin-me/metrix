import CryptoKit
import Foundation
import RelayInterface
import Testing
@testable import Metrix

private final class MemoryCloud: SettingsCloud {
    var values: [String: Any] = [:]
    var writes = 0
    func value(_ key: String) -> Any? { values[key] }
    func put(_ value: Any, _ key: String) { values[key] = value; writes += 1 }
    func delete(_ key: String) { values[key] = nil }
    func flush() -> Bool { true }
    var keys: [String] { Array(values.keys) }
}

private final class MemorySecret: NearbySecretStore {
    var secret: Data?
    init(_ secret: Data?) { self.secret = secret }
    func read() -> Data? { secret }
    func write(_ secret: Data) -> Bool { self.secret = secret; return true }
}

@MainActor
struct CloudActivityTests {
    private let secret = Data(repeating: 7, count: 32)
    private let alice = "@alice:example.org"
    private let now = Date.now.timeIntervalSince1970

    private func entry(_ room: String, _ time: Double, _ body: String = "Hi") -> ActivityEntry {
        ActivityEntry(roomId: room, author: "Bob", senderId: "@bob:example.org", body: body, time: time)
    }

    @Test("A record opens only under its own name, account and secret")
    func sealedToItsPlace() throws {
        let seal = CloudActivitySeal(secret: secret)
        let name = seal.storeKey(for: alice)
        let record = CloudActivityRecord(userId: alice, rooms: [entry("!a:example.org", now - 10)])
        let data = try seal.seal(record, as: name, largest: CloudActivity.largest)

        #expect(try seal.open(data, as: name, for: alice) == record)
        // Nothing readable is stored.
        #expect(data.range(of: Data("!a:example.org".utf8)) == nil)
        #expect(throws: CloudActivitySeal.Failure.unreadable) { try seal.open(data, as: "other.activity", for: alice) }
        #expect(throws: CloudActivitySeal.Failure.otherAccount) { try seal.open(data, as: name, for: "@eve:example.org") }
        let other = CloudActivitySeal(secret: Data(repeating: 8, count: 32))
        #expect(throws: CloudActivitySeal.Failure.unreadable) { try other.open(data, as: name, for: alice) }
        var damaged = data
        damaged[damaged.startIndex + 20] ^= 1
        #expect(throws: CloudActivitySeal.Failure.unreadable) { try seal.open(damaged, as: name, for: alice) }
    }

    @Test("A record's key tells neither the account nor the secret")
    func keysPerAccountAndSecret() {
        let seal = CloudActivitySeal(secret: secret)
        let one = seal.storeKey(for: alice)
        #expect(one != seal.storeKey(for: "@bob:example.org"))
        #expect(one.utf8.count <= 64 && one.hasSuffix(CloudActivity.suffix))
        // Devices whose Keychains have not agreed yet write apart.
        #expect(one != CloudActivitySeal(secret: Data(repeating: 8, count: 32)).storeKey(for: alice))
    }

    @Test("Merging keeps each room's newest message and the newest rooms")
    func mergesNewest() {
        let remote = [entry("!a:x", now - 30, "old"), entry("!b:x", now - 10)]
        let local = [entry("!a:x", now - 20, "new"), entry("!c:x", now - 50)]
        let merged = CloudActivityRecord.merged(remote, local, limit: 2)
        #expect(merged.map(\.roomId) == ["!b:x", "!a:x"])
        #expect(merged.last?.body == "new")
    }

    @Test("What is not a room's recent message is dropped")
    func dropsImplausible() {
        let bad = [
            entry("not-a-room", now), entry("!a:x", .nan), entry("!a:x", -1),
            entry("!" + String(repeating: "x", count: 300), now),
            // From the future: it would stay the newest for good.
            entry("!f:x", now + 86_400),
            // Too old to be news.
            entry("!o:x", now - 90 * 86_400),
        ]
        #expect(CloudActivityRecord.merged(bad, limit: 10).isEmpty)
    }

    @Test("Text is cut by bytes, even one long character")
    func cutsByBytes() {
        let flood = String(repeating: "e\u{301}\u{302}\u{303}", count: 2_000)
        let marks = "e" + String(repeating: "\u{301}", count: 5_000)
        #expect(entry("!a:x", now, flood).body!.utf8.count <= ActivityEntry.longestBody)
        #expect(entry("!a:x", now, marks).body == "")
        #expect("한국어".prefix(utf8Bytes: 7) == "한국")
    }

    @Test("A full record of long Korean messages still fits")
    func fullRecordFits() throws {
        let seal = CloudActivitySeal(secret: secret)
        let body = String(repeating: "가", count: 2_000)
        let rooms = (0..<CloudActivity.mostRooms).map {
            ActivityEntry(
                roomId: "!room\($0):example.org", author: String(repeating: "가", count: 200),
                senderId: "@someone:example.org", body: body, time: now - Double($0), longestBody: CloudActivity.longestBody)
        }
        let (data, kept) = try seal.sealFitting(
            CloudActivityRecord(userId: alice, rooms: rooms), as: "k", largest: CloudActivity.largest)
        #expect(data.count <= CloudActivity.largest)
        #expect(kept.rooms.count == CloudActivity.mostRooms)
        // And a smaller limit drops the oldest instead of failing.
        let (_, fewer) = try seal.sealFitting(CloudActivityRecord(userId: alice, rooms: rooms), as: "k", largest: 8_000)
        #expect(fewer.rooms.count < rooms.count && fewer.rooms.first == rooms.first)
    }

    private func device(_ cloud: MemoryCloud, _ secret: MemorySecret, rooms: [RelayInterface.RoomSummary]) -> (CloudActivity, PreviewMatrixService) {
        let defaults = UserDefaults(suiteName: "activity-\(UUID().uuidString)")!
        let activity = CloudActivity(cloud: cloud, secrets: secret, defaults: defaults, identity: { nil })
        let service = PreviewMatrixService()
        service.rooms = rooms
        activity.turn(on: true)
        activity.use(service)
        return (activity, service)
    }

    private func room(_ body: String, at time: Double) -> RelayInterface.RoomSummary {
        RelayInterface.RoomSummary(
            id: "!r:example.org", name: "Room", lastAuthor: "Bob", lastMessage: AttributedString(body),
            lastMessageTimestamp: Date(timeIntervalSince1970: time))
    }

    @Test("A device shows the newest message another wrote, and writes nothing it already has")
    func carriesBetweenDevices() throws {
        let cloud = MemoryCloud()
        let secret = MemorySecret(Data(repeating: 3, count: 32))
        let (first, _) = device(cloud, secret, rooms: [room("New", at: now - 60)])
        first.step()
        #expect(cloud.writes == 1)
        // Nothing but ciphertext.
        let stored = try #require(cloud.values.values.first as? Data)
        #expect(stored.range(of: Data("New".utf8)) == nil)

        let (second, service) = device(cloud, secret, rooms: [room("Old", at: now - 600)])
        second.step()
        #expect(service.rooms.first.map { String($0.lastMessage!.characters) } == "New")
        #expect(cloud.writes == 1)
        #expect(first.problem == nil && second.problem == nil)
    }

    @Test("Signed out of or erased: nothing is written, and settings stay")
    func stopsWhenAsked() {
        let cloud = MemoryCloud()
        let secret = MemorySecret(Data(repeating: 3, count: 32))
        let (leaving, _) = device(cloud, secret, rooms: [room("New", at: now - 60)])
        leaving.end()
        leaving.step()
        #expect(cloud.writes == 0)

        let (activity, _) = device(cloud, secret, rooms: [room("New", at: now - 60)])
        cloud.values["settings"] = "kept"
        activity.step()
        #expect(cloud.writes == 1)
        activity.erase()
        #expect(cloud.keys == ["settings"])
        activity.step()
        #expect(cloud.keys == ["settings"] && !activity.isOn)
    }
}

@MainActor
struct CombinedSpacesChoiceTests {
    @Test("The newest choice of spaces wins between devices")
    func newestWins() {
        let account = "@test-\(UUID().uuidString):example.org"
        defer {
            UserDefaults.standard.removeObject(forKey: CombinedSpaces.key(account))
            UserDefaults.standard.removeObject(forKey: "combinedSpaces.at." + account)
        }
        let spaces = CombinedSpaces.shared
        // Choices from other devices name only this account's spaces.
        spaces.updateSpaces(["!a:x", "!b:x", "!c:x", "!d:x"].map {
            RoomSummary(id: $0, name: $0, isSpace: true)
        }, account: account)
        spaces.adopt(["!b:x", "!a:x"], chosenAt: 100, account: account)
        #expect(spaces.choice(account: account)?.ids == ["!a:x", "!b:x"])
        spaces.adopt(["!c:x"], chosenAt: 50, account: account)
        #expect(spaces.choice(account: account)?.ids == ["!a:x", "!b:x"])
        // Not from the future, and only room IDs.
        spaces.adopt(["!d:x"], chosenAt: Date.now.timeIntervalSince1970 + 86_400, account: account)
        spaces.adopt(["#alias:x"], chosenAt: 200, account: account)
        #expect(spaces.choice(account: account)?.time == 100)
        spaces.adopt(["!c:x"], chosenAt: 200, account: account)
        #expect(spaces.choice(account: account)?.ids == ["!c:x"])
        // Chosen in the same instant: the same one wins whichever arrives.
        spaces.adopt(["!e:x"], chosenAt: 200, account: account)
        #expect(spaces.choice(account: account)?.ids == ["!c:x"])
        spaces.adopt(["!a:x"], chosenAt: 200, account: account)
        #expect(spaces.choice(account: account)?.ids == ["!a:x"])
    }

    @Test("A message from an older Metrix still reads")
    func olderMessagesDecode() throws {
        let json = Data(#"{"kind":"activity","roomId":"!a:x","body":"Hi","time":5}"#.utf8)
        let message = try JSONDecoder().decode(NearbyMessage.self, from: json)
        #expect(message.entry?.roomId == "!a:x")
        #expect(message.spaceIds == nil)
    }
}
