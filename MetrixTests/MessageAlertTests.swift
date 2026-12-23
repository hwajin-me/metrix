import Foundation
import Testing
import AppIntents
import UserNotifications
@testable import Metrix

@MainActor
struct MessageAlertTests {
    @Test func appAndExtensionShareOneReceipt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for i in 0..<50 {
            let event = "$event-\(i)"
            async let local = MessageDelivery.claimFromSync(owner: "a", room: "room", event: event, directory: directory)
            let remote = Task.detached {
                MessageDelivery.claim(owner: "a", room: "room", event: event, directory: directory)
            }
            let pair = await (local, remote.value)
            #expect(pair.0 != pair.1)
        }
        func claim(_ owner: String, _ room: String, _ now: Double) -> Bool {
            MessageDelivery.claim(owner: owner, room: room, event: "$same", directory: directory, now: now)
        }
        #expect(claim("a", "one", 1000))
        #expect(!claim("a", "one", 1119))
        #expect(claim("a", "one", 1120))
        #expect(claim("a", "two", 1120))
        #expect(claim("b", "two", 1120))
        #expect(MessageDelivery.claim(owner: "a", room: "one", event: nil, directory: directory))
        let data = try Data(contentsOf: directory.appendingPathComponent("alert-receipts-v1"))
        #expect(data.count <= 65536)
        #expect(data.range(of: Data("$event-".utf8)) == nil)
    }

    @Test func bannerMergingPreservesScopeAndSilentMention() {
        let mention = InAppMessage(roomId: "r", title: "mention", body: "read me",
            pictureName: "", pictureURL: nil, pictureID: nil, isMention: true, playsSound: false, owner: "a")
        var ordinary = InAppMessage(roomId: "r", title: "chat", body: "ordinary",
            pictureName: "", pictureURL: nil, pictureID: nil, isMention: false, owner: "a")
        #expect(mention.belongsToSameConversation(as: ordinary))
        let folded = mention.merging(ordinary)
        #expect(folded.count == 2 && folded.isMention && !folded.playsSound)
        #expect(folded.body == mention.body)
        ordinary.owner = "b"
        #expect(!mention.belongsToSameConversation(as: ordinary))
        ordinary.owner = "a"
        ordinary.isSample = true
        #expect(!mention.belongsToSameConversation(as: ordinary))
    }

    @Test func remoteThreadsRespectWindowAndAccount() throws {
        let suite = "burst-tests-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        func follow(_ time: Double, owner: String = "a", thread: String = "room") -> Bool {
            RemoteMessageBurst.followUp(owner: owner, thread: thread, store: store, now: time)
        }
        store.set(10, forKey: RemoteMessageBurst.key)
        #expect(!follow(100, thread: ""))
        #expect(!follow(100))
        #expect(follow(109.99))
        #expect(!follow(110))
        #expect(!follow(111, owner: "b"))
        #expect(!follow(111, thread: "other"))
        #expect(!follow(99))
        store.set(0, forKey: RemoteMessageBurst.key)
        #expect(!follow(100))
    }

    @Test func receiptDoesNotExtendPeerOrChangeActivity() throws {
        typealias R = NotificationRouting
        let rule = R(mode: .mac, idle: 60, grace: 60)
        func session(_ mobile: Bool, sent: Double) -> R.Session {
            let pulse = R.Pulse(policy: rule, mobile: mobile, sent: sent, lastActive: sent,
                                acceptsPush: true, source: mobile ? 1 : 2)
            return .init(account: "a", channel: "test", pulse: pulse, nearby: true)
        }
        let phone = session(true, sent: 10), mac = session(false, sent: 999)
        let receipt = phone.receivingAlert(at: 1000)
        let encoder = JSONEncoder()
        #expect(receipt.pulse.lastActive == 10)
        #expect(receipt.quiet(records: [try encoder.encode(mac.pulse)], now: 1000))
        #expect(!receipt.quiet(records: [try encoder.encode(mac.pulse)], now: 1060))
        #expect(!phone.pulse.fresh(at: 1000))
        #expect(mac.receivingAlert(at: 1000).pulse == mac.pulse)
    }

    @Test func systemAndAppFiltersAgree() throws {
        for rule in MessageAlert.Filter.allCases {
            var intent = MessageFocusIntent()
            intent.alerts = rule
            let predicate = intent.appContext.notificationFilterPredicate
            #expect(predicate?.evaluate(with: "call") ?? true)
            for kind in MessageAlert.allCases {
                let content = UNMutableNotificationContent()
                content.sound = .default
                content.interruptionLevel = .timeSensitive
                content.badge = 7
                kind.apply(to: content, filter: rule)
                let allowed = rule.allows(kind)
                #expect((predicate?.evaluate(with: kind.criteria) ?? true) == allowed)
                #expect((content.sound != nil) == allowed)
                #expect(content.filterCriteria == kind.criteria)
                #expect(content.badge == 7)
                #expect(content.interruptionLevel == (allowed ? .timeSensitive : .passive))
            }
        }
        #expect(MessageAlert(direct: true, mention: true) == .mention)
        #expect(!MessageAlert.Filter.personal.allows(.group))
        #expect(MessageAlert.Filter.personal.allows(.direct))
        #expect(!MessageAlert.Filter.mentions.allows(.direct))
    }

    @Test func tenThousandMessagesUseOneTimerAndOneSummary() throws {
        let queue = MessageBursts()
        let key = MessageBursts.Key(owner: "owner", room: "room")
        for i in 0..<10_000 {
            let grouped = queue.collect(owner: key.owner, room: key.room, kind: .group, seconds: 10)
            if grouped != (i > 0) { Issue.record("Wrong first-alert boundary"); break }
        }
        #expect(queue.count == 1)
        let content = try #require(queue.finish(key))
        #expect(content.body == String(localized: "\(9999) more messages"))
        #expect(content.sound == nil)
        #expect(content.interruptionLevel == .passive)
        #expect(content.userInfo["userId"] as? String == key.owner)
        #expect(content.threadIdentifier == key.room)
        #expect(queue.count == 0)
        #expect(queue.finish(key) == nil)
    }

    @Test func lifecycleAndExemptions() {
        let q = MessageBursts()
        #expect(!q.collect(owner: nil, room: "a", kind: .direct, seconds: 5))
        #expect(!q.collect(owner: "u", room: "a", kind: .direct, seconds: 0))
        #expect(!q.collect(owner: "u", room: "a", kind: .mention, seconds: 5))
        #expect(q.count == 0)
        for owner in ["a","b"] {
            #expect(!q.collect(owner: owner, room: "a", kind: .group, seconds: 5))
            #expect(q.collect(owner: owner, room: "a", kind: .group, seconds: 5))
        }
        #expect(q.count == 2)
        q.remove(room: "a")
        #expect(q.count == 0)
        for i in 0...MessageBursts.capacity {
            #expect(!q.collect(owner: "u", room: String(i), kind: .direct, seconds: 30))
        }
        #expect(q.count == MessageBursts.capacity)
        q.clear()
        #expect(q.count == 0)
    }
}
