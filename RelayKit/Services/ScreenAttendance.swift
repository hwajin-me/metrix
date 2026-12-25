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
        app: .default, session: { CGSessionCopyCurrentDictionary() as? [String: Any] },
        input: { heard in
            let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) {
                heard()
                return $0
            }
            return { monitor.map(NSEvent.removeMonitor) }
        })

    /// Posted to the default center when ``isAttended`` changes.
    public nonisolated static let didChange = Notification.Name("MetrixScreenAttendanceDidChange")

    nonisolated static let locked = Notification.Name("com.apple.screenIsLocked")
    nonisolated static let unlocked = Notification.Name("com.apple.screenIsUnlocked")

    private var isLocked = false {
        didSet {
            if isLocked { left = now() }
            if isLocked != oldValue { announce() }
        }
    }
    private var isSwitchedAway = false {
        didSet {
            if isSwitchedAway { left = now() }
            if isSwitchedAway != oldValue { announce() }
        }
    }
    public var isAttended: Bool { !isLocked && !isSwitchedAway }

    @ObservationIgnored private let session: () -> [String: Any]?
    /// Clicks and keys in this app, listened to only while nobody seems there.
    @ObservationIgnored private let input: (@escaping () -> Void) -> () -> Void
    @ObservationIgnored private var stopListening: (() -> Void)?
    /// When the screen was last said to be locked, or the session left.
    @ObservationIgnored private var left: ContinuousClock.Instant?
    @ObservationIgnored private let now: () -> ContinuousClock.Instant

    /// The centers, the window server's word, the input and the clock are others in tests.
    init(screen: NotificationCenter, workspace: NotificationCenter, app: NotificationCenter,
         session: @escaping () -> [String: Any]?, input: @escaping (@escaping () -> Void) -> () -> Void = { _ in {} },
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.session = session
        self.input = input
        self.now = now
        super.init()
        // Opened at login the app may start behind a lock.
        let words = session()
        isLocked = Self.isLocked(words)
        isSwitchedAway = Self.isSwitchedAway(words)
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
        app.addObserver(self, selector: #selector(check), name: NSWindow.didBecomeKeyNotification, object: nil)
        listen()
    }

    @objc private func lock() { isLocked = true }
    @objc private func unlock() { isLocked = false }
    @objc private func leave() { isSwitchedAway = true }
    @objc private func comeBack() { isSwitchedAway = false }

    /// A missed word of the unlocking must not leave everything unread. Only
    /// that way: the window server may still say locked just after it. As it
    /// may say unlocked just after the locking, it is not asked then.
    @objc private func check() {
        if let left, now() - left < .seconds(3) { return }
        guard !isAttended, let words = session() else { return }
        if !Self.isLocked(words) { isLocked = false }
        if !Self.isSwitchedAway(words) { isSwitchedAway = false }
    }

    private static func isLocked(_ session: [String: Any]?) -> Bool { session?["CGSSessionScreenIsLocked"] as? Bool == true }
    private static func isSwitchedAway(_ session: [String: Any]?) -> Bool { session?[kCGSessionOnConsoleKey as String] as? Bool == false }

    private func announce() {
        listen()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// The app may stay active and its window key all the while: whoever
    /// clicks or types here is there.
    private func listen() {
        if isAttended {
            stopListening?()
            stopListening = nil
        } else if stopListening == nil {
            stopListening = input { [weak self] in self?.check() }
        }
    }
}
#endif
