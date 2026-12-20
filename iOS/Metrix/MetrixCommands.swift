// Copyright 2026 Denis Florent Media Group SRL
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import SwiftUI

/// The Mac's menu commands, on their Mac keys, for the iPad's menu bar and
/// any hardware keyboard. The shared views already act on each of them.
struct MetrixCommands: Commands {
    let appActions: AppActions
    /// Nothing reaches the app beneath the lock's cover.
    var isLocked = false
    @FocusedValue(\.editLastMessage) private var editLastMessage

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Group {
                // ⌘N is New Message, as in Messages and Mail.
                Button("New Message\u{2026}") { appActions.showNewMessage = true }
                    .keyboardShortcut("n", modifiers: .command)
                Button("Create Room\u{2026}") { appActions.showCreateRoom = true }
                    .keyboardShortcut("n", modifiers: [.command, .option])
                Button("Create Space\u{2026}") { appActions.showCreateSpace = true }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("Join Room\u{2026}") { appActions.showJoinRoom = true }
                    .keyboardShortcut("j", modifiers: .command)
                Button("Public Rooms") { appActions.showRoomDirectory = true }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
            }
            .disabled(isLocked)
        }

        CommandGroup(after: .pasteboard) {
            Group {
                Divider()
                Button("Edit Last Message") { editLastMessage?() }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                    .disabled(editLastMessage == nil)
                Button("Search\u{2026}") { appActions.focusSearch = true }
                    .keyboardShortcut("f", modifiers: .command)
            }
            .disabled(isLocked)
        }

        CommandMenu("Conversation") {
            Group {
                Button("Next Conversation") { appActions.roomStep += 1 }
                    .keyboardShortcut(.tab, modifiers: .control)
                Button("Previous Conversation") { appActions.roomStep -= 1 }
                    .keyboardShortcut(.tab, modifiers: [.control, .shift])
                Divider()
                Button("New Poll\u{2026}") { appActions.showCreatePoll = true }
            }
            .disabled(isLocked)
        }

        CommandGroup(after: .toolbar) {
            Group {
                Button("Increase Text Size") { MessageTextScale.increase() }
                    .keyboardShortcut("+", modifiers: .command)
                Button("Reset Text Size") { MessageTextScale.reset() }
                    .keyboardShortcut("0", modifiers: [.option, .command])
                Button("Decrease Text Size") { MessageTextScale.decrease() }
                    .keyboardShortcut("-", modifiers: .command)
            }
            .disabled(isLocked)
        }
    }
}
