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

import RelayInterface
import SwiftUI

/// The settings, laid out as the system's own: the account first, then the
/// pages behind coloured icons.
struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.matrixService) private var matrixService
    @State private var name = ""
    @State private var path: [Page]

    enum Page: Hashable { case account }

    /// - Parameter start: The page to open at, with the list behind it.
    init(start: Page? = nil) {
        _path = State(initialValue: start.map { [$0] } ?? [])
    }
    @State private var avatarURL: String?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    NavigationLink(value: Page.account) { account }
                        .accessibilityIdentifier("settings.account")
                }
                Section("Session") {
                    SignInAgainButton()
                        .labelStyle(.titleAndIcon)
                        .buttonStyle(.borderless)
                        .tint(.accentColor)
                }
                Section {
                    link("General", "gearshape.fill", .gray) { SettingsGeneralTab() }
                    link("Notifications", "bell.badge.fill", .red) { SettingsNotificationsTab() }
                    link("Calls (Beta)", "phone.fill", .green) { CallSettings() }
                    link("Appearance", "paintbrush.fill", .blue) { SettingsAppearanceTab() }
                    link("Behavior", "slider.horizontal.3", .orange) { SettingsBehaviorTab() }
                    link("Devices & Sync", "laptopcomputer.and.iphone", .teal) { SettingsDevicesTab() }
                    link("Local Storage", "internaldrive", .gray) { LocalMediaStorage() }
                    link("Contacts", "person.crop.circle.fill", .brown) { SettingsContactsTab() }
                    link("Keyboard Shortcuts", "keyboard", .gray) { SettingsShortcutsTab() }
                }
                Section {
                    link("Sessions", "iphone", .green) { SettingsSessionsTab() }
                    link("Encryption", "lock.fill", .indigo) { SettingsEncryptionTab() }
                }
                AppLockSettingsSection()
                Section {
                    link("Acknowledgements", "doc.text.fill", .gray) { SettingsAcknowledgementsTab() }
                    LabeledContent("Version", value: Self.version)
                }
            }
            .navigationTitle("Settings")
            .navigationDestination(for: Page.self) { _ in page(SettingsAccountTab(), "Account") }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } }
            }
            .task {
                name = await matrixService.userDisplayName() ?? ""
                avatarURL = await matrixService.userAvatarURL()
            }
        }
    }

    private var account: some View {
        let userId = matrixService.userId() ?? ""
        return HStack(spacing: UIArea.pages.gap(14)) {
            AvatarView(name: name.isEmpty ? userId : name, mxcURL: avatarURL, size: UIArea.pages.size(60), colorID: userId)
            VStack(alignment: .leading, spacing: 2) {
                Text(name.isEmpty ? userId : name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let server = matrixService.homeserverAddress() { ServerAliasLabel(server: server) }
                Text(name.isEmpty ? "Account and security" : userId)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, UIArea.pages.gap(4))
    }

    private func page(_ content: some View, _ title: LocalizedStringKey) -> some View {
        content.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }

    private func link(
        _ title: LocalizedStringKey, _ symbol: String, _ color: Color, @ViewBuilder content: @escaping () -> some View
    ) -> some View {
        NavigationLink { page(content(), title) } label: { SettingsRowLabel(title: title, symbol: symbol, color: color) }
    }

    private static let version: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        return "\(version) (\(info?["CFBundleVersion"] as? String ?? ""))"
    }()
}

/// A title after a white symbol on a coloured tile, as in the system's
/// settings.
struct SettingsRowLabel: View {
    @AppStorage(SettingsIconStyle.key) private var style = SettingsIconStyle.automatic
    let title: LocalizedStringKey
    let symbol: String
    let color: Color

    var body: some View {
        if style == .hidden {
            Text(title)
        } else {
            Label {
                Text(title)
            } icon: {
                let icon = Image(systemName: symbol).font(.system(size: UIArea.pages.size(15))).frame(width: UIArea.pages.size(29), height: UIArea.pages.size(29))
                switch style {
                case .accent: icon.foregroundStyle(.tint)
                case .monochrome: icon.foregroundStyle(.primary)
                default:
                    icon.foregroundStyle(.white)
                        .background(color.gradient, in: .rect(cornerRadius: Radius.small, style: .continuous))
                }
            }
        }
    }
}
