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
        return DeliveredNotifications.read(banners, before: synced, owner: me) { room, _ in rooms.contains(room) }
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
        // Read here, not confirmed: a message since can hide behind the zero.
        #expect(!summary { $0.isOptimisticallyCleared = true })
    }

    /// After an error the same service asks for the top of the list again.
    @Test func aRecoveredServiceHasOnlyTheTopOfTheList() {
        let answers = SyncAnswers(), service = answers.begin()
        for _ in 0..<4 { answers.count(from: service) }
        #expect(answers.given == 4)
        answers.count(from: service, startsOver: true)
        #expect(answers.given == 1)
        answers.count(from: service)
        #expect(answers.given == 2)
    }

    /// Asked only once the sync ran again, its first answer was missed, and
    /// the next can take half a minute.
    @Test func whatWasReadElsewhereIsKnownAtTheFirstAnswer() {
        let answers = SyncAnswers()
        var questions = SyncQuestions(), clock = synced
        func ask() { clock += 1; questions.ask(SyncQuestion(asked: clock, mark: answers.mark())) }
        // A cold launch.
        ask()
        #expect(questions.answered(answers.hasAnswered) == nil)
        var service = answers.begin()
        #expect(questions.answered(answers.hasAnswered) == nil)
        answers.count(from: service)
        #expect(questions.answered(answers.hasAnswered)?.asked == clock)
        questions.close(questions.open[0])
        // In front, something read elsewhere: the answer after the next.
        ask()
        answers.count(from: service)
        #expect(questions.answered(answers.hasAnswered) == nil)
        answers.count(from: service)
        #expect(questions.answered(answers.hasAnswered)?.asked == clock)
        questions.close(questions.open[0])
        // The server is lost, and a new service started.
        ask()
        service = answers.begin()
        answers.count(from: service)
        #expect(questions.answered(answers.hasAnswered)?.asked == clock)
        // Asked again before the answer: the old one still gets its own.
        questions = SyncQuestions()
        ask()
        let first = clock
        for _ in 0..<3 { answers.count(from: service); ask() }
        #expect(questions.open.count == 2 && questions.answered(answers.hasAnswered)?.asked == first)
        questions.close(questions.open[0])
        #expect(questions.open.map(\.asked) == [clock])
        for _ in 0..<2 { answers.count(from: service) }
        #expect(questions.answered(answers.hasAnswered)?.asked == clock)
        // The latest answers those before it.
        ask()
        for _ in 0..<2 { answers.count(from: service) }
        questions.close(questions.answered(answers.hasAnswered)!)
        #expect(questions.open.isEmpty)
    }

    /// A long list of rooms comes in several answers.
    @MainActor @Test func aRoomOlderThanTheBannerIsNotReadYet() {
        let summary = RelayInterface.RoomSummary(id: room, name: "Room")
        let sent = Date(timeIntervalSince1970: 500)
        #expect(!DeliveredNotifications.isRead(summary, sent: sent))
        summary.lastMessageTimestamp = sent - 60
        #expect(!DeliveredNotifications.isRead(summary, sent: sent))
        #expect(DeliveredNotifications.isRead(summary))
        summary.lastMessageTimestamp = sent
        #expect(DeliveredNotifications.isRead(summary, sent: sent))
        let banner = banner("b", ["metrixSent": sent.timeIntervalSince1970])
        var asked: Date?
        _ = DeliveredNotifications.read([banner], before: synced, owner: me) { asked = $1; return true }
        #expect(asked == sent)
        // A sender's clock that is ahead: no room would ever be as new.
        let early = self.banner("c", ["metrixSent": (synced + 3_600).timeIntervalSince1970])
        _ = DeliveredNotifications.read([early], before: synced, owner: me) { asked = $1; return true }
        #expect(asked == early.date)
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
        func tells(waited: Duration = PushWait.longest, watching: Bool = false, delivered: Bool = false, read: Bool = false,
                   mode: DefaultNotificationMode = .allMessages, mention: Bool = false) -> Bool {
            PushWait.tells(waited: waited, isWatching: watching, isDelivered: delivered, isRead: read,
                           mode: mode, isMention: mention)
        }
        #expect(tells())
        // Metrix was left before the push came.
        #expect(tells(waited: .milliseconds(300)))
        #expect(!tells(watching: true))
        #expect(!tells(delivered: true))
        #expect(!tells(read: true))
        // Suspended meanwhile: news from another visit.
        #expect(!tells(waited: .seconds(60)))
        // The room was silenced during the wait.
        #expect(!tells(mode: .mute, mention: true))
        #expect(!tells(mode: .mentionsAndKeywordsOnly))
        #expect(tells(mode: .mentionsAndKeywordsOnly, mention: true))
    }

    @MainActor @Test func theWaitEndsWhenTheRoomWasSeen() async {
        var looks = 0
        // Opened during the wait, and left again.
        #expect(await PushWait.wait(isWatching: { looks += 1; return looks == 2 }, hasLeft: { false }) == nil)
        #expect(looks == 2)
        let left = await PushWait.wait(isWatching: { false }, hasLeft: { true })
        #expect(left.map { $0 < .seconds(1) } == true)
        let full = await PushWait.wait(isWatching: { false }, hasLeft: { false })
        #expect(full.map { $0 >= PushWait.longest } == true)
    }

    @Test func aMessageReadDuringTheWaitIsNotToldOf() {
        func read(_ unread: UInt, cleared: TimeInterval? = nil, waited: Duration = PushWait.longest, counted: Bool = true) -> Bool {
            PushWait.isRead(unread: unread, clearedAt: cleared.map { synced + $0 }, arrived: synced, waited: waited, isCounted: counted)
        }
        #expect(read(0))
        #expect(read(0, cleared: 2, waited: .seconds(3)))
        #expect(!read(1))
        // Its count may still be on the way, or never come.
        #expect(!read(0, waited: .seconds(1)))
        #expect(!read(0, counted: false))
        // Cleared before it came: hidden, not read.
        #expect(!read(0, cleared: -1))
    }

    /// Whichever claims the message first is the one that shows it.
    @Test func neverTwoAlertsForOneMessage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wait = Double(PushWait.longest.components.seconds)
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
        // "New encrypted message" leaves the message itself to be shown, and a
        // push that cannot be read either knows of it.
        #expect(await MessageDelivery.reserveFromSync(owner: me, room: room, event: "$4", directory: directory,
                                                       provisional: true, now: 1_000) == .first)
        #expect(MessageDelivery.reserve(owner: me, room: room, event: "$4", directory: directory,
                                        provisional: true, now: 1_010) == .duplicate)
        #expect(MessageDelivery.reserve(owner: me, room: room, event: "$4", directory: directory,
                                        provisional: false, now: 1_010) == .upgrade)
        #expect(MessageDelivery.reserve(owner: me, room: room, event: "$4", directory: directory,
                                        provisional: true, now: 1_011) == .duplicate)
    }

    @Test func simultaneousPlaceholderAndDecryptionAlertOnlyOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = me, conversation = room
        for index in 0..<64 {
            let event = "$race-\(index)"
            async let sync = MessageDelivery.reserveFromSync(owner: owner, room: conversation, event: event,
                                                             directory: directory, provisional: true)
            let remote = Task.detached {
                MessageDelivery.reserve(owner: owner, room: conversation, event: event,
                                        directory: directory, provisional: false)
            }
            let (a, b) = await (sync, remote.value)
            #expect((a == .first && b == .upgrade) || (a == .duplicate && b == .first))
            #expect(!MessageDelivery.claim(owner: owner, room: conversation, event: event, directory: directory))
        }
    }

    @Test func onlySameAccountRoomAndEventAreDuplicates() {
        let receipt = MessageDelivery.token(owner: me, room: room, event: "$one")
        let generic = DeliveredNotifications.Delivered(id: "fallback", date: synced,
            content: content(["room_id": room, "event_id": "$one", MessageDelivery.provisionalKey: receipt]))
        let rows = [
            generic,
            banner("earlier", ["event_id": "$one"], age: 10),
            banner("decrypted", ["event_id": "$one"], age: 2),
            banner("retry", ["event_id": "$one", "metrixDuplicate": true], age: 1),
            banner("other-room", ["event_id": "$one", "roomId": "!other:x"]),
            banner("other-owner", ["event_id": "$one", "userId": "@other:x"]),
            banner("different", ["event_id": "$two"]),
            banner("call", ["event_id": "$one", "metrixCall": "incoming"]),
            banner("no-id"), banner("also-no-id")
        ]
        #expect(DeliveredNotifications.redundant(rows, owner: me) == ["earlier", "fallback", "retry"])
        #expect(DeliveredNotifications.redundant([generic], owner: me).isEmpty)
        #expect(DeliveredNotifications.redundant(rows, owner: "@other:x").isEmpty)
        #expect(DeliveredNotifications.redundant(rows, owner: "").isEmpty)
    }

    @Test func repeatedFallbackAndDistinctEventsInTheSameRoom() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func reserve(_ event: String, provisional: Bool) -> MessageDelivery.Decision {
            MessageDelivery.reserve(owner: me, room: room, event: event, directory: directory,
                                    provisional: provisional, now: 1_000)
        }
        #expect(reserve("$generic", provisional: true) == .first)
        #expect(reserve("$generic", provisional: true) == .duplicate)
        #expect(reserve("$generic", provisional: false) == .upgrade)
        #expect(reserve("$generic", provisional: false) == .duplicate)
        let events = (1...100).map { "$different-\($0)" }
        for event in events { #expect(reserve(event, provisional: false) == .first) }
        for event in events { #expect(reserve(event, provisional: false) == .duplicate) }
        let token = MessageDelivery.token(owner: me, room: room, event: "$generic")
        #expect(token != MessageDelivery.token(owner: "other", room: room, event: "$generic"))
        #expect(token != MessageDelivery.token(owner: me, room: "other", event: "$generic"))
        #expect(token != MessageDelivery.token(owner: me, room: room, event: "$different"))
    }

    // MARK: - Late pushes

    @Test func aPushForAReadMessageIsKnown() throws {
        var state = UnreadBadge.State()
        #expect(!state.isRead(room, eventId: "$a"))
        // Had, and nothing counted: the count may still be on its way.
        state.replace(counts: [:], countedEventIDs: [room: ["$a"]], readEventIDs: [room: []])
        #expect(!state.isRead(room, eventId: "$a"))
        state.replace(counts: [:], countedEventIDs: [room: ["$a"]], readEventIDs: [room: ["$a"]])
        #expect(state.isRead(room, eventId: "$a"))
        #expect(!state.isRead(room, eventId: "$unknown"))
        #expect(!state.isRead("!other:example.test", eventId: "$a"))
        // Kept for the next launch, which has not seen it.
        state = try PropertyListDecoder().decode(UnreadBadge.State.self, from: PropertyListEncoder().encode(state))
        state.replace(counts: [:], countedEventIDs: [:], readEventIDs: [room: []])
        #expect(state.isRead(room, eventId: "$a"))
        // The extension has counted a newer one there.
        var newer = state
        _ = newer.add(room, eventId: "$b", serverUnread: nil)
        #expect(!newer.isRead(room, eventId: "$a"))
        // Unread again, or no longer certain, though nothing is counted.
        state.replace(counts: [:], countedEventIDs: [room: ["$a", "$b"]])
        #expect(!state.isRead(room, eventId: "$a"))
    }

    /// Left on a slow network, Metrix has the rooms of the visit before.
    @Test func oldRoomsDoNotLowerTheNumber() {
        var pushed = UnreadBadge.State()
        for id in ["$a", "$b"] { _ = pushed.add(room, eventId: id, serverUnread: nil, now: synced) }
        func count(_ counts: [String: UInt] = [:], seen: [String] = [], answered: Date? = nil) -> Int? {
            var state = pushed
            state.replace(counts: counts, countedEventIDs: [room: seen], answered: answered)
            return state.counts?[room]
        }
        #expect(count() == 2)
        #expect(count(answered: synced - 1) == 2)
        #expect(count([room: 1], seen: ["$a"]) == 2)
        #expect(count([room: 5]) == 5)
        // The answer came after the push, or brought its message.
        #expect(count(answered: synced + 1) == nil)
        #expect(count([room: 1], seen: ["$b"]) == 1)
        // Read here: nothing to wait for.
        pushed.markRead(room)
        #expect(count() == nil)
    }

    /// Counts that an earlier version left are read as before.
    @Test func olderBadgeFilesAreRead() throws {
        struct Old: Codable { var counts = ["a": 2], events = ["a": ["$1"]] }
        let state = try PropertyListDecoder().decode(UnreadBadge.State.self, from: PropertyListEncoder().encode(Old()))
        #expect(state.counts == ["a": 2] && state.events == ["a": ["$1"]] && !state.isRead("a", eventId: "$1"))
    }

    @Test func aMessageIsCertainOnlyAfterItsCount() {
        var events = SettledEvents()
        events.note("$a", room: room, at: synced)
        events.note("$b", room: room, at: synced + 4)
        events.note("$a", room: room, at: synced + 4)
        #expect(events.ids(at: synced + 1) == [:])
        #expect(events.ids(at: synced + SettledEvents.settle) == [room: ["$a"]])
        #expect(events.ids(at: synced + 60) == [room: ["$a", "$b"]])
        for number in 0..<40 { events.note("$\(number)", room: room, at: synced) }
        #expect(events.ids(at: synced + 60)[room]?.count == 16)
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

    #if os(iOS)
    /// Signed in, but the banner is another account's, or nothing answers.
    @MainActor @Test func anActionThatCannotBeDoneIsReported() async {
        let service = MatrixService()
        service.authState = .loggedIn(userId: me)
        let actions = AppActions(), focus = ConversationFocus(), calls = CallManager()
        let coordinator = NotificationCoordinator()
        coordinator.start(matrixService: service, appActions: actions, focus: focus, callManager: calls, push: PushRegistration())
        for owner in [me, "@you:example.test"] {
            let banner = content(["roomId": room, "userId": owner])
            let reply = await coordinator.act(NotificationCoordinator.replyAction, reply: " On my way ", banner: banner)
            #expect(reply?.title == "Reply Not Sent", "\(owner)")
            let mark = await coordinator.act(NotificationCoordinator.markReadAction, reply: nil, banner: banner)
            #expect(mark?.title == "Not Marked as Read", "\(owner)")
            let empty = await coordinator.act(NotificationCoordinator.replyAction, reply: "  ", banner: banner)
            #expect(empty == nil)
            let tap = await coordinator.act(UNNotificationDefaultActionIdentifier, reply: nil, banner: banner)
            #expect(tap == nil)
        }
    }

    /// Before the network has its say: Metrix may be closed first.
    @MainActor @Test func signedOutOfPushAtOnce() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let push = PushRegistration(store: defaults)
        push.deviceToken = "00"
        push.signedOut()
        #expect(push.isSignedOut && push.deviceToken == nil)
        #expect(PushRegistration(store: defaults).isSignedOut)
        push.signedIn()
        #expect(!push.isSignedOut)
    }
    #endif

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

    /// What each target is built from, against what its manifest declares.
    /// Reads every source file, so not on the main actor, where others wait.
    @concurrent @Test nonisolated func manifestsDeclareWhatTheTargetsUse() async throws {
        let top = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let project = try String(contentsOf: top.appending(path: "Metrix.xcodeproj/project.pbxproj"), encoding: .utf8)
        /// Files of a shared folder that the project names for a target.
        func shared(_ folder: String, _ target: String) throws -> [String] {
            let start = try #require(project.range(of: "/* Exceptions for \"\(folder)\" folder in \"\(target)\" target */ = {"))
            let list = try #require(project[start.upperBound...].firstMatch(of: /membershipExceptions = \(([^)]*)\)/))
            return list.1.split(separator: "\n").map { $0.trimmingCharacters(in: [" ", "\t", ",", "\""]) }
                .filter { $0.hasSuffix(".swift") }.map { folder + "/" + $0 }
        }
        func sources(_ path: String) throws -> [URL] {
            let url = top.appending(path: path)
            if path.hasSuffix(".swift") { return [url] }
            let files = try #require(FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil))
            return files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        }
        let apis: [(name: String, pattern: String)] = [
            ("UserDefaults", #"UserDefaults|@AppStorage|@SceneStorage"#),
            ("SystemBootTime", #"systemUptime|mach_absolute_time"#),
            ("FileTimestamp", #"attributesOfItem|reationDateKey|odificationDateKey|\bf?l?stat\("#),
            ("DiskSpace", #"volumeAvailableCapacity|volumeTotalCapacity|systemFreeSize|systemSize\b|\bf?statv?fs\("#),
            ("ActiveKeyboards", #"activeInputModes"#),
        ]
        func used(_ paths: [String]) throws -> Set<String> {
            var found = Set<String>()
            for file in try paths.flatMap(sources) {
                let text = try String(contentsOf: file, encoding: .utf8)
                for api in apis where text.range(of: api.pattern, options: .regularExpression) != nil { found.insert(api.name) }
            }
            return found
        }
        func declared(_ path: String) throws -> [String: [String]] {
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
        let notifications = try shared("Metrix", "MetrixNotifications") + shared("RelayKit", "MetrixNotifications")
        #expect(notifications.contains("Metrix/Utilities/BannerSupport.swift"))
        let targets: [(folder: String, paths: [String])] = [
            ("iOS/Metrix", ["iOS/Metrix", "Metrix", "Packages/RelayInterface/Sources", "Packages/OpusCodec/Sources"]),
            ("iOS/MetrixNotifications", ["iOS/MetrixNotifications"] + notifications),
            // The whole Mac folder: more than the target takes, never less.
            ("iOS/MetrixShare", ["iOS/MetrixShare", "MetrixShareExtension"]),
            ("RelayKit", ["RelayKit"]),
        ]
        for target in targets {
            let manifest = try declared(target.folder + "/PrivacyInfo.xcprivacy")
            let used = try used(target.paths)
            #expect(!used.isEmpty)
            #expect(used.subtracting(manifest.keys) == [], "\(target.folder)")
            #expect(manifest.values.allSatisfy { !$0.isEmpty }, "\(target.folder)")
        }
        // No manifest, and no need of one so far.
        #expect(try used(["iOS/MetrixWidgets"]) == [])
        #expect(try declared("iOS/Metrix/PrivacyInfo.xcprivacy")["SystemBootTime"] == ["35F9.1"])
    }
}
