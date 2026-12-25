import SwiftUI
import Testing
@testable import Metrix

@MainActor
struct KeyboardShortcutsTests {
    @Test func noConflictsOnEitherPlatform() {
        for sendKey in ["return", "commandReturn", "Return", "Command-Return"] {
            for platform in KeyboardShortcuts.Platform.allCases {
                let shortcuts = KeyboardShortcuts.catalog(sendKey: sendKey).filter { $0.platforms.contains(platform) }
                let combinations = shortcuts.map { $0.key + ":" + String($0.modifiers.rawValue) }
                #expect(Set(combinations).count == combinations.count)
            }
        }
    }

    /// Snapshot of explicit keyboardShortcut declarations in menus and views.
    @Test func auditedCommandsMatchCatalog() {
        let shared: [(String, String, EventModifiers)] = [
            ("Create Room", "n", [.command, .option]),
            ("Create Space", "n", [.command, .shift]), ("Join Room", "j", .command),
            ("Public Rooms", "d", [.command, .shift]), ("Edit Last Message", "e", [.command, .option]),
            ("Search", "f", .command), ("Next Conversation", "⇥", .control),
            ("Previous Conversation", "⇥", [.control, .shift]),
            ("Reply to Previous Message", "↑", [.command, .control]),
            ("Reply to Next Message", "↓", [.command, .control]),
            ("Next Unread Conversation", "↓", [.command, .option]),
            ("Increase Text Size", "=", .command), ("Reset Text Size", "0", [.command, .option]),
            ("Decrease Text Size", "-", .command), ("Cancel Dialog", "⎋", [])
        ]
        let mac: [(String, String, EventModifiers)] = [
            ("Refresh", "r", .command), ("Show Metrix", "0", .command),
            ("Activity Log", "a", [.command, .option]), ("Quick Switch", "k", .command),
            ("Recent Conversations", "e", .command), ("Save Activity Log", "s", .command)
        ]
        for platform in KeyboardShortcuts.Platform.allCases {
            let action = platform == .macOS ? "Open Conversation in New Window or New Message" : "New Message"
            let expected = shared + (platform == .macOS ? mac : []) + [(action, "n", EventModifiers.command)]
            let actual = KeyboardShortcuts.catalog().filter { $0.platforms.contains(platform) && $0.category != "Compose" }
            #expect(actual.count == expected.count)
            for (name, key, modifiers) in expected {
                #expect(actual.contains { $0.name == name && $0.key == key && $0.modifiers == modifiers })
            }
        }
    }

    @Test func composePreferenceSwapsReturnAndCommandReturn() {
        for value in ["return", "commandReturn", "Return", "Command-Return"] {
            let compose = KeyboardShortcuts.catalog(sendKey: value).filter { $0.category == "Compose" }
            #expect(compose.first { $0.name == "Send Message" }?.modifiers == (["commandReturn", "Command-Return"].contains(value) ? .command : []))
            #expect(compose.first { $0.name == "New Line" }?.modifiers == (["commandReturn", "Command-Return"].contains(value) ? [] : .command))
        }
    }
}
