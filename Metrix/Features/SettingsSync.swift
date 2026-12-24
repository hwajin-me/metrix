// SettingsSync.swift
//
// Keeps settings the same on a person's devices, through iCloud's key-value
// store. Rooms, spaces, pins and tags
// themselves come from the Matrix server; this carries what Metrix keeps beside
// them. Off until turned on: what is in it leaves the device. Never in it:
// passwords, tokens, keys, messages, and the app lock, which is one device's.

import CryptoKit
import Foundation
import Observation
import RelayInterface
import RelayKit
import SwiftUI

/// What the sync needs of iCloud's store, so tests need no iCloud.
protocol SettingsCloud: AnyObject {
    func value(_ key: String) -> Any?
    func put(_ value: Any, _ key: String)
    func delete(_ key: String)
    /// - Returns: False when this build was not signed for iCloud.
    @discardableResult func flush() -> Bool
    var keys: [String] { get }
}

extension NSUbiquitousKeyValueStore: SettingsCloud {
    func value(_ key: String) -> Any? { object(forKey: key) }
    func put(_ value: Any, _ key: String) { set(value, forKey: key) }
    func delete(_ key: String) { removeObject(forKey: key) }
    func flush() -> Bool { synchronize() }
    var keys: [String] { Array(dictionaryRepresentation.keys) }
}

/// The account last used on any of the person's devices, to fill in the
/// sign-in page of a new one.
struct KnownAccount: Equatable {
    let userId: String
    let homeserver: String
}

@Observable
final class SettingsSync {
    static let shared = SettingsSync()

    static let enabledKey = "settingsSync.isOn"
    private static let accountKey = "account"
    /// What both sides had when they last agreed, kept over a restart with the
    /// account it was agreed for.
    private static let agreedKey = "settingsSync.agreed"
    /// iCloud holds 1 MB for an app, and all of it stops when that is full.
    static let largestValue = 200_000

    /// Settings of the person, the same for every account.
    private static let appearanceValues = Set(AppearanceProfile.syncedKeys).subtracting([AppearanceProfile.key])
    static let general = [
        "roomTypeFilter", "showArchivedRooms",
        EncryptionWarnings.storageKey, VerificationReminder.storageKey, "behavior.alwaysLoadNewest",
        "behavior.animateGIFs", "behavior.showMembershipEvents", "behavior.showStateEvents", LinkPreviewSetting.key, ContactGrouping.key,
        "safety.mediaPreviewMode", "safety.sendReadReceipts", "safety.sendTypingNotifications", NotificationPreview.key,
        NotificationRouting.modeKey, NotificationRouting.idleKey, NotificationRouting.graceKey,
        InAppNotificationStyle.key, InAppNotificationStyle.soundKey, InAppNotificationStyle.hapticKey
    ] + ProfileDevice.allCases.map(\.key) + AppearanceProfile.syncedKeys // Those of ``perPlatform`` among them.
    /// Sizes and spacing: the same on every iPhone and iPad, and on every Mac,
    /// but not the same on both, whose screens and pointers differ.
    static let perPlatform = LayoutValue.allCases.map(\.key) + LayoutFlag.allCases.map(\.key) + [MessageTextScale.userDefaultsKey]
    #if os(iOS)
    static let platform = "ios"
    #else
    static let platform = "mac"
    #endif
    private static let splitKey = "settingsSync.perPlatform"
    /// Settings keyed by room IDs, which belong to one account.
    static let perAccount = [PinnedOrder.storageKey, RoomBehaviorStore.storageKey, AlertChoices.key]

    private(set) var isOn: Bool
    /// Whether this build may use iCloud.
    private(set) var isAvailable = true
    /// iCloud took no more: what is changed here does not reach the others.
    private(set) var isFull = false
    @ObservationIgnored private var quotaTotal: Int?
    private struct Snapshot: Equatable {
        let local: NSObject?
        let cloud: NSObject?
        let clocks: SettingsMerge.Times?
        var expires: Double {
            (clocks?.values.lazy.filter(\.deleted).map(\.time).min() ?? .infinity) + SettingsMerge.deletionLifetime
        }
    }
    @ObservationIgnored private var lastRound: [String: Snapshot] = [:]

    @ObservationIgnored private let cloud: any SettingsCloud
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let currentTime: () -> Double
    @ObservationIgnored private let device: ProfileDevice
    @ObservationIgnored private let platform: String
    @ObservationIgnored private var account: KnownAccount?
    /// What both sides had when they last agreed, by key.
    @ObservationIgnored private var times: [String: SettingsMerge.Times] = [:]
    @ObservationIgnored private var agreed: [String: NSObject] = [:]
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var pending: Task<Void, Never>?

    init(cloud: any SettingsCloud = NSUbiquitousKeyValueStore.default, defaults: UserDefaults = .standard,
         platform: String = SettingsSync.platform, device: ProfileDevice = .current,
         currentTime: @escaping () -> Double = { Date.now.timeIntervalSince1970 }) {
        self.cloud = cloud
        self.defaults = defaults
        self.currentTime = currentTime
        self.device = device
        self.platform = platform
        isOn = defaults.bool(forKey: Self.enabledKey)
        isAvailable = cloud.flush()
    }

    /// Called whenever someone is signed in. The account's own settings only
    /// travel between devices with that account.
    func begin(account: KnownAccount) {
        guard account != self.account else { return }
        self.account = account
        observe()
        if isOn { agree() }
    }

    /// Called at sign-out, before the account's settings are cleared here: that
    /// is not a change to pass on.
    func end() {
        pending?.cancel()
        pending = nil
        account = nil
        agreed = [:]
        times = [:]
        defaults.removeObject(forKey: Self.agreedKey)
    }

    func turn(on value: Bool) {
        isOn = value
        defaults.set(value, forKey: Self.enabledKey)
        pending?.cancel()
        if value {
            agree()
        } else {
            agreed = [:]
            times = [:]
            defaults.removeObject(forKey: Self.agreedKey)
        }
    }

    /// Takes everything out of iCloud, for the other devices as well.
    func erase() {
        turn(on: false)
        // Those of accounts used before, too. The sealed recent messages of
        // ``CloudActivity`` have their own switch and their own removal.
        for key in cloud.keys where !key.hasSuffix(CloudActivity.suffix) { cloud.delete(key) }
        cloud.flush()
    }

    /// For the sign-in page. Reading what the person's other devices left
    /// sends nothing.
    func knownAccount() -> KnownAccount? {
        cloud.flush()
        guard let value = cloud.value(Self.accountKey) as? [String: String], let userId = value["userId"],
              let homeserver = value["homeserver"], userId.hasPrefix("@"),
              URL(string: homeserver)?.scheme == "https" else { return nil }
        return KnownAccount(userId: userId, homeserver: homeserver)
    }

    // MARK: - Agreeing

    /// Where the sides differ iCloud wins, as it holds the choice made last
    /// on the devices in use. What it lacks comes from here, and so does what
    /// was changed only here since they agreed, such as right before the app
    /// was closed or without a connection.
    private func agree() {
        cloud.flush()
        let kept = defaults.dictionary(forKey: Self.agreedKey) ?? [:]
        let before = kept["account"] as? String == account?.userId ? kept["values"] as? [String: NSObject] ?? [:] : [:]
        agreed = before
        lastRound = [:]
        times = (kept["account"] as? String == account?.userId ? kept["times"] as? Data : nil).flatMap { try? JSONDecoder().decode([String: SettingsMerge.Times].self, from: $0) } ?? [:]
        splitPlatforms()
        // Before sending this device's: one that joins takes the choice there is,
        // which may be here before observation starts.
        if let remote = cloudKey(Self.spacesKey) { pullSpaces(from: remote) }
        push()
    }

    /// Up to build 34 both platforms wrote the same sizes. What they agreed on
    /// then says nothing about the new keys: without this, their absence would
    /// read as a deletion. A device without a choice starts from the shared one.
    private func splitPlatforms() {
        guard isOn, account != nil, !defaults.bool(forKey: Self.splitKey) else { return }
        for key in Self.perPlatform {
            agreed[key] = nil
            times[key] = nil
            if defaults.object(forKey: key) == nil, cloud.value("\(platform).\(key)") == nil,
               let shared = cloud.value(key) as? NSNumber, shared.doubleValue.isFinite {
                defaults.set(shared, forKey: key)
            }
        }
        defaults.set(true, forKey: Self.splitKey)
    }

    private func keepAgreed() {
        guard let account else { return }
        let new: [String: Any] = ["account": account.userId, "values": agreed, "times": (try? JSONEncoder().encode(times)) ?? Data()]
        // Writing says that the defaults changed, which leads back here.
        guard defaults.dictionary(forKey: Self.agreedKey) as NSDictionary? != new as NSDictionary else { return }
        defaults.set(new, forKey: Self.agreedKey)
    }

    /// - Parameter keys: The changed keys of the store, or nil for all.
    func pull() {
        guard isOn, account != nil else { return }
        defer { keepAgreed() }
        // Contact identifiers and room links stay on this device.
        if reconcile() { cloud.flush() }
        if let remote = cloudKey(Self.spacesKey) { pullSpaces(from: remote) }
    }

    // MARK: - Spaces shown together

    /// The choice of spaces shown together, with when it was made: the newest
    /// choice wins, wherever it was made.
    static let spacesKey = "combinedSpaces"

    private struct SpacesChoice: Codable, Equatable {
        var time: Double
        var ids: [String]
    }

    static let moreSpacesKey = "combinedSpaces.more"

    private func pullSpaces(from remote: String) {
        guard let account, defaults === UserDefaults.standard, let text = cloud.value(remote) as? String,
              let choice = try? JSONDecoder().decode(SpacesChoice.self, from: Data(text.utf8)) else { return }
        CombinedSpaces.shared.adopt(choice.ids, chosenAt: choice.time, account: account.userId)
    }

    /// - Returns: Whether iCloud was changed.
    private func pushSpaces() -> Bool {
        guard let account, defaults === UserDefaults.standard, let remote = cloudKey(Self.spacesKey),
              let local = CombinedSpaces.shared.choice(account: account.userId) else { return false }
        let held = (cloud.value(remote) as? String).flatMap { try? JSONDecoder().decode(SpacesChoice.self, from: Data($0.utf8)) }
        // A choice dated far ahead came from a wrong clock and gives way.
        let heldTime = held.map { $0.time > Date.now.timeIntervalSince1970 + ActivityEntry.leeway ? 0 : $0.time } ?? 0
        guard local.time > heldTime,
              let data = try? JSONEncoder().encode(SpacesChoice(time: local.time, ids: local.ids)),
              data.count < Self.largestValue, let text = String(data: data, encoding: .utf8) else { return false }
        cloud.put(text, remote)
        return true
    }

    func push() {
        guard isOn, let account else { return }
        defer { keepAgreed() }
        var didChange = false
        if reconcile() { didChange = true }
        if pushSpaces() { didChange = true }
        let known = ["userId": account.userId, "homeserver": account.homeserver]
        if cloud.value(Self.accountKey) as? [String: String] != known {
            cloud.put(known, Self.accountKey)
            didChange = true
        }
        if didChange { cloud.flush() }
    }

    private var storedTotal: Int {
        cloud.keys.reduce(0) { total, key in
            guard let value = cloud.value(key),
                  let data = try? PropertyListSerialization.data(fromPropertyList: [value], format: .binary, options: 0) else { return total }
            return total + data.count
        }
    }

    @discardableResult
    private func reconcile() -> Bool {
        device.activate(in: defaults)
        let isolated = defaults.object(forKey: ProfileDevice.baselineKey) != nil
        let now = currentTime()
        var wrote = false
        var blocked = false
        let metadataKeys = ["settingsSync.times.v2", cloudKey("settingsSync.times.v2")].compactMap { $0 }
        for metadataKey in metadataKeys {
            let held = cloud.value(metadataKey) as? Data
            let decoded = held.flatMap { try? JSONDecoder().decode([String: SettingsMerge.Times].self, from: $0) } ?? [:]
            var metadata = decoded
            var apply: [() -> Void] = []
            var completed = Set<String>()
            for (local, remote) in mapped where (Self.general.contains(local) ? metadataKey == metadataKeys[0] : metadataKey != metadataKeys[0]) {
                // Share the library and type rules, never a device's applied values.
                if isolated && Self.appearanceValues.contains(local) { continue }
                let rawLocal = defaults.object(forKey: local) as? NSObject
                let rawCloud = cloud.value(remote) as? NSObject
                let snapshot = Snapshot(local: rawLocal, cloud: rawCloud, clocks: decoded[remote])
                if lastRound[local] == snapshot, now <= snapshot.expires { continue }
                guard let ours = entries(rawLocal, key: local),
                      let theirs = entries(rawCloud, key: local),
                      let before = entries(agreed[local], key: local) else { continue }
                var baseline = before
                var known = times[local]
                var stamps = decoded[remote] ?? [:]
                if local == AppearanceProfile.key {
                    if let previous = known {
                        var recorded = Self.profileStamps(previous, entries: before)
                        // A missing payload may delay the whole library. Record local
                        // edits once so retries cannot outrank newer remote edits.
                        for path in Set(ours.keys).union(before.keys) where ours[path] != before[path] {
                            let time = max(now, (recorded[path]?.time ?? 0) + 0.001)
                            recorded[path] = .init(time: time, deleted: ours[path] == nil,
                                                   hash: ours[path].map(SettingsMerge.valueHash))
                        }
                        known = recorded
                        baseline = ours
                        times[local] = recorded
                        agreed[local] = rawLocal
                    }
                    // An older client writes one clock for the whole profile.
                    // If its payload and clock arrive separately, publishing our
                    // split fields now could overwrite the new payload.
                    var waiting = false
                    let complete = Self.joinedProfiles(theirs)
                    stamps = Self.profileStamps(stamps, entries: theirs, complete: complete)
                    for (id, common) in theirs where !id.contains("/") {
                        guard let stamp = stamps[id], !stamp.deleted, let hash = stamp.hash,
                              stamps[id + "/name"] == nil,
                              hash != SettingsMerge.valueHash(common),
                              let full = complete[id],
                              hash != SettingsMerge.valueHash(full) else { continue }
                        var pending = known?[id] ?? SettingsMerge.Stamp(time: 0, deleted: false)
                        if pending.awaitedHash != hash || pending.awaitedSince == nil {
                            pending.awaitedHash = hash
                            pending.awaitedSince = now
                        }
                        if now - (pending.awaitedSince ?? now) <= 86400 {
                            times[local, default: [:]][id] = pending
                            waiting = true
                        } else {
                            // Same recovery window as SettingsMerge for a lost write.
                            stamps[id] = .init(time: stamp.time + 0.001, deleted: false,
                                               hash: SettingsMerge.valueHash(full))
                        }
                    }
                    if waiting {
                        lastRound[local] = nil
                        continue
                    }
                    stamps = Self.profileStamps(stamps, entries: theirs, complete: complete)
                }
                var result = SettingsMerge.merge(local: ours, baseline: baseline, known: known,
                                                 cloud: theirs, remote: stamps, now: now,
                                                 expireMissing: local == AppearanceProfile.key)
                if local == AppearanceProfile.key {
                    // Profiles share a single payload. Never publish an incomplete
                    // record, but persist its wait clock so recovery survives restart.
                    if result.awaitingValues {
                        for key in result.awaitedKeys {
                            times[local, default: [:]][key] = result.times[key]
                        }
                        lastRound[local] = nil
                        continue
                    }
                    // Name and common settings are both required. Deletion wins
                    // if only one part was edited offline after the deletion.
                    let ids = Set(result.values.keys.map { String($0.prefix { $0 != "/" }) })
                    for id in ids {
                        guard result.times[id]?.deleted == true || result.times[id + "/name"]?.deleted == true else { continue }
                        let paths = [id, id + "/name", id + "/mac", id + "/mobile"]
                        let latest = paths.compactMap { result.times[$0]?.time }.max() ?? now
                        let stamp = SettingsMerge.Stamp(time: latest + 0.001, deleted: true)
                        for path in paths where result.times[path] != nil || result.values[path] != nil {
                            result.values[path] = nil
                            result.publishable[path] = nil
                            result.times[path] = stamp
                            result.remote[path] = stamp
                        }
                    }
                }
                if local.hasPrefix(Self.moreSpacesKey + ".") {
                    let groups = result.values.keys.filter { $0.hasPrefix("group/") }.sorted {
                        let a = result.times[$0]?.time ?? 0, b = result.times[$1]?.time ?? 0
                        return a == b ? $0 < $1 : a > b
                    }
                    if groups.count > CombinedSpaces.mostGroups {
                        let time = (result.times.values.map(\.time).max() ?? 0) + 0.001
                        for key in groups.dropFirst(CombinedSpaces.mostGroups) {
                            result.values[key] = nil
                            result.publishable[key] = nil
                            let stamp = SettingsMerge.Stamp(time: time, deleted: true)
                            result.times[key] = stamp
                            result.remote[key] = stamp
                        }
                    }
                    // Stamped as it is written: every group once, those the
                    // order does not name last. Else its hash never matches.
                    let present = Set(result.values.keys.filter { $0.hasPrefix("group/") }.map { String($0.dropFirst(6)) })
                    let old = result.values["order"] as? [String]
                    var seen = Set<String>()
                    var order = (old ?? []).filter { present.contains($0) && seen.insert($0).inserted }
                    order += present.subtracting(order).sorted()
                    if order != old ?? [] {
                        let value = order.isEmpty ? nil : order as NSArray
                        result.values["order"] = value
                        result.publishable["order"] = value
                        let stamp = SettingsMerge.Stamp(time: (result.times["order"]?.time ?? 0) + 0.001, deleted: value == nil,
                                                        hash: value.map(SettingsMerge.valueHash))
                        result.times["order"] = stamp
                        result.remote["order"] = stamp
                    }
                }
                guard let merged = packed(result.values, key: local),
                      let published = packed(result.publishable, key: local) else { continue }
                guard Self.size(merged) < Self.largestValue, Self.size(published) < Self.largestValue else {
                    blocked = true
                    continue
                }
                metadata[remote] = SettingsMerge.prune(result.remote, now: now)
                let accepted = result
                apply.append { [self] in
                    times[local] = SettingsMerge.prune(accepted.times, now: now)
                    if ours != accepted.values {
                        if accepted.values.isEmpty && !isMap(local) { defaults.removeObject(forKey: local) }
                        else { defaults.set(merged, forKey: local) }
                        if defaults === UserDefaults.standard {
                            if local == RoomBehaviorStore.storageKey { RoomBehaviorStore.shared.reload() }
                            if local == AlertChoices.key { AlertStore.shared.reload() }
                            if local.hasPrefix(Self.moreSpacesKey), let account { CombinedSpaces.shared.reloadExtra(account: account.userId) }
                            if local == MessageFontStyle.key || local == MessageTextScale.userDefaultsKey {
                                AppearanceProfile.refreshText()
                            }
                        }
                    }
                    if accepted.needsValueWrite(cloud: theirs) {
                        if accepted.publishable.isEmpty && !isMap(local) { cloud.delete(remote) }
                        else if local.hasPrefix(Self.moreSpacesKey + "."), let data = published as? Data, let text = String(data: data, encoding: .utf8) { cloud.put(text, remote) }
                        else { cloud.put(published, remote) }
                        wrote = true
                    }
                    agreed[local] = accepted.values.isEmpty && !isMap(local) ? nil : merged
                }
                if result.awaitingValues {
                    lastRound[local] = nil
                } else {
                    completed.insert(local)
                }
            }
            guard let data = try? JSONEncoder().encode(metadata), data.count < Self.largestValue else {
                blocked = true
                continue
            }
            for action in apply { action() }
            if metadata != decoded { cloud.put(data, metadataKey); wrote = true }
            for (local, remote) in mapped where completed.contains(local) {
                lastRound[local] = Snapshot(local: defaults.object(forKey: local) as? NSObject,
                                            cloud: cloud.value(remote) as? NSObject,
                                            clocks: metadata[remote])
            }
        }
        device.activate(in: defaults)
        // Migrate after snapshots so the converted keys are detected on the next push.
        InterfaceStyle.migrateAppearance(in: defaults)
        if let total = quotaTotal, storedTotal < total { quotaTotal = nil }
        isFull = blocked || quotaTotal != nil
        return wrote
    }

    private func isMap(_ key: String) -> Bool {
        key.hasPrefix("deviceLabels.v1.") || key == AppearanceProfile.key || key == RoomBehaviorStore.storageKey || key == AlertChoices.key || key.hasPrefix(Self.moreSpacesKey + ".")
    }

    func entries(_ value: NSObject?, key: String) -> [String: NSObject]? {
        guard let value else { return [:] }
        guard isMap(key) else { return Self.isSetting(value) ? ["value": value] : nil }
        let data = (value as? Data) ?? (value as? String).map { Data($0.utf8) }
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: NSObject] else { return nil }
        if key == AppearanceProfile.key {
            guard AppearanceProfile.library(data) != nil else { return nil }
            var parts: [String: NSObject] = [:]
            for (id, raw) in object {
                guard var profile = raw as? [String: NSObject],
                      var values = profile["values"] as? [String: String] else { return nil }
                for (field, value) in values {
                    guard let owner = AppearanceProfile.Platform.owner(of: field) else { continue }
                    let path = id + (owner == .mac ? "/mac" : "/mobile")
                    var group = parts[path] as? [String: String] ?? [:]
                    group[field] = value
                    parts[path] = group as NSDictionary
                    values[field] = nil
                }
                // A rename and a concurrent appearance update are independent.
                parts[id + "/name"] = profile.removeValue(forKey: "name")
                profile["values"] = values as NSDictionary
                parts[id] = profile as NSDictionary
            }
            return parts
        }
        if key.hasPrefix("deviceLabels.v1.") {
            guard (try? JSONDecoder().decode([String: DeviceLabel].self, from: data)) != nil else { return nil }
            return object
        }
        if key == RoomBehaviorStore.storageKey {
            guard (try? JSONDecoder().decode([String: RoomBehaviorOverrides].self, from: data)) != nil else { return nil }
            return object
        }
        var flat: [String: NSObject] = [:]
        if key == AlertChoices.key {
            guard (try? JSONDecoder().decode(AlertChoices.self, from: data)) != nil else { return nil }
            for (section, value) in object {
                if section == "everything" {
                    if let choice = value as? [String: NSObject], !choice.isEmpty { flat[section] = value }
                    continue
                }
                guard let map = value as? [String: NSObject] else { return nil }
                for (id, choice) in map { flat[section + "/" + id] = choice }
            }
        } else {
            guard let extra = try? JSONDecoder().decode(CombinedSpaces.Extra.self, from: data) else { return nil }
            if let name = extra.firstName { flat["firstName"] = name as NSString }
            if !extra.groups.isEmpty { flat["order"] = extra.groups.map(\.id) as NSArray }
            guard CombinedSpaces.valid(extra) else { return nil }
            for (key, value) in object where !["time", "groups", "firstName"].contains(key) {
                flat["extra/" + key] = value
            }
            guard let groups = object["groups"] as? [[String: NSObject]] else { return nil }
            for (group, original) in zip(extra.groups, groups) {
                var preserved = original
                preserved["spaces"] = group.spaces.sorted() as NSArray
                flat["group/" + group.id] = preserved as NSDictionary
            }
        }
        return flat
    }

    // The stored library stays a UUID map. Give Mac and mobile settings separate
    // clocks so an offline edit on one platform cannot replace the other’s fields.
    private static func joinedProfiles(_ entries: [String: NSObject]) -> [String: NSObject] {
        var profiles = entries.filter { !$0.key.contains("/") }
        for (id, raw) in profiles {
            guard var profile = raw as? [String: NSObject],
                  var values = profile["values"] as? [String: String] else { continue }
            profile["name"] = entries[id + "/name"]
            for suffix in ["/mac", "/mobile"] {
                if let group = entries[id + suffix] as? [String: String] {
                    values.merge(group) { _, new in new }
                }
            }
            profile["values"] = values as NSDictionary
            profiles[id] = profile as NSDictionary
        }
        return profiles
    }

    // Upgrade a whole-profile clock only when its hash matches the complete
    // payload. Mismatched metadata may have arrived ahead of its data.
    private static func profileStamps(_ stamps: SettingsMerge.Times,
                                      entries: [String: NSObject],
                                      complete: [String: NSObject]? = nil) -> SettingsMerge.Times {
        var result = stamps
        for (id, full) in complete ?? joinedProfiles(entries) {
            guard let stamp = stamps[id], !stamp.deleted, let hash = stamp.hash,
                  var common = entries[id] as? [String: NSObject], let name = entries[id + "/name"],
                  stamps[id + "/name"] == nil else { continue }
            common["name"] = name
            let whole = hash == SettingsMerge.valueHash(full)
            guard whole || hash == SettingsMerge.valueHash(common as NSDictionary) else { continue }
            let keys = whole ? [id, id + "/name", id + "/mac", id + "/mobile"] : [id, id + "/name"]
            for key in keys {
                if let value = entries[key] {
                    result[key] = .init(time: stamp.time, deleted: false, hash: SettingsMerge.valueHash(value))
                }
            }
        }
        return result
    }

    func packed(_ entries: [String: NSObject], key: String) -> NSObject? {
        guard isMap(key) else { return entries["value"] ?? NSNull() }
        // Never emit an unreadable library while part of a profile is in flight.
        if key == AppearanceProfile.key, entries.keys.contains(where: { !$0.contains("/") && entries[$0 + "/name"] == nil }) {
            return nil
        }
        var object = key == AppearanceProfile.key ? Self.joinedProfiles(entries) : entries
        if key == AlertChoices.key {
            object = ["everything": [:] as NSDictionary, "rooms": [:] as NSDictionary, "spaces": [:] as NSDictionary,
                      "people": [:] as NSDictionary, "spaceRooms": [:] as NSDictionary]
            for (path, value) in entries {
                guard let slash = path.firstIndex(of: "/") else { object[path] = value; continue }
                let section = String(path[..<slash]), id = String(path[path.index(after: slash)...])
                var map = object[section] as? [String: NSObject] ?? [:]
                map[id] = value
                object[section] = map as NSDictionary
            }
        } else if key.hasPrefix(Self.moreSpacesKey + ".") {
            let order = entries["order"] as? [String] ?? []
            let ids = order + entries.keys.filter { $0.hasPrefix("group/") }.map { String($0.dropFirst(6)) }.filter { !order.contains($0) }.sorted()
            object = ["time": Date.now.timeIntervalSince1970 as NSNumber, "groups": ids.compactMap { entries["group/" + $0] } as NSArray]
            object["firstName"] = entries["firstName"]
            for (key, value) in entries where key.hasPrefix("extra/") {
                object[String(key.dropFirst(6))] = value
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        if key.hasPrefix(Self.moreSpacesKey + ".") {
            guard let extra = try? JSONDecoder().decode(CombinedSpaces.Extra.self, from: data),
                  CombinedSpaces.valid(extra) else { return nil }
        }
        return data as NSData
    }

    private var mapped: [(local: String, remote: String)] {
        Self.general.map { ($0, Self.perPlatform.contains($0) ? "\(platform).\($0)" : $0) } + Self.perAccount.compactMap { key in cloudKey(key).map { (key, $0) } }
            + (account.flatMap { account in cloudKey("deviceLabels.v1").map { [(DeviceLabel.key(account.userId), $0)] } } ?? [])
            + (account.flatMap { account in cloudKey("pinnedPeople").map { [(PinnedPerson.key(account.userId), $0)] } } ?? [])
            + (account.flatMap { account in cloudKey(Self.moreSpacesKey).map { [(CombinedSpaces.extraKey(account.userId), $0)] } } ?? [])
    }

    /// A key of iCloud's store has 64 bytes at most, and a user ID up to 255.
    private func cloudKey(_ key: String) -> String? {
        guard let account else { return nil }
        let hash = SHA256.hash(data: Data(account.userId.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(hash).\(key)"
    }

    /// Only the kinds of value a setting has.
    private static func isSetting(_ value: NSObject) -> Bool {
        if let number = value as? NSNumber { return number.doubleValue.isFinite }
        return value is NSString || value is NSData
    }

    private static func size(_ value: NSObject) -> Int {
        (value as? String)?.utf8.count ?? (value as? Data)?.count ?? 8
    }

    private func observe() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pushSoon() }
            },
            center.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: nil, queue: .main
            ) { [weak self] note in
                let reason = note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
                let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]
                MainActor.assumeIsolated { self?.changed(reason: reason, keys: keys) }
            }
        ]
    }

    func changed(reason: Int?, keys: [String]?) {
        switch reason {
        case NSUbiquitousKeyValueStoreAccountChange:
            // Someone else's iCloud: it must neither change this device nor
            // take its settings, unless the person says so again.
            turn(on: false)
        case NSUbiquitousKeyValueStoreQuotaViolationChange:
            // What was refused is not agreed, and goes again with the next change.
            quotaTotal = storedTotal
            isFull = true
        case NSUbiquitousKeyValueStoreInitialSyncChange:
            // The first download on this device. What was written before it has
            // been thrown away, so what iCloud lacks has to be sent again.
            agreed = [:]
            times = [:]
            lastRound = [:]
            quotaTotal = nil
            defaults.removeObject(forKey: Self.splitKey)
            splitPlatforms()
            pull()
            push()
        default:
            if reason == NSUbiquitousKeyValueStoreServerChange { quotaTotal = nil }
            pull()
        }
    }

    /// Sliders and the like change many times a second.
    private func pushSoon() {
        guard isOn, account != nil else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.push()
        }
    }
}

/// What this fork keeps on the device that belongs to the account.
enum OverlayAccountData {
    static func removeAll() {
        SettingsSync.shared.end()
        CloudActivity.shared.end()
        NotificationPriority.clear()
        BridgeNotificationDefaults.shared.forget()
        #if os(iOS)
        PushRegistration.shared.forget()
        #endif
        UserDefaults.standard.removeObject(forKey: MessageFilterSettings.defaultType)
        UserDefaults.standard.removeObject(forKey: MessageFilterSettings.defaultID)
        MessageFocusIntent.reapply()
        if let account = ContactLinks.account {
            let lists = FocusLists.read()
            if lists.contains(where: { $0.owner == account }) {
                FocusLists.write(lists.filter { $0.owner != account })
            }
            UserDefaults.standard.removeObject(forKey: SpaceLinkRule.key(account))
            ContactLinks.forget(account: account)
            RecentRooms.forget(account: account)
            HiddenRooms.forget(account: account)
            ConversationPins.shared.forget(account)
            UserDefaults.standard.removeObject(forKey: PinnedPerson.key(account))
            UserDefaults.standard.removeObject(forKey: DeviceLabel.key(account))
        }
        ContactLinks.account = nil
        CombinedSpaces.shared.account = nil
        UserDefaults.standard.removeObject(forKey: PinnedOrder.storageKey)
    }
}

/// On the list of rooms, which is on screen whenever someone is signed in.
private struct SyncsSettings: ViewModifier {
    @Environment(\.matrixService) private var matrixService

    func body(content: Content) -> some View {
        content.task(id: matrixService.userId()) {
            // Whose links to contacts apply; the lists read them again.
            ContactLinks.account = matrixService.userId()
            if let account = matrixService.userId(), UserDefaults.standard.bool(forKey: MessageRevisions.key(account) + ".saved") {
                Task { try? await MessageRevisions.shared.maintain(account: account) }
            }
            CombinedSpaces.shared.account = matrixService.userId()
            ContactsDirectory.shared.touch()
            guard let service = matrixService as? MatrixService, let account = service.knownAccount() else { return }
            SettingsSync.shared.begin(account: KnownAccount(userId: account.userId, homeserver: account.homeserver))
        }
        .task(id: SettingsSync.shared.isOn ? matrixService.deviceId() : nil) {
            guard SettingsSync.shared.isOn, let service = matrixService as? MatrixService,
                  let owner = service.userId(), let id = service.deviceId() else { return }
            DeviceLabel.registerFamily(owner: owner, id: id)
        }
        // Approves this account's new devices, and asks while this one is not.
        .task { await DeviceApproval.shared.run(service: matrixService) }
    }
}

extension View {
    func syncsSettings() -> some View { modifier(SyncsSettings()) }
}

/// In the Devices & Sync settings.
struct SettingsSyncSection: View {
    private var sync = SettingsSync.shared
    @State private var confirmsErase = false

    var body: some View {
        Section {
            Toggle("Sync Settings with iCloud", isOn: Binding(get: { sync.isOn }, set: { sync.turn(on: $0) }))
                .disabled(!sync.isAvailable && !sync.isOn)
            Button("Remove Settings from iCloud…", role: .destructive) { confirmsErase = true }
                .disabled(!sync.isAvailable)
                .confirmationDialog("Remove Metrix's settings from iCloud?", isPresented: $confirmsErase, titleVisibility: .visible) {
                    Button("Remove", role: .destructive) { sync.erase() }
                } message: {
                    Text("Your devices keep the settings they have. A device that still syncs puts its own back.")
                }
        } header: {
            Text("iCloud")
        } footer: {
            Text(sync.isAvailable
                 ? "Your conversation list, pins' order, per-room behavior, appearance and other settings stay the same on your devices. Sizes and spacing are shared among your iPhones and iPads, and separately among your Macs. A new device knows your Matrix ID and server. Turn this on on each device that is signed in to your iCloud account. The IDs of rooms are part of this. Passwords and keys are not, and messages only if you share them below. Links to contacts and keyboard choices stay on this device."
                 : "This build of Metrix was not signed for iCloud.")
            if sync.isOn, sync.isFull {
                Label("iCloud has no room for more settings of Metrix. What you change here stays on this device.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
    }
}
