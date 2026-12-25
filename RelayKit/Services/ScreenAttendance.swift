#if os(macOS)
import AppKit
import Observation

/// Whether anybody can see this Mac's windows. A window stays the key one, and
/// its app may stay active, behind a locked screen and while another person
/// uses the Mac: what comes in then has not been read, and nobody is there.
/// See docs/contracts/MACOS-LIFECYCLE-001.md.
@Observable
@MainActor
public final class ScreenAttendance: NSObject {
    public static let shared = ScreenAttendance(
        screen: DistributedNotificationCenter.default(), workspace: NSWorkspace.shared.notificationCenter,
        app: .default, session: { CGSessionCopyCurrentDictionary() as? [String: Any] })

    /// Posted to the default center when ``isAttended`` changes.
    public nonisolated static let didChange = Notification.Name("MetrixScreenAttendanceDidChange")

    nonisolated static let locked = Notification.Name("com.apple.screenIsLocked")
    nonisolated static let unlocked = Notification.Name("com.apple.screenIsUnlocked")

    private var isLocked = false {
        didSet { if isLocked != oldValue { announce() } }
    }
    private var isSwitchedAway = false {
        didSet { if isSwitchedAway != oldValue { announce() } }
    }
    public var isAttended: Bool { !isLocked && !isSwitchedAway }

    @ObservationIgnored private let session: () -> [String: Any]?

    /// The centers and the window server's word are others in tests.
    init(screen: NotificationCenter, workspace: NotificationCenter, app: NotificationCenter,
         session: @escaping () -> [String: Any]?) {
        self.session = session
        super.init()
        // Opened at login the app may start behind a lock.
        let now = session()
        isLocked = Self.isLocked(now)
        isSwitchedAway = Self.isSwitchedAway(now)
        for (name, action) in [(Self.locked, #selector(lock)), (Self.unlocked, #selector(unlock))] {
            // Otherwise held back while the app is not active.
            if let distributed = screen as? DistributedNotificationCenter {
                distributed.addObserver(self, selector: action, name: name, object: nil, suspensionBehavior: .deliverImmediately)
            } else {
                screen.addObserver(self, selector: action, name: name, object: nil)
            }
        }
        workspace.addObserver(self, selector: #selector(leave), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(comeBack), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        app.addObserver(self, selector: #selector(check), name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func lock() { isLocked = true }
    @objc private func unlock() { isLocked = false }
    @objc private func leave() { isSwitchedAway = true }
    @objc private func comeBack() { isSwitchedAway = false }

    /// A missed word of the unlocking must not leave everything unread. Only
    /// that way: the window server may still say locked just after it.
    @objc private func check() {
        guard !isAttended, let now = session() else { return }
        if !Self.isLocked(now) { isLocked = false }
        if !Self.isSwitchedAway(now) { isSwitchedAway = false }
    }

    private static func isLocked(_ session: [String: Any]?) -> Bool { session?["CGSSessionScreenIsLocked"] as? Bool == true }
    private static func isSwitchedAway(_ session: [String: Any]?) -> Bool { session?[kCGSessionOnConsoleKey as String] as? Bool == false }

    private func announce() { NotificationCenter.default.post(name: Self.didChange, object: self) }
}
#endif
