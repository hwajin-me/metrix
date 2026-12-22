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
    private static let largestValue = 200_000

    /// Settings of the person, the same for every account.
    static let general = [
        "roomSortOrder", "roomSortDirection", "roomTypeFilter", "showArchivedRooms", PinnedStyle.storageKey,
        EncryptionWarnings.storageKey, VerificationReminder.storageKey, "appearance.mode", InterfaceStyle.key, InterfaceStyle.tintKey, ListSize.key, MessageBubbleStyle.key,
        AvatarStyle.key, AvatarContent.key, SpaceMark.key, SpaceMarkCorner.key,
        BubbleSize.key, BubbleSpacing.key, SenderPictureSize.key, SenderPictureGap.key, SenderSpacing.key, ConversationGround.Depth.key,
        ConversationGround.FieldDepth.key, ConversationGround.BarShadow.key, "behavior.alwaysLoadNewest",
        "behavior.animateGIFs", "behavior.showMembershipEvents", "behavior.showStateEvents", LinkPreviewSetting.key, ContactGrouping.key, SpaceBadge.key,
        "safety.mediaPreviewMode", "timeline.timeHeaders", "safety.sendReadReceipts", "safety.sendTypingNotifications", NotificationPreview.key,
        InAppNotificationStyle.key, InAppNotificationStyle.soundKey, InAppNotificationStyle.hapticKey, InAppBannerSize.key, InAppBannerDuration.key
    ]
    /// Settings keyed by room IDs, which belong to one account.
    static let perAccount = [PinnedOrder.storageKey, RoomBehaviorStore.storageKey, AlertChoices.key]

    private(set) var isOn: Bool
    /// Whether this build may use iCloud.
    private(set) var isAvailable = true
    /// iCloud took no more: what is changed here does not reach the others.
    private(set) var isFull = false

    @ObservationIgnored private let cloud: any SettingsCloud
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var account: KnownAccount?
    /// What both sides had when they last agreed, by key.
    @ObservationIgnored private var agreed: [String: NSObject] = [:]
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var pending: Task<Void, Never>?

    init(cloud: any SettingsCloud = NSUbiquitousKeyValueStore.default, defaults: UserDefaults = .standard) {
        self.cloud = cloud
        self.defaults = defaults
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
        var changedHere = Set<String>()
        for (local, remote) in mapped {
            guard let old = before[local], cloud.value(remote) as? NSObject == old,
                  let value = defaults.object(forKey: local) as? NSObject, value != old else { continue }
            agreed[local] = old
            changedHere.insert(remote)
        }
        pull(except: changedHere)
        push()
    }

    private func keepAgreed() {
        guard let account else { return }
        let new: [String: Any] = ["account": account.userId, "values": agreed]
        // Writing says that the defaults changed, which leads back here.
        guard defaults.dictionary(forKey: Self.agreedKey) as NSDictionary? != new as NSDictionary else { return }
        defaults.set(new, forKey: Self.agreedKey)
    }

    /// - Parameter keys: The changed keys of the store, or nil for all.
    func pull(_ keys: Set<String>? = nil, except skipped: Set<String> = []) {
        guard isOn, account != nil else { return }
        defer { keepAgreed() }
        // Links to contacts may come with what another device wrote.
        defer { ContactLinks.reload() }
        for (local, remote) in mapped where (keys?.contains(remote) ?? true) && !skipped.contains(remote) {
            guard let value = cloud.value(remote) as? NSObject, Self.isSetting(value) else { continue }
            agreed[local] = value
            guard defaults.object(forKey: local) as? NSObject != value else { continue }
            defaults.set(value, forKey: local)
            InterfaceStyle.migrateAppearance(in: defaults)
            if local == RoomBehaviorStore.storageKey, defaults === UserDefaults.standard { RoomBehaviorStore.shared.reload() }
            if local == AlertChoices.key, defaults === UserDefaults.standard { AlertStore.shared.reload() }
        }
        if let remote = cloudKey(Self.spacesKey), keys?.contains(remote) ?? true { pullSpaces(from: remote) }
        if let remote = cloudKey(Self.moreSpacesKey), keys?.contains(remote) ?? true { pullMoreSpaces(from: remote) }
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

    private func pullMoreSpaces(from remote: String) {
        guard let account, defaults === UserDefaults.standard, let text = cloud.value(remote) as? String,
              let theirs = try? JSONDecoder().decode(CombinedSpaces.Extra.self, from: Data(text.utf8)) else { return }
        CombinedSpaces.shared.adopt(theirs, account: account.userId)
    }

    /// - Returns: Whether iCloud was changed.
    private func pushMoreSpaces() -> Bool {
        guard let account, defaults === UserDefaults.standard, let remote = cloudKey(Self.moreSpacesKey),
              let local = CombinedSpaces.shared.storedExtra(account: account.userId) else { return false }
        let held = (cloud.value(remote) as? String).flatMap { try? JSONDecoder().decode(CombinedSpaces.Extra.self, from: Data($0.utf8)) }
        // As above: one dated far ahead gives way.
        let heldTime = held.map { $0.time > Date.now.timeIntervalSince1970 + ActivityEntry.leeway ? 0 : $0.time } ?? 0
        guard local.time > heldTime, let data = try? JSONEncoder().encode(local),
              data.count < Self.largestValue, let text = String(data: data, encoding: .utf8) else { return false }
        cloud.put(text, remote)
        return true
    }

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
        for (local, remote) in mapped {
            // A setting never touched here has nothing to say.
            guard let value = defaults.object(forKey: local) as? NSObject, value != agreed[local],
                  Self.isSetting(value), Self.size(value) < Self.largestValue else { continue }
            agreed[local] = value
            cloud.put(value, remote)
            didChange = true
        }
        if pushSpaces() { didChange = true }
        if pushMoreSpaces() { didChange = true }
        let known = ["userId": account.userId, "homeserver": account.homeserver]
        if cloud.value(Self.accountKey) as? [String: String] != known {
            cloud.put(known, Self.accountKey)
            didChange = true
        }
        if didChange { cloud.flush() }
    }

    private var mapped: [(local: String, remote: String)] {
        Self.general.map { ($0, $0) } + Self.perAccount.compactMap { key in cloudKey(key).map { (key, $0) } }
    }

    /// A key of iCloud's store has 64 bytes at most, and a user ID up to 255.
    private func cloudKey(_ key: String) -> String? {
        guard let account else { return nil }
        let hash = SHA256.hash(data: Data(account.userId.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(hash).\(key)"
    }

    /// Only the kinds of value a setting has.
    private static func isSetting(_ value: NSObject) -> Bool { value is NSString || value is NSNumber || value is NSData }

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
            isFull = true
            agreed = [:]
            defaults.removeObject(forKey: Self.agreedKey)
        case NSUbiquitousKeyValueStoreInitialSyncChange:
            // The first download on this device. What was written before it has
            // been thrown away, so what iCloud lacks has to be sent again.
            agreed = [:]
            pull()
            push()
        default:
            isFull = false
            pull(keys.map(Set.init))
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
        if let account = ContactLinks.account {
            ContactLinks.forget(account: account)
            RecentRooms.forget(account: account)
            HiddenRooms.forget(account: account)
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
            CombinedSpaces.shared.account = matrixService.userId()
            ContactsDirectory.shared.touch()
            guard let service = matrixService as? MatrixService, let account = service.knownAccount() else { return }
            SettingsSync.shared.begin(account: KnownAccount(userId: account.userId, homeserver: account.homeserver))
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
                 ? "Your conversation list, pins' order, per-room behavior, appearance and other settings stay the same on your devices, and a new device knows your Matrix ID and server. Turn this on on each device that is signed in to your iCloud account. The IDs of rooms are part of this. Passwords and keys are not, and messages only if you share them below. Links to contacts and keyboard choices stay on this device."
                 : "This build of Metrix was not signed for iCloud.")
            if sync.isOn, sync.isFull {
                Label("iCloud has no room for more settings of Metrix. What you change here stays on this device.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
    }
}
