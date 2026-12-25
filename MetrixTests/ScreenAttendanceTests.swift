import AppKit
import Foundation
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
            progress.sees(event, in: ["$1", "$2", "$3", "$4", "$5"], isLive: true, isWatched: isWatched, canSend: canSend)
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
            progress.sees(event, in: rows, isLive: isLive, isWatched: isWatched, canSend: true)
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
