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
import RelayKit
import SwiftUI
import UserNotifications

// MARK: - View Model

@Observable
final class NotificationSettingsViewModel {
    var directMessagesMode: DefaultNotificationMode = .allMessages
    var groupRoomsMode: DefaultNotificationMode = .mentionsAndKeywordsOnly
    var callsEnabled = true
    var invitesEnabled = true
    var roomMentionsEnabled = true
    var userMentionsEnabled = true
    var keywords: [String] = []
    var isLoading = true
    var hasConfigurationMismatch = false
    var isFixingMismatch = false
    var systemNotificationsGranted: Bool?
    var timeSensitive: UNNotificationSetting?
    var roomsWithCustomSettings: [String] = []
    var errorReporter: ErrorReporter?

    private var matrixService: (any MatrixServiceProtocol)?
    @ObservationIgnored private var lastUpdate: Task<Void, Never>?
    @ObservationIgnored private var revisions: [AnyKeyPath: Int] = [:]

    @MainActor
    func load(service: any MatrixServiceProtocol) async {
        matrixService = service
        // Each by itself: one that cannot be read must not leave the ones
        // after it showing a default as though it were the account's.
        var failure: Error?
        func read<T>(_ value: () async throws -> T) async -> T? {
            do { return try await value() } catch {
                failure = failure ?? error
                return nil
            }
        }
        if let mode = await read({ try await service.getDefaultNotificationMode(isOneToOne: true) }) { directMessagesMode = mode }
        if let mode = await read({ try await service.getDefaultNotificationMode(isOneToOne: false) }) { groupRoomsMode = mode }
        if let on = await read({ try await service.isCallNotificationEnabled() }) { callsEnabled = on }
        if let on = await read({ try await service.isInviteNotificationEnabled() }) { invitesEnabled = on }
        if let on = await read({ try await service.isRoomMentionEnabled() }) { roomMentionsEnabled = on }
        if let on = await read({ try await service.isUserMentionEnabled() }) { userMentionsEnabled = on }
        if let words = await read({ try await service.getNotificationKeywords() }) { keywords = words }
        if let consistent = await read({ try await service.hasConsistentNotificationSettings() }) {
            hasConfigurationMismatch = !consistent
        }
        if let rooms = await read({ try await service.roomsWithCustomNotificationSettings() }) { roomsWithCustomSettings = rooms }
        if let failure {
            errorReporter?.report(.notificationSettingsFailed(failure.readableDescription))
        }

        isLoading = false

        // Asked last: the settings above need not wait for the system.
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        systemNotificationsGranted = settings.authorizationStatus == .authorized
    }

    @MainActor
    func update(onFailure: @escaping @MainActor () -> Void = {}, _ block: @escaping (any MatrixServiceProtocol) async throws -> Void) {
        guard let matrixService else { onFailure(); return }
        // One after another: two choices sent at once could arrive the wrong
        // way round and leave the server with the older.
        let before = lastUpdate
        lastUpdate = Task {
            await before?.value
            do {
                try await block(matrixService)
            } catch {
                onFailure()
                errorReporter?.report(.notificationSettingsFailed(error.readableDescription))
            }
        }
    }

    /// Shows a choice at once, and takes it back if it cannot be saved —
    /// unless another has been made since.
    @MainActor
    func change<Value>(
        _ field: ReferenceWritableKeyPath<NotificationSettingsViewModel, Value>, to value: Value,
        _ block: @escaping (any MatrixServiceProtocol) async throws -> Void
    ) {
        let previous = self[keyPath: field]
        self[keyPath: field] = value
        let revision = revisions[field, default: 0] + 1
        revisions[field] = revision
        update(onFailure: { [weak self] in
            guard let self, self.revisions[field] == revision else { return }
            self[keyPath: field] = previous
        }, block)
    }

    /// The conversation follows the defaults again.
    @MainActor
    func restoreDefault(_ roomId: String) {
        update { [weak self] in
            try await $0.restoreDefaultRoomNotificationMode(roomId: roomId)
            self?.roomsWithCustomSettings.removeAll { $0 == roomId }
        }
    }

    @MainActor
    func fixConfigurationMismatch() {
        guard !isFixingMismatch else { return }
        isFixingMismatch = true
        Task {
            do {
                try await matrixService?.fixInconsistentNotificationSettings()
                hasConfigurationMismatch = false
                // Reload modes after fix
                if let service = matrixService {
                    directMessagesMode = try await service.getDefaultNotificationMode(isOneToOne: true)
                    groupRoomsMode = try await service.getDefaultNotificationMode(isOneToOne: false)
                }
            } catch {
                errorReporter?.report(.notificationSettingsFailed(error.readableDescription))
            }
            isFixingMismatch = false
        }
    }

    @MainActor
    func addKeyword(_ keyword: String) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !keywords.contains(trimmed) else { return }
        keywords.append(trimmed)
        update(onFailure: { [weak self] in self?.keywords.removeAll { $0 == trimmed } }) {
            try await $0.addNotificationKeyword(trimmed)
        }
    }

    @MainActor
    func removeKeyword(_ keyword: String) {
        guard let index = keywords.firstIndex(of: keyword) else { return }
        keywords.remove(at: index)
        update(onFailure: { [weak self] in
            guard let self, !self.keywords.contains(keyword) else { return }
            self.keywords.insert(keyword, at: min(index, self.keywords.count))
        }) { try await $0.removeNotificationKeyword(keyword) }
    }
}

// MARK: - Notifications Tab

/// The Notifications tab of the Settings window, providing controls for default
/// notification modes, mention and keyword settings, and other notification toggles.
struct TimelineUnreadBadge: View {
    let count: UInt
    let style: ListUnreadStyle
    let rgb: Int

    var body: some View {
        let tint = Color(cgColor: TimelineArrivalPreferences.color(rgb))
        if style.showsCount {
            Text(verbatim: ListUnreadStyle.label(count))
                .font(.caption2.bold().monospacedDigit())
                .foregroundStyle(TimelineArrivalPreferences.darkText(rgb) ? Color.black : Color.white)
                .padding(.horizontal, 5)
                .frame(minWidth: 19, minHeight: 19)
                .background(tint, in: Capsule())
                .fixedSize()
        } else if style == .dot {
            Circle().fill(tint).frame(width: 9, height: 9)
        }
    }
}

enum TimelineArrivalPreferences {
    static let styleKey = "notifications.timelineArrival.style"
    static func darkText(_ rgb: Int) -> Bool {
        func linear(_ byte: Int) -> Double {
            let v = Double(byte & 255) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb >> 16) + 0.7152 * linear(rgb >> 8) + 0.0722 * linear(rgb) > 0.179
    }
    static let previewKey = "notifications.timelineArrival.preview"
    static let colorKey = "notifications.timelineArrival.dotRGB"
    static let defaultColor = 0xC66B70

    static func color(_ rgb: Int) -> CGColor {
        CGColor(srgbRed: Double((rgb >> 16) & 255) / 255,
                green: Double((rgb >> 8) & 255) / 255,
                blue: Double(rgb & 255) / 255, alpha: 1)
    }

    static func rgb(_ color: CGColor) -> Int? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let components = color.converted(to: space, intent: .defaultIntent, options: nil)?.components,
              components.count >= 3 else { return nil }
        return components.prefix(3).reduce(0) { rgb, component in
            (rgb << 8) | Int((min(1, max(0, component)) * 255).rounded())
        }
    }
}

struct SettingsNotificationsTab: View {
    @AppStorage(TimelineArrivalPreferences.styleKey) private var timelineBadge = ListUnreadStyle.count
    @AppStorage(TimelineArrivalPreferences.previewKey) private var showTimelinePreview = true
    @AppStorage(TimelineArrivalPreferences.colorKey) private var timelineDotRGB = TimelineArrivalPreferences.defaultColor
    @Environment(\.scenePhase) private var scenePhase
    @State private var showBridges = false
    @State private var bannerSampleID: UUID?
    @AppStorage(NotificationPreview.key) private var bannerPreview = NotificationPreview.standard
    @AppStorage(BannerPlacement.key) private var bannerPlacement = BannerPlacement.automatic
    @AppStorage(InAppNotificationStyle.key) private var bannerStyle = InAppNotificationStyle.standard
    @AppStorage(InAppBannerDuration.key) private var bannerDuration = InAppBannerDuration.standard
    @AppStorage(MentionNotificationPolicy.focusKey, store: NotificationIcon.defaults)
    private var mentionsBreakThroughFocus = false
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @State private var viewModel = NotificationSettingsViewModel()

    var body: some View {
        Form {
            if viewModel.systemNotificationsGranted == false { systemPermissionSection }
            NotificationPreviewSection()
            PushServerSection()
            PushPreferencesSection()
            NotificationPrioritySection()
            MessageAlertSettings()
            Section("While Reading Older Messages") {
                Toggle("Show New Message Preview", isOn: $showTimelinePreview)
                Picker("Unread Indicator", selection: $timelineBadge) {
                    Text("Count").tag(ListUnreadStyle.count)
                    Text("Dot").tag(ListUnreadStyle.dot)
                    Text("Hidden").tag(ListUnreadStyle.hidden)
                }
                HStack {
                    TimelineUnreadBadge(count: 123, style: timelineBadge, rgb: timelineDotRGB)
                    ColorPicker("Badge Color", selection: Binding(
                        get: { TimelineArrivalPreferences.color(timelineDotRGB) },
                        set: { if let rgb = TimelineArrivalPreferences.rgb($0) { timelineDotRGB = rgb } }
                    ), supportsOpacity: false)
                }
            }
            Section {
                Button("Bridge Notifications & Status", systemImage: "arrow.triangle.branch") {
                    showBridges = true
                }
                .accessibilityIdentifier("notifications.bridges")
            }
            if viewModel.isLoading {
                Section {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, UIArea.pages.gap(8))
                }
            } else {
                if viewModel.hasConfigurationMismatch {
                    configurationMismatchSection
                }
                defaultLevelsSection
                AlertChoiceSection(target: .everything)
                CustomAlertsSection()
                mentionsSection
                otherSection
                if !viewModel.roomsWithCustomSettings.isEmpty {
                    customRoomsSection
                }
            }
            InAppNotificationSection()
            NotificationTrySection { bannerSampleID = UUID() }
            LocalReminderSection()
        }
        .formStyle(.grouped)
        .overlay(alignment: bannerPlacement.alignment) {
            if bannerStyle == .banner, let sampleID = bannerSampleID {
                InAppBannerView(
                    message: InAppBanners.sample(preview: bannerPreview),
                    onTap: { bannerSampleID = nil },
                    onDismiss: { bannerSampleID = nil },
                    onHold: { _ in })
                    .padding(.horizontal, UIArea.banners.gap(12))
                    .padding(.top, UIArea.banners.gap(6))
                    .id(sampleID)
                    .task(id: bannerDuration) {
                        guard let length = bannerDuration.length else { return }
                        do {
                            try await Task.sleep(for: length)
                            if bannerSampleID == sampleID { bannerSampleID = nil }
                        } catch {}
                    }
            }
        }
        .onChange(of: bannerStyle) { bannerSampleID = nil }
        .sheet(isPresented: $showBridges) {
            NavigationStack {
                SettingsGeneralTab()
                    .navigationTitle("Bridges & Server")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showBridges = false }
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 440)
            #endif
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            if !Task.isCancelled {
                viewModel.systemNotificationsGranted = settings.authorizationStatus == .authorized
                viewModel.timeSensitive = settings.timeSensitiveSetting
            }
        }
        .task {
            viewModel.errorReporter = errorReporter
            await viewModel.load(service: matrixService)
        }
    }

    // MARK: - Configuration Mismatch

    private var configurationMismatchSection: some View {
        Section {
            VStack(alignment: .leading, spacing: UIArea.pages.gap(8)) {
                Label("Inconsistent Notification Settings", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fontWeight(.medium)
                Text(
                    "Your notification settings for encrypted and unencrypted rooms are "
                    + "out of sync, likely from an older Matrix client. This can cause "
                    + "unexpected notification behavior."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)

                Button("Fix Settings") {
                    viewModel.fixConfigurationMismatch()
                }
                .disabled(viewModel.isFixingMismatch)
            }
            .padding(.vertical, UIArea.pages.gap(4))
        }
    }

    // MARK: - System Permission Warning

    private var systemPermissionSection: some View {
        Section {
            VStack(alignment: .leading, spacing: UIArea.pages.gap(8)) {
                Label("System Notifications Disabled", systemImage: "bell.slash.fill")
                    .foregroundStyle(.red)
                    .fontWeight(.medium)
                Text(
                    "Metrix does not have permission to show notifications. "
                    + "Enable notifications in System Settings to receive alerts."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)

                Button("Open System Settings…") {
                    PlatformActions.openNotificationSettings()
                }
            }
            .padding(.vertical, UIArea.pages.gap(4))
        }
    }

    // MARK: - Default Notification Levels

    private var defaultLevelsSection: some View {
        Section {
            Picker("Direct Messages", selection: directMessagesBinding) {
                ForEach(DefaultNotificationMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            Picker("Group Rooms", selection: groupRoomsBinding) {
                ForEach(DefaultNotificationMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
        } header: {
            Text("Default Notification Level")
        } footer: {
            Text("Used for every conversation without a level of its own.")
        }
    }

    // MARK: - Mentions & Keywords

    private var mentionsSection: some View {
        Section {
            Toggle("Time-Sensitive Mentions", isOn: $mentionsBreakThroughFocus)
                .disabled(viewModel.timeSensitive == .notSupported)
            if viewModel.timeSensitive == .notSupported {
                Text("Time-sensitive alerts are unavailable on this device.").font(.footnote)
            } else if mentionsBreakThroughFocus && viewModel.timeSensitive == .disabled {
                Text("Enable Time Sensitive Notifications in system notification settings.").font(.footnote)
            }
            Toggle("When I'm mentioned", isOn: userMentionsBinding)
            Toggle("When the whole room is notified", isOn: roomMentionsBinding)

            KeywordsEditor(
                keywords: viewModel.keywords,
                onAdd: { viewModel.addKeyword($0) },
                onRemove: { viewModel.removeKeyword($0) }
            )
        } header: {
            Text("Mentions & Keywords")
        } footer: {
            Text("Time-sensitive alerts depend on your system notification and Focus settings. Metrix filters still apply.")
        }
    }

    // MARK: - Other

    private var otherSection: some View {
        Section("Other") {
            Toggle("Invitations", isOn: invitesBinding)
            Toggle("Calls", isOn: callsBinding)
        }
    }

    // MARK: - Rooms with Custom Settings

    private var customRoomsSection: some View {
        Section {
            ForEach(viewModel.roomsWithCustomSettings, id: \.self) { roomId in
                if let room = matrixService.rooms.first(where: { $0.id == roomId }) {
                    HStack(spacing: UIArea.pages.gap(10)) {
                        ContactAvatarView(room: room, size: UIArea.pages.size(24))
                        Text(room.name)
                            .lineLimit(1)
                        Spacer()
                        if let mode = room.notificationMode {
                            Menu(mode.label) {
                                ForEach(RoomNotificationMode.allCases, id: \.self) { choice in
                                    Button(choice.label) {
                                        viewModel.update { try await $0.setRoomNotificationMode(roomId: roomId, mode: choice) }
                                    }
                                }
                                Divider()
                                Button("Restore Default", systemImage: "arrow.uturn.backward") {
                                    viewModel.restoreDefault(roomId)
                                }
                            }
                            .font(.callout)
                            .fixedSize()
                        }
                    }
                }
            }
        } header: {
            Text("Conversations with Their Own Level")
        }
    }

    // MARK: - Bindings

    private var directMessagesBinding: Binding<DefaultNotificationMode> {
        Binding(
            get: { viewModel.directMessagesMode },
            set: { newValue in
                viewModel.change(\.directMessagesMode, to: newValue) { try await $0.setDefaultNotificationMode(isOneToOne: true, mode: newValue) }
            }
        )
    }

    private var groupRoomsBinding: Binding<DefaultNotificationMode> {
        Binding(
            get: { viewModel.groupRoomsMode },
            set: { newValue in
                viewModel.change(\.groupRoomsMode, to: newValue) { try await $0.setDefaultNotificationMode(isOneToOne: false, mode: newValue) }
            }
        )
    }

    private var callsBinding: Binding<Bool> {
        Binding(
            get: { viewModel.callsEnabled },
            set: { newValue in
                viewModel.change(\.callsEnabled, to: newValue) { try await $0.setCallNotificationEnabled(newValue) }
            }
        )
    }

    private var invitesBinding: Binding<Bool> {
        Binding(
            get: { viewModel.invitesEnabled },
            set: { newValue in
                viewModel.change(\.invitesEnabled, to: newValue) { try await $0.setInviteNotificationEnabled(newValue) }
            }
        )
    }

    private var roomMentionsBinding: Binding<Bool> {
        Binding(
            get: { viewModel.roomMentionsEnabled },
            set: { newValue in
                viewModel.change(\.roomMentionsEnabled, to: newValue) { try await $0.setRoomMentionEnabled(newValue) }
            }
        )
    }

    private var userMentionsBinding: Binding<Bool> {
        Binding(
            get: { viewModel.userMentionsEnabled },
            set: { newValue in
                viewModel.change(\.userMentionsEnabled, to: newValue) { try await $0.setUserMentionEnabled(newValue) }
            }
        )
    }
}

// MARK: - Keywords Editor

/// An inline keyword list with an add field. Keywords appear as removable tags
/// below the text field.
private struct KeywordsEditor: View {
    let keywords: [String]
    var onAdd: (String) -> Void
    var onRemove: (String) -> Void

    @State private var newKeyword = ""

    var body: some View {
        VStack(alignment: .leading, spacing: UIArea.pages.gap(8)) {
            HStack {
                TextField("Add keyword…", text: $newKeyword)
                    .labelsHidden()
                    .sheetField()
                    .onSubmit { addKeyword() }

                Button("Add", action: addKeyword)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .disabled(newKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !keywords.isEmpty {
                FlowLayout(spacing: UIArea.pages.gap(6)) {
                    ForEach(keywords, id: \.self) { keyword in
                        KeywordTag(keyword: keyword) {
                            onRemove(keyword)
                        }
                    }
                }
            }
        }
    }

    private func addKeyword() {
        let trimmed = newKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onAdd(trimmed)
        newKeyword = ""
    }
}

// MARK: - Keyword Tag

/// A small capsule displaying a keyword with a remove button.
private struct KeywordTag: View {
    let keyword: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: UIArea.pages.gap(4)) {
            Text(keyword)
                .font(.callout)

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.caption)
                    #if os(iOS)
                    .frame(width: UIArea.pages.size(44), height: UIArea.pages.size(44))
                    #else
                    .frame(width: UIArea.pages.size(24), height: UIArea.pages.size(24))
                    #endif
                    .contentShape(.rect)
            }
                .accessibilityLabel("Remove keyword \(keyword)")
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .labelStyle(.iconOnly)
        }
        .padding(.horizontal, UIArea.pages.gap(8))
        .padding(.vertical, UIArea.pages.gap(4))
        .background(.quaternary, in: .capsule)
    }
}

#Preview {
    TabView {
        SettingsNotificationsTab()
            .tabItem { Label("Notifications", systemImage: "bell") }
    }
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 480)
}
#Preview("Per-Room Overrides") {
    let service = PreviewMatrixService()
    // Set custom notification modes on some rooms
    service.rooms[0].notificationMode = .mentionsAndKeywordsOnly // Design Team
    service.rooms[2].notificationMode = .mute                   // Matrix HQ
    service.customNotificationRoomIds = [
        "!design:matrix.org",
        "!hq:matrix.org",
    ]

    return TabView {
        SettingsNotificationsTab()
            .tabItem { Label("Notifications", systemImage: "bell") }
    }
    .environment(\.matrixService, service)
    .frame(width: 480)
}

// MARK: - Notification Content

/// What a notification may reveal. Local to this Mac, so shown even when the
/// server-side settings above cannot be loaded.
private struct NotificationPreviewSection: View {
    @AppStorage(NotificationPreview.key) private var preview = NotificationPreview.standard
    @AppStorage(NotificationIcon.key, store: NotificationIcon.defaults)
    private var icon = NotificationIcon.standard
    #if os(iOS)
    @AppStorage(NotificationIcon.mediaKey, store: NotificationIcon.defaults)
    private var mediaPreviews = true
    #endif

    var body: some View {
        #if os(iOS)
        // A label short enough for the value to stay on its row, as in the
        // section above, and the explanation below.
        Section {
            picker("Show")
            if preview == .nameAndMessage {
                Toggle("Photo and Video Previews", isOn: $mediaPreviews)
            }
            iconPicker
            iconPreview
        } header: {
            Text("Notification Content")
        } footer: {
            // swiftlint:disable:next line_length
            Text("The system keeps notifications in its own database, outside the encryption Metrix applies to your messages, until you clear them. No Name or Message also keeps your conversations out of the share sheet. Touch and hold a notification to preview a photo or video frame without marking it as read. Media previews require Name and Message and are hidden when App Lock is enabled.")
        }
        #else
        Section {
            picker("Show in Notifications")
            iconPicker
            iconPreview
        } header: {
            Text("Notification Content")
            // swiftlint:disable:next line_length
            Text("macOS keeps notifications in its own database, outside the encryption Metrix applies to your messages, until you clear them. No Name or Message also keeps your conversations out of the Share menu. Received Photo shows a sent photo with Name and Message only; other messages show the profile picture.")
        }
        #endif
    }

    private var iconPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Icon", selection: $icon) {
                ForEach(NotificationIcon.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            Text(iconHelp)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(preview == .nothing)
    }

    private var iconPreview: some View {
        HStack(spacing: 10) {
            if preview == .nothing || icon == .appIcon {
                AppIconPreview(choice: .current, size: 40)
            } else if icon == .photo && preview == .nameAndMessage {
                Image(systemName: "photo.fill").foregroundStyle(.white).frame(width: 40, height: 40)
                    .background(.teal.gradient, in: .rect(cornerRadius: 9))
            } else if icon == .space {
                Image(systemName: "person.2.fill").foregroundStyle(.white).frame(width: 40, height: 40)
                    .background(.indigo.gradient, in: .rect(cornerRadius: 9))
            } else {
                AvatarView(name: "Alex", mxcURL: nil, size: 40)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(sampleText.title)
                    .font(.subheadline.weight(.semibold))
                Text(sampleText.body)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Text("Now").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Notification preview")
    }

    private var sampleText: (title: String, body: String) {
        preview.banner(roomName: "Alex", author: "Alex",
                       message: "Are we still on for lunch tomorrow?", isDirect: true)
    }

    private var iconHelp: String {
        if preview == .nothing { return String(localized: "Only the app icon is shown when names are hidden.") }
        if preview == .nameOnly && icon == .photo { return String(localized: "Photos are hidden in Name Only mode. The profile picture is shown instead.") }
        return switch icon {
        case .profile: String(localized: "Shows the sender’s picture, or the conversation picture when unavailable.")
        case .space: String(localized: "Shows the Space picture when available, then the conversation picture.")
        case .appIcon: String(localized: "Shows Metrix’s app mark.")
        case .photo: String(localized: "Shows a received photo when available, then the sender’s picture.")
        }
    }

    private func picker(_ title: LocalizedStringKey) -> some View {
        Picker(title, selection: $preview) {
            ForEach(NotificationPreview.allCases) { option in
                Text(option.title).tag(option)
            }
        }
    }
}

struct BannerAppearanceControls: View {
    @AppStorage("notifications.inApp.expand") private var canExpand = true
    @AppStorage("notifications.inApp.space") private var showSpace = true
    @AppStorage(InAppBannerSize.key) private var size = InAppBannerSize.standard
    @AppStorage(InAppBannerDuration.key) private var duration = InAppBannerDuration.standard
    @AppStorage(BannerPlacement.key) private var placement = BannerPlacement.automatic
    @AppStorage(BannerPlacement.pictureKey) private var picture = true
    @AppStorage(BannerPlacement.timeKey) private var time = true
    @AppStorage(BannerPlacement.countKey) private var count = true

    var body: some View {
        Picker("Banner Size", selection: $size) {
            ForEach(InAppBannerSize.allCases) { Text($0.title).tag($0) }
        }
        Picker("Stays For", selection: $duration) {
            ForEach(InAppBannerDuration.allCases) { Text($0.title).tag($0) }
        }
        Picker("Position", selection: $placement) {
            ForEach(BannerPlacement.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
        Toggle("Show Picture", isOn: $picture)
        Toggle("Show Space", isOn: $showSpace)
        Toggle("Press and Hold to Expand Preview", isOn: $canExpand)
        Toggle("Show Time", isOn: $time)
        Toggle("Show Message Count", isOn: $count)
    }
}

struct BannerAppearanceSection: View {
    @AppStorage(NotificationPreview.key) private var preview = NotificationPreview.standard
    @AppStorage(BannerPlacement.key) private var placement = BannerPlacement.automatic

    var body: some View {
        Section {
            let sample = InAppMessage(roomId: "", title: "Alex", body: "Are we still on for lunch tomorrow?",
                                      pictureName: "Alex", pictureURL: nil, pictureID: nil,
                                      isMention: false, count: 3, isSample: true)
            InAppBannerView(message: sample.limited(to: preview), onTap: {}, onDismiss: {}, onHold: { _ in })
                .frame(maxWidth: .infinity, alignment: placement.alignment)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            BannerAppearanceControls()
        } header: {
            Text("In-App Banners")
        } footer: {
            Text("Profiles save the look and duration of Metrix banners. Choose delivery, sound and privacy in Notifications.")
        }
    }
}

/// While Metrix is open: how a new message shows.
private struct InAppNotificationSection: View {
    @AppStorage(InAppNotificationStyle.key) private var style = InAppNotificationStyle.standard
    @AppStorage(InAppNotificationStyle.soundKey) private var playsSound = true
    @AppStorage(InAppNotificationStyle.hapticKey) private var vibrates = true
    @AppStorage(InAppBannerDuration.key) private var duration = InAppBannerDuration.standard

    var body: some View {
        Section {
            Picker("Show", selection: $style) {
                ForEach(InAppNotificationStyle.allCases) { Text($0.title).tag($0) }
            }
            if style == .banner {
                BannerAppearanceControls()
                Toggle("Play Sound", isOn: $playsSound)
                #if os(iOS)
                Toggle("Vibrate", isOn: $vibrates)
                #endif
            }
        } header: {
            Text("While Using Metrix")
        } footer: {
            Text("A message in the conversation you are reading never shows a banner. The Metrix banner opens the conversation when you \(tapOrClick) it, and swipes away.")
            if style == .banner, duration == .untilDismissed {
                Text("A newer message from another conversation takes its place after 10 seconds.")
            }
        }
    }

    private var tapOrClick: String {
        #if os(iOS)
        String(localized: "tap")
        #else
        String(localized: "click")
        #endif
    }
}

/// What a notification will look like, with the choices above, and a way to
/// see a real one.
private struct NotificationTrySection: View {
    let showBanner: () -> Void
    #if os(iOS)
    @Environment(\.matrixService) private var matrixService
    @AppStorage(PushServer.enabledKey) private var pushEnabled = true
    @AppStorage(PushServer.storageKey) private var chosenGateway = ""
    @State private var sendingPush = false
    @State private var pushMessage: String?
    #endif
    @AppStorage(NotificationPreview.key) private var preview = NotificationPreview.standard
    @AppStorage(InAppNotificationStyle.key) private var style = InAppNotificationStyle.standard
    @State private var sentSystem = false
    @State private var sampleError: String?

    var body: some View {
        Section {
            InAppBannerView(
                message: sample, onTap: {}, onDismiss: {}, onHold: { _ in })
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .allowsHitTesting(false)
                .accessibilityLabel(Text("Preview: \(sample.title), \(sample.body)"))
            Button("Show Metrix Banner", systemImage: "rectangle.topthird.inset.filled") {
                showBanner()
            }
            .disabled(style != .banner)
            Button(sentSystem ? "Local Test Scheduled" : "Send Local Test Notification", systemImage: "bell.badge") {
                Task { await sendSystemSample() }
            }
            .disabled(sentSystem)
            if let sampleError { Text(sampleError).foregroundStyle(.red) }
            #if os(iOS)
            Button(sendingPush ? "Sending Test Push…" : "Send Test Push to This iPhone", systemImage: "bell.badge") {
                Task { await sendPushSample() }
            }
            .disabled(sendingPush || !canSendPushSample)
            if let pushMessage { Text(pushMessage) }
            #endif
        } header: {
            Text("Preview")
        } footer: {
            Text("The local test checks system alerts after 5 seconds.")
            #if os(iOS)
            Text("The remote test requires a registered iPhone, the homeserver gateway, and a homeserver administrator account.")
            #endif
        }
    }

    private var sample: InAppMessage { InAppBanners.sample(preview: preview) }

    #if os(iOS)
    private var canSendPushSample: Bool {
        let push = PushRegistration.shared
        return pushEnabled && push.state == .registered && !push.registrationMissing
            && chosenGateway.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && matrixService.userId() != nil
    }

    private func sendPushSample() async {
        guard !sendingPush, canSendPushSample, let service = matrixService as? MatrixService,
              let owner = service.userId(), let token = PushRegistration.shared.deviceToken,
              let app = PushRegistration.appId else { return }
        sendingPush = true
        pushMessage = nil
        defer { sendingPush = false }
        do {
            let accepted = try await service.sendAPNsTest(owner: owner, app: app, pushkey: token)
            guard matrixService.userId() == owner else { return }
            pushMessage = accepted
                ? String(localized: "Apple accepted the test push. Check this iPhone’s notifications.")
                : String(localized: "Apple did not accept the test push. Check the gateway and device registration.")
        } catch let error as MatrixHTTPError where error.status == 403 {
            pushMessage = String(localized: "Your homeserver requires an administrator account to send test pushes.")
        } catch {
            pushMessage = String(localized: "The homeserver could not send a test push. Check that its APNs test endpoint is available for this device.")
        }
    }
    #endif

    private func sendSystemSample() async {
        let center = UNUserNotificationCenter.current()
        sampleError = nil
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard granted else {
            sampleError = String(localized: "Allow notifications in System Settings to try this alert.")
            return
        }
        let content = UNMutableNotificationContent()
        content.title = sample.title
        content.body = sample.body
        content.sound = .default
        content.threadIdentifier = "metrix.sample"
        do {
            try await center.add(UNNotificationRequest(
                identifier: "metrix.sample", content: content,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
        } catch {
            sampleError = String(localized: "Could not schedule the test notification. Try again.")
            return
        }
        sentSystem = true
        try? await Task.sleep(for: .seconds(6))
        sentSystem = false
    }
}

/// Device-local, one-shot reminders. Only the interval is kept in preferences.
private struct LocalReminderSection: View {
    @AppStorage("reminder.hours") private var hours = 1
    @AppStorage("reminder.minutes") private var minutes = 0
    @State private var note = ""
    @State private var status = ""
    @State private var saving = false

    var body: some View {
        Section("Remind Later") {
            TextField("What should I remind you about?", text: $note, axis: .vertical)
                .lineLimit(1...5)
            Stepper("Hours: \(hours)", value: $hours, in: 0...168)
            Stepper("Minutes: \(minutes)", value: $minutes, in: 0...59)
            Button("Schedule Reminder", systemImage: "bell.badge") {
                let seconds = TimeInterval(hours * 3600 + minutes * 60)
                let body = note.trimmingCharacters(in: .whitespacesAndNewlines)
                saving = true
                Task {
                    defer { saving = false }
                    do {
                        let center = UNUserNotificationCenter.current()
                        guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                            status = "Allow notifications in system settings."
                            return
                        }
                        let content = UNMutableNotificationContent()
                        content.title = "Metrix"
                        content.body = body
                        content.sound = .default
                        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
                        try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: trigger))
                        status = "Scheduled for " + Date.now.addingTimeInterval(seconds).formatted(date: .abbreviated, time: .shortened)
                        note = ""
                    } catch { status = error.localizedDescription }
                }
            }
            .disabled(saving || hours + minutes == 0 || note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

extension NotificationIcon {
    /// Where the setting is kept: on iOS in the app group, where the
    /// notification service extension reads it; on the Mac, where the app
    /// posts its own banners, in the app's own defaults.
    static var defaults: UserDefaults? {
        #if os(iOS)
        UserDefaults(suiteName: AppGroup.identifier)
        #else
        UserDefaults.standard
        #endif
    }
}
