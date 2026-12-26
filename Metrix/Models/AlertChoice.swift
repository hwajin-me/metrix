import Foundation
import UserNotifications

/// The sound a message makes.
nonisolated enum AlertTone: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The system's own.
    case system
    case chime, bell, drop, marimba, glass, pulse, rise
    case silent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: String(localized: "System Default")
        case .chime: String(localized: "Chime")
        case .bell: String(localized: "Bell")
        case .drop: String(localized: "Drop")
        case .marimba: String(localized: "Marimba")
        case .glass: String(localized: "Glass")
        case .pulse: String(localized: "Pulse")
        case .rise: String(localized: "Rise")
        case .silent: String(localized: "None")
        }
    }

    /// The file in the app, without its extension.
    var file: String? {
        switch self {
        case .system, .silent: nil
        default: "Tone" + rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }
}

/// How the phone vibrates for a message that arrives while Metrix is open.
nonisolated enum AlertHaptic: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard, light, strong, double, triple, long
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: String(localized: "Standard")
        case .light: String(localized: "Light")
        case .strong: String(localized: "Strong")
        case .double: String(localized: "Double")
        case .triple: String(localized: "Triple")
        case .long: String(localized: "Long")
        case .off: String(localized: "None")
        }
    }
}

/// What is chosen for one person, conversation or Space. Nothing chosen
/// follows the next one that applies.
nonisolated struct AlertChoice: Codable, Equatable, Sendable {
    var tone: AlertTone?
    var haptic: AlertHaptic?
    var icon: NotificationIcon?

    var isEmpty: Bool { tone == nil && haptic == nil && icon == nil }
}

/// Whose sound and vibration it is.
nonisolated enum AlertTarget: Hashable, Sendable {
    case everything
    case space(String), room(String), person(String)
}

/// Every choice of sound and vibration.
///
/// The person comes first, then the conversation, its Space, and what is
/// chosen for everything; the sound and the vibration each by themselves.
nonisolated struct AlertChoices: Codable, Equatable, Sendable {
    static let key = "notifications.alertChoices"

    var everything = AlertChoice()
    var spaces: [String: AlertChoice] = [:]
    var rooms: [String: AlertChoice] = [:]
    var people: [String: AlertChoice] = [:]
    /// The conversations of the Spaces above, for the notification
    /// extension, which does not know the Spaces.
    var spaceRooms: [String: [String]] = [:]

    subscript(target: AlertTarget) -> AlertChoice {
        get {
            switch target {
            case .everything: everything
            case .space(let id): spaces[id] ?? AlertChoice()
            case .room(let id): rooms[id] ?? AlertChoice()
            case .person(let id): people[id] ?? AlertChoice()
            }
        }
        set {
            let value = newValue.isEmpty ? nil : newValue
            switch target {
            case .everything: everything = newValue
            case .space(let id):
                spaces[id] = value
                if value == nil { spaceRooms[id] = nil }
            case .room(let id): rooms[id] = value
            case .person(let id): people[id] = value
            }
        }
    }

    func resolved(room: String, sender: String?) -> (tone: AlertTone, haptic: AlertHaptic) {
        // In a fixed order, should a conversation be in two such Spaces.
        let ofSpaces = spaceRooms.filter { $0.value.contains(room) }.keys.sorted().compactMap { spaces[$0] }
        let chain = [sender.flatMap { people[$0] }, rooms[room]].compactMap(\.self) + ofSpaces + [everything]
        return (chain.lazy.compactMap(\.tone).first ?? .system, chain.lazy.compactMap(\.haptic).first ?? .standard)
    }

    func icon(room: String, defaults: UserDefaults?) -> NotificationIcon {
        rooms[room]?.icon ?? NotificationIcon.stored(in: defaults)
    }

    /// The two in-app switches independently limit the resolved room settings.
    func feedback(room: String, sender: String?, soundEnabled: Bool, hapticsEnabled: Bool) -> (tone: AlertTone, haptic: AlertHaptic) {
        let choice = resolved(room: room, sender: sender)
        return (soundEnabled ? choice.tone : .silent, hapticsEnabled ? choice.haptic : .off)
    }

    /// A silent sound lets iOS apply its system haptics when only vibration is requested.
    func sound(room: String, sender: String?, soundEnabled: Bool = true, hapticsEnabled: Bool = true) -> UNNotificationSound? {
        let (tone, haptic) = feedback(room: room, sender: sender, soundEnabled: soundEnabled, hapticsEnabled: hapticsEnabled)
        if let file = tone.file { return UNNotificationSound(named: UNNotificationSoundName(file + ".caf")) }
        guard tone == .silent else { return .default }
        #if os(iOS)
        return haptic == .off ? nil : UNNotificationSound(named: UNNotificationSoundName("ToneSilent.caf"))
        #else
        return nil
        #endif
    }

    static func load(from defaults: UserDefaults?) -> AlertChoices {
        defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode(AlertChoices.self, from: $0) } ?? AlertChoices()
    }
}
