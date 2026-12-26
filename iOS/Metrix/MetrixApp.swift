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

import RelayInterface
import RelayKit
import PDFKit
import SwiftUI
import UIKit
import UserNotifications

@main
struct MetrixApp: App {
    @UIApplicationDelegateAdaptor(MetrixAppDelegate.self) private var appDelegate
    @State private var matrixService: MatrixService
    @State private var appActions: AppActions
    @State private var composeDraftStore = ComposeDraftStore()
    /// Held here so voice-message playback outlives every timeline rebuild.
    @State private var audioPlayback = AudioPlaybackCoordinator()
    @State private var callManager: CallManager
    @State private var notifications: NotificationCoordinator
    @State private var conversationFocus: ConversationFocus
    @State private var appLock = AppLock()
    @State private var appLockWindows = AppLockWindows()
    /// Which window does the app-wide work: the pusher, unlocking, taking shares.
    @State private var windowOwnership = WindowOwnership()
    @AppStorage(AppLock.key) private var requireAuthentication = false
    /// The notification icon, as the extension reads it.
    @AppStorage(NotificationIcon.key, store: UserDefaults(suiteName: AppGroup.identifier))
    private var notificationIcon = ""
    private let push = PushRegistration.shared
    @AppStorage(PushServer.enabledKey) private var pushEnabled = true
    @AppStorage(PushServer.storageKey) private var pushServer = ""
    @AppStorage(NotificationPreview.key) private var notificationPreview = NotificationPreview.standard
    @AppStorage("appearance.mode") private var appearanceMode: AppAppearance = .system
    @Environment(\.scenePhase) private var scenePhase

    init() {
        MessageBubbleStyle.migrateLegacySettingIfNeeded()
        InterfaceStyle.migrateAppearance()
        ProfileDevice.current.activate(in: .standard, force: true)
        // Staged attachments and decrypted copies a crash left behind.
        MediaFileHelper.removeDecryptedFiles()

        // Wired before any window exists, for a reply typed into a banner
        // while the app was closed.
        let matrixService = MatrixService()
        let appActions = AppActions()
        let callManager = CallManager()
        let conversationFocus = ConversationFocus()
        CallCenter.shared.start(manager: callManager, service: matrixService)
        SystemReport.watch()
        let notifications = NotificationCoordinator()
        notifications.start(
            matrixService: matrixService,
            appActions: appActions,
            focus: conversationFocus,
            callManager: callManager,
            push: PushRegistration.shared
        )
        matrixService.keepStoresOpen { [weak callManager] in (callManager?.hasActiveCall ?? false) || CallCenter.shared.hasSystemCall }
        // Before launch ends, as iOS asks for the handlers by then.
        BackgroundFetch.shared.register(service: matrixService)
        BackgroundFetch.shared.onSyncing = { [weak notifications] in notifications?.askServer() }
        BackgroundFetch.shared.onSynced = { [weak notifications] in await notifications?.reconcile(until: $0) }
        ScheduledMessages.shared.onQueueChange = { BackgroundFetch.shared.schedule() }
        _matrixService = State(initialValue: matrixService)
        _appActions = State(initialValue: appActions)
        _callManager = State(initialValue: callManager)
        _conversationFocus = State(initialValue: conversationFocus)
        _notifications = State(initialValue: notifications)
    }

    #if DEBUG && targetEnvironment(simulator)
    // Opt-in, in-memory content for UI tests. A normal launch still exercises session restoration.
    @State private var previewService: PreviewMatrixService? = {
        guard ProcessInfo.processInfo.arguments.contains("-metrix-ui-fixture") else { return nil }
        let service = PreviewMatrixService()
        service.isSessionVerified = false
        service.rooms.removeAll { $0.isInvited }
        let wideAvatar = ProcessInfo.processInfo.arguments.contains("-metrix-wide-avatar") ? "mxc://example.org/wide-avatar" : nil
        if let wideAvatar, let index = service.rooms.firstIndex(where: { $0.isFavourite }) {
            service.rooms[index].avatarURL = wideAvatar
        }
        service.rooms.insert(RoomSummary(id: "!seoul:example.org", name: "서울 디자인 회의",
            avatarURL: wideAvatar,
            lastMessage: AttributedString("내일 오전 회의"), lastMessageTimestamp: .now), at: 0)
        if ProcessInfo.processInfo.environment["METRIX_TEST_PDF"] == "1" { Self.showSamplePDF() }
        return service
    }()
    #endif

    #if DEBUG && targetEnvironment(simulator)
    /// The viewer for a received PDF, over the list, with pages made here.
    private static func showSamplePDF() {
        let page = CGRect(x: 0, y: 0, width: 595, height: 842)
        let data = UIGraphicsPDFRenderer(bounds: page).pdfData { context in
            for number in 1...3 {
                context.beginPage()
                UIColor.systemTeal.setFill()
                context.fill(CGRect(x: 0, y: 0, width: page.width, height: 24))
                ("Top of page \(number)" as NSString).draw(at: CGPoint(x: 40, y: 40), withAttributes: [.font: UIFont.systemFont(ofSize: 32)])
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard let document = PDFDocument(data: data) else { return }
            MediaViewer.show(.pdf(document), title: "Quarterly report with a rather long file name.pdf")
        }
    }
    #endif

    private var contentService: any MatrixServiceProtocol {
        #if DEBUG && targetEnvironment(simulator)
        if let previewService { return previewService }
        #endif
        return matrixService
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-metrix-playback-review") {
                PlaybackReview()
                    .environment(appActions)
                    .environment(conversationFocus)
                    .environment(\.composeDraftStore, composeDraftStore)
                    .environment(\.audioPlayback, audioPlayback)
                    .environment(\.callManager, callManager)
            } else if ProcessInfo.processInfo.arguments.contains("-metrix-index-scale") {
                IndexScaleProbe()
            } else {
                mainContent
            }
            #else
            mainContent
            #endif
        }
        .commands { MetrixCommands(appActions: appActions, isLocked: appLock.isLocked) }
    }

    /// Each room's Space picture, for banners that show it. Written when the
    /// app leaves the screen, as Spaces change seldom; removed otherwise.
    private func writeSpacePictures() {
        let shared = UserDefaults(suiteName: AppGroup.identifier)
        guard NotificationIcon.stored(in: shared) == .space || AlertStore.shared.choices.rooms.values.contains(where: { $0.icon == .space }) else {
            shared?.removeObject(forKey: NotificationIcon.spacePicturesKey)
            return
        }
        let order = Dictionary(matrixService.spaces.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pictures = matrixService.spaces.map(\.avatarURL)
        var byRoom: [String: String] = [:]
        for room in matrixService.rooms where !room.parentSpaceIds.isEmpty {
            // The first of its Spaces that has a picture, in the Spaces' order.
            let places = room.parentSpaceIds.compactMap { order[$0] }.sorted()
            if let picture = places.lazy.compactMap({ pictures[$0] }).first {
                byRoom[room.id] = picture
            }
        }
        shared?.set(byRoom, forKey: NotificationIcon.spacePicturesKey)
    }

    private var mainContent: some View {
        PrimaryWindowGate(ownership: windowOwnership) { isPrimary in
            let window = ContentView()
                .inAppBanners { appActions.pendingRoomId = $0 }
                .respectsReduceMotion()
                .environment(\.matrixService, contentService)
                .environment(\.errorReporter, matrixService.errorReporter)
                #if DEBUG && targetEnvironment(simulator)
                .task { if ProcessInfo.processInfo.environment["METRIX_TEST_EXPIRED"] == "1" { matrixService.errorReporter.noteExpiredSession() } }
                #endif
                .environment(\.activityLog, matrixService.activityLog)
                .environment(\.audioPlayback, audioPlayback)
                .environment(\.composeDraftStore, composeDraftStore)
                .environment(\.callManager, callManager)
                .environment(appActions)
                .environment(conversationFocus)
                .onOpenURL { url in
                    if UploadsRequest.shared.open(url) { return }
                    if let uri = MatrixURI(url: url) { matrixService.pendingDeepLink = uri }
                }
                .task(id: isPrimary && scenePhase == .active ? matrixService.directorySession : nil) {
                    guard isPrimary, scenePhase == .active, matrixService.directorySession != nil else { return }
                    await matrixService.refreshDirectoryWhileActive()
                }
                .task(id: isPrimary && scenePhase == .active && matrixService.shouldStartInitialHistory) {
                    guard isPrimary && scenePhase == .active && matrixService.shouldStartInitialHistory else { return }
                    await matrixService.loadInitialHistory()
                }
                .task {
                    matrixService.willSignOut = { [callManager] in
                        // Side by side: the time for all of them is short.
                        async let call: Void = callManager.endCall()
                        async let leaves: Void = PendingRoomLeaves.shared.finish()
                        async let fetch: Void = BackgroundFetch.shared.cancelForAccountChange()
                        _ = await (call, leaves, fetch)
                    }
                }
                .onChange(of: matrixService.authState) { old, state in
                    // A session that ended without a sign-out (revoked elsewhere).
                    if case let .loggedIn(userId: account) = old, old != state {
                        NotificationContactIndex.save(nil, in: NotificationIcon.defaults)
                        NotificationArtwork.forget(AppGroup.containerURL, owner: account)
                        TimelineHeightCache.shared.clearAll()
                        if state == .loggedOut {
                            ScheduledMessages.shared.removeAccount(account)
                            CallRecents.shared.remove(account: account)
                        }
                        let cleanup = BackgroundFetch.shared.captureAccountCleanup(for: account)
                        Task { @MainActor in
                            await cleanup.value
                            await callManager.endCall()
                        }
                    }
                }
                .onChange(of: matrixService.authState, initial: true) { _, state in
                    if case .loggedIn = state {
                        if isPrimary { BackgroundFetch.shared.schedule() }
                        push.signedIn()
                        Task { await notifications.requestAuthorization() }
                    } else {
                        audioPlayback.stop()
                    }
                    if state == .loggedOut {
                        composeDraftStore.removeAll()
                        RoomBehaviorStore.shared.removeAll()
                        AlertStore.shared.forgetAccount()
                        RecentSearches.shared.removeAll()
                        // At once: the rest can take long, and Metrix be closed.
                        push.signedOut()
                        notifications.clearForSignOut()
                        Task {
                            // Until the session is gone, a push that was on its
                            // way still brings a banner.
                            await matrixService.finishSignOut()
                            if case .loggedIn = matrixService.authState { return }
                            notifications.clearForSignOut()
                        }
                    }
                }
                // Over everything while locked, and in the app switcher's
                // snapshot whenever the lock is on.
                // Locking under a cover already up shuts the app beneath off.
                .onChange(of: appLock.isLocked) { _, locked in
                    if locked { appLockWindows.show(appLock) }
                }
                .onChange(of: appLock.isLocked || (requireAuthentication && scenePhase != .active), initial: true) { _, cover in
                    if cover { appLockWindows.show(appLock) } else { appLockWindows.hide() }
                }
                // Behind Face ID, nothing of a message shows or is read aloud
                // in the app: the system's banner, as set, takes over.
                .onChange(of: appLock.isLocked, initial: true) { _, locked in
                    InAppBanners.shared.isCovered = locked
                }
                // A window opened while locked is covered as well.
                .onReceive(NotificationCenter.default.publisher(for: UIScene.willEnterForegroundNotification)) { _ in
                    // Locked only: a cover for the switcher alone would stay,
                    // with nothing to take it away, while the app stays active.
                    if appLock.isLocked { appLockWindows.show(appLock) }
                }
                // At launch, once for all windows: the lock asks only when it
                // starts locked, and not again after a cancelled prompt.
                .task { await appLock.returnedToForeground() }
                .onChange(of: ContactsDirectory.shared.revision, initial: true) {
                    if isPrimary { NotificationContacts.publish(matrixService) }
                }
                .onChange(of: isPrimary && matrixService.hasLoadedRooms) {
                    if isPrimary { NotificationContacts.publish(matrixService) }
                    if isPrimary, let owner = matrixService.userId() {
                        ConversationIcon.publishExisting(owner: owner, rooms: matrixService.rooms)
                    }
                }
                // Choosing the Space's picture has the next banner show it.
                .onChange(of: notificationIcon) {
                    if isPrimary { writeSpacePictures() }
                }
                .background {
                    if isPrimary, scenePhase == .active, matrixService.hasLoadedRooms,
                       case let .loggedIn(account) = matrixService.authState {
                        ScheduledDeliveryDriver(service: matrixService, account: account)
                            .id(matrixService.callSessionGeneration)
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    // The app's phase, seen by every window. Each takes shares
                    // and locks: taking a share empties it, and locking twice
                    // changes nothing.
                    if phase == .active {
                        if isPrimary { ContactsDirectory.shared.refreshAuthorization() }
                        if isPrimary, push.deviceToken == nil, case .loggedIn = matrixService.authState { UIApplication.shared.registerForRemoteNotifications() }
                        takePendingShare()
                        Task { await appLock.returnedToForeground() }
                    }
                    if phase == .background {
                        appLock.lockIfEnabled()
                        if isPrimary {
                            MessageBursts.shared.flush()
                            notifications.registerCategories()
                            writeSpacePictures()
                            NotificationContacts.publish(matrixService)
                        }
                    }
                    // A push may have set the badge meanwhile: the app's
                    // count is the one that holds.
                    // Not on coming back: the rooms are still those of the last visit.
                    if phase != .active { Task { await notifications.showBadge() } }
                }
            window
                // Once both the account and Apple's device token are known,
                // the homeserver learns where to send notifications.
                .task(id: PusherDuty(isPrimary: isPrimary, request: pusherRequest, retry: push.retry)) {
                    guard isPrimary else { return }
                    // A token rotation must not lift the current account’s restrictions.
                    if case .loggedIn(let owner) = matrixService.authState {
                        push.invalidate(for: owner)
                    } else {
                        push.invalidate(for: nil)
                    }
                    await updatePusher(pusherRequest)
                }
                .task(id: isPrimary && scenePhase == .active && push.state == .registered ? pusherRequest : nil) {
                    guard isPrimary, scenePhase == .active, push.state == .registered, let request = pusherRequest else { return }
                    while !Task.isCancelled {
                        let generation = push.preferenceGeneration
                        var rules: PushSnapshot?
                        var isUnsupported = false
                        do { rules = try await matrixService.pushPreferences(owner: request.userId, compact: true) }
                        catch { isUnsupported = MatrixService.lacksPushRules(error) }
                        guard !Task.isCancelled, pusherRequest == request else { return }
                        // A foreground refresh must not undo a newer save in Settings.
                        if generation == push.preferenceGeneration {
                            push.receive(rules, owner: request.userId)
                            if request.enabled, request.isAutomatic {
                                push.checkRegistration(owner: request.userId)
                            }
                        }
                        // A custom gateway on a server without these rules.
                        if isUnsupported { return }
                        try? await Task.sleep(for: .seconds(60))
                    }
                }
                .onChange(of: notifications.unreadCounts, initial: true) { old, counts in
                    Task { await notifications.showBadge() }
                    // Read in the list, or on another device while this one is in front.
                    if let old, let counts, old.keys.contains(where: { counts[$0] == nil }) { notifications.reconcileSoon() }
                }
                // No push says so when iOS holds it back or Metrix was force quit.
                // Asked before the new sync is answered: a start in the front, and
                // each time the server is lost. The first answer after counts then.
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    // The sync wakes here, before the scene is active.
                    notifications.askServer()
                }
                .onChange(of: scenePhase, initial: true) { old, phase in
                    if phase == .active || phase == old { notifications.reconcileSoon() }
                }
                .onChange(of: matrixService.syncState == .running) { _, isRunning in
                    if !isRunning { notifications.reconcileSoon() }
                }
                // Joining a call, or opening its room, answers the ring.
                .onChange(of: callManager.hasActiveCall) { _, active in
                    if active { CallRinger.shared.stop() }
                    else { matrixService.noteKeepStoresOpenEnded() }
                }
                .onChange(of: conversationFocus.roomId) {
                    CallRinger.shared.stop()
                }
                .onChange(of: matrixService.pendingVerificationRequest?.id) { _, id in
                    if isPrimary, id != nil, let request = matrixService.pendingVerificationRequest {
                        notifications.announceVerification(fromDevice: request.deviceId, flowId: request.flowId)
                    }
                }
                // With previews turned off, the system's share suggestions
                // must not learn conversation names either.
                .onChange(of: [notificationPreview.rawValue, String(requireAuthentication)], initial: true) {
                    // Nor while the app is locked: the share sheet shows them to anyone holding the phone.
                    matrixService.allowsShareSuggestions = notificationPreview != .nothing && !requireAuthentication
                    // The notification service extension writes the banners
                    // of pushed messages, under the same setting.
                    UserDefaults(suiteName: AppGroup.identifier)?
                        .set(notificationPreview.rawValue, forKey: NotificationPreview.key)
                    if isPrimary { NotificationContacts.publish(matrixService) }
                    if isPrimary, let owner = matrixService.userId() {
                        ConversationIcon.publishExisting(owner: owner, rooms: matrixService.rooms)
                    }
                    // The share extension asks for the face or code as well
                    // before it lists the conversations.
                    UserDefaults(suiteName: AppGroup.identifier)?
                        .set(requireAuthentication, forKey: AppLock.key)
                }
                // Set on the windows themselves, so sheets, alerts and the app
                // lock follow, and so Auto gives the choice back to the system
                // at once.
                .modifier(AppearanceTint())
                .onChange(of: appearanceMode, initial: true) { _, mode in
                    let style: UIUserInterfaceStyle = switch mode.colorScheme {
                    case .light: .light
                    case .dark: .dark
                    default: .unspecified
                    }
                    for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                        for window in scene.windows { window.overrideUserInterfaceStyle = style }
                    }
                }
        }
    }

    /// The account and device token a pusher is registered for.
    private var pusherRequest: PusherRequest? {
        guard case .loggedIn(let userId) = matrixService.authState,
              let deviceToken = push.deviceToken else { return nil }
        return PusherRequest(
            userId: userId, deviceID: matrixService.deviceId(), deviceToken: deviceToken,
            enabled: pushEnabled,
            isAutomatic: pushServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            gatewayURL: PushServer.gateway(chosen: pushServer, homeserver: matrixService.homeserverAddress())
        )
    }

    private func updatePusher(_ request: PusherRequest?) async {
        guard !Task.isCancelled else { return }
        guard let request else { push.state = .waiting; return }
        guard let appID = PushRegistration.appId, !request.enabled || request.gatewayURL != nil else { push.state = .invalid; return }
        push.state = request.enabled ? .registering : .removing
        for attempt in 1... {
            guard !Task.isCancelled, request == pusherRequest else { return }
            do {
                // No gateway was chosen: the homeserver's own, if it has one.
                if request.enabled, request.isAutomatic {
                    let isSupported = try await matrixService.hasPushGateway(owner: request.userId)
                    guard !Task.isCancelled, request == pusherRequest else { return }
                    if !isSupported {
                        // The gateway chosen before must not go on. One of this
                        // server's stays: it may only be down for a while.
                        let own = request.gatewayURL.map { [$0] } ?? []
                        if PushServer.notedGateways != own {
                            try await PusherCalls.inOrder {
                                guard request == pusherRequest else { throw CancellationError() }
                                try await matrixService.removePusher(pushkey: request.deviceToken, appId: appID)
                            }
                            PushServer.notedGateways = own
                        }
                        guard !Task.isCancelled, request == pusherRequest else { return }
                        push.state = .unsupported
                        try? await Task.sleep(for: .seconds(900))
                        continue
                    }
                }
                try await PusherCalls.inOrder {
                    guard request == pusherRequest else { throw CancellationError() }
                    if request.enabled, let url = request.gatewayURL {
                        // Noted first: cut short, it may be registered all the same.
                        if !PushServer.notedGateways.contains(url) { PushServer.notedGateways.append(url) }
                        try await matrixService.registerPusher(
                            pushkey: request.deviceToken, appId: appID,
                            gatewayURL: url, deviceName: UIDevice.current.name)
                    } else {
                        try await matrixService.removePusher(pushkey: request.deviceToken, appId: appID)
                    }
                }
                guard !Task.isCancelled, request == pusherRequest else { return }
                PushServer.notedGateways = request.enabled ? request.gatewayURL.map { [$0] } ?? [] : []
                push.state = request.enabled ? .registered : .disabled
                return
            } catch {
                guard !Task.isCancelled, request == pusherRequest else { return }
                push.state = .retrying
                try? await Task.sleep(for: .seconds(30 * min(attempt, 20)))
            }
        }
    }

    /// Stages what the share extension handed over in its conversation, and
    /// opens that conversation, for the user to review and send.
    private func takePendingShare() {
        PendingShareStore.takeAll().forEach(stage)
    }

    private func stage(_ share: PendingShare) {
        if let text = share.text {
            composeDraftStore.draft(for: share.roomId).appendShared(text, shareId: share.id)
            appActions.pendingRoomId = share.roomId
        }
        let fileURLs = share.filenames.compactMap { PendingShareStore.fileURL(for: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if !fileURLs.isEmpty {
            // Staging copies the files out of the container, so the record
            // and its files can go right after.
            let draft = composeDraftStore.draft(for: share.roomId)
            let staged = draft.stageAttachments(fileURLs, errorReporter: matrixService.errorReporter)
            appActions.pendingRoomId = share.roomId
            PendingShareStore.finish(share, staged: staged)
            return
        }
        PendingShareStore.remove(id: share.id)
    }
}

/// Only the primary foreground window owns a timer. Empty queues sleep
/// indefinitely. A reconnect or an earlier due date replaces the sleeper.
private struct ScheduledDeliveryDriver: View {
    let service: MatrixService
    let account: String
    @State private var revision = 0

    private struct Trigger: Equatable {
        let due: Date?
        let running: Bool
        let revision: Int
    }

    var body: some View {
        let queue = ScheduledMessages.shared
        let trigger = Trigger(due: queue.nextDue(for: account), running: service.syncState == .running,
                              revision: revision)
        Color.clear
            .allowsHitTesting(false)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                revision &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                revision &+= 1
            }
            .task(id: trigger) {
                queue.reloadIfNeeded()
                guard let due = trigger.due else { return }
                while !Task.isCancelled {
                    let delay = due.timeIntervalSinceNow
                    if delay > 0 {
                        do { try await Task.sleep(for: .seconds(min(delay, 86_400))) } catch { return }
                        continue
                    }
                    guard !Task.isCancelled, service.authState == .loggedIn(userId: account),
                          UIApplication.shared.applicationState == .active else { return }
                    guard trigger.running, service.syncState == .running else {
                        service.resumeForMessageActivity()
                        return
                    }
                    // Saving the pre-submission marker changes the next due date.
                    // Cancelling this timer must not interrupt that submission.
                    await Task { await queue.sendDue(service: service) }.value
                    guard queue.nextDue(for: account) == due else { return }
                    // A pending leave or an uncertain identical message can
                    // hold an overdue item. Do not spin while it stays held.
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                }
            }
    }
}

/// The pusher task runs in the primary window only.
private struct PusherDuty: Equatable {
    let isPrimary: Bool
    let request: PusherRequest?
    let retry: Int
}

/// Picks one window, of however many are open, for work that must happen
/// once for the whole app. When it closes, the next open window takes over.
@Observable
private final class WindowOwnership {
    private(set) var owner: UUID?
    @ObservationIgnored private var waiting: [UUID] = []

    func claim(_ token: UUID) {
        guard owner != token, !waiting.contains(token) else { return }
        if owner == nil { owner = token } else { waiting.append(token) }
    }

    func release(_ token: UUID) {
        waiting.removeAll { $0 == token }
        if owner == token { owner = waiting.isEmpty ? nil : waiting.removeFirst() }
    }
}

private struct PrimaryWindowGate<Content: View>: View {
    let ownership: WindowOwnership
    @ViewBuilder let content: (Bool) -> Content
    @State private var token = UUID()

    @State private var scene: UIScene?

    var body: some View {
        content(ownership.owner == token)
            .background(SceneReader(scene: $scene))
            .onAppear { ownership.claim(token) }
            // Back in a scene after giving the role up, without appearing anew.
            .onChange(of: scene) { _, scene in if scene != nil { ownership.claim(token) } }
            .onDisappear { ownership.release(token) }
            // A window closed from the app switcher may never disappear.
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) { note in
                if let scene, note.object as? UIScene === scene { ownership.release(token) }
            }
    }
}

/// Finds the scene a view is shown in.
private struct SceneReader: UIViewRepresentable {
    @Binding var scene: UIScene?

    func makeUIView(context: Context) -> SceneReaderView {
        let view = SceneReaderView()
        view.found = { scene in if self.scene !== scene { self.scene = scene } }
        return view
    }

    func updateUIView(_ uiView: SceneReaderView, context: Context) {}

    final class SceneReaderView: UIView {
        var found: ((UIScene?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            let scene = window?.windowScene
            Task { @MainActor [found] in found?(scene) }
        }
    }
}

/// Pusher changes reach the homeserver in the order they were made: one
/// still under way when the setting changes finishes before the next starts.
private enum PusherCalls {
    private static var last: Task<Void, Never>?

    static func inOrder(_ call: @escaping @MainActor () async throws -> Void) async throws {
        let previous = last
        let current = Task { @MainActor in
            await previous?.value
            try await call()
        }
        last = Task { _ = try? await current.value }
        try await current.value
    }
}

private struct PusherRequest: Equatable {
    let userId: String
    let deviceID: String?
    let deviceToken: String
    let enabled: Bool
    let isAutomatic: Bool
    let gatewayURL: String?
}

#if DEBUG && targetEnvironment(simulator)
/// Run with scripts/ios-ui/index-scale.sh on a dedicated signed-out simulator.
private struct IndexScaleProbe: View {
    @State private var result = "Running"
    var body: some View {
        Text(result).accessibilityIdentifier("index.scale")
            .task { result = await Self.run() ? "Passed" : "Failed" }
    }

    nonisolated private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }

    @concurrent private static func run() async -> Bool {
        let path = URL.temporaryDirectory.appending(path: "metrix-scale.txt")
        var log = ""
        var start = ContinuousClock.now
        var cpu = clock()
        func record(_ stage: String) {
            let dt = start.duration(to: .now).components
            let wall = Double(dt.seconds) + Double(dt.attoseconds) / 1e18
            let used = Double(clock() - cpu) / Double(CLOCKS_PER_SEC)
            log += "\(stage) wall=\(wall) cpu=\(used) pct=\(100 * used / wall) memory=\(footprint())\n"
            try? log.write(to: path, atomically: true, encoding: .utf8)
            start = .now
            cpu = clock()
        }
        var passed = false
        defer { record(passed ? "PASS" : "FAIL") }
        let large = ProcessInfo.processInfo.arguments.contains("-million")
        let count = large ? 1_000_000 : 10_000
        let index = RoomSearchIndex()
        var entries: [RoomSearchQuery.Entry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            if i.isMultiple(of: 4096), Task.isCancelled { return false }
            let name = ["서울 개발", "東京 ガイド", "Team", "부산 회의"][i % 4]
            entries.append(.init(id: "!r\(i)", name: "\(name) \(i)", alias: "#team\(i)", topic: i % 7 == 0 ? "Project Atlas" : nil))
        }
        func query(_ text: String) -> RoomSearchQuery { .init(text: text, rooms: entries) }
        record("source-\(count)")
        guard await index.search(query("ㅅㅇ")).count == count / 4 else { return false }
        record("create")
        let paced = ContinuousClock.now
        for step in 0..<10 {
            let i = count - 1 - step
            guard await index.search(query("#team\(i)")) == [i] else { return false }
            if !large { try? await Task.sleep(until: paced.advanced(by: .milliseconds((step + 1) * 100)), clock: .continuous) }
        }
        record("unique10")
        entries[count / 2] = .init(id: "!r\(count / 2)", name: "Unique", alias: nil, topic: nil)
        guard await index.search(query("unique")) == [count / 2], await index.statistics.generated == count + 1 else { return false }
        record("partial")
        entries.remove(at: count / 2)
        guard await index.search(query("unique")).isEmpty, await index.statistics.count == count - 1,
              await index.statistics.generated == count + 1 else { return false }
        record("remove")
        guard await index.rebuild(query("がいど")).count == count / 4 else { return false }
        record("rebuild")
        await index.clear()
        entries.removeAll()
        guard await index.statistics.count == 0, await index.statistics.cachedQueries == 0 else { return false }
        record("clear")
        let total = large ? 10_000_000 : 100_000
        guard await MessageScaleProbe.matchBatch(start: total - 10_000, count: 10_000, firstPage: true) else { return false }
        record("newest-30")
        for offset in stride(from: 0, to: total, by: 10_000) {
            guard !Task.isCancelled, await MessageScaleProbe.matchBatch(start: total - offset - 10_000, count: 10_000) else { return false }
            if (offset + 10_000).isMultiple(of: 1_000_000) { record("events-\(offset + 10_000)") }
        }
        record("matched-\(total)")
        passed = true
        return true
    }
}
#endif
