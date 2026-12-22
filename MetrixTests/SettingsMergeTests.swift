import Foundation
import Testing
#if canImport(Metrix)
@testable import Metrix
#endif

struct SettingsMergeTests {
    typealias M = SettingsMerge
    @Test func absenceAndReaddition() {
        let old: [String: NSObject] = ["room": "same" as NSString]
        let absent = M.merge(local: old, baseline: old, known: [:], cloud: [:], remote: [:], now: 100)
        #expect(absent.values == old)
        let deleted = M.merge(local: [:], baseline: old, known: [:], cloud: old, remote: [:], now: 101)
        #expect(deleted.values.isEmpty)
        let added = M.merge(local: old, baseline: [:], known: deleted.times, cloud: [:], remote: deleted.remote, now: 102)
        #expect(added.values == old)
        #expect(added.times["room"]?.deleted == false)
    }
    @Test func deliveryOrderAndOldWriter() {
        let stamp = M.Stamp(time: 10, deleted: false)
        let pending = M.merge(local: [:], baseline: [:], known: [:], cloud: [:], remote: ["a": stamp], now: 20)
        #expect(pending.times["a"]?.time == 0)
        let received = M.merge(local: [:], baseline: [:], known: pending.times, cloud: ["a": "new" as NSString], remote: ["a": stamp], now: 20)
        #expect(received.values["a"] == "new" as NSString)
        let legacy = M.merge(local: received.values, baseline: received.values, known: received.times, cloud: ["a": "legacy" as NSString], remote: received.remote, now: 20)
        #expect(legacy.values["a"] == "legacy" as NSString)
        let deletion = M.merge(local: legacy.values, baseline: legacy.values, known: legacy.times, cloud: legacy.values, remote: ["a": .init(time: 11, deleted: true)], now: 20)
        #expect(deletion.values.isEmpty)
    }
    @Test func clockRecovery() {
        let value = ["a": "new" as NSObject]
        for clock in [100.0, 7300.0] {
            let known = ["a": M.Stamp(time: 3700, deleted: false)]
            let result = M.merge(local: value, baseline: [:], known: known, cloud: [:], remote: known, now: clock)
            #expect(result.values == value)
            #expect(result.times["a"]!.time >= clock)
        }
    }

    @Test func skewedClocksConvergeAndLaterSlowEditWins() {
        let fast = M.merge(local: ["a": "fast" as NSString], baseline: [:], known: [:], cloud: [:], remote: [:], now: 10000)
        let slow = M.merge(local: [:], baseline: [:], known: [:], cloud: fast.values, remote: fast.remote, now: 2800)
        #expect(slow.times == fast.times)
        #expect(slow.remote == fast.remote)
        let edit = M.merge(local: ["a": "slow" as NSString], baseline: slow.values, known: slow.times, cloud: fast.values, remote: fast.remote, now: 2801)
        #expect(edit.times["a"]!.time > fast.times["a"]!.time)
        let received = M.merge(local: fast.values, baseline: fast.values, known: fast.times, cloud: edit.values, remote: edit.remote, now: 10002)
        #expect(received.values == edit.values)
        #expect(received.remote == edit.remote)
    }
    @Test func awaitingEntryDoesNotBlockOtherEdits() {
        let old = ["missing": "keep" as NSString]
        let r = M.merge(local: old.merging(["new": "choice" as NSString]) { a, _ in a }, baseline: old,
                        known: [:], cloud: [:], remote: ["missing": .init(time: 100, deleted: false)], now: 101)
        #expect(r.values["missing"] == old["missing"])
        #expect(r.publishable["missing"] == nil)
        #expect(r.publishable["new"] == "choice" as NSString)
        #expect(r.remote["missing"]?.time == 100)
    }

    /// Server writes replace one key; delivery copies one key into a device view.
    struct Network {
        var maps: [[String: NSObject]] = Array(repeating: [:], count: 3)
        var clocks: [M.Times] = Array(repeating: [:], count: 3)
        var server: [String: NSObject] = [:]
        var metadata: M.Times = [:]
        mutating func deliver(_ device: Int, map: Bool) {
            if map { maps[device] = server } else { clocks[device] = metadata }
        }
    }
    @Test(arguments: [56789, 1, 17, 92837, 1234567] as [UInt64])
    func seededThreeDeviceConvergence(initialSeed: UInt64) {
        var net = Network()
        var values = Array(repeating: [String: NSObject](), count: 3)
        var baseline = values
        var known = Array(repeating: M.Times(), count: 3)
        var seed = initialSeed
        var writes = 0
        func random() -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 33)
        }
        func round(_ device: Int, _ now: Double) {
            let result = M.merge(local: values[device], baseline: baseline[device], known: known[device], cloud: net.maps[device], remote: net.clocks[device], now: 20000 + now + [-7200.0, 0, 7200][device])
            values[device] = result.values; baseline[device] = result.values; known[device] = result.times
            if result.needsValueWrite(cloud: net.maps[device]) { net.server = result.publishable; net.maps[device] = result.publishable; writes += 1 }
            if result.remote != net.clocks[device] { net.metadata = result.remote; net.clocks[device] = result.remote; writes += 1 }
        }
        for step in 1...300 {
            let device = random() % 3
            let key = "room\(random() % 8)"
            values[device][key] = random() % 4 == 0 ? nil : NSNumber(value: step)
            if step % 47 == 0 {
                // An older writer replaces the map without metadata.
                net.server = [key: NSNumber(value: step)]
            }
            if step == 150 {
                // Erase clears both stored keys; active peers may restore them.
                net.server = [:]
                net.metadata = [:]
            }
            if step % 31 == 0 {
                // Restarts retain the persisted baseline and clocks.
                let data = try! JSONEncoder().encode(known[device])
                known[device] = try! JSONDecoder().decode(M.Times.self, from: data)
                baseline[device] = baseline[device].mapValues { $0.copy() as! NSObject }
            }
            round(device, Double(step))
            net.deliver(random() % 3, map: random() % 2 == 0)
        }
        // Both split delivery orders overlap unrelated edits on the other peers.
        net.deliver(0, map: true); net.deliver(0, map: false)
        values[0]["winner"] = "newest" as NSString
        round(0, 60000)
        let newestTime = known[0]["winner"]!.time
        net.deliver(1, map: false)
        net.deliver(2, map: true)
        for device in 1...2 {
            values[device]["side/" + String(device)] = NSNumber(value: random())
            round(device, 301)
        }
        for step in 302...340 {
            for device in 0..<3 { net.deliver(device, map: true); net.deliver(device, map: false); round(device, Double(step)) }
        }
        #expect(values[0] == values[1] && values[1] == values[2])
        #expect(values.allSatisfy { $0["winner"] == "newest" as NSString })
        #expect(known.allSatisfy { $0["winner"]?.time == newestTime })
        let settled = writes
        for device in 0..<3 { round(device, 350) }
        #expect(writes == settled)

        // The author leaves after only its metadata arrives.
        net.metadata["orphan"] = .init(time: 300000, deleted: false, hash: M.valueHash("unavailable" as NSString))
        for device in 1...2 {
            values[device]["orphan"] = NSNumber(value: random())
            baseline[device] = values[device]
            net.deliver(device, map: true); net.deliver(device, map: false)
            round(device, 400000)
            let data = try! JSONEncoder().encode(known[device])
            known[device] = try! JSONDecoder().decode(M.Times.self, from: data)
        }
        // Both survivors recover independently, then receive split updates.
        for device in 1...2 { round(device, 600000) }
        for step in 1...80 {
            let device = 1 + random() % 2
            net.deliver(device, map: random() % 2 == 0)
            round(device, 600000 + Double(step))
        }
        for step in 81...100 {
            for device in 1...2 {
                net.deliver(device, map: true); net.deliver(device, map: false)
                round(device, 600000 + Double(step))
            }
        }
        #expect(values[1] == values[2])
        #expect(values[1]["orphan"] != nil)
        #expect(known[1]["orphan"]?.hash == values[1]["orphan"].map(M.valueHash))
        let recoveredWrites = writes
        for device in 1...2 { round(device, 600101) }
        #expect(writes == recoveredWrites)
    }
}

extension SettingsMergeTests {
    @Test func overwrittenWritesHealAndDeletionWins() {
        let a = M.merge(local: ["one": "a" as NSString], baseline: [:], known: [:], cloud: [:], remote: [:], now: 100)
        let b = M.merge(local: ["two": "b" as NSString], baseline: [:], known: [:], cloud: [:], remote: [:], now: 101)
        let healed = M.merge(local: a.values, baseline: a.values, known: a.times, cloud: b.values, remote: b.remote, now: 102)
        #expect(healed.values.count == 2)
        #expect(healed.remote.count == 2)
        let caughtUp = M.merge(local: b.values, baseline: b.values, known: b.times, cloud: healed.values, remote: healed.remote, now: 103)
        #expect(caughtUp.values == healed.values)
        let sameRoom = M.merge(local: ["one": "newer" as NSString], baseline: a.values, known: a.times, cloud: a.values, remote: a.remote, now: 104)
        let older = M.merge(local: a.values, baseline: a.values, known: a.times, cloud: sameRoom.values, remote: sameRoom.remote, now: 105)
        #expect(older.values == sameRoom.values)
        let deletion = M.merge(local: [:], baseline: sameRoom.values, known: sameRoom.times, cloud: sameRoom.values, remote: sameRoom.remote, now: 106)
        let stale = M.merge(local: sameRoom.values, baseline: sameRoom.values, known: sameRoom.times, cloud: sameRoom.values, remote: deletion.remote, now: 107)
        #expect(stale.values.isEmpty)
    }
    @Test func invalidClocksAreNotRewritten() {
        for time in [-1.0, Double.infinity, 5000000000] {
            let remote = ["a": M.Stamp(time: time, deleted: false)]
            let result = M.merge(local: [:], baseline: [:], known: nil, cloud: [:], remote: remote, now: 100)
            #expect(result.remote == remote)
            #expect(result.times["a"] == nil)
        }
        let tombstones = Dictionary(uniqueKeysWithValues: (0..<400).map {
            (String($0), M.Stamp(time: Double($0), deleted: true))
        })
        #expect(M.prune(tombstones, now: 500).count == 300)
    }
    @Test func retentionAndUnknownEntries() {
        let remote: M.Times = ["unknown": .init(time: 100, deleted: false), "gone": .init(time: 1, deleted: true)]
        let merged = M.merge(local: [:], baseline: [:], known: nil, cloud: [:], remote: remote, now: 200)
        #expect(merged.remote == remote)
        #expect(M.prune(remote, now: 100 * 86400)["gone"] == nil)
        #expect(M.prune(remote, now: 100 * 86400)["unknown"] != nil)
    }
}

extension SettingsMergeTests {
    @Test func metadataBeforeValueDoesNotPoisonClock() {
        let old: [String: NSObject] = ["a": "old" as NSString]
        let edit = M.merge(local: ["a": "new" as NSString], baseline: old, known: [:], cloud: old, remote: [:], now: 100)
        let waiting = M.merge(local: old, baseline: old, known: [:], cloud: old, remote: edit.remote, now: 101)
        #expect(waiting.awaitingValues)
        #expect(waiting.publishable["a"] == nil)
        #expect(waiting.times["a"]?.time != 100)
        let arrived = M.merge(local: waiting.values, baseline: waiting.values, known: waiting.times, cloud: edit.values, remote: edit.remote, now: 102)
        #expect(arrived.values == edit.values)
        let legacy = M.merge(local: edit.values, baseline: edit.values, known: edit.times, cloud: old, remote: edit.remote, now: 103)
        #expect(legacy.times["a"]!.time > 100)
        let recovered = M.merge(local: waiting.values, baseline: waiting.values, known: waiting.times,
                                cloud: old, remote: legacy.remote, now: 104)
        #expect(!recovered.awaitingValues)
        #expect(recovered.times["a"] == legacy.times["a"])
        let repeated = M.merge(local: edit.values, baseline: edit.values, known: edit.times,
                               cloud: old, remote: edit.remote, now: 999)
        #expect(repeated.remote == legacy.remote)
        let orphan = M.merge(local: waiting.values, baseline: waiting.values, known: waiting.times, cloud: old, remote: edit.remote, now: 101 + 86401)
        #expect(!orphan.awaitingValues)
        #expect(orphan.values == old)
    }
}

extension SettingsMergeTests {
    @Test func canonicalHashesSurviveSerialization() throws {
        let value: NSDictionary = ["bool": true, "integer": 1, "double": 1.0, "text": "hello", "nested": ["b": 2, "a": 1]]
        let json = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: value)) as! NSObject
        let plist = try PropertyListSerialization.propertyList(from: PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0), format: nil) as! NSObject
        #expect(M.valueHash(value) == M.valueHash(json))
        #expect(M.valueHash(value) == M.valueHash(plist))
        #expect(M.valueHash(Data([0, 1, 2]) as NSData) == M.valueHash("AAEC" as NSString))
    }
}


extension SettingsMergeTests {
    @Test func missingOrphanRecoversAfterRestart() throws {
        let old: [String: NSObject] = ["a": "held" as NSString]
        let remote: M.Times = ["a": .init(time: 100, deleted: false, hash: M.valueHash("lost" as NSString))]
        let waiting = M.merge(local: old, baseline: old, known: [:], cloud: [:], remote: remote, now: 101)
        #expect(waiting.times["a"]?.awaitedSince == 101)
        let persisted = try JSONDecoder().decode(M.Times.self, from: JSONEncoder().encode(waiting.times))
        let recovered = M.merge(local: old, baseline: old, known: persisted, cloud: [:], remote: remote, now: 86502)
        #expect(!recovered.awaitingValues)
        #expect(recovered.publishable == old)
        #expect(recovered.remote["a"]?.time == 100.001)
        #expect(recovered.remote["a"]?.hash == M.valueHash(old["a"]!))
    }
    @Test func equalTimeRepairsHashEvenWhenValueIsUnchanged() {
        let value: [String: NSObject] = ["a": "held" as NSString]
        let remote: M.Times = ["a": .init(time: 100, deleted: false, hash: M.valueHash("lost" as NSString))]
        let repaired = M.merge(local: value, baseline: value, known: remote, cloud: value, remote: remote, now: 101)
        #expect(repaired.remote["a"]?.time == 100.001)
        let repeated = M.merge(local: value, baseline: value, known: repaired.times, cloud: value, remote: repaired.remote, now: 200)
        #expect(repeated.remote == repaired.remote)
    }
}

extension SettingsMergeTests {
    @Test func awaitingAloneDoesNotPublish() {
        let old: [String: NSObject] = ["a": "held" as NSString]
        let remote: M.Times = ["a": .init(time: 100, deleted: false, hash: M.valueHash("lost" as NSString))]
        let waiting = M.merge(local: old, baseline: old, known: [:], cloud: old, remote: remote, now: 101)
        #expect(!waiting.needsValueWrite(cloud: old))
        let edited = M.merge(local: old.merging(["b": "edit" as NSString]) { a, _ in a }, baseline: old, known: waiting.times, cloud: old, remote: remote, now: 102)
        #expect(edited.needsValueWrite(cloud: old))
        #expect(edited.publishable["a"] == nil)
    }
}
