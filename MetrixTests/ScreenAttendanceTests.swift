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

    private func attendance() -> ScreenAttendance {
        ScreenAttendance(screen: screen, workspace: workspace, app: app, session: { [session] in session.words })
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
                                          input: { heard = $0; return { heard = nil } })
        // Nobody listens while nothing is wrong.
        #expect(heard == nil)
        lock()
        session.words = ["CGSSessionScreenIsLocked": true]
        heard?()
        #expect(!attendance.isAttended && heard != nil)
        // The word of the unlocking was missed; the app was active all along.
        session.words = [kCGSessionOnConsoleKey as String: true]
        heard?()
        #expect(attendance.isAttended && heard == nil)
        lock()
        app.post(name: NSWindow.didBecomeKeyNotification, object: nil)
        #expect(attendance.isAttended)
    }

    @Test func bannersThatWaitGoToTheSystemWhenTheMacLocks() {
        let attendance = attendance()
        var posted: [String] = []
        let banners = InAppBanners(attendance: attendance, post: { posted.append($0.content.threadIdentifier) })
        defer { banners.clear() }
        let window = UUID()
        banners.register(window, open: { _ in }, eligible: { _ in true })
        banners.setActive(window, true)
        for room in ["!a:x", "!b:x", "!c:x"] {
            banners.enqueue(InAppMessage(roomId: room, title: "A", body: "Hi", pictureName: "", pictureURL: nil,
                                         pictureID: nil, isMention: false))
        }
        #expect(banners.current?.roomId == "!a:x")
        lock()
        #expect(posted == ["!b:x", "!c:x"])
        #expect(banners.current == nil && banners.isCovered)
        unlock()
        #expect(!banners.isCovered && posted.count == 2)
    }

    /// The fully-read marker, for a locked screen and an unfocused window alike.
    @Test func whatCameIntoViewUnseenIsReadLater() {
        let order = ["$1", "$2", "$3", "$4"]
        func later(_ a: String, _ b: String) -> String? { order.last { $0 == a || $0 == b } }
        var progress = FullyReadProgress()
        func sees(_ event: String, isWatched: Bool, canSend: Bool = true) -> Bool {
            progress.sees(event, isWatched: isWatched, canSend: canSend, later: later)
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
