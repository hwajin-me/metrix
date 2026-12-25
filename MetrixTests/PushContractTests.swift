import Foundation
import Testing
import UserNotifications
#if os(iOS)
@testable import MetrixMobile
#else
@testable import Metrix
#endif
@testable import RelayKit

/// Synthetic responses from the native tuwunel-ext push policy endpoint.
/// PUT replaces the entire policy, including scopes the editor never opened.
struct PushContractTests {
    @Test func providerMapping() {
        for destination in [APNsDestination.production, .development] {
            #expect(APNsRoute.accepts(app: destination.appID, environment: destination.gateway, topic: APNsRoute.topic))
            #expect(!APNsRoute.accepts(app: destination.appID, environment: destination.gateway, topic: "us.myong.plic"))
            #expect(!APNsRoute.accepts(app: "us.myong.plic.ios", environment: destination.gateway, topic: "us.myong.plic"))
        }
        #expect(!APNsRoute.accepts(app: "us.myong.metrix.ios", environment: "sandbox", topic: APNsRoute.topic))
        #expect(!APNsRoute.accepts(app: "custom.app", environment: "sandbox", topic: "us.myong.metrix.dev"))
        #expect(!APNsRoute.accepts(app: "US.MYONG.PLIC.ios", environment: "sandbox", topic: "custom.bundle"))
        #expect(APNsRoute.accepts(app: "custom.app", environment: "sandbox", topic: "custom.bundle"))
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func pushDeadlineLeavesSharedRestoreRunning() async {
        // Release the restore only after the timed waiter returns. This checks
        // ordering without relying on spare CPU time on a busy build host.
        let (stream, gate) = AsyncStream<Bool>.makeStream()
        let shared = Task {
            for await value in stream { return value }
            return false
        }
        defer { gate.finish(); shared.cancel() }
        let success = await BackgroundFetchPolicy.syncBefore(.now + .milliseconds(30)) {
            await shared.value
        }
        #expect(!success)
        #expect(!shared.isCancelled)
        gate.yield(true)
        #expect(await shared.value)
        let fast = await BackgroundFetchPolicy.syncBefore(.now + .seconds(2)) { true }
        #expect(fast)
        let expired = await BackgroundFetchPolicy.syncBefore(.now - .seconds(1)) {
            Issue.record("No work should start after the deadline")
            return true
        }
        #expect(!expired)
    }

    @Test func silentWakeCountsOnlyNewEvents() {
        let held = ["a": ["1", "2"], "b": ["3"]]
        #expect(!BackgroundFetchPolicy.receivedEvents(before: held, after: held))
        #expect(!BackgroundFetchPolicy.receivedEvents(before: held, after: ["a": ["2"]]))
        #expect(!BackgroundFetchPolicy.receivedEvents(before: held, after: [:]))
        #expect(BackgroundFetchPolicy.receivedEvents(before: held, after: ["a": ["2", "4"]]))
        #expect(BackgroundFetchPolicy.receivedEvents(before: held, after: ["c": ["5"]]))
    }

    @Test func historyNeedsKnownCompleteRooms() {
        #expect(!BackgroundFetchPolicy.historyComplete(rooms: 0, completed: 0))
        #expect(!BackgroundFetchPolicy.historyComplete(rooms: 5, completed: 4))
        #expect(BackgroundFetchPolicy.historyComplete(rooms: 5, completed: 5))
    }

    @Test func cacheDetectsChangesWithoutRevisionBump() throws {
        let original = try snapshot(background: false, ready: true)
        var changed = try snapshot(background: false, ready: true)
        #expect(original == changed)
        changed.policy.defaults.hideIcon.toggle()
        #expect(original != changed)
        let unavailable = try snapshot(background: false, ready: false)
        #expect(original != unavailable)
    }

    #if os(iOS)
    @MainActor @Test func identicalPolicyDoesNotRewriteDefaults() throws {
        let name = "push-cache-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let registration = PushRegistration(store: defaults)
        var value = try snapshot(background: false, ready: false)
        registration.receive(value, owner: "one")
        let saved = try #require(defaults.data(forKey: PushRegistration.savedKey))
        registration.receive(value, owner: "one")
        #expect(defaults.data(forKey: PushRegistration.savedKey) == saved)
        value.policy.defaults.silent.toggle()
        registration.receive(value, owner: "one")
        #expect(defaults.data(forKey: PushRegistration.savedKey) != saved)
    }
    #endif

    @Test func syncWakeRequiresBothSettingsAndSilentPayload() {
        func accepted(_ extra: [String: Any] = [:], push: Bool = true, background: Bool = true) -> Bool {
            let aps = extra.merging(["content-available": 1]) { old, _ in old }
            return PushServer.acceptsSyncWake(["com.tuwunel.sync": 1, "aps": aps],
                                              pushEnabled: push, backgroundEnabled: background)
        }
        #expect(accepted())
        #expect(!accepted(push: false))
        #expect(!accepted(background: false))
        #expect(!accepted(["content-available": 0]))
        for key in ["badge", "sound", "alert"] { #expect(!accepted([key: 1])) }
        #expect(!PushServer.acceptsSyncWake(["aps": ["content-available": 1]],
                                           pushEnabled: true, backgroundEnabled: true))
    }

    @Test func visibleMatrixAlertsMayWakeWithoutSilentMarker() {
        let event: [String: Any] = ["room_id": "!room:example.org", "event_id": "$event"]
        for alert: Any in ["Message", ["body": "Message"]] {
            var info = event
            info["aps"] = ["alert": alert]
            #expect(PushServer.isMessageAlert(info))
            info["aps"] = ["alert": alert, "content-available": 1]
            #expect(PushServer.isMessageAlert(info))
            for key in ["room_id", "event_id"] {
                var malformed = info
                malformed[key] = "invalid"
                #expect(!PushServer.isMessageAlert(malformed))
                malformed[key] = nil
                #expect(!PushServer.isMessageAlert(malformed))
            }
        }
        var badge = event
        badge["aps"] = ["badge": 1, "content-available": 1]
        #expect(!PushServer.isMessageAlert(badge))
    }

    @Test func missingRegistrationNeedsConfirmationAndBacksOff() {
        var repair = PushServer.RegistrationRepair()
        let start = ContinuousClock.now
        func retry(_ offset: Int, owner: String = "one", id: String = "device", ids: [String]? = []) -> Bool {
            repair.shouldRetry(owner: owner, identifier: id, registered: ids, now: start + .seconds(offset))
        }
        #expect(!retry(0))
        #expect(!retry(10))
        #expect(!retry(60, ids: nil))
        #expect(!retry(120))
        #expect(retry(180))
        #expect(!retry(240))
        #expect(!retry(300))
        #expect(retry(1080))
        #expect(!retry(1140, owner: "two"))
        #expect(!retry(1200, owner: "two", id: "new"))
        #expect(!retry(1260, owner: "two", id: "new", ids: ["new"]))
        #expect(!retry(1320, owner: "two", id: "new"))
    }

    @Test func productionAndSandboxStaySeparate() {
        let dev = APNsDestination.development
        let prod = APNsDestination.production
        #expect(dev.gateway == "sandbox" && dev.appID == "us.myong.metrix.ios.dev")
        #expect(prod.gateway == "production" && prod.appID == "us.myong.metrix.ios")
        #expect(APNsDestination(rawValue: "unknown") == nil)
    }

    @Test func localRulesUseOnlyMatchedBridgesAndSpaces() throws {
        var policy = try snapshot(background: false, ready: false).policy
        policy.quiet = nil
        policy.bridges["chat_bridge"]?.mute = true
        policy.spaces["!s_1:example.test"]?.silent = true
        func present(_ ids: [String]?, spaces: [String] = []) -> (alert: PushPreferences.LocalAlert, generic: Bool) {
            policy.localPresentation(device: "DEV_TEST", room: "r", sender: "s", spaceIDs: spaces, bridgeIDs: ids)
        }
        #expect(present([]).alert == .normal)
        #expect(present(nil).alert == .blocked)
        #expect(present(["chat_bridge"]).alert == .blocked)
        #expect(present([], spaces: ["!s_1:example.test"]).alert == .silent)
        policy.bridges["chat_bridge"]?.mute = false
        policy.bridges["chat_bridge"]?.hidePreview = true
        #expect(present(["chat_bridge"]).generic)
        #expect(!present([]).generic)
        policy.devices["DEV_TEST"]?.hidePreview = true
        #expect(present([]).generic)
        policy.bridges["chat_bridge"]?.background = true
        #expect(present(["chat_bridge"]).alert == .blocked)
    }

    #if os(iOS)
    @Test func slowBridgeLookupCannotHoldTheBannerUntilNetworkCompletion() async {
        let start = ContinuousClock.now
        let slow = await PushRegistration.boundedBridgeLookup(timeout: .milliseconds(20)) {
            // Simulate a network operation which ignores the caller's cancellation.
            await Task.detached {
                try? await Task.sleep(for: .seconds(1))
                return ["late"]
            }.value
        }
        #expect(slow == nil)
        #expect(start.duration(to: .now) < .milliseconds(800))
        let empty = await PushRegistration.boundedBridgeLookup { [] }
        #expect(empty == [])
        let matched = await PushRegistration.boundedBridgeLookup { ["bridge"] }
        #expect(matched == ["bridge"])
    }

    @MainActor @Test func concurrentEventsShareOneSenderLookupAndRespectLogout() async throws {
        actor Counter {
            var calls = 0
            func lookup() async -> [String] {
                calls += 1
                try? await Task.sleep(for: .milliseconds(30))
                return ["chat_bridge"]
            }
        }
        let counter = Counter()
        let registration = PushRegistration()
        var value = try snapshot(background: false, ready: false)
        value.policy.bridges["chat_bridge"]?.mute = true
        registration.receive(value, owner: "one")
        let lookup: @Sendable (String, String) async -> [String]? = { _, _ in await counter.lookup() }
        async let first = registration.resolveBridges(owner: "one", event: "$one", sender: "s", lookup: lookup)
        async let second = registration.resolveBridges(owner: "one", event: "$two", sender: "s", lookup: lookup)
        let ids = await [first, second]
        #expect(ids == [["chat_bridge"], ["chat_bridge"]])
        let count = await counter.calls
        #expect(count == 1)
        registration.receive(nil, owner: nil)
        registration.receive(value, owner: "one")
        let uncached = await registration.resolveBridges(owner: "one", event: nil, sender: "s", lookup: lookup)
        #expect(uncached == nil)
    }

    @MainActor @Test func registrationRetainsOnlyCurrentAccountRules() throws {
        let registration = PushRegistration()
        var value = try snapshot(background: false, ready: false)
        value.policy.quiet = nil
        registration.receive(value, owner: "one")
        registration.receive(nil, owner: "one")
        func blocked(_ owner: String) -> Bool {
            registration.presentation(owner: owner, room: "r", sender: "@test_user:example.test",
                                      bridges: [], spaces: []).alert == .blocked
        }
        #expect(blocked("one"))
        #expect(!registration.acceptsVisiblePush(for: "one"))
        registration.receive(nil, owner: "two")
        #expect(!blocked("two"))
        #expect(!blocked("one"))
    }
    #endif

    @Test func foregroundAndFallbackRespectServerLimits() throws {
        var policy = try snapshot(background: false, ready: true).policy
        let awake = Date(timeIntervalSince1970: 420 * 60)
        func alert(_ minutes: Int) -> PushPreferences.LocalAlert {
            policy.localAlert(device: "DEV_TEST", room: "room", sender: "sender",
                              spaceIDs: ["s"], now: Date(timeIntervalSince1970: Double(minutes * 60)))
        }
        #expect(alert(1320) == .blocked)
        #expect(alert(419) == .blocked)
        #expect(alert(420) == .normal)
        #expect(!policy.permitsLocalFallback(device: "DEV_TEST"))
        policy.quiet = nil
        policy.blocked = []
        #expect(policy.permitsLocalFallback(device: "DEV_TEST"))
        policy.defaults.silent = true
        #expect(alert(420) == .silent)
        #expect(!policy.permitsLocalFallback(device: "DEV_TEST"))
        policy.spaces["s", default: PushAppearance()].background = true
        #expect(alert(420) == .blocked)
        policy.blocked = ["sender"]
        #expect(policy.localAlert(device: "other", room: "room", sender: "sender",
                                  spaceIDs: [], now: awake) == .blocked)
    }

    @Test func quietHoursAreChosenInLocalTime() throws {
        let seoul = try #require(TimeZone(identifier: "Asia/Seoul"))
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        let winter = Date(timeIntervalSince1970: 1_797_984_000)
        #expect(PushPreferences.utcMinute(ofLocal: 22 * 60, in: seoul, at: winter) == 13 * 60)
        #expect(PushPreferences.utcMinute(ofLocal: 7 * 60, in: seoul, at: winter) == 22 * 60)
        #expect(PushPreferences.utcMinute(ofLocal: 22 * 60, in: newYork, at: winter) == 3 * 60)
    }

    /// The server could not say which bridge the sender is of.
    @Test func unansweredBridgeLookupsGoByTheSender() throws {
        let policy = try snapshot(background: false, ready: true).policy
        func likely(_ sender: String) -> [String]? {
            policy.likelyBridges(sender: sender, owner: "@me:me.org", known: ["sms"])
        }
        #expect(likely("@alice:me.org") == [])
        #expect(likely("@sms_1:other.org") == [])
        #expect(likely("@sms_1:me.org") == ["sms"])
        #expect(likely("@smsbot:me.org") == ["sms"])
        #expect(likely("@text_1:me.org") == nil)
        #expect(likely("@textbot:me.org") == nil)
        #expect(likely("") == nil)
    }

    @Test func serversWithoutPushRules() {
        #expect(MatrixService.lacksPushRules(MatrixHTTPError(status: 404, code: "M_UNRECOGNIZED", message: "")))
        #expect(!MatrixService.lacksPushRules(MatrixHTTPError(status: 502, code: "", message: "")))
        #expect(!MatrixService.lacksPushRules(URLError(.notConnectedToInternet)))
    }

    @Test func visibleFallbackKeepsDeliveryAndRequiresVerifiedOwner() {
        let content = UNMutableNotificationContent()
        content.title = "Private sender"
        content.subtitle = "Private room"
        content.body = "Private text"
        content.threadIdentifier = "group"
        content.categoryIdentifier = "ROOM_MESSAGE"
        content.userInfo = ["room_id": "!r:example.test", "event_id": "$event",
                            "roomId": "unverified", "userId": "unverified"]
        content.sound = .default
        content.badge = 3
        content.interruptionLevel = .active
        let presentation = PushPresentation(content.userInfo)
        presentation.prepare(content)
        #expect(content.title == "Metrix")
        #expect(content.subtitle.isEmpty)
        #expect(!content.body.isEmpty && content.body != "Private text")
        #expect(content.threadIdentifier == "group")
        #expect(content.categoryIdentifier.isEmpty)
        #expect(content.userInfo["userId"] == nil)
        #expect(content.userInfo["roomId"] == nil)
        #expect(content.sound != nil && content.badge == 3)
        #expect(content.interruptionLevel == .active)
        PushPresentation.bind(content, room: "!r:example.test", owner: "@me:example.test")
        #expect(content.categoryIdentifier == "ROOM_MESSAGE")
        #expect(content.userInfo["userId"] as? String == "@me:example.test")
        #expect(content.userInfo["roomId"] as? String == "!r:example.test")
        presentation.restrict(content, quiet: true)
        #expect(content.sound == nil && content.badge == 3)
        #expect(content.interruptionLevel == .passive)
    }

    @Test func countOnlyFallbackPreservesUnrelatedAlerts() {
        let content = UNMutableNotificationContent()
        content.body = "You have 6 new Metrix notifications"
        content.badge = 6
        content.threadIdentifier = "group"
        let presentation = PushPresentation(content.userInfo)
        presentation.prepare(content)
        #expect(content.title == "Metrix")
        #expect(content.body == String(localized: "\(6) new messages"))
        content.body = "You have 1 new Metrix notification"
        presentation.prepare(content)
        #expect(content.body == String(localized: "New message"))
        #expect(content.badge == 6 && content.threadIdentifier == "group")
        content.body = "You have 6 new Metrix notifications"
        PushPresentation(["com.tuwunel.options": ["hide_badge": true]]).prepare(content)
        #expect(content.body == String(localized: "New message") && content.badge == nil)
        content.body = "Account update"
        presentation.prepare(content)
        #expect(content.body == "Account update")
    }

    @Test func partialPayloadAndRestylingRespectGatewayRestrictions() {
        let content = UNMutableNotificationContent()
        content.userInfo = ["event_id": "$event", "com.tuwunel.options":
            ["silent": true, "hide_badge": true, "extra": "future"] as [String: Any]]
        let presentation = PushPresentation(content.userInfo)
        content.body = "Private text"
        content.sound = .default
        content.badge = 4
        presentation.prepare(content)
        #expect(content.body != "Private text")
        #expect(content.sound == nil && content.badge == nil)
        content.interruptionLevel = .timeSensitive
        content.sound = .default
        content.badge = 4
        presentation.restrict(content, quiet: false)
        #expect(content.sound == nil && content.badge == nil)
        #expect(content.interruptionLevel == .passive)
    }

    private let ids = [
        "bridges": "chat_bridge", "spaces": "!s_1:example.test",
        "rooms": "!r_1:example.test", "devices": "DEV_TEST"
    ]

    private func snapshot(background: Bool?, ready: Bool?) throws -> PushSnapshot {
        var options: [String: Any] = [
            "mute": false, "silent": false, "hide_badge": true, "hide_preview": false,
            "hide_icon": false, "hide_image": true, "group": true,
            "icon": "mxc://example.test/test_icon", "image": ""
        ]
        options["background"] = background
        var policy: [String: Any] = [
            "defaults": options, "quiet": [1320, 420], "blocked": ["@test_user:example.test"]
        ]
        for (scope, id) in ids { policy[scope] = [id: options] }
        var response: [String: Any] = [
            "active": true, "device": "DEV_TEST", "bridge_ids": ["chat_bridge"],
            "revision": "test_revision", "policy": policy
        ]
        response["delivery_ready"] = ready
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PushSnapshot.self, from: JSONSerialization.data(withJSONObject: response))
    }

    private func editedPolicy(_ snapshot: PushSnapshot) throws -> [String: Any] {
        var policy = snapshot.policy
        policy.defaults.silent = true
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(policy)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func editingSoundPreservesBackgroundInEveryScope() throws {
        let response = try snapshot(background: true, ready: false)
        #expect(response.deliveryReady == false)
        let policy = try editedPolicy(response)
        #expect(response.bridgeIds == ["chat_bridge"])
        #expect(response.device == "DEV_TEST")
        #expect(policy["quiet"] as? [Int] == [1320, 420])
        #expect(policy["blocked"] as? [String] == ["@test_user:example.test"])
        let defaults = try #require(policy["defaults"] as? [String: Any])
        #expect(defaults["silent"] as? Bool == true)
        #expect(defaults["background"] as? Bool == true)
        for (scope, id) in ids {
            let entries = try #require(policy[scope] as? [String: [String: Any]])
            let value = try #require(entries[id])
            #expect(value["background"] as? Bool == true, "Lost background in \(scope)")
            #expect(value["hide_badge"] as? Bool == true)
            #expect(value["hide_image"] as? Bool == true)
            #expect(value["group"] as? Bool == true)
            #expect(value["icon"] as? String == "mxc://example.test/test_icon")
        }
    }

    @Test func olderGatewayRejectsUnknownOptions() throws {
        let response = try snapshot(background: nil, ready: nil)
        #expect(response.deliveryReady == nil)
        let policy = try editedPolicy(response)
        let defaults = try #require(policy["defaults"] as? [String: Any])
        #expect(defaults["background"] == nil)
        for (scope, id) in ids {
            let entries = try #require(policy[scope] as? [String: [String: Any]])
            #expect(entries[id]?["background"] == nil)
        }
    }

    @Test func activeGatewayAndVisibleDeliveryAreSeparate() throws {
        let ready = try snapshot(background: false, ready: true)
        let pending = try snapshot(background: false, ready: false)
        #expect(ready.active && pending.active)
        #expect(ready.deliveryReady == true)
        #expect(pending.deliveryReady == false)
        #expect(ready.policy.defaults.background == false)
    }

    @Test func readingRoomClearsOnlyItsBannersRegardlessOfGrouping() {
        let content = UNMutableNotificationContent()
        let room = "!read:example.test"
        content.userInfo = ["roomId": room]
        #expect(DeliveredNotifications.belongs(content, to: room))
        content.threadIdentifier = String(repeating: "a", count: 64)
        #expect(DeliveredNotifications.belongs(content, to: room))
        content.userInfo = ["room_id": room]
        #expect(DeliveredNotifications.belongs(content, to: room))
        content.threadIdentifier = room
        content.userInfo = ["roomId": "!other:example.test"]
        #expect(!DeliveredNotifications.belongs(content, to: room))
        content.userInfo = [:]
        #expect(DeliveredNotifications.belongs(content, to: room))
        content.threadIdentifier = ""
        #expect(!DeliveredNotifications.belongs(content, to: ""))
    }

    @Test func burstClaimDeduplicatesSameEventWithoutConflatingDistinctEvents() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = "@me:example.test"
        let room = "!bridge:example.test"
        #expect(MessageDelivery.claim(owner: owner, room: room, event: "$msg-1", directory: directory, now: 1000))
        let duplicateSyncClaim = await MessageDelivery.claimFromSync(owner: owner, room: room, event: "$msg-1", directory: directory, now: 1000)
        #expect(!duplicateSyncClaim)
        #expect(MessageDelivery.claim(owner: owner, room: room, event: "$msg-2", directory: directory, now: 1000))
        let freshSyncClaim = await MessageDelivery.claimFromSync(owner: owner, room: room, event: "$msg-3", directory: directory, now: 1000)
        #expect(freshSyncClaim)
        #expect(!MessageDelivery.claim(owner: owner, room: room, event: "$msg-3", directory: directory, now: 1000))
        // Provisional UTD check does not consume the receipt needed by its decrypted replacement,
        // but still suppresses a local UTD when APNs already claimed the canonical event ID.
        #expect(await MessageDelivery.claimFromSync(owner: owner, room: room, event: "$utd-1", directory: directory, record: false, now: 1000))
        #expect(await MessageDelivery.claimFromSync(owner: owner, room: room, event: "$utd-1", directory: directory, now: 1000))
        #expect(!(await MessageDelivery.claimFromSync(owner: owner, room: room, event: "$msg-1", directory: directory, record: false, now: 1000)))
        // Expired claims allow fresh delivery after TTL.
        #expect(await MessageDelivery.claimFromSync(owner: owner, room: room, event: "$msg-1", directory: directory, now: 1000 + MessageDelivery.lifetime))
    }

    #if os(iOS)
    @MainActor @Test func producerAndCanonicalIdentityRulesPreserveFallbackAndAccountScope() throws {
        let registration = PushRegistration()
        let value = try snapshot(background: false, ready: true)
        registration.deviceToken = "0123456789abcdef"
        registration.state = .registered
        registration.receive(value, owner: "@me:example.test")

        let proven = registration.expectsRemoteAlert(for: "@me:example.test", generic: false, duringWake: false)
        #expect(proven)
        #expect(NotificationCoordinator.prefersRemoteProducer(
            isAppActive: true, supportsNativePushPresentation: true,
            expectsRemoteAlert: proven, duringWake: false
        ))
        #expect(!NotificationCoordinator.prefersRemoteProducer(
            isAppActive: true, supportsNativePushPresentation: false,
            expectsRemoteAlert: proven, duringWake: false
        ))
        #expect(NotificationCoordinator.prefersRemoteProducer(
            isAppActive: false, supportsNativePushPresentation: false,
            expectsRemoteAlert: proven, duringWake: false
        ))

        let otherAccount = registration.expectsRemoteAlert(for: "@other:example.test", generic: false, duringWake: false)
        #expect(!otherAccount)
        #expect(!NotificationCoordinator.prefersRemoteProducer(
            isAppActive: true, supportsNativePushPresentation: true,
            expectsRemoteAlert: otherAccount, duringWake: false
        ))
        #expect(NotificationCoordinator.prefersRemoteProducer(
            isAppActive: false, supportsNativePushPresentation: true,
            expectsRemoteAlert: otherAccount, duringWake: true
        ))

        #expect(NotificationCoordinator.canonicalEventID(messageEventId: "$live", bridgeEventID: "$bridge") == "$live")
        #expect(NotificationCoordinator.canonicalEventID(messageEventId: nil, bridgeEventID: "$bridge") == "$bridge")
        #expect(NotificationCoordinator.canonicalEventID(messageEventId: "", bridgeEventID: "$bridge") == "$bridge")
        #expect(NotificationCoordinator.canonicalEventID(messageEventId: nil, bridgeEventID: nil) == nil)
    }
    #endif

    @Test func prepareClearsDuplicateMarkerWhilePreservingEventIdentity() {
        let content = UNMutableNotificationContent()
        content.userInfo = [
            "room_id": "!bridge:example.test",
            "event_id": "$msg-1",
            "metrixDuplicate": true,
            "roomId": "unverified",
            "userId": "unverified"
        ]
        PushPresentation(content.userInfo).prepare(content)
        #expect(content.userInfo["metrixDuplicate"] == nil)
        #expect(content.userInfo["roomId"] == nil)
        #expect(content.userInfo["userId"] == nil)
        #expect(content.userInfo["room_id"] as? String == "!bridge:example.test")
        #expect(content.userInfo["event_id"] as? String == "$msg-1")
    }
}
