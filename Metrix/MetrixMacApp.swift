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

import AppKit
import Intents
import os
import RelayKit
import RelayInterface
import SwiftUI
import UserNotifications

private let logger = Logger(subsystem: "Relay", category: "DeepLink")

/// The main entry point for the Relay macOS application.
///
/// ``MetrixMacApp`` creates the ``MatrixService``, injects it into the SwiftUI environment,
/// manages the dock badge for unread counts, and posts local notifications for new
/// mentions, direct messages, and incoming verification requests.
@main
struct MetrixMacApp: App {
    /// `true` when Xcode is running the process solely to render SwiftUI
    /// previews. Checked once at launch so that heavy services (Matrix SDK,
    /// keychain, network monitor, etc.) are never created in preview mode.
    private static let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"

    init() {
        // Carries an existing Colored choice over from the Bool this setting
        // used to be, before any view reads the new key. Without it, anyone
        // who had picked Colored would silently land back on Grey.
        MessageBubbleStyle.migrateLegacySettingIfNeeded()
        InterfaceStyle.migrateAppearance()
        ProfileDevice.current.activate(in: .standard, force: true)

        // Attachments are viewed and played from memory; nothing decrypted is
        // written to disk. Earlier builds did write copies, and this removes
        // any they left behind.
        MediaFileHelper.removeDecryptedFiles()
        // Once the application exists, the Dock icon chosen in Settings.
        DispatchQueue.main.async { AppIconChoice.showStoredInDock() }
    }

    @State private var matrixService = MatrixService()
    @State private var callManager = CallManager()
    @State private var notificationDelegate = NotificationDelegate()
    @State private var appActions = AppActions()
    @State private var composeDraftStore = ComposeDraftStore()
    /// Held here so playback outlives every timeline rebuild below it.
    @State private var audioPlayback = AudioPlaybackCoordinator()
    @State private var showClearCacheConfirmation = false
    @State private var checkingForMacUpdate = false
    @AppStorage("automaticallyChecksForMacUpdates") private var automaticallyChecksForMacUpdates = true
    @AppStorage("lastMacUpdateCheck") private var lastMacUpdateCheck = 0.0
    private var macBackground = MacBackground.shared

    @Environment(\.openWindow) private var openWindow

    @AppStorage("selectedRoomId") private var selectedRoomId: String?
    @State private var catchUpDigest = CatchUpDigest()
    @AppStorage(NotificationPreview.key) private var notificationPreview = NotificationPreview.standard

    @MainActor
    private func checkForMacUpdate(automatic: Bool = false) async {
        guard !checkingForMacUpdate else { return }
        checkingForMacUpdate = true
        defer { checkingForMacUpdate = false }

        struct Release: Decodable {
            let tag_name: String
        }
        let alert = NSAlert()
        do {
            let feed = URL(string: "https://raw.githubusercontent.com/hwajin-me/homebrew-tap/main/updates/metrix.json")!
            let (data, response) = try await URLSession.shared.data(from: feed)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let release = try? JSONDecoder().decode(Release.self, from: data),
                  release.tag_name.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$"#, options: .regularExpression) != nil,
                  let installedVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                  let installedBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String else {
                throw URLError(.cannotParseResponse)
            }
            lastMacUpdateCheck = Date.now.timeIntervalSince1970
            let available = String(release.tag_name.dropFirst())
            let installed = "\(installedVersion)-\(installedBuild)"
            guard available.compare(installed, options: .numeric) == .orderedDescending else {
                guard !automatic else { return }
                alert.messageText = String(localized: "Metrix is up to date.")
                alert.runModal()
                return
            }
            alert.messageText = String(localized: "A Metrix update is available.")
            alert.informativeText = available
            alert.addButton(withTitle: String(localized: "View Release"))
            alert.addButton(withTitle: String(localized: "Later"))
            if alert.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "https://github.com/hwajin-me/homebrew-tap/releases/tag/metrix-\(release.tag_name)") {
                NSWorkspace.shared.open(url)
            }
        } catch {
            guard !automatic, !Task.isCancelled else { return }
            alert.messageText = String(localized: "Could not check for updates.")
            alert.runModal()
        }
    }

    private var mainCommandsEnabled: Bool {
        if case .loggedIn = shownService.authState { return true }
        return false
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            contentView
                .task(id: automaticallyChecksForMacUpdates) {
                    guard automaticallyChecksForMacUpdates, !Self.isPreview,
                          ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
                    while !Task.isCancelled {
                        if Date.now.timeIntervalSince1970 - lastMacUpdateCheck >= 86_400 {
                            await checkForMacUpdate(automatic: true)
                        }
                        do {
                            try await Task.sleep(for: .seconds(3_600))
                        } catch {
                            return
                        }
                    }
                }
        }
        .defaultSize(width: 880, height: 560)
        .commands {
            FileMenuCommands(appActions: appActions, isLoggedIn: mainCommandsEnabled)
            EditLastMessageCommand()
            SearchCommand(appActions: appActions, isLoggedIn: mainCommandsEnabled)
            QuickSwitchCommand(appActions: appActions, isLoggedIn: mainCommandsEnabled)
            // Grouped: the builder of older SDKs takes at most ten.
            Group {
                ConversationCommands(appActions: appActions, isLoggedIn: mainCommandsEnabled)
                SidebarCommands()
                InspectorCommands()
                TextSizeCommands()
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    Task { await checkForMacUpdate() }
                }
                .disabled(checkingForMacUpdate)
                Toggle("Check for Updates Automatically", isOn: $automaticallyChecksForMacUpdates)
            }
            CommandGroup(replacing: .appTermination) {
                Button("Clear Cache…") {
                    showClearCacheConfirmation = true
                }
                Divider()
                Button(macBackground.showsMenuBar ? "Keep Running in Background" : "Quit Metrix…") {
                    macBackground.handleQuitCommand()
                }
                .keyboardShortcut("q", modifiers: .command)
            }
            CommandGroup(after: .toolbar) {
                // What pulling down does on iPhone: the sync and the open
                // conversations brought up to date.
                Button("Refresh") {
                    let service = shownService
                    Task { await service.refreshNow() }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled({ if case .loggedIn = shownService.authState { false } else { true } }())
            }
            CommandGroup(after: .windowArrangement) {
                Button("Metrix") {
                    MainWindow.show { openWindow(id: "main") }
                }
                .keyboardShortcut("0", modifiers: .command)
            }
            CommandGroup(after: .help) {
                Divider()
                Button(appActions.demo == nil ? "Try the Demo" : "Exit Demo", systemImage: "sparkles") {
                    if appActions.demo == nil { appActions.startDemo() } else { appActions.endDemo() }
                    MainWindow.show { openWindow(id: "main") }
                }
            }
        }

        MenuBarExtra(isInserted: Binding(
            get: { macBackground.showsMenuBar },
            // Set again with the same value as the scene updates: only a
            // change is written, or every write updates the scene again.
            set: { if macBackground.showsMenuBar != $0 { macBackground.showsMenuBar = $0 } })) {
            MetrixMenuBarContent(
                service: shownService,
                open: { MainWindow.show { openWindow(id: "main") } },
                openRoom: { roomId in
                    UserDefaults.standard.set(roomId, forKey: "selectedRoomId")
                    appActions.pendingRoomId = roomId
                    MainWindow.show { openWindow(id: "main") }
                })
        } label: {
            MetrixMenuBarLabel(service: shownService)
        }
        Settings {
            SettingsView()
                .environment(\.callManager, callManager)
                .environment(appActions)
                .environment(\.matrixService, appActions.demo ?? shownService)
                .environment(\.audioPlayback, audioPlayback)
                .environment(\.errorReporter, matrixService.errorReporter)
                .windowTheme()
                // Also here: the setting can change while no main window is open.
                .onChange(of: notificationPreview) {
                    applyNotificationPreview()
                }
        }
        // One bar for the title and the toolbar, where a Settings scene would
        // stack them.
        .windowToolbarStyle(.unified)

        WindowGroup("Conversation", id: "room", for: UUID.self) { $id in
            RoomWindow(id: id)
                .environment(\.matrixService, appActions.demo ?? shownService)
                .environment(\.callManager, callManager)
                .environment(\.audioPlayback, audioPlayback)
                .environment(\.errorReporter, matrixService.errorReporter)
                .windowTheme()
        }
        .defaultSize(width: 520, height: 680)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("Activity Log", id: "activity-log") {
            ActivityLogView()
                .environment(\.matrixService, matrixService)
                .environment(\.activityLog, matrixService.activityLog)
                .windowTheme()
        }
        .defaultSize(width: 900, height: 600)
        .keyboardShortcut("a", modifiers: [.option, .command])

        Window("Call", id: "call") {
            CallWindowView()
                .environment(\.matrixService, matrixService)
                .environment(\.callManager, callManager)
                .windowTheme()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 360, height: 540)
        .defaultPosition(.topTrailing)
        .defaultLaunchBehavior(.suppressed)
    }

    /// Development builds can be started on sample data, to look at the
    /// windows without an account.
    private var shownService: any MatrixServiceProtocol {
        #if DEBUG
        if ProcessInfo.processInfo.environment["METRIX_TEST_SAMPLE_DATA"] == "1" { return Self.sampleService }
        #endif
        return matrixService
    }

    #if DEBUG
    private static let sampleService = PreviewMatrixService()
    #endif

    /// The root content view, configured with real services at runtime or
    /// bare (using environment-key defaults) during Xcode previews.
    @ViewBuilder private var contentView: some View {
        if Self.isPreview {
            ContentView()
                .windowTheme()
        } else {
            ContentView()
                .inAppBanners { appActions.pendingRoomId = $0 }
                .environment(\.matrixService, shownService)
                .environment(\.callManager, callManager)
                .environment(\.errorReporter, matrixService.errorReporter)
                .environment(\.composeDraftStore, composeDraftStore)
                .environment(appActions)
                .onChange(of: callManager.hasActiveCall) { _, active in
                    if active { CallRinger.shared.stop() }
                }
                .onChange(of: selectedRoomId) {
                    // Opening a room answers its ring, whether or not the
                    // user then joins.
                    CallRinger.shared.stop()
                }
                .background { DockBadgeObserver(matrixService: matrixService) }
                .task(id: matrixService.directorySession) {
                    guard (matrixService.directorySession) != nil else { return }
                    await matrixService.refreshDirectoryWhileActive()
                }
                .task(id: matrixService.shouldStartInitialHistory) {
                    guard matrixService.shouldStartInitialHistory else { return }
                    await matrixService.loadInitialHistory()
                }
                .task {
                    matrixService.willSignOut = { [callManager] in
                        await callManager.endCall()
                        await PendingRoomLeaves.shared.finish()
                        await matrixService.cancelManagedFetch()
                    }
                }
                .onChange(of: matrixService.authState) { old, state in
                    // A session that ended without a sign-out (revoked elsewhere).
                    if case .loggedIn = old, old != state {
                        Task { @MainActor in
                            await callManager.endCall()
                        }
                    }
                }
                .onChange(of: matrixService.authState, initial: true) { _, state in
                    if case .loggedIn = state {
                        MacBackground.shared.signedIn(true)
                    } else {
                        audioPlayback.stop()
                        MacBackground.shared.signedIn(false)
                    }
                }
                .onChange(of: matrixService.authState) { _, state in
                    if state == .loggedOut {
                        catchUpDigest.reset()
                        composeDraftStore.removeAll()
                        // Delivered banners hold decrypted text; the last
                        // room is the previous account's.
                        UNUserNotificationCenter.current().removeAllDeliveredNotifications(); InAppBanners.shared.clear()
                        selectedRoomId = nil
                        // Per-room settings are keyed by room ID, and those
                        // IDs are the previous account's too.
                        RoomBehaviorStore.shared.removeAll()
                        AlertStore.shared.forgetAccount()
                        RecentSearches.shared.removeAll()
                    }
                }
                .onChange(of: notificationPreview, initial: true) {
                    applyNotificationPreview()
                }
                .onChange(of: matrixService.pendingVerificationRequest?.id) { _, newValue in
                    if newValue != nil, let request = matrixService.pendingVerificationRequest {
                        postVerificationNotification(request: request)
                    }
                }
                .onOpenURL { url in
                    if let uri = MatrixURI(url: url) {
                        logger.info("Received deep link: \(url.absoluteString)")
                        appActions.endDemo()
                        matrixService.pendingDeepLink = uri
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    Task { await MessageFocusIntent.refresh() }
                    checkForPendingShare()
                }
                .onContinueUserActivity(NSStringFromClass(INSendMessageIntent.self)) { activity in
                    if let intent = activity.interaction?.intent as? INSendMessageIntent,
                       let roomId = intent.conversationIdentifier {
                        logger.info("Received share suggestion for room: \(roomId)")
                        appActions.pendingRoomId = roomId
                    }
                }
                .task {
                    await setupNotifications()
                    matrixService.onNotificationEvent = { event in
                        // A call is announced below, when it is seen to begin.
                        guard event.callEventId == nil else { return }
                        Task { @MainActor in
                            self.handleNotificationEvent(event)
                        }
                    }
                    matrixService.onCallStarted = { room in
                        Task { @MainActor in
                            self.handleCallStarted(in: room)
                        }
                    }
                }
                .alert("Clear Cache", isPresented: $showClearCacheConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Clear Cache", role: .destructive) {
                        MessageBubbleContent.invalidateParseCaches()
                        Task { await matrixService.clearLocalData() }
                    }
                } message: {
                    Text("This clears cached events, media, avatars and the share sheet room list, then syncs again. You stay signed in. Archives, the search index and pending shares are kept.")
                }
                .windowTheme(isMain: true)
        }
    }

    // MARK: - Notifications

    private func setupNotifications() async {
        let center = UNUserNotificationCenter.current()
        center.delegate = notificationDelegate
        notificationDelegate.matrixService = matrixService
        notificationDelegate.appActions = appActions
        let openWindow = openWindow
        notificationDelegate.openMainWindow = { openWindow(id: "main") }
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])

        // Register the verification request notification category with an Accept action.
        let acceptAction = UNNotificationAction(
            identifier: NotificationDelegate.acceptActionIdentifier,
            title: "Accept",
            options: [.foreground]
        )
        let verificationCategory = UNNotificationCategory(
            identifier: NotificationDelegate.verificationCategoryIdentifier,
            actions: [acceptAction],
            intentIdentifiers: []
        )
        let replyAction = UNTextInputNotificationAction(
            identifier: NotificationDelegate.replyActionIdentifier,
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Message"
        )
        let markReadAction = UNNotificationAction(
            identifier: NotificationDelegate.markReadActionIdentifier,
            title: String(localized: "Mark as Read"),
            options: []
        )
        let roomMessageCategory = UNNotificationCategory(
            identifier: NotificationDelegate.roomMessageCategoryIdentifier,
            actions: [replyAction, markReadAction],
            intentIdentifiers: []
        )
        center.setNotificationCategories([verificationCategory, roomMessageCategory])
    }

    private var foregroundRoom: String? {
        guard NSApp.isActive else { return nil }
        if let room = RoomWindows.shared.focusedRoom(in: matrixService) { return room }
        return MainWindow.window?.isKeyWindow == true ? selectedRoomId : nil
    }

    /// Announces a call that just started in a room: a notification that
    /// opens the room, and for a direct chat a ring, unless the user is
    /// already on a call or has that room in front of them.
    private func handleCallStarted(in room: RoomSummary) {
        guard !callManager.hasActiveCall,
              matrixService.effectiveNotificationMode(room.notificationMode, isDirect: room.isDirect) != .mute
        else { return }
        let isWatching = foregroundRoom == room.id
        if room.isDirect && !isWatching {
            CallRinger.shared.start()
        }

        let content = UNMutableNotificationContent()
        content.title = NotificationPreview.current.callTitle(roomName: room.name, isDirect: room.isDirect)
        content.body = "Open the room to join."
        content.sound = room.isDirect ? nil : .default
        content.threadIdentifier = room.id
        content.userInfo = ["roomId": room.id, "userId": matrixService.userId() ?? "",
                            NotificationPreview.limitKey: NotificationPreview.current.rawValue, "metrixCall": true]
        content.categoryIdentifier = NotificationDelegate.roomMessageCategoryIdentifier
        content.interruptionLevel = isWatching ? .passive : .timeSensitive
        let request = UNNotificationRequest(
            identifier: "call-\(room.id)-\(Date.now.timeIntervalSince1970)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    /// Handles a notification event from the room list manager.
    ///
    /// Posts a system notification banner and/or plays a sound when a room has new
    /// unread activity, respecting the room's effective notification mode:
    /// - **All Messages**: sound + banner for every message.
    /// - **Mentions & Keywords Only**: sound + banner only for mentions.
    /// - **Mute**: no sound or banner.
    /// - **Default** (`nil`): DMs behave as All Messages; groups as Mentions & Keywords Only.
    ///
    /// When the user is actively viewing the room, the banner is suppressed but
    /// the sound still plays (if warranted by the notification mode).
    private func handleNotificationEvent(_ event: RoomNotificationEvent) {
        if let placeholder = event.removesID {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [placeholder])
        }
        let effectiveMode = matrixService.effectiveNotificationMode(
            event.notificationMode, isDirect: event.isDirect
        )

        // Muted rooms produce no sound, banner, or other system notification.
        guard effectiveMode != .mute else { return }

        // For "Mentions & Keywords Only", only notify when the message is a mention.
        if effectiveMode == .mentionsAndKeywordsOnly, !event.isMention {
            return
        }

        if event.callEventId == nil, NotificationPriority.quiet(matrixService.userId()) {
            return
        }

        if event.callEventId == nil, NSApp.isActive, InAppNotificationStyle.current == .off { return }
        if event.callEventId == nil, !FocusAudience.allows(in: NotificationIcon.defaults,
            owner: matrixService.userId(), sender: event.senderId, room: event.roomId, body: event.focusText) { return }
        // Only what came before this session is gathered into one.
        guard !event.isCatchUp || event.isMention else {
            catchUpDigest.add(roomID: event.roomId, direct: event.isDirect)
            return
        }
        let preview = UserDefaults.standard.string(forKey: NotificationPreview.key)
            .flatMap(NotificationPreview.init(rawValue:)) ?? .standard
        let kind = MessageAlert(direct: event.isDirect, mention: event.isMention)
        let filter = MessageAlert.Filter.current(in: NotificationIcon.defaults)
        let watching = foregroundRoom == event.roomId && InAppBanners.shared.canShowInApp
        if !watching, filter.allows(kind),
           InAppBanners.shared.present(event, preview: preview, isAppActive: NSApp.isActive, owner: matrixService.userId()) { return }
        let content = UNMutableNotificationContent()
        let banner = preview.banner(
            roomName: event.roomName, author: event.messageAuthor,
            message: event.messageBody, isDirect: event.isDirect
        )
        content.title = banner.title
        content.body = banner.body
        content.sound = event.playsSound
            ? AlertStore.shared.choices.sound(room: event.roomId, sender: event.senderId) : nil
        if event.isMention,
           NotificationIcon.defaults?.bool(forKey: MentionNotificationPolicy.focusKey) == true {
            content.interruptionLevel = .timeSensitive
        }
        if event.callEventId == nil { kind.apply(to: content, filter: filter) }
        content.threadIdentifier = event.roomId
        content.userInfo = ["roomId": event.roomId, "userId": matrixService.userId() ?? "",
                            NotificationPreview.limitKey: preview.rawValue]
        content.userInfo["event_id"] = event.messageEventId
        content.categoryIdentifier = NotificationDelegate.roomMessageCategoryIdentifier

        // Suppress the banner when the user is actively viewing this room,
        // but still deliver the notification so the sound plays.
        // Only with the conversation window in front, not Settings or a menu.
        if watching { content.interruptionLevel = .passive }

        // With the picture the user chose; the plain banner when it has none.
        if event.callEventId == nil, event.replacementID == nil, event.removesID == nil,
           content.interruptionLevel != .passive,
           MessageBursts.shared.collect(owner: matrixService.userId(), room: event.roomId,
                                        kind: kind, seconds: MessageBursts.window) { return }
        let identifier = event.replacementID ?? "room-\(event.roomId)-\(Date.now.timeIntervalSince1970)"
        MacNotificationBanner.post(content, identifier: identifier, for: event, preview: preview, service: matrixService)
    }

    /// Suggests conversations to macOS only when notifications may name them.
    ///
    /// With No Name or Message chosen, the share sheet's suggestions would
    /// still hand macOS the room and sender names the user chose to withhold.
    private func applyNotificationPreview() {
        matrixService.allowsShareSuggestions = notificationPreview != .nothing
    }

    /// Checks the app group container for a pending share from the share extension.
    ///
    /// The extension writes the share ID to `latest-share-id.txt` and activates
    /// the app. This method reads that file, loads the corresponding pending share
    /// record, navigates to the target room, and stages the attachments in the
    /// compose bar for user review.
    private func checkForPendingShare() {
        PendingShareStore.takeAll().forEach(stage)
    }

    private func stage(_ share: PendingShare) {
        let shareId = share.id
        let idString = shareId.uuidString

        logger.info("Share handoff: \(share.filenames.count) file(s) for room \(share.roomId)")

        // Navigate to the target room.
        appActions.pendingRoomId = share.roomId

        // Resolve file URLs from the app group container and stage them.
        let fileURLs = share.filenames.compactMap { PendingShareStore.fileURL(for: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        let draft = composeDraftStore.draft(for: share.roomId)
        if let text = share.text { draft.appendShared(text, shareId: share.id) }

        guard !fileURLs.isEmpty else {
            if share.text == nil { logger.warning("No valid files found for pending share \(idString)") }
            PendingShareStore.remove(id: shareId)
            return
        }

        // Stage attachments in the compose bar for the target room.
        let staged = draft.stageAttachments(fileURLs, errorReporter: matrixService.errorReporter)
        // The copies are removed after send by TimelineViewModel.sendAttachment.
        PendingShareStore.finish(share, staged: staged)
    }

    private func postVerificationNotification(request: IncomingVerificationRequest) {
        let content = UNMutableNotificationContent()
        content.title = "Verification Request"
        content.body = "Another device (\(request.deviceId)) wants to verify this session."
        content.sound = .default
        content.categoryIdentifier = NotificationDelegate.verificationCategoryIdentifier
        content.userInfo = ["flowId": request.flowId]

        let notificationRequest = UNNotificationRequest(
            identifier: "verification-\(request.flowId)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(notificationRequest)
    }
}

// MARK: - File Menu Commands

/// Replaces the default File menu items with room-related commands.
///
/// The focused conversation takes precedence over composing a new message.
struct FileMenuCommands: Commands {
    @FocusedValue(\.detachRoom) private var detachRoom
    let appActions: AppActions
    let isLoggedIn: Bool

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            if let detachRoom {
                Button("Open Conversation in New Window", systemImage: "macwindow.badge.plus", action: detachRoom)
                    .keyboardShortcut("n", modifiers: .command)
            }
            CreationMenuItems(actions: appActions, shortcuts: true, messageShortcut: detachRoom == nil)
                .disabled(!isLoggedIn)
        }
    }
}

// MARK: - Edit Last Message Command

/// Adds an "Edit Last Message" item (⌘E) to the Edit menu.
///
/// The command reads the ``EditLastMessageKey`` focused value published by
/// ``TimelineView``.  When a timeline is focused and contains at least one
/// outgoing text message, pressing ⌘E starts editing that message.
struct EditLastMessageCommand: Commands {
    @FocusedValue(\.editLastMessage) private var editLastMessage
    @FocusedValue(\.stepReply) private var stepReply

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Button("Edit Last Message") {
                editLastMessage?()
            }
            // Not ⌘E, which macOS gives to "Use Selection for Find".
            .keyboardShortcut("e", modifiers: [.command, .option])
            .disabled(editLastMessage == nil)
            Button("Reply to Previous Message") { stepReply?(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .control])
                .disabled(stepReply == nil)
            Button("Reply to Next Message") { stepReply?(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .control])
                .disabled(stepReply == nil)
        }
    }
}

// MARK: - Search Command

/// Adds a "Search…" item (⌘G) to the Edit menu.
///
/// When pressed, the command sets ``AppActions/focusSearch`` to `true`.
/// ``MainView`` observes this flag and moves keyboard focus to the
/// toolbar search field.
struct SearchCommand: Commands {
    let appActions: AppActions
    let isLoggedIn: Bool

    @FocusedValue(\.mainWindowSearchAvailable) private var mainWindowSearchAvailable

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Search\u{2026}") {
                guard isLoggedIn, mainWindowSearchAvailable == true else { return }
                appActions.focusSearch = true
            }
            // ⌘F, as in Messages and Mail; ⌘G is "Find Next" everywhere else.
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!isLoggedIn || mainWindowSearchAvailable != true)
        }
    }
}

// MARK: - Conversation Commands

/// A Conversation menu, as Messages has one: the next and previous
/// conversation in the sidebar's current order, on Messages' own keys.
struct ConversationCommands: Commands {
    let appActions: AppActions
    let isLoggedIn: Bool

    var body: some Commands {
        CommandMenu("Conversation") {
            Button("Next Conversation") {
                appActions.roomStep += 1
            }
            .keyboardShortcut(.tab, modifiers: .control)
            .disabled(!isLoggedIn)

            Button("Previous Conversation") {
                appActions.roomStep -= 1
            }
            .keyboardShortcut(.tab, modifiers: [.control, .shift])
            .disabled(!isLoggedIn)

            Button("Next Unread Conversation") {
                appActions.nextUnreadRequest += 1
            }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(!isLoggedIn)

            Divider()

            Button("New Poll…") {
                appActions.showCreatePoll = true
            }
            .disabled(!isLoggedIn)
        }
    }
}

// MARK: - Quick Switch Command

/// Adds a "Quick Switch…" item (⌘K) to the Edit menu.
///
/// When pressed, the command sets ``AppActions/showQuickSwitch`` to `true`.
/// ``MainView`` observes this flag and presents the quick room switch overlay.
struct QuickSwitchCommand: Commands {
    let appActions: AppActions
    let isLoggedIn: Bool

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Button("Quick Switch\u{2026}") {
                appActions.showQuickSwitch = true
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(!isLoggedIn)
            // ⌘E, which macOS otherwise gives to "Use Selection for Find".
            Button("Recent Conversations") {
                appActions.showRecentRooms = true
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(!isLoggedIn)
        }
    }
}

// MARK: - Text Size Commands

/// Adds message text-zoom items to the View menu: Increase Text Size (⌘+),
/// Reset Text Size (⌥⌘0), and Decrease Text Size (⌘−).
///
/// Each adjusts ``MessageTextScale``, which rescales the conversation text,
/// mention pills, and the compose field together.
struct TextSizeCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            Button("Increase Text Size") {
                MessageTextScale.increase()
            }
            .keyboardShortcut("=", modifiers: .command)

            Button("Reset Text Size") {
                MessageTextScale.reset()
            }
            .keyboardShortcut("0", modifiers: [.option, .command])

            Button("Decrease Text Size") {
                MessageTextScale.decrease()
            }
            .keyboardShortcut("-", modifiers: .command)
        }
    }
}

// MARK: - Notification Delegate

/// Handles notification presentation and user interactions for local notifications.
///
/// When the user taps the verification notification or its "Accept" action,
/// the delegate creates a ``SessionVerificationViewModel`` and presents the
/// verification sheet via ``MatrixService/showVerificationSheet``.
/// When the user taps a room message notification, the delegate navigates to
/// that room by setting the `selectedRoomId` in `UserDefaults`.
@Observable
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let verificationCategoryIdentifier = "VERIFICATION_REQUEST"
    nonisolated static let acceptActionIdentifier = "ACCEPT_VERIFICATION"
    nonisolated static let roomMessageCategoryIdentifier = "ROOM_MESSAGE"
    nonisolated static let replyActionIdentifier = "REPLY_TO_ROOM"
    nonisolated static let markReadActionIdentifier = "MARK_ROOM_READ"

    weak var matrixService: MatrixService?
    weak var appActions: AppActions?
    /// Opens a main window, for a notification clicked after it was closed.
    var openMainWindow: (() -> Void)?

    /// Show notifications even when the app is in the foreground.
    ///
    /// When a notification has `.passive` interruption level (set when the user is
    /// actively viewing the room), the banner is suppressed but the sound still plays.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        if notification.request.content.userInfo["burstSummary"] as? Bool == true { return [.list] }
        let content = notification.request.content
        if content.categoryIdentifier == Self.roomMessageCategoryIdentifier,
           !notification.request.identifier.hasPrefix("reply-failed-") {
            let owner = content.userInfo["userId"] as? String
            let call = content.userInfo["metrixCall"] as? Bool == true
            let limit = content.userInfo[NotificationPreview.limitKey] as? String
            let allowed = await MainActor.run {
                let original = limit.flatMap(NotificationPreview.init(rawValue:)) ?? .nameAndMessage
                guard let owner, owner == self.matrixService?.userId() else { return false }
                if call { return NotificationPreview.current != .nothing || original == .nothing }
                return InAppNotificationStyle.current != .off && !NotificationPreview.current.tightens(original)
            }
            guard allowed else { return [] }
        }
        if notification.request.content.interruptionLevel == .passive {
            return [.sound]
        }
        return [.banner, .sound]
    }

    /// Sends a reply typed into a banner. One that cannot go out says so, and
    /// becomes the conversation's draft unless something else is written there.
    private func sendReply(_ text: String, to roomId: String, expectedOwner: String) async {
        guard let matrixService, let owner = matrixService.userId(), owner == expectedOwner,
              case .loggedIn = matrixService.authState else { return }
        do {
            let result = await matrixService.sendTextNow(roomId: roomId, text: text, expectedOwner: expectedOwner)
            if case .failed(let reason) = result { throw RelayError.messageSendFailed(reason) }
        } catch {
            guard matrixService.userId() == owner,
                  case .loggedIn = matrixService.authState else { return }
            var isKept = false
            let draft = await matrixService.loadDraft(roomId: roomId)
            guard matrixService.userId() == owner,
                  case .loggedIn = matrixService.authState else { return }
            if (draft ?? "").isEmpty {
                await matrixService.saveDraft(roomId: roomId, text: text)
                guard matrixService.userId() == owner,
                      case .loggedIn = matrixService.authState else { return }
                isKept = await matrixService.loadDraft(roomId: roomId) == text
                guard matrixService.userId() == owner,
                      case .loggedIn = matrixService.authState else { return }
            }
            let content = UNMutableNotificationContent()
            content.title = "Reply Not Sent"
            content.body = isKept ? "It is kept as a draft in the conversation." : "Open the conversation to send it again."
            content.sound = .default
            content.threadIdentifier = roomId
            content.userInfo = ["roomId": roomId, "userId": owner]
            content.categoryIdentifier = Self.roomMessageCategoryIdentifier
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "reply-failed-\(roomId)-\(Date.now.timeIntervalSince1970)", content: content, trigger: nil
            ))
        }
    }

    /// Handle the user tapping a notification.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content

        if response.notification.request.identifier == CatchUpDigest.identifier {
            await MainActor.run { MainWindow.show { openMainWindow?() } }
            return
        }

        if content.categoryIdentifier == Self.verificationCategoryIdentifier {
            await MainActor.run {
                matrixService?.shouldPresentVerificationSheet = true
            }
            return
        }

        if content.categoryIdentifier == Self.roomMessageCategoryIdentifier {
            // A banner left from an account signed out since opens nothing here.
            let owner = content.userInfo["userId"] as? String ?? ""
            let currentUser = await MainActor.run { matrixService?.userId() }
            guard NotificationOwnerPolicy.matches(owner, currentUser: currentUser) else { return }
            let roomId = content.userInfo["roomId"] as? String

            // Typed into the banner: sent without bringing the window up.
            if let reply = response as? UNTextInputNotificationResponse,
               response.actionIdentifier == Self.replyActionIdentifier {
                let text = reply.userText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let roomId, !text.isEmpty else { return }
                await sendReply(text, to: roomId, expectedOwner: owner)
                return
            }
            if response.actionIdentifier == Self.markReadActionIdentifier {
                guard let roomId else { return }
                let sendReceipt = ConversationPreferences.publicReceipts(account: owner, room: roomId)
                guard await matrixService?.markAsReadSuccessfully(roomId: roomId, sendPublicReceipt: sendReceipt) == true else { return }
                guard await MainActor.run(body: {
                    guard matrixService?.userId() == owner else { return false }
                    MessageBursts.shared.remove(room: roomId)
                    return true
                }) else { return }
                let delivered = await center.deliveredNotifications()
                center.removeDeliveredNotifications(withIdentifiers: delivered
                    .filter { DeliveredNotifications.belongs($0.request.content, to: roomId) &&
                        $0.request.content.userInfo["userId"] as? String == owner }
                    .map(\.request.identifier))
                return
            }

            let eventId = content.userInfo["event_id"] as? String
            await MainActor.run {
                guard matrixService?.userId() == owner else { return }
                if let roomId, let uri = InAppMessage.destination(room: roomId, event: eventId) {
                    matrixService?.pendingDeepLink = uri
                } else if let roomId {
                    // For a window that is not up yet, and for one that is.
                    UserDefaults.standard.set(roomId, forKey: "selectedRoomId")
                    appActions?.pendingRoomId = roomId
                }
                MainWindow.show { openMainWindow?() }
            }
            return
        }
    }
}

#if os(macOS)
private struct DockBadgeObserver: View {
    let matrixService: MatrixService
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .task(id: dockBadgeCount) {
                let count = dockBadgeCount
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
            }
    }
    private var dockBadgeCount: UInt {
        matrixService.rooms.reduce(0 as UInt) { total, room in
            guard room.successorRoomId == nil else { return total }
            switch room.notificationMode {
            case .mute:
                return total
            case .mentionsAndKeywordsOnly:
                return total + room.highlightCount
            case .allMessages:
                return total + room.notificationCount
            case nil:
                // No rule of its own: the account's default for its kind.
                let fallback = room.isDirect
                    ? matrixService.defaultDirectNotificationMode
                    : matrixService.defaultGroupNotificationMode
                switch fallback {
                case .mute: return total
                case .mentionsAndKeywordsOnly: return total + room.highlightCount
                case .allMessages: return total + room.notificationCount
                }
            }
        }
    }

}
#endif
