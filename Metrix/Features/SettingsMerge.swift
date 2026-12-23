import Foundation
import CryptoKit

/// Per-entry clocks survive overwritten map writes.
enum SettingsMerge {
    struct Stamp: Codable, Equatable {
        var time: Double
        var deleted: Bool
        var hash: String? = nil
        var awaitedHash: String? = nil
        var awaitedSince: Double? = nil
        var awaitedTime: Double? = nil
    }
    static func valueHash(_ value: NSObject) -> String {
        // JSON normalizes numeric representations; data uses its portable base64 form.
        func canonical(_ value: Any) -> Any {
            if let data = value as? Data { return data.base64EncodedString() }
            if let map = value as? [String: Any] { return map.mapValues(canonical) }
            if let array = value as? [Any] { return array.map(canonical) }
            return value
        }
        let data = try! JSONSerialization.data(withJSONObject: canonical(value), options: [.sortedKeys, .fragmentsAllowed])
        return SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    typealias Times = [String: Stamp]
    struct Result {
        var values: [String: NSObject]
        var times: Times
        var remote: Times
        var awaitingValues: Bool
        var awaitedKeys: Set<String>
        func needsValueWrite(cloud: [String: NSObject]) -> Bool {
            publishable != cloud.filter { !awaitedKeys.contains($0.key) }
        }
        var publishable: [String: NSObject]
    }
    static func merge(local: [String: NSObject], baseline: [String: NSObject],
                      known: Times?, cloud: [String: NSObject], remote: Times,
                      now: Double, expireMissing: Bool = false) -> Result {
        func valid(_ stamp: Stamp?) -> Stamp? {
            guard let stamp, stamp.time.isFinite, stamp.time >= 0, stamp.time < 4102444800 else { return nil }
            return stamp
        }
        var awaited = Set<String>()
        var values = local
        var times = known ?? [:]
        var uploaded = remote
        let keys = Set(local.keys).union(baseline.keys).union(cloud.keys).union(times.keys).union(remote.keys)
        for key in keys {
            var l = valid(known?[key])
            let r = valid(remote[key])
            if known != nil, local[key] != baseline[key] {
                let time = max(now, (l?.time ?? 0) + 0.001)
                l = Stamp(time: time, deleted: local[key] == nil, hash: local[key].map(valueHash))
            }
            let lt = l?.time ?? 0, rt = r?.time ?? 0
            if lt > rt {
                if l?.deleted == true { values[key] = nil }
                times[key] = l
                uploaded[key] = l
            } else if rt > lt {
                if r?.deleted == true {
                    values[key] = nil
                    times[key] = r
                } else if let value = cloud[key], r?.hash == nil || r?.hash == valueHash(value) {
                    values[key] = value
                    times[key] = r
                } else {
                    var pending = l ?? Stamp(time: 0, deleted: false)
                    if pending.awaitedTime != rt || pending.awaitedHash != r?.hash || pending.awaitedSince == nil {
                        pending.awaitedTime = rt
                        pending.awaitedHash = r?.hash
                        pending.awaitedSince = now
                    }
                    if let since = pending.awaitedSince, now - since > 86400,
                       expireMissing || cloud[key] != nil || local[key] != nil {
                        let value = cloud[key] ?? local[key]
                        let stamp = Stamp(time: rt + 0.001, deleted: value == nil, hash: value.map(valueHash))
                        values[key] = value
                        times[key] = stamp
                        uploaded[key] = stamp
                    } else {
                        times[key] = pending
                        awaited.insert(key)
                    }
                }
            } else if r?.deleted == true || l?.deleted == true {
                values[key] = nil
                times[key] = r ?? l
                uploaded[key] = r ?? l
            } else {
                if let stamp = r ?? l { times[key] = stamp; uploaded[key] = stamp }
                if let value = cloud[key] {
                    values[key] = value
                    if let stamp = r ?? l,
                       let hash = stamp.hash, hash != valueHash(value) {
                        let replacement = Stamp(time: lt + 0.001, deleted: false, hash: valueHash(value))
                        times[key] = replacement
                        uploaded[key] = replacement
                    }
                }
            }
        }
        return Result(values: values, times: times, remote: uploaded, awaitingValues: !awaited.isEmpty, awaitedKeys: awaited,
                      publishable: values.filter { !awaited.contains($0.key) })
    }
    static let deletionLifetime: Double = 90 * 86400

    static func prune(_ times: Times, now: Double, cap: Int = 300) -> Times {
        let kept = times.filter { !$0.value.deleted || $0.value.time >= now - deletionLifetime }
        let deleted = kept.filter { $0.value.deleted }.sorted {
            $0.value.time == $1.value.time ? $0.key < $1.key : $0.value.time > $1.value.time
        }.prefix(cap)
        return kept.filter { !$0.value.deleted }.merging(Dictionary(uniqueKeysWithValues: deleted.map { ($0.key, $0.value) })) { a, _ in a }
    }
}
