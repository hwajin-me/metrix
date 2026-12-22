import SwiftUI

struct SettingsShortcutsTab: View {
    @AppStorage("compose.sendKey") private var sendKey = "return"
    private var shortcuts: [KeyboardShortcuts.Shortcut] {
        #if os(macOS)
        KeyboardShortcuts.catalog(sendKey: sendKey).filter { $0.platforms.contains(.macOS) }
        #else
        KeyboardShortcuts.catalog().filter { $0.platforms.contains(.iOS) }
        #endif
    }
    var body: some View {
        Form {
            ForEach(Array(Set(shortcuts.map(\.category))).sorted(), id: \.self) { category in
                Section(category) {
                    ForEach(shortcuts.filter { $0.category == category }) { shortcut in
                        LabeledContent(shortcut.name) {
                            Text(shortcut.glyphs).monospaced().foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                Text("Return also confirms the default action in dialogs. Shortcuts apply while their conversation, window or dialog is active. On iPhone and iPad, use a hardware keyboard.")
                #if os(iOS)
                Text("Hardware Return and Command-Return send. Shift-Return and Option-Return insert a new line. Return Key Sends controls the software keyboard only.")
                #endif
                #if os(macOS)
                Text("Shortcuts follow system conventions; customize app shortcuts in System Settings > Keyboard > Keyboard Shortcuts > App Shortcuts")
                #endif
            }.font(.footnote).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}
