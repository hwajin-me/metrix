import SwiftUI
import UserNotifications
import RelayKit
import RelayInterface
#if os(macOS)
import AppKit
#endif

@MainActor
enum NotificationPriority {
    typealias Session = NotificationRouting.Session
    static let store = UserDefaults(suiteName: AppGroup.identifier)
    static var current: Session?
    private static var lastCloudWrite: (key: String, date: Double)?
    private static let source: UInt64 = {
        let key = "routing.installation"
        if let raw = UserDefaults.standard.string(forKey: key), let value = UInt64(raw) { return value }
        let value = UInt64.random(in: 1 ... .max)
        UserDefaults.standard.set(String(value), forKey: key)
        return value
    }()

    /// Supersede cached Bonjour evidence as well as the iCloud record.
    static func clear() {
        let saved = store?.data(forKey: Session.key).flatMap { try? JSONDecoder().decode(Session.self, from: $0) }
        guard let previous = current ?? saved else { return }
        let withdrawal = NotificationRouting.Pulse(
            policy: .init(mode: .both, idle: 60, grace: 60), mobile: previous.pulse.mobile,
            sent: Date.now.timeIntervalSince1970, lastActive: 0, acceptsPush: false, source: previous.pulse.source)
        current = Session(account: previous.account, channel: previous.channel, pulse: withdrawal, nearby: previous.nearby)
        if let record = try? JSONEncoder().encode(withdrawal) {
            NSUbiquitousKeyValueStore.default.set(record, forKey: previous.localKey)
        }
        NearbyDevices.shared.sharePriority()
        store?.removeObject(forKey: previous.peerKey)
        store?.removeObject(forKey: Session.key)
        current = nil
    }

    #if os(macOS)
    static func suspend() {
        guard current != nil else { return }
        clear()
        NSUbiquitousKeyValueStore.default.synchronize()
    }
    #endif

    static func publish(account: String, policy: NotificationRouting, registered: Bool, channel: String, lastActive: Double? = nil, isLast: Bool = false) {
        let now = Date.now.timeIntervalSince1970
        #if os(macOS)
        let mobile = false
        let inputs: [CGEventType] = [.mouseMoved, .keyDown, .scrollWheel, .leftMouseDown, .rightMouseDown,
                                     .leftMouseDragged, .rightMouseDragged, .flagsChanged, .otherMouseDown]
        let idle = inputs.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? now
        let active = max(0, now - idle)
        #else
        let mobile = true
        let active = min(lastActive ?? now, now)
        #endif
        let pulse = NotificationRouting.Pulse(policy: policy, mobile: mobile, sent: now,
                                               lastActive: active, acceptsPush: registered, source: source)
        let session = Session(account: account, channel: channel, pulse: pulse, nearby: NearbyDevices.shared.isOn)
        guard let store, let record = try? JSONEncoder().encode(pulse) else { return }
        let previous = current
        current = session
        #if os(iOS)
        guard let data = try? JSONEncoder().encode(session) else { return }
        store.set(data, forKey: Session.key)
        #endif
        // Once the Mac is idle the phone already alerts by default.
        func isResting(_ pulse: NotificationRouting.Pulse) -> Bool {
            !mobile && policy.mode != .mobile && policy.valid && pulse.sent - pulse.lastActive >= Double(policy.idle)
        }
        let resting = isResting(pulse)
        let wasResting = previous.map { isResting($0.pulse) } ?? false
        let changed = previous?.pulse.policy != policy || previous?.pulse.acceptsPush != registered || resting != wasResting
        let isDue = lastCloudWrite.map { $0.key != session.localKey || now - $0.date >= policy.cloudInterval - 1 } ?? true
        if isLast || changed || (!resting && isDue) {
            lastCloudWrite = (session.localKey, now)
            NSUbiquitousKeyValueStore.default.set(record, forKey: session.localKey)
        }
        NearbyDevices.shared.sharePriority()
    }

    static func receive(_ pulse: NotificationRouting.Pulse, account: String) {
        guard let current, current.account == account, current.nearby,
              current.pulse.mobile != pulse.mobile, pulse.fresh(at: Date.now.timeIntervalSince1970),
              let data = try? JSONEncoder().encode(pulse) else { return }
        var peers = store?.dictionary(forKey: current.peerKey) as? [String: Data] ?? [:]
        let key = String(pulse.source, radix: 16)
        if let old = peers[key], let known = try? JSONDecoder().decode(NotificationRouting.Pulse.self, from: old),
           known.sent >= pulse.sent { return }
        if peers.count >= 32, peers[key] == nil {
            peers = peers.filter { _, data in
                (try? JSONDecoder().decode(NotificationRouting.Pulse.self, from: data))?.fresh(at: Date.now.timeIntervalSince1970) == true
            }
        }
        guard peers.count < 32 || peers[key] != nil else { return }
        peers[key] = data
        store?.set(peers, forKey: current.peerKey)
    }

    static func quiet(_ account: String?) -> Bool {
        guard let account, let current, current.account == account,
              !MessageAlert.Filter.restrictsPriority(in: NotificationIcon.defaults) else { return false }
        return current.quiet(store: store)
    }
}

struct PriorityPublisher: ViewModifier {
    @Environment(\.matrixService) private var service
    let account: String?
    let active: Bool
    let online: Bool
    @State private var asleep = false
    @AppStorage(MessageAlert.Filter.key, store: NotificationIcon.defaults)
    private var focusFilter = MessageAlert.Filter.standard
    @AppStorage(FocusAudience.activeKey, store: NotificationIcon.defaults) private var audienceID = ""
    @AppStorage(NotificationRouting.modeKey) private var mode = NotificationRouting.Mode.both
    @AppStorage(NotificationRouting.idleKey) private var idle = 60
    @AppStorage(NotificationRouting.graceKey) private var grace = 60

    private struct Duty: Equatable {
        let account: String?
        let policy: NotificationRouting
        let active: Bool
        let registered: Bool
        let nearby: Bool
    }

    func body(content: Content) -> some View {
        #if os(iOS)
        let registered = online && service.isNetworkConnected && PushRegistration.shared.acceptsVisiblePush(for: account)
        #else
        let registered = online && service.isNetworkConnected && !asleep && ScreenAttendance.shared.isAttended
        #endif
        let policy = NotificationRouting(mode: mode, idle: idle, grace: grace)
        // A device filtering messages must not cause its peer to drop an alert.
        let canTakePriority = registered && focusFilter == .standard && audienceID.isEmpty
        let duty = Duty(account: account, policy: policy, active: active, registered: canTakePriority,
                        nearby: NearbyDevices.shared.isOn)
        content
        #if os(macOS)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            asleep = true
            NotificationPriority.suspend()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            asleep = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            NotificationPriority.suspend()
        }
        #endif
        .task(id: duty) {
            guard !Task.isCancelled else { return }
            guard let account, policy.valid else {
                NotificationPriority.clear()
                return
            }
            if let old = NotificationPriority.current, old.account != account || old.pulse.policy != policy {
                NotificationPriority.clear()
            }
            #if os(macOS)
            guard canTakePriority else {
                NotificationPriority.suspend()
                return
            }
            #else
            guard canTakePriority else {
                NotificationPriority.clear()
                return
            }
            guard active else {
                if let old = NotificationPriority.current, old.account == account {
                    NotificationPriority.publish(account: account, policy: policy, registered: old.pulse.acceptsPush && registered,
                                                 channel: old.channel, lastActive: old.pulse.lastActive, isLast: true)
                }
                return
            }
            #endif
            let secrets = KeychainNearbySecret()
            while !Task.isCancelled {
                let permission = await UNUserNotificationCenter.current().notificationSettings()
                guard !Task.isCancelled else { return }
                guard permission.authorizationStatus == .authorized, permission.alertSetting == .enabled else {
                    NotificationPriority.clear()
                    try? await Task.sleep(for: .seconds(30))
                    continue
                }
                if let keys = NearbyKeys.load(store: secrets, creating: true) {
                    let channel = CloudActivitySeal(secret: keys.secret).storeKey(for: "priority/" + account) + ".route"
                    for _ in 0..<5 {
                        guard !Task.isCancelled else { return }
                        NotificationPriority.publish(account: account, policy: policy, registered: registered, channel: channel)
                        // Also without a change: the other device goes by how
                        // fresh this is.
                        try? await Task.sleep(for: .seconds(12), tolerance: .seconds(3))
                    }
                } else {
                    try? await Task.sleep(for: .seconds(30))
                }
            }
        }
    }
}

struct NotificationPrioritySection: View {
    @AppStorage(NotificationRouting.modeKey) private var mode = NotificationRouting.Mode.both
    @AppStorage(NotificationRouting.idleKey) private var idle = 60
    @AppStorage(NotificationRouting.graceKey) private var grace = 60

    var body: some View {
        Section {
            Picker("Alert on", selection: $mode) {
                Text("Both devices").tag(NotificationRouting.Mode.both)
                Text("Mac until idle").tag(NotificationRouting.Mode.mac)
                Text("iOS when recently active").tag(NotificationRouting.Mode.mobile)
                Text("iOS when active or Mac idle").tag(NotificationRouting.Mode.automatic)
            }
            if mode == .mac || mode == .automatic {
                duration("Mac idle for", selection: $idle, options: NotificationRouting.intervals + [600])
            }
            if mode == .mobile || mode == .automatic {
                duration("After using Metrix on iOS", selection: $grace, options: NotificationRouting.intervals)
            }
        } header: {
            Text("Device priority")
        } footer: {
            if mode == .both {
                Text("Both devices alert. Choose a priority to share activity times through iCloud and Nearby Devices.")
            } else {
                Text("Use the same rule on both devices and enable iOS push. Activity means Mac input or Metrix open in front on iOS. If a device goes offline or the settings disagree, both may alert. Calls are unchanged.")
            }
        }
    }

    private func duration(_ title: LocalizedStringKey, selection: Binding<Int>, options: [Int]) -> some View {
        Picker(title, selection: selection) {
            ForEach(options, id: \.self) { seconds in
                Text(Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds]))).tag(seconds)
            }
        }
    }
}
