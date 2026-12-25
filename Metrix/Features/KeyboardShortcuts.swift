import SwiftUI

/// Audited app commands. System-provided editing and window commands remain system managed.
enum KeyboardShortcuts {
    enum Platform: String, CaseIterable { case macOS, iOS }
    struct Shortcut: Identifiable {
        let name: String
        let key: String
        let modifiers: EventModifiers
        let category: String
        let platforms: [Platform]
        var id: String { category + name }
        var glyphs: String {
            (modifiers.contains(.control) ? "⌃" : "")
            + (modifiers.contains(.option) ? "⌥" : "")
            + (modifiers.contains(.shift) ? "⇧" : "")
            + (modifiers.contains(.command) ? "⌘" : "") + key.uppercased()
        }
    }
    static func catalog(sendKey: String = "return") -> [Shortcut] {
        // Accept the persisted enum spelling as well as the requested storage values.
        let commandReturn = sendKey == "commandReturn" || sendKey == "Command-Return"
        let both = Platform.allCases
        func entry(_ name: String, _ key: String, _ modifiers: EventModifiers,
                   _ category: String, _ platforms: [Platform] = Platform.allCases) -> Shortcut {
            Shortcut(name: name, key: key, modifiers: modifiers, category: category, platforms: platforms)
        }
        return [
            entry("New Message", "n", .command, "Conversations", [.iOS]),
            entry("Open Conversation in New Window or New Message", "n", .command, "Conversations", [.macOS]),
            entry("Create Room", "n", [.command, .option], "Conversations"),
            entry("Create Space", "n", [.command, .shift], "Conversations"),
            entry("Join Room", "j", .command, "Conversations"),
            entry("Public Rooms", "d", [.command, .shift], "Conversations"),
            entry("Edit Last Message", "e", [.command, .option], "Messages"),
            entry("Search", "f", .command, "Navigation"),
            entry("Next Conversation", "⇥", .control, "Navigation"),
            entry("Previous Conversation", "⇥", [.control, .shift], "Navigation"),
            entry("Reply to Previous Message", "↑", [.command, .control], "Messages"),
            entry("Reply to Next Message", "↓", [.command, .control], "Messages"),
            entry("Next Unread Conversation", "↓", [.command, .option], "Navigation"),
            entry("Quick Switch", "k", .command, "Navigation", [.macOS]),
            entry("Recent Conversations", "e", .command, "Navigation", [.macOS]),
            entry("Increase Text Size", "=", .command, "Appearance"),
            entry("Reset Text Size", "0", [.option, .command], "Appearance"),
            entry("Decrease Text Size", "-", .command, "Appearance"),
            entry("Refresh", "r", .command, "Windows", [.macOS]),
            entry("Show Metrix", "0", .command, "Windows", [.macOS]),
            entry("Activity Log", "a", [.option, .command], "Windows", [.macOS]),
            entry("Save Activity Log", "s", .command, "Windows", [.macOS]),
            entry("Cancel Dialog", "⎋", [], "Dialogs", both),
            entry("Send Message", "↩", commandReturn ? .command : [], "Compose", [.macOS]),
            entry("Send Message", "↩", [], "Compose", [.iOS]),
            entry("Send Message (Command)", "↩", .command, "Compose", [.iOS]),
            entry("New Line", "↩", commandReturn ? [] : .command, "Compose", [.macOS]),
            entry("New Line (Shift)", "↩", .shift, "Compose", both),
            entry("New Line (Option)", "↩", .option, "Compose", both)
        ]
    }
}
