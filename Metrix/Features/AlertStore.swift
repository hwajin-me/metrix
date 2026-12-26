import Observation
import RelayInterface
import RelayKit
import SwiftUI
#if os(iOS)
import AudioToolbox
import CoreHaptics
import UIKit
#else
import AppKit
#endif

/// The sounds and vibrations chosen for people, conversations and Spaces.
@MainActor @Observable
final class AlertStore {
    static let shared = AlertStore()

    private(set) var choices: AlertChoices
    @ObservationIgnored private let defaults: UserDefaults
    /// Where the notification extension reads them.
    @ObservationIgnored private let mirror: UserDefaults?

    init(defaults: UserDefaults = .standard, mirror: UserDefaults? = AlertStore.extensionDefaults) {
        self.defaults = defaults
        self.mirror = mirror
        choices = .load(from: defaults)
    }

    nonisolated private static var extensionDefaults: UserDefaults? {
        #if os(iOS)
        UserDefaults(suiteName: AppGroup.identifier)
        #else
        nil
        #endif
    }

    func set(_ choice: AlertChoice, for target: AlertTarget, rooms: [RoomSummary] = []) {
        choices[target] = choice
        fillSpaces(from: rooms)
        save()
    }

    /// Keeps the list of each chosen Space's conversations current.
    func update(rooms: [RoomSummary]) {
        // Not yet loaded, or signed out: what is known stays.
        guard !choices.spaces.isEmpty, !rooms.isEmpty else { return }
        let before = choices.spaceRooms
        fillSpaces(from: rooms)
        if choices.spaceRooms != before { save() }
    }

    private func fillSpaces(from rooms: [RoomSummary]) {
        guard !rooms.isEmpty else { return }
        for id in choices.spaces.keys {
            choices.spaceRooms[id] = rooms.filter { !$0.isSpace && $0.parentSpaceIds.contains(id) }.map(\.id).sorted()
        }
    }

    /// Takes up what another device's settings left.
    func reload() {
        let fresh = AlertChoices.load(from: defaults)
        if fresh != choices { choices = fresh }
        mirrorChoices()
    }

    /// Signed out: the people and conversations belong to the account that
    /// left; what is chosen for everything stays.
    func forgetAccount() {
        choices = AlertChoices(everything: choices.everything)
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(choices) else { return }
        defaults.set(data, forKey: AlertChoices.key)
        mirrorChoices()
    }

    private func mirrorChoices() {
        guard let mirror, let data = try? JSONEncoder().encode(choices) else { return }
        mirror.set(data, forKey: AlertChoices.key)
    }

    // MARK: - Playing

    func play(room: String, sender: String?) {
        let (tone, haptic) = choices.resolved(room: room, sender: sender)
        AlertPlayer.play(tone)
        AlertPlayer.vibrate(haptic)
    }
}

/// Plays a tone and a vibration while Metrix is in front.
@MainActor
enum AlertPlayer {
    #if os(iOS)
    private static var loaded: [AlertTone: SystemSoundID] = [:]
    private static var engine: CHHapticEngine?

    static func play(_ tone: AlertTone) {
        guard tone != .silent else { return }
        guard let file = tone.file, let url = Bundle.main.url(forResource: file, withExtension: "caf") else {
            AudioServicesPlaySystemSound(1007)
            return
        }
        var id = loaded[tone] ?? 0
        if id == 0 {
            guard AudioServicesCreateSystemSoundID(url as CFURL, &id) == noErr else { return }
            loaded[tone] = id
        }
        AudioServicesPlaySystemSound(id)
    }

    static func vibrate(_ haptic: AlertHaptic) {
        switch haptic {
        case .off: return
        case .standard: UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .light: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .strong: pattern([(0, 0.12)])
        case .double: pattern([(0, 0.08), (0.18, 0.08)])
        case .triple: pattern([(0, 0.07), (0.15, 0.07), (0.3, 0.07)])
        case .long: pattern([(0, 0.6)])
        }
    }

    private static func pattern(_ beats: [(start: TimeInterval, length: TimeInterval)]) {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        let events = beats.map {
            CHHapticEvent(eventType: .hapticContinuous, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5),
            ], relativeTime: $0.start, duration: $0.length)
        }
        do {
            let engine = try engine ?? CHHapticEngine()
            // Haptics only: it leaves playing music alone.
            engine.playsHapticsOnly = true
            engine.isAutoShutdownEnabled = true
            Self.engine = engine
            try engine.start()
            try engine.makePlayer(with: CHHapticPattern(events: events, parameters: [])).start(atTime: CHHapticTimeImmediate)
        } catch {
            engine = nil
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }
    #else
    private static var playing: NSSound?

    static func play(_ tone: AlertTone) {
        guard tone != .silent else { return }
        let sound = tone.file.flatMap { Bundle.main.url(forResource: $0, withExtension: "caf") }
            .flatMap { NSSound(contentsOf: $0, byReference: true) } ?? NSSound(named: "Glass")
        // Kept while it plays.
        playing = sound
        sound?.play()
    }

    static func vibrate(_: AlertHaptic) {}
    #endif
}

/// Picks the sound and the vibration of one target, each played as chosen.
struct AlertChoiceRows: View {
    let target: AlertTarget
    @Environment(\.matrixService) private var matrixService

    var body: some View {
        let store = AlertStore.shared
        let choice = store.choices[target]
        if case .room = target {
            Picker("Notification Icon", selection: Binding(
                get: { choice.icon }, set: { icon in update { $0.icon = icon } }
            )) {
                Text("Default").tag(NotificationIcon?.none)
                ForEach(NotificationIcon.allCases) { option in
                    Text(option.title).tag(NotificationIcon?.some(option))
                }
            }
            .accessibilityIdentifier("alert.icon")
        }
        Picker("Sound", selection: Binding(
            get: { target == .everything ? choice.tone ?? .system : choice.tone },
            set: { tone in
                update { $0.tone = tone }
                if let tone { AlertPlayer.play(tone) }
            }
        )) {
            if target != .everything {
                Text("Default").tag(AlertTone?.none)
                Divider()
            }
            ForEach(AlertTone.allCases) { Text($0.title).tag(AlertTone?.some($0)) }
        }
        .accessibilityIdentifier("alert.sound")
        #if os(iOS)
        Picker("Vibration", selection: Binding(
            get: { target == .everything ? choice.haptic ?? .standard : choice.haptic },
            set: { haptic in
                update { $0.haptic = haptic }
                if let haptic { AlertPlayer.vibrate(haptic) }
            }
        )) {
            if target != .everything {
                Text("Default").tag(AlertHaptic?.none)
                Divider()
            }
            ForEach(AlertHaptic.allCases) { Text($0.title).tag(AlertHaptic?.some($0)) }
        }
        .accessibilityIdentifier("alert.haptic")
        #endif
    }

    private func update(_ change: (inout AlertChoice) -> Void) {
        var choice = AlertStore.shared.choices[target]
        change(&choice)
        AlertStore.shared.set(choice, for: target, rooms: matrixService.rooms)
    }
}

/// The sound and vibration of a person, conversation or Space, as a section.
struct AlertChoiceSection: View {
    let target: AlertTarget

    var body: some View {
        Section {
            AlertChoiceRows(target: target)
        } header: {
            if case .room = target { Text("Conversation Alerts") } else { Text("Sound & Vibration") }
        } footer: {
            Text(footer)
        }
    }

    private var footer: LocalizedStringKey {
        switch target {
        case .everything: "Used wherever nothing else is chosen."
        case .space: "For every conversation in this Space, unless the conversation or the person has their own."
        case .room: "The icon applies to this conversation. A sender’s sound and vibration settings take priority."
        case .person: "For this person\u{2019}s messages, in every conversation."
        }
    }
}

/// Every person, conversation and Space with a sound or vibration of its own.
struct CustomAlertsSection: View {
    @Environment(\.matrixService) private var matrixService
    @State private var editing: Item?
    @State private var adding = false

    struct Item: Identifiable, Hashable {
        let target: AlertTarget
        let name: String
        var avatarURL: String?
        var symbol = "person.fill"
        var id: AlertTarget { target }
    }

    var body: some View {
        let items = Self.items(in: AlertStore.shared.choices, rooms: matrixService.rooms, spaces: matrixService.spaces)
        Section {
            ForEach(items) { item in
                Button { editing = item } label: {
                    HStack(spacing: UIArea.banners.gap(10)) {
                        AvatarView(name: item.name, mxcURL: item.avatarURL, size: UIArea.banners.size(28), symbol: item.symbol)
                        Text(item.name).lineLimit(1).foregroundStyle(Color.primary)
                        Spacer()
                        Text(Self.summary(AlertStore.shared.choices[item.target]))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .swipeActions {
                    Button("Reset", role: .destructive) { AlertStore.shared.set(AlertChoice(), for: item.target) }
                }
                .contextMenu {
                    Button("Reset to Default", systemImage: "arrow.uturn.backward") {
                        AlertStore.shared.set(AlertChoice(), for: item.target)
                    }
                }
            }
            Button("Add Person, Conversation, or Space\u{2026}", systemImage: "plus") { adding = true }
                .accessibilityIdentifier("alerts.add")
                // On the row: on a section, every row would present them.
                .sheet(item: $editing) { AlertEditorSheet(item: $0) }
                .sheet(isPresented: $adding) { AlertTargetPicker() }
        } header: {
            Text("Custom Alerts")
        } footer: {
            #if os(iOS)
            Text("A person\u{2019}s choice comes first, then the conversation\u{2019}s, then the Space\u{2019}s. While Metrix is closed, notifications use the chosen sound, and iOS decides how they vibrate.")
            #else
            Text("A person\u{2019}s choice comes first, then the conversation\u{2019}s, then the Space\u{2019}s.")
            #endif
        }
    }

    static func summary(_ choice: AlertChoice) -> String {
        [choice.icon.map { String(localized: $0.title) }, choice.tone?.title, choice.haptic.map { String(localized: "Vibration: \($0.title)") }]
            .compactMap(\.self).joined(separator: " \u{00B7} ")
    }

    static func items(in choices: AlertChoices, rooms: [RoomSummary], spaces: [RoomSummary]) -> [Item] {
        let people = choices.people.keys.sorted().map { id in
            let room = rooms.first { $0.directUserId == id }
            return Item(target: .person(id), name: room?.name ?? MatrixName.short(id), avatarURL: room?.avatarURL)
        }
        // One left since keeps its row, to be reset.
        let conversations = choices.rooms.keys.sorted().map { id in
            rooms.first { $0.id == id }.map {
                Item(target: .room(id), name: $0.name, avatarURL: $0.avatarURL, symbol: $0.avatarSymbol)
            } ?? Item(target: .room(id), name: String(localized: "Conversation You Left"))
        }
        let inSpaces = choices.spaces.keys.sorted().map { id in
            spaces.first { $0.id == id }.map { Item(target: .space(id), name: $0.name, avatarURL: $0.avatarURL) }
                ?? Item(target: .space(id), name: String(localized: "Space You Left"))
        }
        return people + conversations + inSpaces
    }
}

/// One target's sound and vibration.
struct AlertEditorSheet: View {
    let item: CustomAlertsSection.Item
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetStack(title: LocalizedStringKey(item.name)) {
            Form {
                AlertChoiceSection(target: item.target)
                Section {
                    Button("Reset to Default", systemImage: "arrow.uturn.backward") {
                        AlertStore.shared.set(AlertChoice(), for: item.target)
                        dismiss()
                    }
                    .disabled(AlertStore.shared.choices[item.target].isEmpty)
                }
            }
            .formStyle(.grouped)
        }
        .sheetFrame(width: 420, height: 340)
        #if os(iOS)
        .presentationDetents([.medium])
        #endif
    }
}

/// Finds the person, conversation or Space to give its own sound.
struct AlertTargetPicker: View {
    @Environment(\.matrixService) private var matrixService
    @State private var query = ""
    @State private var picked: CustomAlertsSection.Item?

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespaces)
        let rooms = RoomSearch.rank(matrixService.rooms.filter { !$0.isSpace }, for: term)
        // One person may have several conversations.
        var seen: Set<String> = []
        let people = rooms.filter { room in room.directUserId.map { seen.insert($0).inserted } ?? false }
        let spaces = matrixService.spaces.filter { term.isEmpty || $0.name.localizedStandardContains(term) }
        SheetStack(title: "Custom Sound", search: $query, searchPrompt: "Find a person, conversation, or Space") {
            List {
                section("Spaces", spaces.map { .init(target: .space($0.id), name: $0.name, avatarURL: $0.avatarURL) })
                section("People", people.compactMap { room in
                    room.directUserId.map { .init(target: .person($0), name: room.name, avatarURL: room.avatarURL) }
                })
                section("Conversations", rooms.filter { $0.directUserId == nil }.map {
                    .init(target: .room($0.id), name: $0.name, avatarURL: $0.avatarURL, symbol: $0.avatarSymbol)
                })
            }
        }
        .sheetFrame(width: 420, height: 520)
        .sheet(item: $picked) { AlertEditorSheet(item: $0) }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ items: [CustomAlertsSection.Item]) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { item in
                    Button { picked = item } label: {
                        HStack(spacing: UIArea.banners.gap(10)) {
                            AvatarView(name: item.name, mxcURL: item.avatarURL, size: UIArea.banners.size(28), symbol: item.symbol)
                            Text(item.name).lineLimit(1).foregroundStyle(Color.primary)
                            Spacer()
                            Text(CustomAlertsSection.summary(AlertStore.shared.choices[item.target]))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
