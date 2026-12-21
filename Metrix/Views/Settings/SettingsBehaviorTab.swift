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

/// The Behavior tab of the Settings window, providing toggles and pickers for
/// privacy, timeline display, and media preferences.
struct SettingsBehaviorTab: View {
    @AppStorage("safety.sendReadReceipts") private var sendReadReceipts = true
    @AppStorage("safety.sendTypingNotifications") private var sendTypingNotifications = true
    @AppStorage("safety.mediaPreviewMode") private var mediaPreviewMode = MediaPreviewMode.privateOnly
    @AppStorage(LinkPreviewSetting.key) private var showURLPreviews = LinkPreviewSetting.standard
    @AppStorage("behavior.animateGIFs") private var animateGIFs = GIFAnimationMode.onHover
    @AppStorage("behavior.alwaysLoadNewest") private var alwaysLoadNewest = true
    @AppStorage("behavior.showMembershipEvents") private var showMembershipEvents = true
    @AppStorage("behavior.showStateEvents") private var showStateEvents = true

    var body: some View {
        Form {
            SettingsSyncSection()
            CloudActivitySection()
            DeviceApprovalSection()
            NearbyDevicesSection()

            Section("Privacy") {
                Toggle("Send Read Receipts", isOn: $sendReadReceipts)
                Toggle("Send Typing Notifications", isOn: $sendTypingNotifications)
            }

            ReaderFilterSettings()

            Section {
                Toggle("Always Load Newest Messages", isOn: $alwaysLoadNewest)
            } header: {
                Text("Timeline")
                // swiftlint:disable:next line_length
                Text("When disabled, rooms open at your last read position so you can catch up on missed messages.")
            }

            Section {
                Toggle("Show Membership & Profile Changes", isOn: $showMembershipEvents)
                Toggle("Show Room State Changes", isOn: $showStateEvents)
            } header: {
                Text("Timeline Events")
                // swiftlint:disable:next line_length
                Text("Control which system events appear in the timeline, such as users joining or leaving, and room setting changes.")
            }

            Section {
                Toggle("Show URL Previews", isOn: $showURLPreviews)
            } header: {
                Text("Link Previews")
                // swiftlint:disable:next line_length
                Text("A preview is fetched by this \(PlatformActions.deviceName) from the linked site, which then learns your IP address and when you read the message. Addresses on your local network are never fetched.")
            }

            Section {
                Picker("Animate GIFs", selection: $animateGIFs) {
                    ForEach(GIFAnimationMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }

                Picker("Show Media Previews In", selection: $mediaPreviewMode) {
                    ForEach(MediaPreviewMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
            } header: {
                Text("Media")
                Text("Hidden previews can always be revealed by clicking on the media.")
            }

            IgnoredUsersSection()
        }
        .formStyle(.grouped)
    }
}

// MARK: - GIF Animation Mode

/// Controls when GIF images animate in the timeline.
enum GIFAnimationMode: String, CaseIterable {
    case always
    case onHover
    case never

    var label: String {
        switch self {
        case .always: "Always"
        case .onHover: "On hover"
        case .never: "Never"
        }
    }
}

// MARK: - Media Preview Mode

enum MediaPreviewMode: String, CaseIterable {
    case allRooms
    case privateOnly

    var label: String {
        switch self {
        case .allRooms: "All rooms"
        case .privateOnly: "Private rooms only"
        }
    }
}

#Preview {
    TabView {
        SettingsBehaviorTab()
            .tabItem { Label("Behavior", systemImage: "gearshape") }
    }
    .frame(width: 480)
}

private struct ReaderFilterSettings: View {
    @AppStorage(ReaderFilter.bridgeKey) private var hideBridges = true
    @AppStorage(ReaderFilter.customKey) private var custom = ""
    @State private var draft = ""

    private var ids: [String] { ReaderFilter(custom: custom).hidden.sorted() }
    private var candidate: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        let parts = candidate.dropFirst().split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        return candidate.hasPrefix("@") && !candidate.contains(where: \.isWhitespace)
            && parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty && !ids.contains(candidate)
    }

    var body: some View {
        Section {
            Toggle("Hide Bridge Bots", isOn: $hideBridges)
                .accessibilityIdentifier("readers.hideBots")
            ForEach(ids, id: \.self) { id in
                HStack {
                    Text(verbatim: id).lineLimit(2)
                    Spacer()
                    Button("Remove", systemImage: "minus.circle", role: .destructive) {
                        custom = ids.filter { $0 != id }.joined(separator: "\n")
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            HStack {
                TextField("@bot:example.org", text: $draft)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityIdentifier("readers.id")
                Button("Hide") {
                    guard valid else { return }
                    custom = (ids + [candidate]).joined(separator: "\n")
                    draft = ""
                }
                .buttonStyle(.borderless).disabled(!valid)
                .accessibilityIdentifier("readers.add")
            }
        } header: {
            Text("Read by")
        } footer: {
            Text("Hide imessagebot, kakaotalkbot and kakaobot from reader lists. Add other Matrix IDs to hide on this device. This only changes what you see, not which receipts you send.")
        }
    }
}
