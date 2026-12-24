import SwiftUI

/// The first creation command also owns the compose button's tap on iPhone and iPad.
/// Shortcuts belong to commands, so changing order never reassigns a key.
enum CreationAction: String, CaseIterable {
    case message, room, space, join, directory
    static let key = "appearance.menu.createFirst"

    var ordered: [Self] { [self] + Self.allCases.filter { $0 != self } }

    var title: LocalizedStringKey {
        switch self {
        case .message: "New Message"
        case .room: "Create Room"
        case .space: "Create Space"
        case .join: "Join Room"
        case .directory: "Public Rooms"
        }
    }

    var symbol: String {
        switch self {
        case .message: "square.and.pencil"
        case .room: "person.3"
        case .space: "square.grid.2x2"
        case .join: "number"
        case .directory: "globe"
        }
    }

    var shortcut: KeyboardShortcut {
        switch self {
        case .message: KeyboardShortcut("n", modifiers: .command)
        case .room: KeyboardShortcut("n", modifiers: [.command, .option])
        case .space: KeyboardShortcut("n", modifiers: [.command, .shift])
        case .join: KeyboardShortcut("j", modifiers: .command)
        case .directory: KeyboardShortcut("d", modifiers: [.command, .shift])
        }
    }

    func perform(_ actions: AppActions) {
        switch self {
        case .message: actions.showNewMessage = true
        case .room: actions.showCreateRoom = true
        case .space: actions.showCreateSpace = true
        case .join: actions.showJoinRoom = true
        case .directory: actions.showRoomDirectory = true
        }
    }
}

struct CreationMenuItems: View {
    let actions: AppActions
    var shortcuts = false
    var messageShortcut = true
    @AppStorage(CreationAction.key) private var first = CreationAction.message
    @AppStorage(MenuAppearance.symbols) private var symbols = true

    var body: some View {
        ForEach(first.ordered, id: \.self) { action in
            Button {
                action.perform(actions)
            } label: {
                if symbols { Label(action.title, systemImage: action.symbol) }
                else { Text(action.title) }
            }
            .keyboardShortcut(shortcuts && (action != .message || messageShortcut) ? action.shortcut : nil)
        }
    }
}

enum MessageMenuPriority: String, CaseIterable {
    case standard = "Reply", copy = "Copy", select = "Select Text", forward = "Forward"
    static let key = "appearance.menu.messageFirst"

    var entry: TimelineMessageContextMenuEntry? {
        switch self {
        case .standard: nil
        case .copy: .copyMessage
        case .select: .selectText
        case .forward: .forward
        }
    }

    func ordered(_ items: [TimelineMessageContextMenuEntry]) -> [TimelineMessageContextMenuEntry] {
        guard let entry, items.contains(entry) else { return items }
        return [entry] + items.filter { $0 != entry }
    }
}

enum SettingsIconStyle: String, CaseIterable {
    case automatic = "Automatic", monochrome = "Monochrome", accent = "App Accent", hidden = "Text Only"
    static let key = "appearance.menu.settingsIcons"
}

enum MenuAppearance {
    static let symbols = "appearance.menu.creationSymbols"
    static let inlineFilters = "appearance.menu.filters"
    static let reactionCount = "appearance.menu.reactions"
    static let maximumReactions = 8

    static func reactions(in defaults: UserDefaults = .standard) -> Int {
        guard defaults.object(forKey: reactionCount) != nil else { return maximumReactions }
        return min(maximumReactions, max(0, defaults.integer(forKey: reactionCount)))
    }
}

enum ListTextSize: String, CaseIterable {
    case small = "Small", standard = "Standard", large = "Large"
    static let key = "appearance.list.textSize"
    var nameFont: Font {
        switch self {
        case .small: .subheadline.weight(.semibold)
        case .standard: .headline
        case .large: .title3.weight(.semibold)
        }
    }
    var previewFont: Font {
        switch self {
        case .small: .footnote
        case .standard: .subheadline
        case .large: .body
        }
    }
}

enum ListUnreadStyle: String, CaseIterable {
    case automatic = "Automatic", dot = "Dot", count = "Count", hidden = "Hidden"
    static let key = "appearance.list.unread"
    var showsCount: Bool { self == .automatic || self == .count }
    static func label(_ count: UInt) -> String { count > 99 ? "99+" : String(count) }
}

enum ListTimeStyle: String, CaseIterable {
    case automatic = "Automatic", relative = "Relative", numeric = "Short Date"
    static let key = "appearance.list.timestamp"

    func text(_ date: Date) -> Text {
        switch self {
        case .automatic: Text(RoomListRow.formatTimestamp(date))
        case .relative: Text(date, style: .relative)
        case .numeric: Text(date, format: .dateTime.month(.defaultDigits).day())
        }
    }
}

enum ListNameWeight: String, CaseIterable {
    case automatic = "Automatic", unread = "Bold Unread Only", regular = "Regular", bold = "Bold"
    static let key = "appearance.list.nameWeight"

    func weight(unread: Bool) -> Font.Weight? {
        switch self {
        case .automatic:
            #if os(iOS)
            nil
            #else
            unread ? .semibold : .regular
            #endif
        case .unread: unread ? .bold : .regular
        case .regular: .regular
        case .bold: .bold
        }
    }
}

struct MenuAppearanceSection: View {
    @AppStorage(CreationAction.key) private var primary = CreationAction.message
    @AppStorage(MenuAppearance.symbols) private var symbols = true
    @AppStorage(MenuAppearance.inlineFilters) private var inlineFilters = true
    @AppStorage(MessageMenuPriority.key) private var priority = MessageMenuPriority.standard
    @AppStorage(SettingsIconStyle.key) private var icons = SettingsIconStyle.automatic
    @AppStorage(MenuAppearance.reactionCount) private var reactions = Double(MenuAppearance.maximumReactions)

    var body: some View {
        Section {
            Picker("First Creation Action", selection: $primary) {
                ForEach(CreationAction.allCases, id: \.self) { item in
                    Label(item.title, systemImage: item.symbol).tag(item)
                }
            }
            Toggle("Show Icons in Creation Menu", isOn: $symbols)
            Toggle("Show Sort and Filter Options Inline", isOn: $inlineFilters)
            Picker("Preferred Message Action", selection: $priority) {
                ForEach(MessageMenuPriority.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            #if os(iOS)
            Stepper(value: $reactions, in: 0...Double(MenuAppearance.maximumReactions), step: 1) {
                LabeledContent("Quick Reactions", value: reactions.formatted(.number.precision(.fractionLength(0))))
            }
            #endif
            Picker("Settings Icons", selection: $icons) {
                ForEach(SettingsIconStyle.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
        } header: {
            Text("Menus & Navigation")
        } footer: {
            #if os(iOS)
            Text("Tap the compose button for your first action. Touch and hold for all actions. Message actions appear when available.")
            #else
            Text("The first action appears at the top of the File and creation menus. Keyboard shortcuts stay the same.")
            #endif
        }
    }
}

struct ConversationListOptions: View {
    @AppStorage(ListTextSize.key) private var textSize = ListTextSize.standard
    @AppStorage(ListNameWeight.key) private var weight = ListNameWeight.automatic
    @AppStorage(ListUnreadStyle.key) private var badge = ListUnreadStyle.automatic
    @AppStorage(ListTimeStyle.key) private var timestamp = ListTimeStyle.automatic
    @AppStorage("roomSortOrder") private var sort = RoomSortOrder.lastMessage
    @AppStorage("roomSortDirection") private var direction = RoomSortDirection.descending

    var body: some View {
        Section("Conversation Order") {
            Picker("Sort By", selection: $sort) {
                ForEach(RoomSortOrder.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Picker("Order", selection: $direction) {
                Text("Ascending").tag(RoomSortDirection.ascending)
                Text("Descending").tag(RoomSortDirection.descending)
            }
        }
        Section("List Details") {
            Picker("Text Size", selection: $textSize) {
                ForEach(ListTextSize.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            Picker("Conversation Names", selection: $weight) {
                ForEach(ListNameWeight.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            Picker("Unread Indicator", selection: $badge) {
                ForEach(ListUnreadStyle.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            if AppearanceLayout.shared[.listTime] {
                Picker("Timestamp", selection: $timestamp) {
                    ForEach(ListTimeStyle.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
            }
        }
    }
}
