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
    @AppStorage("settings.selectedPane") private var selectedPane = SettingsPane.account.rawValue
    @State private var searchText = ""

    private var pane: SettingsPane { SettingsPane(rawValue: selectedPane) ?? .account }

    private var selection: Binding<SettingsPane?> {
        Binding(get: { pane }, set: { if let value = $0 { selectedPane = value.rawValue } })
    }

    private var matchingPanes: [SettingsPane] {
        SettingsPane.allCases.filter {
            searchText.isEmpty || $0.rawValue.localizedStandardContains(searchText)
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
                            Label {
                                Text(item.rawValue)
                            } icon: {
                                Image(systemName: item.symbol)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 26, height: 26)
                                    .background(item.color, in: RoundedRectangle(cornerRadius: 6))
                            }
                            .tag(item)
                        }
                    }
                    .listStyle(.sidebar)
                    .overlay {
                        if matchingPanes.isEmpty {
                            ContentUnavailableView.search(text: searchText)
                        }
                    }
                    .searchable(text: $searchText, placement: .sidebar, prompt: "Search Settings")
                    .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 300)
                } detail: {
                    paneContent
                        .id(pane)
                        .frame(maxWidth: 720)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.background)
                        .navigationTitle(pane.rawValue)
                }
                .navigationSplitViewStyle(.balanced)
#else
                TabView {
                    SettingsAccountTab()
                        .tabItem { Label("Account", systemImage: "person.crop.circle") }
                    SettingsAppearanceTab()
                        .tabItem { Label("Appearance", systemImage: "paintbrush") }
                    SettingsBehaviorTab()
                        .tabItem { Label("Behavior", systemImage: "gearshape") }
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
        case .appearance: SettingsAppearanceTab()
        case .behavior: SettingsBehaviorTab()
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
    case appearance = "Appearance"
    case behavior = "Behavior"
    case contacts = "Contacts"
    case notifications = "Notifications"
    case sessions = "Sessions"
    case encryption = "Encryption"
    case labs = "Labs"
    case acknowledgements = "Acknowledgements"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .account: "person.crop.circle"
        case .appearance: "paintbrush"
        case .behavior: "gearshape"
        case .contacts: "person.crop.circle.badge.checkmark"
        case .notifications: "bell.fill"
        case .sessions: "desktopcomputer"
        case .encryption: "lock.fill"
        case .labs: "flask.fill"
        case .acknowledgements: "doc.text.fill"
        }
    }

    var color: Color {
        switch self {
        case .account: .blue
        case .appearance: .purple
        case .behavior: .gray
        case .contacts: .brown
        case .notifications: .red
        case .sessions: .indigo
        case .encryption: .green
        case .labs: .orange
        case .acknowledgements: .teal
        }
    }
}
#endif
