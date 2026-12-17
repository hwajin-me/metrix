// CriticalAlerts.swift (this fork's overlay)
//
// Rooms whose messages sound through silent mode and any Focus. Also compiled
// into the iOS notification extension, which shows what arrives while the app
// is closed (Overlay/Patches/0015-critical-alerts.patch).
//
// Apple has to grant the app the entitlement first; CRITICAL_ALERTS in
// Overlay/overlay.conf puts it into the app.

import Foundation
import UserNotifications

public nonisolated enum CriticalAlerts {
    public enum Permission: Sendable {
        case allowed
        case refused
        /// This build was signed without Apple's entitlement.
        case notInBuild
    }

    private static let key = "criticalAlertRooms"

    private static var defaults: UserDefaults {
        #if os(iOS)
        // Where the extension can read it.
        UserDefaults(suiteName: AppGroup.identifier) ?? .standard
        #else
        .standard
        #endif
    }

    public static var rooms: Set<String> {
        get { Set(defaults.stringArray(forKey: key) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: key) }
    }

    public static func set(_ roomId: String, _ isOn: Bool) {
        if isOn { rooms.insert(roomId) } else { rooms.remove(roomId) }
    }

    /// Asks the first time; afterwards tells what the person decided.
    public static func askPermission() async -> Permission {
        let center = UNUserNotificationCenter.current()
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge, .criticalAlert])
        return await permission()
    }

    public static func permission() async -> Permission {
        switch await UNUserNotificationCenter.current().notificationSettings().criticalAlertSetting {
        case .enabled: .allowed
        case .notSupported: .notInBuild
        default: .refused
        }
    }

    /// Makes a message's notification critical if its room is. One that is
    /// silent, or shown quietly because the room is in view, stays so.
    public static func apply(to content: UNMutableNotificationContent, roomId: String, rooms: Set<String> = rooms) {
        guard rooms.contains(roomId) else { return }
        if content.sound == nil {
            quiet(content)
        } else if content.interruptionLevel != .passive {
            content.sound = .defaultCritical
            content.interruptionLevel = .critical
        }
    }

    /// Takes it back, for a notification that turned out not to be one.
    public static func quiet(_ content: UNMutableNotificationContent) {
        guard content.interruptionLevel == .critical else { return }
        content.interruptionLevel = .active
        if content.sound != nil { content.sound = .default }
    }
}
