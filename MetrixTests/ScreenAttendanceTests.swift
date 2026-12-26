import AppKit
import Foundation
import RelayInterface
import Testing
import UserNotifications
@testable import Metrix
@testable import RelayKit

/// docs/contracts/MACOS-LIFECYCLE-001.md: a locked screen and another
/// person's session, told by the test's own notification centers.
@MainActor
struct ScreenAttendanceTests {
    private let screen = NotificationCenter(), workspace = NotificationCenter(), app = NotificationCenter()

    private final class Session { var words: [String: Any]? }
    private let session = Session()

    private final class Clock { var now = ContinuousClock.now }
    private let clock = Clock()

    private func attendance() -> ScreenAttendance {
        ScreenAttendance(screen: screen, workspace: workspace, app: app, session: { [session] in session.words },
                         now: { [clock] in clock.now })
    }

    private func lock() { screen.post(name: ScreenAttendance.locked, object: nil) }
    private func unlock() { screen.post(name: ScreenAttendance.unlocked, object: nil) }
    private func leave() { workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil) }
    private func comeBack() { workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil) }
    private func activate() { app.post(name: NSApplication.didBecomeActiveNotification, object: nil) }

    @Test func nobodySeesALockedScreen() {
        let attendance = attendance()
        #expect(attendance.isAttended)
        lock()
        #expect(!attendance.isAttended)
        unlock()
        #expect(attendance.isAttended)
    }

    @Test func nobodySeesASessionSwitchedAwayFrom() {
        let attendance = attendance()
        leave()
        #expect(!attendance.isAttended)
        // Back, but at the password: both have to be over.
        lock()
        comeBack()
        #expect(!attendance.isAttended)
        unlock()
        #expect(attendance.isAttended)
    }

    @Test func anAppStartedBehindALockKnowsIt() {
        session.words = ["CGSSessionScreenIsLocked": true, kCGSessionOnConsoleKey as String: true]
        #expect(!attendance().isAttended)
        session.words = [kCGSessionOnConsoleKey as String: false]
        #expect(!attendance().isAttended)
        session.words = [kCGSessionOnConsoleKey as String: true]
        #expect(attendance().isAttended)
    }

    @Test func aMissedUnlockingIsMadeUpFor() {
        let attendance = attendance()
        lock()
        clock.now += .seconds(5)
        // Nobody knows better: it stays locked.
        activate()
        #expect(!attendance.isAttended)
        session.words = ["CGSSessionScreenIsLocked": true]
        activate()
        #expect(!attendance.isAttended)
        session.words = [kCGSessionOnConsoleKey as String: true]
        activate()
        #expect(attendance.isAttended)
        // The window server lags behind: its old word locks nothing.
        session.words = ["CGSSessionScreenIsLocked": true]
        activate()
        #expect(attendance.isAttended)
    }

    @Test func whoeverTypesOrTakesAWindowIsThere() {
        var heard: (() -> Void)?
        let attendance = ScreenAttendance(screen: screen, workspace: workspace, app: app, session: { [session] in session.words },
                                          input: { heard = $0; return { heard = nil } }, now: { [clock] in clock.now })
        // Nobody listens while nothing is wrong.
        #expect(heard == nil)
        // The window server lags behind: its old word undoes no lock.
        session.words = [kCGSessionOnConsoleKey as String: true]
        lock()
        heard?()
        #expect(!attendance.isAttended && heard != nil)
        clock.now += .seconds(5)
        session.words = ["CGSSessionScreenIsLocked": true]
        heard?()
        #expect(!attendance.isAttended && heard != nil)
        // The word of the unlocking was missed; the app was active all along.
        session.words = [kCGSessionOnConsoleKey as String: true]
        heard?()
        #expect(attendance.isAttended && heard == nil)
        lock()
        clock.now += .seconds(5)
        app.post(name: NSWindow.didBecomeKeyNotification, object: nil)
        #expect(attendance.isAttended)
    }

    @Test func bannersGoToTheSystemWhenTheMacLocks() {
        let attendance = attendance()
        var posted: [UNNotificationContent] = []
        let banners = InAppBanners(attendance: attendance, post: { posted.append($0.content) })
        defer { banners.clear() }
        let window = UUID()
        banners.register(window, open: { _ in }, eligible: { _ in true })
        banners.setActive(window, true)
        func arrive(_ rooms: String...) {
            for room in rooms {
                banners.enqueue(InAppMessage(roomId: room, title: "A", body: "Hi", pictureName: "", pictureURL: nil,
                                             pictureID: nil, isMention: false))
            }
        }
        arrive("!a:x", "!b:x", "!c:x")
        #expect(banners.current?.roomId == "!a:x")
        lock()
        // Nobody may have seen the one that showed: it waits in the list, quietly.
        #expect(posted.map(\.threadIdentifier) == ["!a:x", "!b:x", "!c:x"])
        #expect(posted.first?.interruptionLevel == .passive && posted.last?.interruptionLevel == .active)
        #expect(banners.current == nil && banners.isCovered)
        // The window goes too: none is posted twice.
        banners.setActive(window, false)
        unlock()
        #expect(!banners.isCovered && posted.count == 3)
        // Somebody had the pointer on this one.
        banners.setActive(window, true)
        arrive("!d:x")
        banners.hold(true)
        lock()
        #expect(posted.count == 3 && banners.current == nil)
    }

    /// From the lock to what the system is told: the delegate has the last word.
    @Test func aBannerHandedOverReachesTheList() throws {
        let attendance = attendance()
        var posted: [UNNotificationContent] = []
        let banners = InAppBanners(attendance: attendance, post: { posted.append($0.content) })
        defer { banners.clear() }
        let window = UUID(), me = "@me:x"
        banners.register(window, open: { _ in }, isRead: { $0.roomId == "!read:x" }, eligible: { _ in true })
        banners.setActive(window, true)
        for room in ["!a:x", "!b:x", "!read:x"] {
            banners.enqueue(InAppMessage(roomId: room, title: "A", body: "Hi", pictureName: "", pictureURL: nil,
                                         pictureID: nil, isMention: false, owner: me))
        }
        lock()
        // Read on another device meanwhile, one is not told of again.
        try #require(posted.map(\.threadIdentifier) == ["!a:x", "!b:x"])
        for content in posted {
            #expect(ForegroundPresentation.mayShowOnMac(
                owner: content.userInfo["userId"] as? String, account: me, isCall: false,
                limit: content.userInfo[NotificationPreview.limitKey] as? String, isAppActive: false))
        }
        #expect(ForegroundPresentation.onMac(posted[0], isAttended: false) == [.list])
        #expect(ForegroundPresentation.onPhone(posted[0]) == [.list])
        #expect(ForegroundPresentation.onPhone(posted[0], isSilenced: true) == [.list])
        // Never shown before, the next one still shows, and stays in the list.
        #expect(ForegroundPresentation.onMac(posted[1], isAttended: false) == [.banner, .list, .sound])
        #expect(ForegroundPresentation.onPhone(posted[1]) == [.banner, .list, .sound])
        // The conversation in view only sounds.
        let watched = UNMutableNotificationContent()
        watched.interruptionLevel = .passive
        #expect(ForegroundPresentation.onMac(watched, isAttended: true) == [.sound] && ForegroundPresentation.onPhone(watched) == [.sound])
        #expect(ForegroundPresentation.onPhone(watched, isSilenced: true) == [])
        #expect(ForegroundPresentation.onPhone(watched, isRedacted: true) == [.list])
    }

    @Test func whatComesBehindTheLockStaysInTheList() {
        let message = UNMutableNotificationContent()
        #expect(ForegroundPresentation.onMac(message, isAttended: true) == [.banner, .sound])
        #expect(ForegroundPresentation.onMac(message, isAttended: false) == [.banner, .list, .sound])
        message.interruptionLevel = .passive
        #expect(ForegroundPresentation.onMac(message, isAttended: false) == [.list, .sound])
    }

    @Test func inAppRetryDoesNotCountTwiceOrReplaceADecryptedMessage() {
        let attendance = attendance()
        let banners = InAppBanners(attendance: attendance, post: { _ in })
        defer { banners.clear() }
        let window = UUID()
        banners.register(window, open: { _ in }, eligible: { _ in true })
        banners.setActive(window, true)
        func message(_ id: String, placeholder: Bool = false) -> InAppMessage {
            InAppMessage(roomId: "!room:x", title: "A", body: "same text", pictureName: "", pictureURL: nil,
                         pictureID: nil, isMention: false, playsSound: false, owner: "@me:x", eventId: id,
                         placeholderID: placeholder ? "utd-!room:x" : nil)
        }
        let real = message("$one")
        banners.enqueue(message("$one", placeholder: true))
        banners.enqueue(real)
        banners.enqueue(message("$one"))
        banners.enqueue(message("$one", placeholder: true))
        #expect(banners.current?.id == real.id && banners.current?.count == 1)
        banners.enqueue(message("$two"))
        #expect(banners.current?.eventId == "$two" && banners.current?.count == 2)
    }

    @Test func delayedActionsStayWithTheirBannerAndDraftsAreNotReplaced() throws {
        let banners = InAppBanners(attendance: attendance(), post: { _ in })
        defer { banners.clear() }
        let window = UUID()
        banners.register(window, open: { _ in }, isRead: { _ in false }, eligible: { _ in true })
        banners.setActive(window, true)
        func message(_ body: String, mention: Bool = false, root: String? = nil) -> InAppMessage {
            InAppMessage(roomId: "!room:x", title: "A", body: body, pictureName: "", pictureURL: nil,
                         pictureID: nil, isMention: mention, playsSound: false, owner: "@me:x",
                         isInThread: root != nil, threadRoot: root)
        }
        let first = message("one", root: "$one"), next = message("two"), third = message("three", root: "$three")
        banners.enqueue(first)
        #expect(banners.isCurrent(first, in: window))
        banners.enqueue(next)
        #expect(!banners.isCurrent(first, in: window))
        #expect(!banners.isCurrent(next, in: UUID()))
        #expect(banners.current?.replyTarget == .room && banners.current?.includesThread == true)
        banners.hold(true)
        banners.enqueue(third)
        #expect(banners.isCurrent(next, in: window))
        banners.dismiss()
        #expect(!banners.isCurrent(next, in: window))
        #expect(banners.current?.replyTarget == .thread("$three"))
        let mention = message("mention", mention: true, root: "$mention")
        #expect(mention.merging(next).replyTarget == .thread("$mention"))
        #expect(mention.merging(third).replyTarget == .thread("$mention"))
        #expect(first.merging(third).replyTarget == .thread("$three"))
    }

    /// The room's count says nothing of a thread, or of what is not decrypted.
    @Test func aBannerOutsideTheRoomsCountIsNotTakenForRead() throws {
        let attendance = attendance()
        var posted: [UNNotificationRequest] = []
        let banners = InAppBanners(attendance: attendance, post: { posted.append($0) })
        defer { banners.clear() }
        let window = UUID(), me = "@me:x"
        banners.register(window, open: { _ in }, isRead: { _ in true }, eligible: { _ in true })
        banners.setActive(window, true)
        func arrive(_ room: String, isInThread: Bool = false, placeholderID: String? = nil) {
            banners.enqueue(InAppMessage(roomId: room, title: "A", body: "Hi", pictureName: "", pictureURL: nil, pictureID: nil,
                                         isMention: false, owner: me, isInThread: isInThread, placeholderID: placeholderID))
        }
        arrive("!read:x")
        arrive("!thread:x", isInThread: true)
        // A message beside the thread does not make its reply read.
        arrive("!thread:x")
        arrive("!utd:x", placeholderID: "utd-!utd:x")
        lock()
        try #require(posted.map(\.content.threadIdentifier) == ["!thread:x", "!utd:x"])
        // The message takes the placeholder's place once it is decrypted.
        #expect(posted[1].identifier == "utd-!utd:x")
        #expect(posted[0].content.quickReplyTarget == .room)
        #expect(posted[1].content.quickReplyTarget == .unavailable)
        // Nor does the sweep of read rooms take them, but it would another.
        let plain = UNMutableNotificationContent()
        plain.userInfo = ["roomId": "!read:x", "userId": me]
        let delivered = posted.map { DeliveredNotifications.Delivered(id: $0.identifier, date: .distantPast, content: $0.content) }
            + [.init(id: "room-!read:x-1", date: .distantPast, content: plain)]
        #expect(DeliveredNotifications.read(delivered, before: .now, owner: me) { _, _ in true } == ["room-!read:x-1"])
        #expect(DeliveredNotifications.placeholder("private-utd-!a:x") == "utd-!a:x")
        // Once it is readable, both the placeholder and its shorter copy go.
        #expect(DeliveredNotifications.names(of: "utd-!a:x") == ["utd-!a:x", "private-utd-!a:x"])
        #expect(DeliveredNotifications.placeholder("room-!a:x-1") == nil)
    }

    /// A Focus that goes by the text was asked when the message came.
    @Test func aBannerHandedOverPassesTheFocusItPassed() throws {
        let suite = "HandedOver-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let intent = MessageFocusIntent()
        intent.alerts = .standard
        intent.messageContains = "release"
        MessageFilterSettings.record(.standard, id: nil, in: store, conditions: intent.conditions)
        let rule = MessageFilterSettings.resolve(in: store, lists: [])
        _ = MessageFocusIntent.apply(rule.type, id: rule.id, list: rule.list, in: store, conditions: rule.conditions)
        let revision = try #require(store.string(forKey: FocusAudience.revisionKey))
        let attendance = attendance()
        var posted: [UNNotificationContent] = []
        let banners = InAppBanners(attendance: attendance, post: { posted.append($0.content) })
        defer { banners.clear() }
        let window = UUID()
        banners.register(window, open: { _ in }, eligible: { _ in true })
        banners.setActive(window, true)
        banners.enqueue(InAppMessage(roomId: "!a:x", title: "A", body: "Hi", pictureName: "", pictureURL: nil,
                                     pictureID: nil, isMention: false, focusRevision: revision))
        lock()
        let content = try #require(posted.first)
        // As the iPhone's delegate asks, which has no text to go by.
        for shown in [content, NotificationPreview.nothing.limitedContent(content)] {
            #expect(MessageAlert.group.allowsDelivery(in: store, owner: "@me:x", sender: "@a:x", room: "!a:x",
                                                      checkedRevision: shown.userInfo[FocusAudience.matchedKey] as? String))
        }
        #expect(!MessageAlert.group.allowsDelivery(in: store, owner: "@me:x", sender: "@a:x", room: "!a:x", checkedRevision: nil))
    }

    /// An iPhone that locks itself, with the banner on its screen.
    @Test func theBannerThatShowsIsNotLostWithItsWindow() {
        var posted: [String] = []
        let banners = InAppBanners(attendance: attendance(), post: { posted.append($0.content.threadIdentifier) })
        defer { banners.clear() }
        let window = UUID()
        banners.register(window, open: { _ in }, eligible: { _ in true })
        banners.setActive(window, true)
        banners.enqueue(InAppMessage(roomId: "!a:x", title: "A", body: "Hi", pictureName: "", pictureURL: nil,
                                     pictureID: nil, isMention: false))
        banners.setActive(window, false)
        banners.isCovered = true
        #expect(posted == ["!a:x"])
    }

    /// The fully-read marker, for a locked screen and an unfocused window alike.
    @Test func whatCameIntoViewUnseenIsReadLater() {
        var progress = FullyReadProgress()
        func sees(_ event: String, isWatched: Bool, canSend: Bool = true) -> Bool {
            progress.sees(event, in: ["$1", "$2", "$3", "$4", "$5"], end: "$5", isWatched: isWatched, canSend: canSend)
        }
        #expect(sees("$1", isWatched: true))
        progress.wasSent("$1")
        #expect(progress.pending == nil)
        #expect(!sees("$2", isWatched: false))
        #expect(!sees("$3", isWatched: false))
        // Never backward.
        #expect(!sees("$2", isWatched: false))
        #expect(progress.pending == "$3")
        #expect(sees("$3", isWatched: true))
        progress.wasSent("$3")
        #expect(!sees("$2", isWatched: true))
        #expect(!sees("$4", isWatched: true, canSend: false))
        #expect(progress.pending == "$4" && progress.sent == "$3")
    }

    @Test(arguments: [true, false]) func aJumpToAnOldMessageDoesNotMoveTheMarkerBack(isSent: Bool) {
        var progress = FullyReadProgress()
        func sees(_ event: String, in rows: [String], isLive: Bool, isWatched: Bool = true) -> Bool {
            progress.sees(event, in: rows, end: isLive ? "$9" : nil, isWatched: isWatched, canSend: true)
        }
        let old = ["$1", "$2", "$3"]
        // Nothing read yet: an old message says nothing of where the marker is.
        #expect(!sees("$2", in: old, isLive: false))
        #expect(sees("$8", in: ["$7", "$8", "$9"], isLive: true, isWatched: isSent) == isSent)
        if isSent { progress.wasSent("$8") }
        let before = progress
        // Around the old message what was read is not loaded.
        for event in old { #expect(!sees(event, in: old, isLive: false)) }
        // Nor may it be in the live rows: taken away, or long ago.
        #expect(!sees("$7", in: ["$7", "$9"], isLive: true))
        #expect(progress == before)
        // What still waits is sent from anywhere, and the end is always further.
        if !isSent { #expect(sees("$8", in: old, isLive: false)) }
        #expect(sees("$9", in: ["$7", "$9", "local"], isLive: true))
    }

    private func message(_ n: Int, _ kind: TimelineMessage.Kind = .text) -> TimelineMessage {
        TimelineMessage(id: "$\(n)", senderID: "@a:x", body: "x", timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)),
                        isOutgoing: false, kind: kind)
    }

    /// Every row comes into view, and what is to be sent is sent at once.
    private func show(_ messages: [TimelineMessage], hidesJoins: Bool = false, to progress: inout FullyReadProgress) -> [String] {
        let visible = messages.filter { !hidesJoins || $0.kind != .membership }
        let rows = MessageRowBuilder.buildRows(for: visible, hasReachedStart: false, receiptSource: messages)
        var sent: [String] = []
        for row in rows + rows.reversed()
        where progress.sees(row, drawn: rows, of: messages, isLive: true, isWatched: true, canSend: true) {
            guard let event = progress.pending else { continue }
            sent.append(event)
            progress.wasSent(event)
        }
        return sent
    }

    @Test func eventsWithoutARowDoNotHideTheEnd() {
        let joins = (2...7).map { message($0, .membership) }
        for hidesJoins in [false, true] {
            var progress = FullyReadProgress()
            progress.wasSent("$gone")
            #expect(show([message(1)] + joins, hidesJoins: hidesJoins, to: &progress) == [hidesJoins ? "$1" : "$7"])
        }
    }

    @Test func aRowThatIsFoldedAwayTakesNothingBack() {
        // A fourth join folds the three before it.
        var folded = FullyReadProgress()
        let joins = (2...5).map { message($0, .membership) }
        #expect(show([message(1)] + joins.dropLast(), to: &folded).last == "$4")
        #expect(show([message(1)] + joins, to: &folded) == ["$5"])
        // Older history makes a group longer at its beginning.
        var extended = FullyReadProgress()
        let group = (10...13).map { message($0, .membership) }
        #expect(show(group, to: &extended) == ["$13"])
        #expect(show((4...9).map { message($0, .membership) } + group, to: &extended).isEmpty)
        // The last one read is hidden in the settings.
        var hidden = FullyReadProgress()
        let last = [message(1), message(2, .membership)]
        #expect(show(last, to: &hidden).last == "$2")
        #expect(show(last, hidesJoins: true, to: &hidden).isEmpty)
        #expect(show(last + [message(3)], hidesJoins: true, to: &hidden) == ["$3"])
    }

    @Test func aChangeIsToldOnce() async {
        let attendance = attendance()
        await confirmation(expectedCount: 2) { told in
            let observer = NotificationCenter.default.addObserver(forName: ScreenAttendance.didChange, object: attendance, queue: nil) { _ in told() }
            lock(); lock()
            unlock()
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
