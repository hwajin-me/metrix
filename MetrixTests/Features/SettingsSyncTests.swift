// SettingsSyncTests.swift

import Foundation
import ImageIO
import RelayInterface
import Testing
import SwiftUI
@testable import Metrix
@testable import RelayKit

private final class FakeCloud: SettingsCloud {
    var values: [String: Any] = [:]
    var writes = 0
    var profileReads = 0
    func value(_ key: String) -> Any? {
        if key == AppearanceProfile.key { profileReads += 1 }
        return values[key]
    }
    func put(_ value: Any, _ key: String) { values[key] = value; writes += 1 }
    func delete(_ key: String) { values[key] = nil }
    func flush() -> Bool { true }
    var keys: [String] { Array(values.keys) }
}

struct SettingsSyncTests {
    private let cloud = FakeCloud()
    private let alice = KnownAccount(userId: "@alice:example.org", homeserver: "https://matrix.example.org")

    private func device(on: Bool = true, platform: String = "mac", kind: ProfileDevice = .mac) -> (SettingsSync, UserDefaults) {
        let defaults = UserDefaults(suiteName: "sync-\(UUID().uuidString)")!
        defaults.set(on, forKey: SettingsSync.enabledKey)
        return (SettingsSync(cloud: cloud, defaults: defaults, platform: platform, device: kind), defaults)
    }

    @Test func deviceLabelsFollowOnlyTheSignedInAccount() throws {
        let (first, local) = device()
        let (second, remote) = device(platform: "ios")
        first.begin(account: alice)
        second.begin(account: alice)
        let key = DeviceLabel.key(alice.userId)
        let label = DeviceLabel(name: "Kitchen", kind: .tablet)
        local.set(try JSONEncoder().encode(["TABLET": label]), forKey: key)
        first.push()
        second.pull()
        let synced = try JSONDecoder().decode([String: DeviceLabel].self, from: #require(remote.data(forKey: key)))
        #expect(synced["TABLET"] == label)
        let (other, store) = device()
        let bob = KnownAccount(userId: "@bob:example.org", homeserver: "https://matrix.example.org")
        other.begin(account: bob)
        other.pull()
        #expect(store.data(forKey: key) == nil)
        #expect(store.data(forKey: DeviceLabel.key(bob.userId)) == nil)
        #expect(DeviceLabel.Kind.inferred("Element (iOS)") == .ios)
        #expect(DeviceLabel.Kind.inferred("iPadOS") == .tablet)
        #expect(DeviceLabel.Kind.inferred("Studios") == .unknown)
        #expect(DeviceLabel.Kind.inferred("KakaoBridge") == .bridge)
        #expect(DeviceLabel.Kind.inferred(nil) == .unknown)
    }

    @Test func conversationPictureRequiresTheSamePeer() {
        let room = RelayInterface.RoomSummary(id: "!r:example.org", name: "Chat")
        room.directUserId = "@a:example.org"
        room.memberPicture = ("@a:example.org", "mxc://example.org/a")
        #expect(room.conversationPicture == "mxc://example.org/a")
        room.directUserId = "@b:example.org"
        #expect(room.conversationPicture == nil)
        room.avatarURL = "mxc://example.org/room"
        #expect(room.conversationPicture == room.avatarURL)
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

    @Test func animatedWebPDecodesBothFrames() throws {
        let data = try #require(Data(base64Encoded: "UklGRoQAAABXRUJQVlA4WAoAAAACAAAAAQAAAQAAQU5JTQYAAAD/////AABBTk1GKAAAAAAAAAAAAAEAAAEAAHgAAABWUDhMEAAAAC8BQAAAB1Cy/kf/AxHR/wBBTk1GKAAAAAAAAAAAAAEAAAEAAPAAAABWUDhMEAAAAC8BQAAAB1Dk/kf/AxHR/wA="))
        #expect(ImageDecoding.isAnimated(data))
        #expect(ImageDecoding.canAnimate(data))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 2)
        let frames = try (0..<2).map { index in
            try #require(CGImageSourceCreateImageAtIndex(source, index, nil)?.dataProvider?.data) as Data
        }
        #expect(frames[0] != frames[1])
        #expect(AnimatedImageFormat.identify(mimeType: nil, filename: "", data: (Data([1]) + data).dropFirst()) == .webP)
    }

    @Test func legacyHeaderStrengthAndColor() {
        for mode in ConversationBackdrop.allCases {
            #expect(ConversationBackdrop.effective(mode, strength: 0) == .transparent)
            #expect(ConversationBackdrop.effective(mode, strength: 1) == (mode == .transparent ? .automatic : mode))
        }
    }

    @Test func animatedMediaFormatRecognizesWebPByMIMEExtensionAndSignature() {
        #expect(AnimatedImageFormat.identify(mimeType: "image/webp", filename: "upload.bin") == .webP)
        #expect(AnimatedImageFormat.identify(mimeType: "IMAGE/WEBP; charset=binary", filename: "upload.bin") == .webP)
        #expect(AnimatedImageFormat.identify(mimeType: nil, filename: "animation.WEBP") == .webP)
        #expect(AnimatedImageFormat.identify(mimeType: nil, filename: "unknown", data: Data("RIFF0000WEBP".utf8)) == .webP)
        #expect(AnimatedImageFormat.identify(mimeType: "image/gif", filename: "animation.bin") == .gif)
        #expect(AnimatedImageFormat.identify(mimeType: "image/png", filename: "still.png") == nil)
        #expect(AnimatedImageFormat.identify(mimeType: nil, filename: "short.webp", data: Data("bad".utf8)) == .webP)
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

    @Test func menuOrderKeepsEveryCommandAndHonorsPermissions() {
        for first in CreationAction.allCases {
            #expect(first.ordered.first == first)
            #expect(first.ordered.count == CreationAction.allCases.count)
            #expect(Set(first.ordered) == Set(CreationAction.allCases))
        }
        let menu: [TimelineMessageContextMenuEntry] = [.reply, .selectText, .copyMessage, .separatorBeforeReport, .report]
        #expect(MessageMenuPriority.forward.ordered(menu) == menu)
        #expect(MessageMenuPriority.copy.ordered(menu) == [.copyMessage, .reply, .selectText, .separatorBeforeReport, .report])
        #expect(MessageMenuPriority.select.ordered([]).isEmpty)
        let (_, store) = device()
        #expect(MenuAppearance.reactions(in: store) == MenuAppearance.maximumReactions)
        store.set(-1, forKey: MenuAppearance.reactionCount)
        #expect(MenuAppearance.reactions(in: store) == 0)
        store.set(99, forKey: MenuAppearance.reactionCount)
        #expect(MenuAppearance.reactions(in: store) == MenuAppearance.maximumReactions)
    }

    @Test func menuAndListPreferencesTravelLiveAndAsProfiles() throws {
        let (one, first) = device(platform: "ios")
        let (two, second) = device(platform: "ios")
        let choices = [
            CreationAction.key: CreationAction.join.rawValue,
            MessageMenuPriority.key: MessageMenuPriority.copy.rawValue,
            SettingsIconStyle.key: SettingsIconStyle.hidden.rawValue,
            ListTextSize.key: ListTextSize.large.rawValue,
            ListNameWeight.key: ListNameWeight.unread.rawValue,
            ListUnreadStyle.key: ListUnreadStyle.count.rawValue,
            ListTimeStyle.key: ListTimeStyle.numeric.rawValue,
            ConversationBackdrop.key: ConversationBackdrop.white.rawValue,
            "behavior.animateWebP": GIFAnimationMode.never.rawValue,
            "roomSortOrder": "name", "roomSortDirection": "ascending"
        ]
        for (key, value) in choices { first.set(value, forKey: key) }
        first.set(false, forKey: MenuAppearance.symbols)
        first.set(false, forKey: MenuAppearance.inlineFilters)
        first.set(3.0, forKey: MenuAppearance.reactionCount)
        first.set(0.65, forKey: LayoutValue.headerFade.key)
        first.set(0.35, forKey: LayoutValue.roomCorners.key)
        first.set(0.0, forKey: LayoutValue.fieldRadius.key)
        first.set(0.0, forKey: LayoutValue.radius.key)
        first.set(1.25, forKey: LayoutValue.corners.key)
        first.set(false, forKey: LayoutFlag.profileGlass.key)
        first.set(false, forKey: LayoutFlag.spaceBadges.key)
        let profile = AppearanceProfile.capture("Custom", icon: .mint, defaults: first, platform: .mobile)
        let id = UUID().uuidString
        first.set(try JSONEncoder().encode([id: profile]), forKey: AppearanceProfile.key)
        one.begin(account: alice)
        two.begin(account: alice)
        let data = try #require(second.data(forKey: AppearanceProfile.key))
        let received = try #require(AppearanceProfile.library(data)?[id])
        let (_, restored) = device()
        received.apply(to: restored, platform: .mobile)
        for store in [second, restored] {
            for (key, value) in choices { #expect(store.string(forKey: key) == value) }
            #expect(store.object(forKey: MenuAppearance.symbols) as? Bool == false)
            #expect(store.object(forKey: MenuAppearance.inlineFilters) as? Bool == false)
            #expect(MenuAppearance.reactions(in: store) == 3)
            #expect(LayoutValue.headerFade.read(store) == 0.65)
            #expect(LayoutValue.roomCorners.read(store) == 0.35)
            #expect(LayoutValue.radius.read(store) == 0)
            #expect(LayoutValue.fieldRadius.read(store) == 0)
            #expect(LayoutValue.corners.read(store) == 1.25)
            #expect(!LayoutFlag.profileGlass.read(store))
            #expect(!LayoutFlag.spaceBadges.read(store))
        }
        let mac = AppearanceProfile.capture("Mac", icon: .mint, defaults: restored, platform: .mac)
        #expect(mac.values[MenuAppearance.reactionCount] == nil)
        #expect(mac.values[LayoutValue.headerFade.key] == nil)
        #expect(mac.values[LayoutFlag.profileGlass.key] == nil)
        #expect(mac.values[LayoutFlag.spaceBadges.key] == nil)
        #expect(Set(SettingsSync.general).count == SettingsSync.general.count)
    }

    @Test func deletionWinsOverOfflineCommonEditAndOtherProfilesStillSync() throws {
        let (one, a) = device()
        let (two, b) = device()
        let id = UUID().uuidString, other = UUID().uuidString, key = AppearanceProfile.key
        let original = AppearanceProfile.capture("Work", icon: .ink, defaults: a)
        a.set(try JSONEncoder().encode([id: original]), forKey: key)
        one.begin(account: alice)
        two.begin(account: alice)
        a.set(Data("{}".utf8), forKey: key)
        one.push()
        b.set(AppearanceColor.green.rawValue, forKey: AppearanceColor.accentKey)
        let edited = AppearanceProfile.capture("Work", icon: .mint, defaults: b)
        b.set(try JSONEncoder().encode([id: edited, other: original]), forKey: key)
        two.push()
        one.pull()
        for store in [a, b] {
            let data = try #require(store.data(forKey: key))
            #expect(AppearanceProfile.library(data) == [other: original])
        }
    }

    @Test func missingProfileExpiresAfterRestartWithoutBlockingNewProfiles() throws {
        var now = 1000.0
        let (_, store) = device()
        let key = AppearanceProfile.key, id = UUID().uuidString, other = UUID().uuidString
        let metadata = "settingsSync.times.v2"
        let stamp = SettingsMerge.Stamp(time: 900, deleted: false, hash: "missing")
        cloud.values[metadata] = try JSONEncoder().encode([key: [id: stamp]])
        let sync = SettingsSync(cloud: cloud, defaults: store, currentTime: { now })
        sync.begin(account: alice)
        let profile = AppearanceProfile.capture("Work", icon: .mint, defaults: store)
        store.set(try JSONEncoder().encode([other: profile]), forKey: key)
        sync.push()
        #expect(cloud.values[key] == nil)
        now += 86401
        let restarted = SettingsSync(cloud: cloud, defaults: store, currentTime: { now })
        restarted.begin(account: alice)
        let data = try #require(cloud.values[key] as? Data)
        #expect(AppearanceProfile.library(data) == [other: profile])
        let clocks = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: #require(cloud.values[metadata] as? Data))
        #expect(clocks[key]?[id]?.deleted == true)
    }

    @Test func sliderChangeKeepsProfileSnapshot() throws {
        let (sync, store) = device()
        let profile = AppearanceProfile.capture("Work", icon: .mint, defaults: store)
        store.set(try JSONEncoder().encode([UUID().uuidString: profile]), forKey: AppearanceProfile.key)
        sync.begin(account: alice)
        cloud.profileReads = 0
        sync.push()
        let idleReads = cloud.profileReads
        let (other, remote) = device()
        other.begin(account: alice)
        remote.set(1.2, forKey: MessageTextScale.userDefaultsKey)
        other.push()
        cloud.profileReads = 0
        sync.pull()
        #expect(store.double(forKey: MessageTextScale.userDefaultsKey) == 1.2)
        #expect(cloud.profileReads == idleReads)
    }

    @Test func listChangesDoNotRemeasureTimeline() {
        #expect(!AppearanceLayout.timelineChanged(from: [:], to: [.rowSpacing: 10, .previewLines: 2],
                                                   flags: [:], nextFlags: [.listSeparators: false]))
        #expect(AppearanceLayout.timelineChanged(from: [:], to: [.messageGap: 10],
                                                  flags: [:], nextFlags: [:]))
    }

    @Test func profileRefreshesTextOnlyWhenTypographyChanges() {
        let (_, store) = device()
        let profile = AppearanceProfile.capture("Work", icon: .mint, defaults: store)
        store.set(CreationAction.join.rawValue, forKey: CreationAction.key)
        #expect(!profile.apply(to: store))
        store.set(1.1, forKey: MessageTextScale.userDefaultsKey)
        #expect(profile.apply(to: store))
        #expect(!profile.apply(to: store))
    }

    @Test func waitingDoesNotRedateAnOfflineRename() throws {
        var now = 1000.0
        let (_, store) = device()
        let sync = SettingsSync(cloud: cloud, defaults: store, currentTime: { now })
        let key = AppearanceProfile.key, id = UUID().uuidString, missing = UUID().uuidString
        let metadata = "settingsSync.times.v2"
        var profile = AppearanceProfile.capture("Original", icon: .mint, defaults: store)
        store.set(try JSONEncoder().encode([id: profile]), forKey: key)
        sync.begin(account: alice)
        var clocks = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: #require(cloud.values[metadata] as? Data))
        clocks[key]?[missing] = .init(time: 1050, deleted: false)
        cloud.values[metadata] = try JSONEncoder().encode(clocks)
        now = 1100
        profile.name = "Offline"
        store.set(try JSONEncoder().encode([id: profile]), forKey: key)
        sync.push()
        now = 1300
        profile.name = "Newer"
        cloud.values[key] = try JSONEncoder().encode([id: profile])
        clocks[key]?[missing] = nil
        clocks[key]?[id + "/name"] = .init(time: 1200, deleted: false)
        cloud.values[metadata] = try JSONEncoder().encode(clocks)
        sync.pull()
        let data = try #require(store.data(forKey: key))
        #expect(AppearanceProfile.library(data)?[id]?.name == "Newer")
    }

    @Test func unchangedDeletionExpiresWithoutRestart() throws {
        var now = 1000.0
        let (_, store) = device()
        let sync = SettingsSync(cloud: cloud, defaults: store, currentTime: { now })
        let key = "showArchivedRooms", metadata = "settingsSync.times.v2"
        store.set(true, forKey: key)
        sync.begin(account: alice)
        store.removeObject(forKey: key)
        sync.push()
        func stamp() throws -> SettingsMerge.Stamp? {
            let data = try #require(cloud.values[metadata] as? Data)
            return try JSONDecoder().decode([String: SettingsMerge.Times].self, from: data)[key]?["value"]
        }
        #expect(try stamp()?.deleted == true)
        now += 90 * 86400 + 1
        sync.push()
        #expect(try stamp() == nil)
    }

    @Test func convertedGlassSettingsPublishOnNextPush() {
        let (sync, store) = device()
        cloud.values["appearance.mode"] = "glass"
        sync.begin(account: alice)
        sync.push()
        #expect(cloud.values["appearance.mode"] as? String == AppAppearance.dark.rawValue)
        #expect(cloud.values[InterfaceStyle.key] as? String == InterfaceStyle.glass.rawValue)
    }

    @Test func profileNameClockWaitSurvivesRestart() throws {
        var now = 1000.0
        let (_, store) = device()
        let sync = SettingsSync(cloud: cloud, defaults: store, currentTime: { now })
        sync.begin(account: alice)
        let id = UUID().uuidString, key = AppearanceProfile.key
        let profile = AppearanceProfile.capture("Original", icon: .mint, defaults: store)
        store.set(try JSONEncoder().encode([id: profile]), forKey: key)
        sync.push()
        let metadataKey = "settingsSync.times.v2"
        let data = try #require(cloud.values[metadataKey] as? Data)
        var metadata = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: data)
        let nameKey = id + "/name"
        metadata[key]?[nameKey] = .init(time: 1100, deleted: false, hash: SettingsMerge.valueHash("Missing" as NSString))
        cloud.values[metadataKey] = try JSONEncoder().encode(metadata)
        sync.pull()
        let kept = try #require(store.dictionary(forKey: "settingsSync.agreed"))
        let clocks = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: #require(kept["times"] as? Data))
        #expect(clocks[key]?[nameKey]?.awaitedSince == 1000)
        now += 86401
        let restarted = SettingsSync(cloud: cloud, defaults: store, currentTime: { now })
        restarted.begin(account: alice)
        let recovered = try #require(cloud.values[metadataKey] as? Data)
        let times = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: recovered)
        #expect(times[key]?[nameKey]?.time == 1100.001)
    }

    @Test func profileRenameAndBannerEditsMergeOffline() throws {
        let (one, first) = device()
        let (two, second) = device()
        let key = AppearanceProfile.key
        let id = UUID().uuidString
        let original = AppearanceProfile.capture("Work", icon: .ink, defaults: first)
        first.set(try JSONEncoder().encode([id: original]), forKey: key)
        one.begin(account: alice)
        two.begin(account: alice)
        var renamed = original
        renamed.name = "Home"
        first.set(try JSONEncoder().encode([id: renamed]), forKey: key)
        second.set(false, forKey: BannerPlacement.pictureKey)
        second.set(InAppBannerSize.expanded.rawValue, forKey: InAppBannerSize.key)
        second.set(InAppBannerDuration.long.rawValue, forKey: InAppBannerDuration.key)
        second.set(BannerPlacement.trailing.rawValue, forKey: BannerPlacement.key)
        second.set(AppearanceColor.green.rawValue, forKey: AppearanceColor.accentKey)
        let edited = AppearanceProfile.capture("Work", icon: .ink, defaults: second, updating: original)
        second.set(try JSONEncoder().encode([id: edited]), forKey: key)
        one.push()
        two.push()
        one.pull()
        for defaults in [first, second] {
            let data = try #require(defaults.data(forKey: key))
            let merged = try #require(AppearanceProfile.library(data)?[id])
            #expect(merged.name == "Home")
            #expect(merged.values == edited.values)
            let (_, target) = device()
            target.set(NotificationPreview.nothing.rawValue, forKey: NotificationPreview.key)
            target.set(InAppNotificationStyle.off.rawValue, forKey: InAppNotificationStyle.key)
            merged.apply(to: target)
            #expect(target.string(forKey: NotificationPreview.key) == NotificationPreview.nothing.rawValue)
            #expect(target.string(forKey: InAppNotificationStyle.key) == InAppNotificationStyle.off.rawValue)
            #expect(target.string(forKey: BannerPlacement.key) == BannerPlacement.trailing.rawValue)
            #expect(target.object(forKey: BannerPlacement.pictureKey) as? Bool == false)
            #expect(target.string(forKey: InAppBannerDuration.key) == InAppBannerDuration.long.rawValue)
            #expect(target.string(forKey: InAppBannerSize.key) == InAppBannerSize.expanded.rawValue)
        }
    }

    @Test func deviceProfilePriorityAndRestore() throws {
        let (_, store) = device(on: false)
        let a = UUID().uuidString, b = UUID().uuidString
        let key = LayoutValue.headerFade.key
        let first = AppearanceProfile(name: "Phone", values: [key: "0.6"], icon: "")
        let other = AppearanceProfile(name: "Here", values: [key: "0.2"], icon: "")
        store.set(try JSONEncoder().encode([a: first, b: other]), forKey: AppearanceProfile.key)
        store.set(a, forKey: ProfileDevice.phone.key)
        ProfileDevice.phone.activate(in: store)
        #expect(LayoutValue.headerFade.read(store) == 0.6)
        store.set(b, forKey: ProfileDevice.overrideKey(in: store))
        ProfileDevice.phone.activate(in: store)
        #expect(LayoutValue.headerFade.read(store) == 0.2)
        store.set(try JSONEncoder().encode([a: first]), forKey: AppearanceProfile.key)
        ProfileDevice.phone.activate(in: store)
        #expect(LayoutValue.headerFade.read(store) == 0.6)
        store.set(ProfileDevice.manual, forKey: ProfileDevice.overrideKey(in: store))
        ProfileDevice.phone.activate(in: store)
        #expect(store.object(forKey: key) == nil)
        #expect(store.object(forKey: ProfileDevice.baselineKey) == nil)
    }

    @Test func automaticProfileDoesNotLeakToOtherDevices() throws {
        let (phone, first) = device(platform: "ios", kind: .phone)
        let (pad, second) = device(platform: "ios", kind: .pad)
        let (other, third) = device(platform: "ios", kind: .phone)
        let id = UUID().uuidString
        let key = LayoutValue.headerFade.key
        let profile = AppearanceProfile(name: "Phone", values: [key: "0.8"], icon: "")
        first.set(try JSONEncoder().encode([id: profile]), forKey: AppearanceProfile.key)
        first.set(id, forKey: ProfileDevice.phone.key)
        first.set(id, forKey: ProfileDevice.overrideKey(in: first))
        phone.begin(account: alice)
        pad.begin(account: alice)
        other.begin(account: alice)
        #expect(LayoutValue.headerFade.read(first) == 0.8)
        #expect(LayoutValue.headerFade.read(third) == 0.8)
        #expect(second.object(forKey: key) == nil)
        #expect(third.object(forKey: ProfileDevice.overrideKey(in: third)) == nil)
        second.set(0.3, forKey: key)
        pad.push()
        phone.pull()
        other.pull()
        #expect(LayoutValue.headerFade.read(first) == 0.8)
        #expect(LayoutValue.headerFade.read(third) == 0.8)
        #expect(cloud.value("ios." + key) as? Double == 0.3)
        #expect(cloud.value(ProfileDevice.baselineKey) == nil)
        #expect(cloud.value(ProfileDevice.overrideKey(in: first)) == nil)
        #expect(ProfileDevice.installationID(in: first) != ProfileDevice.installationID(in: third))
    }

    @Test func allNavigationChoicesRoundTripOnMobileOnly() throws {
        let (phone, store) = device(platform: "ios", kind: .phone)
        let (pad, target) = device(platform: "ios", kind: .pad)
        let (_, restored) = device(on: false)
        for value in LayoutValue.navigation { store.set(value.range.upperBound, forKey: value.key) }
        for flag in LayoutFlag.navigation { store.set(false, forKey: flag.key) }
        let profile = AppearanceProfile.capture("Navigation", icon: .mint, defaults: store, platform: .mobile)
        let id = UUID().uuidString
        store.set(try JSONEncoder().encode([id: profile]), forKey: AppearanceProfile.key)
        phone.begin(account: alice)
        pad.begin(account: alice)
        let data = try #require(target.data(forKey: AppearanceProfile.key))
        let received = try #require(AppearanceProfile.library(data)?[id])
        received.apply(to: restored, platform: .mobile)
        for result in [target, restored] {
            for value in LayoutValue.navigation { #expect(value.read(result) == value.range.upperBound) }
            for flag in LayoutFlag.navigation { #expect(!flag.read(result)) }
        }
    }

    @Test func foreignProfileChangeDoesNotResetLocalAdjustments() throws {
        let (_, store) = device(on: false)
        let id = UUID().uuidString
        let key = LayoutValue.headerFade.key
        store.set(id, forKey: ProfileDevice.phone.key)
        for style in ["standard", "glass"] {
            let profile = AppearanceProfile(name: "Work", values: [key: "0.4", InterfaceStyle.key: style], icon: "")
            store.set(try JSONEncoder().encode([id: profile]), forKey: AppearanceProfile.key)
            ProfileDevice.phone.activate(in: store)
            if style == "standard" { store.set(0.8, forKey: key) }
        }
        #expect(LayoutValue.headerFade.read(store) == 0.8)
    }

    @Test func navigationUsesLegacyProfilePartition() {
        let (_, phone) = device(platform: "ios")
        let (_, mac) = device()
        phone.set(0.4, forKey: LayoutValue.headerFade.key)
        phone.set(false, forKey: LayoutFlag.profileGlass.key)
        let original = AppearanceProfile.capture("Phone", icon: .ink, defaults: phone, platform: .mobile)
        let updated = AppearanceProfile.capture("Updated", icon: .ink, defaults: mac, platform: .mac, updating: original)
        updated.apply(to: mac, platform: .mac)
        for key in LayoutValue.navigation.map(\.key) + LayoutFlag.navigation.map(\.key) {
            #expect(AppearanceProfile.Platform.owner(of: key) == nil)
            #expect(original.values[key] != nil)
            #expect(updated.values[key] == original.values[key])
            #expect(mac.object(forKey: key) == nil)
        }
    }

    @Test func profilesRespectPlatformSpecificSettings() {
        let (_, phone) = device()
        let (_, mac) = device()
        mac.set(InterfaceStyle.glass.rawValue, forKey: InterfaceStyle.key)
        mac.set(0.6, forKey: InterfaceStyle.tintKey)
        phone.set(false, forKey: LayoutFlag.headerPicture.key)
        phone.set(60, forKey: LayoutValue.headerPicture.key)
        let mobile = AppearanceProfile.capture("Phone", icon: .ink, defaults: phone, platform: .mobile)
        let desktop = AppearanceProfile.capture("Mac", icon: .ink, defaults: mac, platform: .mac)
        #expect(mobile.values[InterfaceStyle.key] == nil)
        #expect(mobile.values[InterfaceStyle.tintKey] == nil)
        #expect(desktop.values[LayoutFlag.headerPicture.key] == nil)
        #expect(desktop.values[LayoutValue.headerPicture.key] == nil)
        mobile.apply(to: mac, platform: .mac)
        desktop.apply(to: phone, platform: .mobile)
        #expect(mac.string(forKey: InterfaceStyle.key) == InterfaceStyle.glass.rawValue)
        #expect(mac.double(forKey: InterfaceStyle.tintKey) == 0.6)
        #expect(!LayoutFlag.headerPicture.read(phone))
        #expect(LayoutValue.headerPicture.read(phone) == 60)
        let current = AppearanceProfile.capture("", icon: .ink, defaults: mac, platform: .mac)
        #expect(mobile.matches(current))
        let updated = AppearanceProfile.capture("Mac", icon: .ink, defaults: phone, platform: .mobile, updating: desktop)
        #expect(updated.values[InterfaceStyle.key] == InterfaceStyle.glass.rawValue)
        #expect(updated.values[LayoutFlag.headerPicture.key] == "false")
        updated.apply(to: phone, platform: .mobile)
        #expect(phone.object(forKey: InterfaceStyle.key) == nil)
    }

    @Test func offlineUpdatesToSameProfileKeepBothPlatforms() throws {
        let (one, mac) = device()
        let (two, phone) = device()
        let id = UUID().uuidString
        let key = AppearanceProfile.key
        let original = AppearanceProfile.capture("Work", icon: .ink, defaults: mac, platform: .mac)
        mac.set(try JSONEncoder().encode([id: original]), forKey: key)
        one.begin(account: alice)
        two.begin(account: alice)
        mac.set(InterfaceStyle.glass.rawValue, forKey: InterfaceStyle.key)
        phone.set(false, forKey: LayoutFlag.headerPicture.key)
        let desktop = AppearanceProfile.capture("Work", icon: .ink, defaults: mac, platform: .mac, updating: original)
        let mobile = AppearanceProfile.capture("Work", icon: .ink, defaults: phone, platform: .mobile, updating: original)
        mac.set(try JSONEncoder().encode([id: desktop]), forKey: key)
        phone.set(try JSONEncoder().encode([id: mobile]), forKey: key)
        one.push()
        two.push()
        one.pull()
        for defaults in [mac, phone] {
            let data = try #require(defaults.data(forKey: key))
            let profile = try #require(AppearanceProfile.library(data)?[id])
            #expect(profile.values[InterfaceStyle.key] == InterfaceStyle.glass.rawValue)
            #expect(profile.values[LayoutFlag.headerPicture.key] == "false")
        }
        let writes = cloud.writes
        two.push()
        one.push()
        #expect(cloud.writes == writes)
    }

    @Test func deletedProfileDoesNotLeavePlatformSettingsInCloud() throws {
        let (one, mac) = device()
        let (two, phone) = device()
        let id = UUID().uuidString
        let key = AppearanceProfile.key
        let original = AppearanceProfile.capture("Work", icon: .ink, defaults: mac, platform: .mac)
        mac.set(try JSONEncoder().encode([id: original]), forKey: key)
        one.begin(account: alice)
        two.begin(account: alice)
        let mobile = AppearanceProfile.capture("Work", icon: .ink, defaults: phone, platform: .mobile, updating: original)
        mac.set(Data("{}".utf8), forKey: key)
        phone.set(try JSONEncoder().encode([id: mobile]), forKey: key)
        one.push()
        two.push()
        one.pull()
        let data = try #require(phone.data(forKey: key))
        #expect(AppearanceProfile.library(data)?.isEmpty == true)
        let metadata = try #require(cloud.values["settingsSync.times.v2"] as? Data)
        let clocks = try JSONDecoder().decode([String: SettingsMerge.Times].self, from: metadata)
        #expect(clocks[key]?[id + "/mobile"]?.deleted != false)
    }

    @Test func wholeProfileClockMigratesWithoutWaitingForAnotherCloudWrite() throws {
        let (sync, store) = device()
        let id = UUID().uuidString
        let profile = AppearanceProfile.capture("Legacy", icon: .mint, defaults: store, platform: .mac)
        let data = try JSONEncoder().encode([id: profile])
        let records = try #require(JSONSerialization.jsonObject(with: data) as? [String: NSObject])
        let full = try #require(records[id])
        let stamp = SettingsMerge.Stamp(time: 1000, deleted: false, hash: SettingsMerge.valueHash(full))
        cloud.values[AppearanceProfile.key] = data
        cloud.values["settingsSync.times.v2"] = try JSONEncoder().encode([AppearanceProfile.key: [id: stamp]])
        sync.begin(account: alice)
        let received = try #require(store.data(forKey: AppearanceProfile.key))
        #expect(AppearanceProfile.library(received)?[id] == profile)
    }

    @Test func legacyGlassEditArrivingBeforeItsClockIsNotOverwritten() throws {
        let (sync, store) = device()
        let id = UUID().uuidString
        let key = AppearanceProfile.key
        let metadata = "settingsSync.times.v2"
        func clock(_ data: Data, at time: Double) throws -> Data {
            let records = try #require(JSONSerialization.jsonObject(with: data) as? [String: NSObject])
            let full = try #require(records[id])
            let stamp = SettingsMerge.Stamp(time: time, deleted: false, hash: SettingsMerge.valueHash(full))
            return try JSONEncoder().encode([key: [id: stamp]])
        }
        let old = AppearanceProfile.capture("Work", icon: .mint, defaults: store, platform: .mac)
        let oldData = try JSONEncoder().encode([id: old])
        let oldClock = try clock(oldData, at: 1000)
        cloud.values[key] = oldData
        cloud.values[metadata] = oldClock
        sync.begin(account: alice)
        let (_, other) = device()
        other.set(InterfaceStyle.glass.rawValue, forKey: InterfaceStyle.key)
        let new = AppearanceProfile.capture("Work", icon: .mint, defaults: other, platform: .mac)
        let newData = try JSONEncoder().encode([id: new])
        cloud.values[key] = newData
        cloud.values[metadata] = oldClock
        sync.pull()
        #expect(cloud.values[key] as? Data == newData)
        cloud.values[metadata] = try clock(newData, at: 1001)
        sync.pull()
        let received = try #require(store.data(forKey: key))
        #expect(AppearanceProfile.library(received)?[id] == new)
    }

    @Test func conflictingProfileNamesKeepExistingSuffixes() {
        let (_, store) = device()
        let work = AppearanceProfile.capture("Work", icon: .paper, defaults: store)
        var second = work
        second.name = "work"
        var numbered = work
        numbered.name = "Work (2)"
        let names = AppearanceProfile.displayNames(["b": second, "a": work, "c": numbered])
        #expect(names == ["a": "Work", "b": "work (3)", "c": "Work (2)"])
    }

    @Test func backgroundPreviewFollowsSentBubbleColor() throws {
        #expect(MessageBubbleStyle.grey.previewOutgoingColor(.green) == AppearanceColor.green.color)
        #expect(MessageBubbleStyle.glass.previewOutgoingColor(.automatic) == Color.accentColor)
        #expect(MessageBubbleStyle.none.previewOutgoingColor(.green) == nil)
        let first = try #require(MessageBubbleStyle.colored.previewOutgoingColor(.green))
        let second = try #require(MessageBubbleStyle.colored.previewOutgoingColor(.blue))
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            #expect(first.resolve(in: environment) == second.resolve(in: environment))
        }
    }

    @Test func appearanceProfilesMergeByIDAndRespectDeletion() throws {
        let (one, first) = device()
        let (two, second) = device()
        let key = AppearanceProfile.key
        let a = UUID().uuidString, b = UUID().uuidString
        let day = AppearanceProfile.capture("Day", icon: .paper, defaults: first)
        second.set("dark", forKey: "appearance.mode")
        let night = AppearanceProfile.capture("Night", icon: .ink, defaults: second)
        one.begin(account: alice)
        two.begin(account: alice)
        first.set(try JSONEncoder().encode([a: day]), forKey: key)
        second.set(try JSONEncoder().encode([b: night]), forKey: key)
        one.push()
        two.push()
        one.pull()
        let merged = try #require(first.data(forKey: key))
        #expect(AppearanceProfile.library(merged) == [a: day, b: night])
        first.set(try JSONEncoder().encode([b: night]), forKey: key)
        one.push()
        two.pull()
        let remaining = try #require(second.data(forKey: key))
        #expect(AppearanceProfile.library(remaining) == [b: night])
        #expect(Set(SettingsSync.general).count == SettingsSync.general.count)
    }

    @Test func activeAppearanceSyncsWithoutChangingTheDeviceIcon() {
        let (one, first) = device()
        let (two, second) = device()
        first.set("Violet", forKey: AppearanceColor.accentKey)
        first.set("Rounded", forKey: MessageFontStyle.key)
        first.set(1.2, forKey: MessageTextScale.userDefaultsKey)
        first.set(false, forKey: LayoutFlag.listAuthor.key)
        first.set(12.0, forKey: LayoutValue.fieldRadius.key)
        first.set(AppIconChoice.ink.rawValue, forKey: AppIconChoice.key)
        one.begin(account: alice)
        two.begin(account: alice)
        #expect(second.string(forKey: AppearanceColor.accentKey) == "Violet")
        #expect(second.string(forKey: MessageFontStyle.key) == "Rounded")
        #expect(second.double(forKey: MessageTextScale.userDefaultsKey) == 1.2)
        #expect(!LayoutFlag.listAuthor.read(second))
        #expect(LayoutValue.fieldRadius.read(second) == 12)
        #expect(second.object(forKey: AppIconChoice.key) == nil)
    }

    @Test func appearanceRestoresDefaultsAndIgnoresUnknownOrInvalidValues() throws {
        let (_, store) = device()
        store.set(21.0, forKey: LayoutValue.radius.key)
        store.set(false, forKey: LayoutFlag.listTime.key)
        store.set("Serif", forKey: MessageFontStyle.key)
        store.set(1.3, forKey: MessageTextScale.userDefaultsKey)
        let profile = AppearanceProfile.capture("Work", icon: .mint, defaults: store)
        store.set("dark", forKey: "appearance.mode")
        store.removeObject(forKey: LayoutFlag.listTime.key)
        store.removeObject(forKey: MessageFontStyle.key)
        store.removeObject(forKey: MessageTextScale.userDefaultsKey)
        profile.apply(to: store)
        #expect(store.string(forKey: "appearance.mode") == "system")
        #expect(!LayoutFlag.listTime.read(store))
        #expect(store.string(forKey: MessageFontStyle.key) == "Serif")
        #expect(store.double(forKey: MessageTextScale.userDefaultsKey) == 1.3)
        let invalid = AppearanceProfile(name: "Invalid", values: [
            SettingsSync.enabledKey: "false", LayoutValue.radius.key: "999", "appearance.mode": "bad"
        ], icon: "")
        invalid.apply(to: store)
        #expect(store.bool(forKey: SettingsSync.enabledKey))
        #expect(store.double(forKey: LayoutValue.radius.key) == 21)
        #expect(store.string(forKey: "appearance.mode") == "system")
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

    @Test func typedRoomSettingsKeepWhatOthersChanged() {
        var old = RoomSettings()
        old.name = "Room"
        old.topic = "Old"
        var typed = old
        typed.name = "Renamed"
        var now = old
        now.topic = "New"
        now.aliases = ["#room:example.org"]
        let result = typed.rebased(from: old, onto: now)
        #expect(result.name == "Renamed")
        #expect(result.topic == "New")
        #expect(result.aliases == now.aliases)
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
        let other = KnownAccount(userId: "@other:example.org", homeserver: "https://matrix.example.org")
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

extension SettingsSyncTests {
    @Test func pinnedPeopleStayWithTheirOwner() throws {
        let (phone, local) = device(platform: "ios")
        let (mac, other) = device()
        phone.begin(account: alice)
        mac.begin(account: alice)
        let key = PinnedPerson.key(alice.userId)
        let bob = PinnedPerson(id: "@bob:example.org", name: "Bob")
        let encoded = try JSONEncoder().encode([bob])
        local.set(encoded, forKey: key)
        phone.push()
        mac.pull()
        #expect(other.data(forKey: key) == encoded)
        let (another, unrelated) = device()
        another.begin(account: KnownAccount(userId: bob.id, homeserver: "https://matrix.example.org"))
        another.pull()
        #expect(unrelated.data(forKey: PinnedPerson.key(bob.id)) == nil)
        #expect(unrelated.data(forKey: key) == nil)
        let repeated = try JSONEncoder().encode([bob, bob, .init(id: alice.userId, name: "Self")])
        #expect(PinnedPerson.read(repeated, owner: alice.userId) == [bob])
        #expect(PinnedPerson.read(Data(), owner: alice.userId).isEmpty)
        local.set(try JSONEncoder().encode([PinnedPerson]()), forKey: key)
        phone.push()
        mac.pull()
        #expect(PinnedPerson.read(try #require(other.data(forKey: key)), owner: alice.userId).isEmpty)
    }

    @Test func moreReactionsAreUniqueAndIncludeTheQuickOnes() {
        let store = RecentEmojiStore.shared
        #expect(store.expandedEmoji.count >= 32)
        #expect(Set(store.expandedEmoji).count == store.expandedEmoji.count)
        #expect(store.expandedEmoji.starts(with: store.recentEmoji))
    }
}

@MainActor
private final class ThumbnailProbe: PreviewMatrixService {
    var requests: [String] = []
    override func mediaContent(mxcURL: String, mediaSourceJSON: String?) async -> Data? {
        requests.append(mxcURL + "|" + (mediaSourceJSON ?? ""))
        return DemoArt.data(for: "mxc://demo/poster")
    }
    override func mediaThumbnail(mxcURL: String, mediaSourceJSON: String?, width: UInt64, height: UInt64) async -> Data? {
        requests.append("server")
        return nil
    }
}

extension SettingsSyncTests {
    @MainActor @Test func independentThumbnailAndBoundedFallback() async {
        let service = ThumbnailProbe()
        var info = TimelineMessage.MediaInfo(mxcURL: "mxc://example/main", mediaSourceJSON: "main",
                                             filename: "photo.png", size: 230_686_720)
        info.thumbnailURL = "mxc://example/thumb"
        info.thumbnailSourceJSON = "thumb"
        let preview = await info.previewImage(using: service, pixels: 96, allowOriginal: true)
        #expect(preview != nil)
        #expect(service.requests == ["mxc://example/thumb|thumb"])
        info.thumbnailURL = nil
        service.requests = []
        _ = await info.previewImage(using: service, pixels: 96, allowOriginal: true)
        info.size = 512
        _ = await info.previewImage(using: service, pixels: 96, allowOriginal: false)
        #expect(service.requests == ["server", "server"])
        _ = await info.previewImage(using: service, pixels: 96, allowOriginal: true)
        #expect(service.requests.last == "mxc://example/main|main")
    }
}

extension SettingsSyncTests {
    @MainActor @Test func inlineAnimationBudgetFollowsVisibleRows() {
        let slots = InlinePlayback()
        let rows = (0..<6).map { _ in UUID() }
        for id in rows {
            slots.request(id, active: true)
            slots.request(id, active: true)
        }
        #expect(rows.filter { slots.permits($0) } == Array(rows.prefix(4)))
        slots.request(rows[1], active: false)
        slots.request(rows[1], active: false)
        #expect(slots.permits(rows[4]))
        #expect(!slots.permits(rows[5]))
        for id in rows { slots.request(id, active: false) }
        #expect(rows.allSatisfy { !slots.permits($0) })
    }
}
