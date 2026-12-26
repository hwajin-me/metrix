import AppIntents
import Intents
import RelayInterface
import SwiftUI
import UserNotifications

extension MessageAlert.Filter: nonisolated AppEnum {
    nonisolated static var typeDisplayRepresentation: TypeDisplayRepresentation { "Message alerts" }
    nonisolated static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
        [.standard: "All messages", .personal: "Mentions and direct messages",
         .mentions: "Mentions only", .quiet: "Silence messages"]
    }
}

nonisolated enum MessageFilterSettings {
    static let defaultType = "notifications.focus.defaultType"
    static let defaultID = "notifications.focus.defaultList"
    private static let systemType = "notifications.focus.appleType"
    private static let systemID = "notifications.focus.appleList"

    static let conditionsKey = "notifications.focus.appleConditions"
    static func record(_ type: MessageAlert.Filter, id: String?, in defaults: UserDefaults,
                       conditions: FocusAudience.Conditions? = nil) {
        let data = defaults.data(forKey: conditionsKey)
        if let conditions {
            if data.flatMap({ try? PropertyListDecoder().decode(FocusAudience.Conditions.self, from: $0) }) != conditions {
                defaults.set(try? PropertyListEncoder().encode(conditions), forKey: conditionsKey)
            }
        } else if data != nil { defaults.removeObject(forKey: conditionsKey) }
        if defaults.string(forKey: systemType) != type.rawValue { defaults.set(type.rawValue, forKey: systemType) }
        if defaults.string(forKey: systemID) != id { defaults.set(id, forKey: systemID) }
    }

    static func combined(_ type: MessageAlert.Filter, list: FocusAudience?) -> MessageAlert.Filter {
        switch (type, list?.alerts ?? .standard) {
        case (.quiet, _), (_, .quiet): .quiet
        case (.mentions, _), (_, .mentions): .mentions
        case (.personal, _), (_, .personal): .personal
        default: .standard
        }
    }

    // Keep the original system selection separate from the effective extension snapshot.
    static func resolve(in defaults: UserDefaults, lists: @autoclosure () -> [FocusAudience]) -> (type: MessageAlert.Filter, id: String?, list: FocusAudience?, conditions: FocusAudience.Conditions?) {
        var type = defaults.string(forKey: systemType).flatMap(MessageAlert.Filter.init(rawValue:)) ?? .standard
        var id = defaults.string(forKey: systemID)
        let data = defaults.data(forKey: conditionsKey)
        let conditions = data.flatMap { try? PropertyListDecoder().decode(FocusAudience.Conditions.self, from: $0) }
        if data != nil && id == nil { id = FocusAudience.directID }
        if data != nil && conditions == nil { type = .quiet }
        if type == .standard && id == nil {
            type = defaults.string(forKey: defaultType).flatMap(MessageAlert.Filter.init(rawValue:)) ?? .standard
            id = defaults.string(forKey: defaultID).flatMap { $0.isEmpty ? nil : $0 }
        }
        let list = id.flatMap { key in key == FocusAudience.directID ? nil : lists().first { $0.id == key } }
        return (combined(type, list: list), id, list, conditions)
    }

    static func migrateIfNeeded(in defaults: UserDefaults, store: UserDefaults?) {
        guard defaults.object(forKey: systemType) == nil else { return }
        record(.current(in: store), id: store?.string(forKey: FocusAudience.activeKey), in: defaults)
    }
}

struct MessageFocusIntent: SetFocusFilterIntent {
    static var title: LocalizedStringResource { "Filter message alerts" }
    static var description: IntentDescription { "Choose which Metrix messages can alert you during this Focus." }

    @Parameter(title: "Message alerts", default: .standard)
    var alerts: MessageAlert.Filter

    @Parameter(title: "Message list")
    var audience: FocusListEntity?

    @Parameter(title: "Sender Matrix IDs", description: "Separate full IDs such as @alex:example.org with commas.")
    var senderIDs: String?

    @Parameter(title: "Message contains", description: "A word or phrase, ignoring case. Both sender and text must match when provided.")
    var messageContains: String?

    @Parameter(title: "Silence matches", description: "Silence matching messages instead of allowing only matches. Applies to sender and text fields.", default: false)
    var silenceMatches: Bool

    var conditions: FocusAudience.Conditions? {
        .init(senders: senderIDs, phrase: messageContains, silence: silenceMatches)
    }

    var displayRepresentation: DisplayRepresentation {
        if conditions != nil { return DisplayRepresentation(title: "Custom message filter") }
        if let audience { return DisplayRepresentation(title: "\(audience.name)") }
        return MessageAlert.Filter.caseDisplayRepresentations[alerts] ?? "Message alerts"
    }

    var appContext: FocusFilterAppContext {
        guard alerts != .standard || audience != nil || conditions != nil else { return .init() }
        // Unclassified notifications such as calls and verification are unaffected.
        let list = audience.flatMap { entity in FocusLists.read().first { $0.id == entity.id } }
        let type = MessageFilterSettings.combined(alerts, list: list)
        let excluded = MessageAlert.allCases.filter { !type.allows($0) }.map(\.criteria) + [FocusAudience.suppressed]
        return .init(notificationFilterPredicate: NSPredicate(format: "NOT (SELF IN %@)", excluded))
    }

    func perform() async throws -> some IntentResult {
        await Self.save(alerts, id: audience?.id, conditions: conditions)
        return .result()
    }

    @MainActor private static var generation = 0

    @MainActor static func save(_ filter: MessageAlert.Filter, id: String?, conditions: FocusAudience.Conditions? = nil) {
        generation &+= 1
        MessageFilterSettings.record(filter, id: id, in: .standard, conditions: conditions)
        reapply()
    }

    @MainActor static func reapply() {
        MessageFilterSettings.migrateIfNeeded(in: .standard, store: NotificationIcon.defaults)
        let choice = MessageFilterSettings.resolve(in: .standard, lists: FocusLists.read())
        if apply(choice.type, id: choice.id, list: choice.list, in: NotificationIcon.defaults, conditions: choice.conditions) {
            // An intent may run before the window's priority publisher is active.
            if choice.type != .standard || choice.id != nil { NotificationPriority.clear() }
            MessageBursts.shared.clear()
            InAppBanners.shared.purgeIneligible()
        }
    }

    @MainActor static func apply(_ filter: MessageAlert.Filter, id: String?, list: FocusAudience?, in store: UserDefaults?, conditions: FocusAudience.Conditions? = nil) -> Bool {
        let previous = store?.string(forKey: FocusAudience.revisionKey)
        let changed = MessageAlert.Filter.current(in: store) != filter || store?.string(forKey: FocusAudience.activeKey) != id
        FocusAudience.activate(id: id, list: list, in: store, conditions: conditions)
        if changed { store?.set(filter.rawValue, forKey: MessageAlert.Filter.key) }
        guard changed || store?.string(forKey: FocusAudience.revisionKey) != previous else { return false }
        store?.set(UUID().uuidString, forKey: RemoteMessageBurst.focusEpoch)
        return true
    }

    @MainActor static func refresh() async {
        let before = generation
        do {
            let current = try await Self.current
            guard !Task.isCancelled, generation == before else { return }
            save(current.alerts, id: current.audience?.id, conditions: current.conditions)
        }
        catch SetFocusFilterIntentError.notFound {
            guard !Task.isCancelled, generation == before else { return }
            save(.standard, id: nil)
        }
        catch { /* Keep the last system-provided filter on transient errors. */ }
    }
}

struct MessageTypePicker: View {
    @Binding var selection: MessageAlert.Filter
    var body: some View {
        Picker("Message alerts", selection: $selection) {
            Text("All messages").tag(MessageAlert.Filter.standard)
            Text("Mentions and direct messages").tag(MessageAlert.Filter.personal)
            Text("Mentions only").tag(MessageAlert.Filter.mentions)
            Text("Silence messages").tag(MessageAlert.Filter.quiet)
        }.pickerStyle(.menu)
    }
}

/// The system knows which apps and people may interrupt a Focus. Its
/// shared status is optional and independent of Metrix's own Focus filter.
@MainActor
enum AppleFocusStatus {
    static var silencesApp: Bool {
        let center = INFocusStatusCenter.default
        guard center.authorizationStatus == .authorized else { return false }
        return center.focusStatus.isFocused == true
    }
}

private struct FocusStatusAccess: View {
    @Environment(\.scenePhase) private var phase
    @State private var status = INFocusStatusCenter.default.authorizationStatus
    @State private var requesting = false

    var body: some View {
        Group {
            switch status {
            case .notDetermined:
                Button("Allow Focus Status Access") {
                    requesting = true
                    INFocusStatusCenter.default.requestAuthorization { result in
                        Task { @MainActor in
                            status = result
                            requesting = false
                        }
                    }
                }
                .disabled(requesting)
                .accessibilityIdentifier("notifications.focus.request")
            case .authorized:
                LabeledContent("Focus Status Access", value: "Allowed")
            case .denied:
                LabeledContent("Focus Status Access", value: "Denied")
                #if os(iOS)
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Link("Open Metrix Settings", destination: url)
                }
                #else
                Text("To allow access, open System Settings → Privacy & Security → Focus.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
            case .restricted:
                LabeledContent("Focus Status Access", value: "Restricted")
            @unknown default:
                LabeledContent("Focus Status Access", value: "Unavailable")
            }
            Text("When Focus shares that alerts are silenced, system notifications replace Metrix banners so allowed people and time-sensitive mentions follow your system settings. Focus status stays on this device.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .onChange(of: phase, initial: true) { _, phase in
            if phase == .active { status = INFocusStatusCenter.default.authorizationStatus }
        }
    }
}

struct MessageAlertSettings: View {
    @Environment(\.matrixService) private var service
    @AppStorage(FocusLists.key) private var data = Data()
    @AppStorage(MessageFilterSettings.defaultType) private var defaultType = MessageAlert.Filter.standard
    @AppStorage(MessageFilterSettings.defaultID) private var defaultID = ""
    @AppStorage(MessageAlert.Filter.key, store: NotificationIcon.defaults)
    private var filter = MessageAlert.Filter.standard
    @AppStorage(FocusAudience.activeKey, store: NotificationIcon.defaults) private var listID = ""
    @AppStorage(MessageBursts.key, store: NotificationIcon.defaults) private var window = MessageBursts.defaultWindow

    var body: some View {
        let lists = ((try? PropertyListDecoder().decode([FocusAudience].self, from: data)) ?? [])
            .filter { $0.owner == service.userId() }
        Section {
            MessageTypePicker(selection: Binding(get: { defaultType }, set: {
                defaultType = $0
                MessageFocusIntent.reapply()
            })).accessibilityIdentifier("notifications.default.type")
            Picker("Message list", selection: Binding(get: { defaultID }, set: {
                defaultID = $0
                MessageFocusIntent.reapply()
            })) {
                Text("No list").tag("")
                if !defaultID.isEmpty && !lists.contains(where: { $0.id == defaultID }) {
                    Text("Unavailable list").tag(defaultID)
                }
                ForEach(lists) { list in Text(list.name).tag(list.id) }
            }.pickerStyle(.menu).accessibilityIdentifier("notifications.default.list")
            if defaultType != .standard || !defaultID.isEmpty {
                Button("Reset Message Defaults") {
                    defaultType = .standard
                    defaultID = ""
                    MessageFocusIntent.reapply()
                }.accessibilityIdentifier("notifications.default.reset")
            }
        } header: {
            Text("Message defaults on this device")
        } footer: {
            Text("These settings apply when Apple Focus has no Metrix restrictions. A selected list can further limit alerts. Calls and verification are unchanged.")
        }
        Section("Apple Focus") {
            FocusStatusAccess()
            LabeledContent("Current filter") {
                switch filter {
                case .standard: Text("All messages")
                case .personal: Text("Mentions and direct messages")
                case .mentions: Text("Mentions only")
                case .quiet: Text("Silence messages")
                }
            }
            FocusListSettings()
            if filter != .standard || !listID.isEmpty {
                Text("Device priority pauses on this device while a message filter is active.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #if os(iOS)
            Text("In Settings → Focus, choose a Focus, add a Focus Filter and select Metrix, then choose a list, sender IDs or a phrase. Sender and text conditions work together. Calls and verification are unchanged.")
                .font(.footnote).foregroundStyle(.secondary)
            #else
            Text("In System Settings → Focus, choose a Focus, add a Focus Filter and select Metrix, then choose a list, sender IDs or a phrase. Sender and text conditions work together. Calls and verification are unchanged.")
                .font(.footnote).foregroundStyle(.secondary)
            #endif
        }
        Section {
            Picker("Group rapid messages", selection: $window) {
                Text("Off").tag(0)
                ForEach(MessageBursts.windows, id: \.self) { seconds in
                    Text(Duration.seconds(seconds).formatted(.units(allowed: [.seconds]))).tag(seconds)
                }
            }
            .accessibilityIdentifier("notifications.burst")
            .onChange(of: window) { MessageBursts.shared.clear() }
        } header: {
            Text("Busy conversations")
        } footer: {
            Text("For local system alerts, the first message arrives immediately. Further messages in that conversation get one quiet summary. Mentions and calls stay separate. With Group by Room enabled, matching iOS pushes arrive quietly after the first alert.")
        }
    }
}
