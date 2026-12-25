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


import Foundation
import Observation

/// Shared observable state that bridges menu commands with the main view hierarchy.
///
/// ``AppActions`` is created at the app level and injected into both the SwiftUI
/// environment (for views) and the ``FileMenuCommands`` struct. ``MainView``
/// observes these flags and presents the corresponding UI.
@Observable
final class AppActions {
    /// One-shot form defaults only; never persist credentials or a session.
    struct SignInHint {
        let userID: String
        let homeserver: String
    }
    var signInHint: SignInHint?
    var showNewMessage = false
    var showCreateRoom = false
    var showCreateSpace = false
    var showJoinRoom = false
    var showRoomDirectory = false
    var focusSearch = false
    /// A room to open, asked for from outside the window: a notification, a
    /// share from another app or a Share menu suggestion. The main view
    /// takes it and clears it.
    var pendingRoomId: String? {
        // What is asked for from outside is in the account, not in the demo.
        didSet { if pendingRoomId != nil { endDemo() } }
    }
    struct ProfileDestination: Equatable {
        let space: String
        let room: String
    }
    var profileDestination: ProfileDestination?
    var showQuickSwitch = false
    /// Opens the switcher on the conversations opened last (⌘E). Set again
    /// while it is open, it moves on to the next one.
    var showRecentRooms = false
    /// Requests to move the selection in the sidebar: incremented for the
    /// next conversation, decremented for the previous one.
    var roomStep = 0
    /// Asks the sidebar to open the next unread conversation.
    var nextUnreadRequest = 0
    /// Asks the open room's compose bar to present the poll composer.
    var showCreatePoll = false
    /// What the inspector column of the open room shows, asked for from its
    /// toolbar or its info.
    var roomPanel: RoomPanel?
    /// The demo's account while the demo runs, in place of a real one.
    private(set) var demo: DemoMatrixService?
    /// The room the account had open, for when the demo is over.
    @ObservationIgnored private var roomBeforeDemo: String?

    func startDemo() {
        guard demo == nil else { return }
        let service = DemoMatrixService()
        service.onExit = { [weak self] in self?.endDemo() }
        roomBeforeDemo = UserDefaults.standard.string(forKey: Self.openRoomKey)
        UserDefaults.standard.removeObject(forKey: Self.openRoomKey)
        demo = service
    }

    /// Back to the account, or to signing in, as it was.
    func endDemo() {
        guard demo != nil else { return }
        UserDefaults.standard.set(roomBeforeDemo, forKey: Self.openRoomKey)
        roomBeforeDemo = nil
        demo = nil
    }

    private static let openRoomKey = "selectedRoomId"
}

/// What can stand beside a conversation apart from its info.
enum RoomPanel: String, Identifiable {
    case threads, media, widgets
    var id: String { rawValue }
}
