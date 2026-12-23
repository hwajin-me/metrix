// Copyright 2026 Link Dupont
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
import RelayInterface
import SwiftUI

// MARK: - Settings View

/// Account and application preferences.
struct SettingsView: View {
    @Environment(\.matrixService) private var matrixService

#if os(macOS)
    @AppStorage(SettingsIconStyle.key) private var icons = SettingsIconStyle.automatic
    @AppStorage("settings.selectedPane") private var selectedPane = SettingsPane.account.rawValue
    @State private var searchText = ""

    private var pane: SettingsPane { SettingsPane(rawValue: selectedPane) ?? .account }

    private var selection: Binding<SettingsPane?> {
        Binding(get: { pane }, set: { if let value = $0 { selectedPane = value.rawValue } })
    }

    private var matchingPanes: [SettingsPane] {
        SettingsPane.allCases.filter {
            searchText.isEmpty || $0.rawValue.localizedStandardContains(searchText)
                || $0.contents.contains { $0.localizedStandardContains(searchText) }
        }
    }
#endif

    var body: some View {
        Group {
            if matrixService.userId() != nil {
#if os(macOS)
                NavigationSplitView {
                    List(selection: selection) {
                        ForEach(matchingPanes) { item in
                            Group {
                                switch icons {
                                case .hidden: Text(item.rawValue)
                                case .automatic: Label(item.rawValue, systemImage: item.symbol)
                                case .accent, .monochrome:
                                    Label { Text(item.rawValue) } icon: {
                                        if icons == .accent { Image(systemName: item.symbol).foregroundStyle(.tint) }
                                        else { Image(systemName: item.symbol).foregroundStyle(.primary) }
                                    }
                                }
                            }
                            .tag(item)
                        }
                    }
                    .listStyle(.sidebar)
                    // The panes are the window: hiding their list leaves no way back.
                    .toolbar(removing: .sidebarToggle)
                    .overlay {
                        if matchingPanes.isEmpty {
                            ContentUnavailableView.search(text: searchText)
                        }
                    }
                    .searchable(text: $searchText, placement: .sidebar, prompt: "Search Settings")
                    .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 300)
                } detail: {
                    paneContent
                        .toolbarFade()
                        .id(pane)
                        .readableContentWidth(680)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .navigationTitle(pane.rawValue)
                }
                .navigationSplitViewStyle(.balanced)
#else
                TabView {
                    SettingsAccountTab()
                        .tabItem { Label("Account", systemImage: "person.crop.circle") }
                    SettingsGeneralTab()
                        .tabItem { Label("General", systemImage: "gearshape") }
                    SettingsAppearanceTab()
                        .tabItem { Label("Appearance", systemImage: "paintbrush") }
                    SettingsBehaviorTab()
                        .tabItem { Label("Behavior", systemImage: "slider.horizontal.3") }
                    SettingsDevicesTab()
                        .tabItem { Label("Devices & Sync", systemImage: "laptopcomputer.and.iphone") }
                    SettingsNotificationsTab()
                        .tabItem { Label("Notifications", systemImage: "bell") }
                    SettingsSessionsTab()
                        .tabItem { Label("Sessions", systemImage: "desktopcomputer") }
                    SettingsEncryptionTab()
                        .tabItem { Label("Encryption", systemImage: "lock.fill") }
                    SettingsLabsTab()
                        .tabItem { Label("Labs", systemImage: "flask") }
                    SettingsAcknowledgementsTab()
                        .tabItem { Label("Acknowledgements", systemImage: "doc.text") }
                }
#endif
            } else {
                ContentUnavailableView(
                    "Not Signed In",
                    systemImage: "person.crop.circle.badge.questionmark",
                    description: Text("Sign in to access settings.")
                )
            }
        }
#if os(macOS)
        .frame(minWidth: 720, minHeight: 480)
#else
        .frame(width: 480)
#endif
    }

#if os(macOS)
    @ViewBuilder
    private var paneContent: some View {
        switch pane {
        case .account: SettingsAccountTab()
        case .general: SettingsGeneralTab()
        case .appearance: SettingsAppearanceTab()
        case .behavior: SettingsBehaviorTab()
        case .devices: SettingsDevicesTab()
        case .shortcuts: SettingsShortcutsTab()
        case .contacts: SettingsContactsTab()
        case .notifications: SettingsNotificationsTab()
        case .sessions: SettingsSessionsTab()
        case .encryption: SettingsEncryptionTab()
        case .labs: SettingsLabsTab()
        case .acknowledgements: SettingsAcknowledgementsTab()
        }
    }
#endif
}

// MARK: - Previews

#Preview("General") {
    SettingsView()
        .environment(\.matrixService, PreviewMatrixService())
}

#Preview("Verification — Emoji") {
    VerificationSheet(
        viewModel: PreviewSessionVerificationViewModel(
            state: .showingEmojis,
            emojis: PreviewSessionVerificationViewModel.sampleEmojis
        )
    )
}

#Preview("Verification — Idle") {
    VerificationSheet(viewModel: PreviewSessionVerificationViewModel())
}

#Preview("Verification — No Other Devices") {
    VerificationSheet(viewModel: PreviewSessionVerificationViewModel(hasOtherDevices: false))
}

#Preview("Verification — Recovery Key") {
    VerificationSheet(viewModel: PreviewSessionVerificationViewModel(state: .enteringRecoveryKey))
}

#if os(macOS)
private enum SettingsPane: String, CaseIterable, Identifiable {
    case account = "Account"
    case general = "General"
    case appearance = "Appearance"
    case behavior = "Behavior"
    case devices = "Devices & Sync"
    case shortcuts = "Keyboard Shortcuts"
    case contacts = "Contacts"
    case notifications = "Notifications"
    case sessions = "Sessions"
    case encryption = "Encryption"
    case labs = "Labs"
    case acknowledgements = "Acknowledgements"

    var id: String { rawValue }

    /// What a pane holds, for the search to find it by.
    var contents: [String] {
        switch self {
        case .account: ["Display Name", "Photo", "User ID", "Homeserver", "Search Index", "Password", "Keep Me Signed In", "Cache", "Log Out", "Delete Account"]
        case .appearance: ["Menus", "Settings Icons", "New Message", "Unread", "Sort", "List Text", "Appearance Profiles", "Colors", "Accent", "List Font", "Dark", "Light", "Liquid Glass", "Profile Pictures", "Avatar", "Space Icon", "List Size", "Message Font", "Text Size", "Bubbles", "Background"]
        case .general: ["Server Status", "Bridges", "Response Time", "Homeserver"]
        case .behavior: ["Combined Spaces", "Read Receipts", "Typing", "Link Previews", "GIF", "Media", "Timeline", "Ignored Users"]
        case .shortcuts: ["Keyboard", "Commands", "Send", "Return"]
        case .devices: ["My Devices", "iCloud", "Nearby", "Peer", "P2P", "Messages in iCloud", "Approve", "Background"]
        case .contacts: ["Address Book"]
        case .notifications: ["Device Priority", "Bridges", "Gateway", "Mentions", "Keywords", "Calls", "Invitations", "Preview", "Reminder", "Banner", "In-App", "Sound", "Test Notification", "Push"]
        case .sessions: ["Devices", "Verify", "QR Code", "Sign Out"]
        case .encryption: ["Recovery Key", "Key Backup", "Verification", "Verification Reminder", "Session Not Verified"]
        case .labs: ["Experiments"]
        case .acknowledgements: ["Licences", "Licenses", "Open Source"]
        }
    }

    var symbol: String {
        switch self {
        case .account: "person.crop.circle"
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .behavior: "slider.horizontal.3"
        case .devices: "laptopcomputer.and.iphone"
        case .shortcuts: "keyboard"
        case .contacts: "person.crop.circle.badge.checkmark"
        case .notifications: "bell.fill"
        case .sessions: "desktopcomputer"
        case .encryption: "lock.fill"
        case .labs: "flask.fill"
        case .acknowledgements: "doc.text.fill"
        }
    }
}
#endif
