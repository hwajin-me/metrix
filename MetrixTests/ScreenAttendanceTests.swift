import AppKit
import Foundation
import Testing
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
