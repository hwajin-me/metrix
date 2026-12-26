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

import RelayKit
import RelayInterface
import SwiftUI

/// The Behavior tab of the Settings window, providing toggles and pickers for
/// privacy, timeline display, and media preferences.
struct SettingsBehaviorTab: View {
    #if os(macOS)
    @Environment(\.callManager) private var callManager
    @State private var showInternalRTC = false
    #endif
    @AppStorage("compose.voiceShortcut") private var voiceShortcut = true
    @AppStorage("compose.optionsOnTap") private var optionsOnTap = false
    @Environment(\.matrixService) private var readService
    @AppStorage("safety.manualRead") private var manualRead = false
    @AppStorage("safety.sendReadReceipts") private var sendReadReceipts = true
    @AppStorage(ApiLink.key) private var apiOverRTC = false
    @AppStorage("safety.sendTypingNotifications") private var sendTypingNotifications = true
    @AppStorage(MediaPreviewMode.key) private var mediaPreviewMode = MediaPreviewMode.standard
    @AppStorage(TimeHeaderSpacing.key) private var timeHeaders = TimeHeaderSpacing.standard
    @AppStorage(LinkPreviewSetting.key) private var showURLPreviews = LinkPreviewSetting.standard
    #if os(iOS)
    @AppStorage(MessagePlayback.key) private var autoplayMedia = false
    #endif
    @AppStorage("behavior.animateGIFs") private var animateGIFs = GIFAnimationMode.onHover
    @AppStorage("behavior.animateWebP") private var animateWebP = GIFAnimationMode.always
    @AppStorage("behavior.alwaysLoadNewest") private var alwaysLoadNewest = false
    @AppStorage("behavior.showMembershipEvents") private var showMembershipEvents = true
    @AppStorage("behavior.showStateEvents") private var showStateEvents = true

    @AppStorage(ComposeSendKey.key) private var sendKey = ComposeSendKey.return
    @AppStorage(ComposeSettings.returnKeySends) private var returnKeySends = false

    var body: some View {
        Form {
            CombinedSpacesSettingsSection()
            #if os(macOS)
            Section("Internal RTC") {
                Button("Local Network Voice Test") { showInternalRTC = true }
                    .sheet(isPresented: $showInternalRTC) { InternalRTCView(manager: callManager) }
            }
            #endif

            Section {
                #if os(macOS)
                Picker("Send Message With", selection: $sendKey) {
                    ForEach(ComposeSendKey.allCases, id: \.self) { key in
                        Text(key.rawValue).tag(key)
                    }
                }
                #elseif os(iOS)
                Toggle("Return Key Sends", isOn: $returnKeySends)
                Toggle("Show Microphone When Empty", isOn: $voiceShortcut)
                Toggle("Tap for Send Options", isOn: $optionsOnTap)
                Text(optionsOnTap ? "Tap the options button and choose Send Now or Send Later." : "Tap to send immediately. Touch and hold Send for more options.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
            } header: {
                Text("Composing")
            }

            Section("Privacy") {
                Toggle("Mark as Read Manually", isOn: $manualRead)
                    .onChange(of: manualRead) { _, manual in
                        if manual { (readService as? MatrixService)?.cancelPendingReads() }
                    }
                if manualRead {
                    Text("Opening a chat won’t send read receipts or update your reading position on the server. Use Mark as Read in the conversation list when ready.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Toggle("Send Read Receipts", isOn: $sendReadReceipts)
                Toggle("Send Typing Notifications", isOn: $sendTypingNotifications)
            }

            Section("Links") {
                NavigationLink { SpaceLinkSettings() } label: { Label("Space Links", systemImage: "link") }
            }
            if let account = readService.userId() { RevisionControls(account: account).id(account) }
            ChatTypography()
            ReaderFilterSettings()

            Section {
                Toggle("Always Load Newest Messages", isOn: $alwaysLoadNewest)
            } header: {
                Text("Timeline")
            } footer: {
                // swiftlint:disable:next line_length
                Text("When disabled, rooms open at your last read position so you can catch up on missed messages.")
            }

            ConversationPreloadSettings()

            Section {
                Toggle("Show Membership & Profile Changes", isOn: $showMembershipEvents)
                Toggle("Show Room State Changes", isOn: $showStateEvents)
            } header: {
                Text("Timeline Events")
            } footer: {
                // swiftlint:disable:next line_length
                Text("Control which system events appear in the timeline, such as users joining or leaving, and room setting changes.")
            }

            Section {
                Toggle("Send Matrix Requests over MatrixRTC", isOn: $apiOverRTC)
            } header: {
                Text("Connection")
            } footer: {
                // swiftlint:disable:next line_length
                Text("Uses a lasting real-time connection to your homeserver, if it offers one, and connects directly otherwise. Requests stay encrypted between this \(PlatformActions.deviceName) and the homeserver. Takes effect the next time Metrix opens.")
            }

            Section {
                Toggle("Show URL Previews", isOn: $showURLPreviews)
            } header: {
                Text("Link Previews")
            } footer: {
                // swiftlint:disable:next line_length
                Text("A preview is fetched by this \(PlatformActions.deviceName) from the linked site, which then learns your IP address and when you read the message. Addresses on your local network are never fetched.")
            }

            Section {
                Picker("Show the Time", selection: $timeHeaders) {
                    ForEach(TimeHeaderSpacing.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Conversations")
            } footer: {
                Text("The time shows between messages sent this far apart, and at each new day.")
            }

            Section {
                #if os(iOS)
                Toggle("Autoplay Videos and Audio", isOn: $autoplayMedia)
                #endif
                Picker("Animate GIFs", selection: Binding(
                    // A Mac may have synced its choice here.
                    get: { GIFAnimationMode.choices.contains(animateGIFs) ? animateGIFs : .always },
                    set: { animateGIFs = $0 }
                )) {
                    ForEach(GIFAnimationMode.choices, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }

                Picker("Animate WebP", selection: Binding(
                    get: { GIFAnimationMode.choices.contains(animateWebP) ? animateWebP : .always },
                    set: { animateWebP = $0 }
                )) {
                    ForEach(GIFAnimationMode.choices, id: \.self) { mode in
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
            } footer: {
                Text("Photos, videos and files show as they arrive unless you choose otherwise. Hidden ones show when you tap or click them.")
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

    /// There is no pointer to hover with on iPhone and iPad.
    static var choices: [GIFAnimationMode] {
        #if os(iOS)
        [.always, .never]
        #else
        allCases
        #endif
    }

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
    case nowhere

    static let key = "safety.mediaPreviewMode"
    /// Shown everywhere, as in other messaging apps, until changed.
    static let standard = MediaPreviewMode.allRooms

    var label: String {
        switch self {
        case .allRooms: "All conversations"
        case .privateOnly: "Private conversations only"
        case .nowhere: "Nowhere"
        }
    }

    /// Whether media in a conversation shows without a tap.
    func reveals(isPrivate: Bool) -> Bool {
        switch self {
        case .allRooms: true
        case .privateOnly: isPrivate
        case .nowhere: false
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

/// Which spaces show together, chosen here as well as from the space list.
struct CombinedSpacesSettingsSection: View {
    @Environment(\.matrixService) private var matrixService
    private var combined = CombinedSpaces.shared
    @State private var editing: CombinedSpaces.Group?
    @State private var isAdding = false
    @State private var removing: CombinedSpaces.Group?

    var body: some View {
        Section {
            ForEach(combined.groups) { group in
                row(group)
            }
            Button(combined.isConfigured ? "Add Combined Spaces\u{2026}" : "Combine Spaces\u{2026}") { isAdding = true }
                .disabled(matrixService.spaces.isEmpty || combined.groups.count > CombinedSpaces.mostGroups)
                .accessibilityIdentifier("combined.add")
                // On one row: a sheet on a whole section is a sheet of each
                // of its rows, and opening one closed the settings.
                .sheet(isPresented: $isAdding) { CombinedSpacesEditor() }
                .sheet(item: $editing) { CombinedSpacesEditor(group: $0) }
                .confirmationDialog("Stop combining these spaces?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                    titleVisibility: .visible, presenting: removing) { group in
                    Button("Stop Combining", role: .destructive) { combined.remove(group.id) }
                } message: { _ in
                    Text("Each space shows its own conversations again. Your spaces and conversations are not changed.")
                }
        } header: {
            Text("Combined Spaces")
        } footer: {
            Text("Conversations in the spaces you choose show in one list, and a person's conversations from different services, such as text messages and chats, show as one. You can make several lists.")
        }
    }

    private func row(_ group: CombinedSpaces.Group) -> some View {
        HStack(spacing: 10) {
            Button { editing = group } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(combined.title(of: group, spaces: matrixService.spaces)).foregroundStyle(Color.primary).lineLimit(1)
                    if group.name != nil {
                        Text(names(of: group)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .accessibilityHint("Changes its name and spaces")
            Button("Stop Combining", systemImage: "minus.circle.fill", role: .destructive) { removing = group }
                .labelStyle(.iconOnly)
                .foregroundStyle(.red)
        }
        // Each button in the row takes its own taps.
        .buttonStyle(.borderless)
    }

    private func names(of group: CombinedSpaces.Group) -> String {
        matrixService.spaces.filter { group.spaces.contains($0.id) }.map(\.name).sorted().formatted(.list(type: .and))
    }
}

private struct ConversationPreloadSettings: View {
    @AppStorage(ConversationPreloadRule.key) private var rule = ConversationPreloadRule.standard
    @AppStorage(ConversationPreloadRule.countKey) private var count = ConversationPreloadRule.defaultCount

    var body: some View {
        Section {
            Picker("Preload Chats", selection: $rule) {
                ForEach(ConversationPreloadRule.allCases, id: \.self) { option in
                    Text(option.label).tag(option)
                }
            }
            if rule != .off {
                Stepper("Chat Limit: \(count)", value: $count, in: ConversationPreloadRule.counts)
            }
        } header: {
            Text("Background Loading")
        } footer: {
            Text("Prepare messages while you use the app. Recent chats are the ones you opened last. A higher limit uses more memory and data. Loading pauses in Low Data Mode or when the device gets too warm.")
        }
    }
}
