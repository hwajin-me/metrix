import Foundation
import RelayInterface
import Security
import Testing
import UserNotifications
#if os(iOS)
@testable import MetrixMobile
#else
@testable import Metrix
#endif
@testable import RelayKit

/// The rules of docs/contracts/PUSH-DELIVERY-001.md that need no device.
struct PushDeliveryTests {
    private let me = "@me:example.test"
    private let room = "!room:example.test"
    private let synced = Date(timeIntervalSince1970: 1_000)

    private func content(_ info: [String: Any], category: String = "ROOM_MESSAGE") -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = category
        content.userInfo = info
        return content
    }

    private func banner(_ id: String, _ info: [String: Any] = [:], category: String = "ROOM_MESSAGE",
                        age: TimeInterval = 10) -> DeliveredNotifications.Delivered {
        let info = ["roomId": room, "userId": me].merging(info) { _, new in new }
        return .init(id: id, date: synced - age, content: content(info, category: category))
    }

    private func read(_ banners: [DeliveredNotifications.Delivered], rooms: Set<String>? = nil) -> [String] {
        let rooms = rooms ?? [room]
        return DeliveredNotifications.read(banners, before: synced, owner: me) { rooms.contains($0) }
    }

    // MARK: - Read elsewhere

    @Test func readElsewhereIsAPushOfItsOwn() {
        func payload(_ aps: [String: Any], read: Any? = 1) -> [AnyHashable: Any] {
            var info: [AnyHashable: Any] = ["aps": aps]
            info["com.tuwunel.read"] = read
            return info
        }
        let sent = payload(["badge": 3, "content-available": 1])
        #expect(PushServer.isReadElsewhere(sent))
        // As it arrives, out of JSON.
        let data = Data(#"{"aps":{"badge":0,"content-available":1},"com.tuwunel.read":1}"#.utf8)
        #expect((try? JSONSerialization.jsonObject(with: data) as? [String: Any]).map(PushServer.isReadElsewhere) == true)

        #expect(!PushServer.isReadElsewhere(payload(["badge": 3, "content-available": 1], read: nil)))
        #expect(!PushServer.isReadElsewhere(payload(["badge": 3, "content-available": 1], read: 0)))
        #expect(!PushServer.isReadElsewhere(payload(["badge": 3])))
        for key in ["alert", "sound"] {
            #expect(!PushServer.isReadElsewhere(payload(["content-available": 1, key: "x"])))
        }
        #expect(!PushServer.acceptsSyncWake(sent, pushEnabled: true, backgroundEnabled: true))
        #expect(!PushServer.isMessageAlert(sent))
    }

    @Test func bannersOfReadRoomsGo() {
        #expect(read([
            banner("extension", ["event_id": "$a", "metrixSender": "@a:example.test"]),
            banner("room-\(room)-$b"),
            banner("private-room-\(room)-$c"),
            // The extension could not read it: only what the server sent.
            .init(id: "generic", date: synced - 5, content: content(["room_id": room, "event_id": "$d"], category: "")),
        ]) == ["extension", "room-\(room)-$b", "private-room-\(room)-$c", "generic"])
    }

    @Test func bannersOfOtherRoomsStay() {
        #expect(read([banner("unread")], rooms: []) == [])
        #expect(read([banner("other", ["roomId": "!other:example.test"]), banner("mine")]) == ["mine"])
    }

    /// Pushed since the sync began, a message may not be in it.
    @Test func aBannerNewerThanTheSyncStays() {
        #expect(read([banner("new", age: -1), banner("same", age: 0), banner("old", age: 1)]) == ["old"])
    }

    @Test func whatIsNoMessageStays() {
        #expect(read([
            banner("call-\(room)-1", ["metrixCall": NotificationPreview.CallState.incoming.rawValue]),
            banner("missed-call-\(room)-1", ["metrixCall": NotificationPreview.CallState.missed.rawValue]),
            banner("reply-failed-\(room)-1"),
            banner("private-reply-failed-\(room)-1"),
            .init(id: "verification-1", date: synced - 9, content: content(["flowId": "1"], category: "VERIFICATION_REQUEST")),
            .init(id: "test", date: synced - 9, content: content([:], category: "")),
        ]) == [])
    }

    /// The room's count says nothing of these.
    @Test func whatTheCountLeavesOutStays() {
        #expect(read([
            banner("thread", ["metrixThread": true]),
            banner("utd-\(room)"),
            banner("other account", ["userId": "@you:example.test"]),
        ]) == [])
    }

    @MainActor @Test func aRoomIsReadOnceNothingSaysOtherwise() {
        func summary(_ change: (RelayInterface.RoomSummary) -> Void = { _ in }) -> Bool {
            let room = RelayInterface.RoomSummary(id: room, name: "Room")
            change(room)
            return DeliveredNotifications.isRead(room)
        }
        #expect(summary())
        #expect(!summary { $0.notificationCount = 1 })
        #expect(!summary { $0.highlightCount = 1 })
        #expect(!summary { $0.isMarkedUnread = true })
        // An invite counts nothing, and is not read.
        #expect(!summary { $0.membership = .invited })
    }

    /// What marks a banner as a call or a thread survives a stricter preview.
    @MainActor @Test func previewsKeepWhatABannerIs() {
        let source = content(["roomId": room, "metrixCall": "Missed call", "metrixThread": true])
        let safe = NotificationPreview.nothing.limitedContent(source)
        #expect(safe.userInfo["metrixCall"] as? String == "Missed call")
        #expect(safe.userInfo["metrixThread"] as? Bool == true)
        // Only the extension says so, never the server.
        PushPresentation(source.userInfo).prepare(source)
        #expect(source.userInfo["metrixCall"] == nil && source.userInfo["metrixThread"] == nil)
    }

    // MARK: - In front

    @Test func aMessageWhosePushDoesNotComeIsToldOf() {
        func tells(waited: Duration = MessageDelivery.pushWait, active: Bool = true,
                   watching: Bool = false, delivered: Bool = false) -> Bool {
            MessageDelivery.tellsItself(waited: waited, isActive: active, isWatching: watching, isDelivered: delivered)
        }
        #expect(tells())
        #expect(!tells(active: false))
        #expect(!tells(watching: true))
        #expect(!tells(delivered: true))
        // Suspended meanwhile: news from another visit.
        #expect(!tells(waited: .seconds(60)))
    }

    /// Whichever claims the message first is the one that shows it.
    @Test func neverTwoAlertsForOneMessage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wait = Double(MessageDelivery.pushWait.components.seconds)
        #expect(wait < MessageDelivery.lifetime)
        // The push was read: the app, after its wait, says nothing.
        #expect(MessageDelivery.claim(owner: me, room: room, event: "$1", directory: directory, now: 1_000))
        #expect(!(await MessageDelivery.claimFromSync(owner: me, room: room, event: "$1", directory: directory, now: 1_000 + wait)))
        // The app told of it: a push that comes later is quiet, readable or not.
        #expect(await MessageDelivery.claimFromSync(owner: me, room: room, event: "$2", directory: directory, now: 1_000))
        #expect(!MessageDelivery.claim(owner: me, room: room, event: "$2", directory: directory, now: 1_010))
        #expect(!MessageDelivery.claim(owner: me, room: room, event: "$2", directory: directory, record: false, now: 1_010))
        // One that could not be read claims nothing, and the app still tells.
        #expect(MessageDelivery.claim(owner: me, room: room, event: "$3", directory: directory, record: false, now: 1_000))
        #expect(await MessageDelivery.claimFromSync(owner: me, room: room, event: "$3", directory: directory, now: 1_005))
    }

    // MARK: - Late pushes

    @Test func aPushForAReadMessageIsKnown() {
        var state = UnreadBadge.State()
        #expect(!state.isRead(room, eventId: "$a"))
        state.replace(counts: [:], countedEventIDs: [room: ["$a"]])
        #expect(state.isRead(room, eventId: "$a"))
        #expect(!state.isRead(room, eventId: "$unknown"))
        #expect(!state.isRead("!other:example.test", eventId: "$a"))
        // Unread again: every message there may be the unread one.
        state.replace(counts: [room: 1], countedEventIDs: [room: ["$a", "$b"]])
        #expect(!state.isRead(room, eventId: "$b"))
        // One the extension has just counted is not read.
        var fresh = UnreadBadge.State(counts: [:])
        _ = fresh.add(room, eventId: "$c", serverUnread: nil)
        #expect(!fresh.isRead(room, eventId: "$c"))
    }

    // MARK: - Actions in a banner

    @MainActor @Test func aReplyThatWentNowhereSaysSo() throws {
        let source = content(["roomId": room, "userId": me])
        let reply = try #require(DeliveredNotifications.notDone(reply: "On my way", marksRead: false, banner: source))
        #expect(reply.title == "Reply Not Sent")
        #expect(!reply.body.contains("On my way"))
        #expect(reply.sound != nil)
        #expect(reply.userInfo["roomId"] as? String == room && reply.userInfo["userId"] as? String == me)
        #expect(reply.categoryIdentifier == "ROOM_MESSAGE" && reply.threadIdentifier == room)
        let mark = try #require(DeliveredNotifications.notDone(reply: nil, marksRead: true, banner: source))
        #expect(mark.title == "Not Marked as Read")
        #expect(mark.sound == nil && mark.interruptionLevel == .passive)
        // A tap opens Metrix, which says itself what is wrong.
        #expect(DeliveredNotifications.notDone(reply: nil, marksRead: false, banner: source) == nil)
        #expect(DeliveredNotifications.notDone(reply: "", marksRead: false, banner: source) == nil)
    }

    // MARK: - Signing out

    /// A Keychain that cannot be read, as before the first unlock, says
    /// nothing of whether anyone is signed in.
    @Test func onlyAMissingSessionIsSignedOut() {
        #expect(KeychainService.Lookup.notFound.isSignedOut)
        #expect(!KeychainService.Lookup.failed(errSecInteractionNotAllowed).isSignedOut)
        #expect(!KeychainService.Lookup.found(Data()).isSignedOut)
    }

    @Test func signingOutForgetsEarlierVersions() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let versions = MessageRevisions(root: root, defaults: UserDefaults(suiteName: suite)!)
        // Never turned on: nothing is made only to be emptied.
        await versions.forget(account: "me")
        #expect(!FileManager.default.fileExists(atPath: root.path))
        let row = TimelineMessage(id: "$a", eventID: "$a", senderID: me, body: "deleted since",
                                  timestamp: .now, isOutgoing: false)
        for account in ["me", "you"] {
            defaults.set(true, forKey: MessageRevisions.key(account))
            try await versions.record([row], room: room, account: account)
        }
        let seen = Date.now
        await versions.forget(account: "me")
        // On its way when the account left.
        try await versions.record([row], room: room, account: "me", now: seen)
        #expect(try await versions.load(account: "me", room: room, event: "$a").isEmpty)
        #expect(try await versions.load(account: "you", room: room, event: "$a").count == 1)
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix(ContentArchive.hash("me")) {
            #expect(try Data(contentsOf: file).range(of: Data("deleted since".utf8)) == nil)
        }
        // Signed in again.
        try await versions.record([row], room: room, account: "me")
        #expect(try await versions.load(account: "me", room: room, event: "$a").count == 1)
    }

    // MARK: - Privacy manifests

    /// Required-reason APIs, by the file that uses them, are declared where
    /// that file is built in.
    @Test func manifestsDeclareWhatTheTargetsUse() throws {
        let top = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func reasons(_ path: String) throws -> [String: [String]] {
            let data = try Data(contentsOf: top.appending(path: path))
            let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            #expect(plist["NSPrivacyTracking"] as? Bool == false)
            let types = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
            return Dictionary(uniqueKeysWithValues: types.compactMap { type in
                guard let name = type["NSPrivacyAccessedAPIType"] as? String else { return nil }
                return (name.replacing("NSPrivacyAccessedAPICategory", with: ""),
                        type["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? [])
            })
        }
        let app = try reasons("iOS/Metrix/PrivacyInfo.xcprivacy")
        #expect(app["SystemBootTime"] == ["35F9.1"])
        for path in ["iOS/MetrixNotifications/PrivacyInfo.xcprivacy", "iOS/MetrixShare/PrivacyInfo.xcprivacy"] {
            let found = try reasons(path)
            #expect(found["UserDefaults"] == ["1C8F.1"], "\(path)")
            #expect(found["FileTimestamp"] == ["C617.1"], "\(path)")
        }
    }
}
