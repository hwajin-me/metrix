// MacAccountKeeper.swift
//
// What Metrix does for the account on the Mac whether or not a window is open:
// starting the session, notifications, the Dock badge, and forgetting the
// account once it is signed out. Owned by the app and driven by the service; a
// view does none of this after its window is closed.

#if os(macOS)
import AppKit
import Observation
import RelayInterface
import RelayKit
import UserNotifications

@MainActor
final class MacAccountKeeper {
    let notificationDelegate = NotificationDelegate()
    private let service: any MatrixServiceProtocol
    private let signedIn: @MainActor (Bool) -> Void
    private let forget: @MainActor () -> Void
    private let showBadge: @MainActor (String?) -> Void
    private let announce: @MainActor (IncomingVerificationRequest) -> Void
    private let digest = CatchUpDigest()
    private weak var matrixService: MatrixService?
    private weak var calls: CallManager?
    private var tasks: [Task<Void, Never>] = []

    init(service: any MatrixServiceProtocol,
         signedIn: @escaping @MainActor (Bool) -> Void,
         forget: @escaping @MainActor () -> Void,
         showBadge: @escaping @MainActor (String?) -> Void = { NSApp.dockTile.badgeLabel = $0 },
         announce: @escaping @MainActor (IncomingVerificationRequest) -> Void = MacAccountKeeper.postVerificationNotification) {
        self.service = service
        self.signedIn = signedIn
        self.forget = forget
        self.showBadge = showBadge
        self.announce = announce
    }

    isolated deinit { tasks.forEach { $0.cancel() } }

    /// Once the app runs.
    func begin(service: MatrixService, calls: CallManager, actions: AppActions, startsSession: Bool) {
        matrixService = service
        self.calls = calls
        // Signing in again waits for this to end, so nothing of the old
        // account can reach the next one.
        service.willSignOut = { [weak self, weak service] in
            self?.forgetAccount()
            // Side by side: the time for all of them is short.
            async let call: Void = calls.endCall()
            async let leaves: Void = PendingRoomLeaves.shared.finish()
            async let fetch: Void? = service?.cancelManagedFetch()
            _ = await (call, leaves, fetch)
        }
        // Again: what was under way until the client was gone may have left more.
        service.didSignOut = { [weak self] in self?.forgetAccount() }
        service.onNotificationEvent = { [weak self, weak service] event in
            // A call is announced below, when it is seen to begin.
            guard event.callEventId == nil else { return }
            Task { @MainActor in
                guard let self, let service else { return }
                self.handleNotificationEvent(event, service)
            }
        }
        service.onCallStarted = { [weak self, weak service] room in
            Task { @MainActor in
                guard let self, let service else { return }
                self.handleCallStarted(in: room, service)
            }
        }
        applyNotificationPreview()
        observe()
        follow({ [weak calls] in calls?.hasActiveCall == true }) { _, isActive in
            if isActive { CallRinger.shared.stop() }
        }
        tasks.append(Task { [weak self] in await self?.setupNotifications() })
        guard startsSession else { return }
        // The window does the same while it is open; the service starts each once.
        tasks.append(Task { await service.restoreSession() })
        follow({ [weak service] in
            guard let service, case .loggedIn = service.authState else { return false }
            return service.syncState == .idle
        }) { [weak service] _, needsSync in
            if needsSync { service?.startSyncIfNeeded() }
        }
    }

    /// Follows the account, its badge and requests to verify a device.
    func observe() {
        follow({ [service] in service.authState }) { [weak self] old, state in
            guard let self else { return }
            if case .loggedIn = state { signedIn(true) } else { signedIn(false) }
            // Also when a session ends without a sign-out, revoked elsewhere.
            if let old, case .loggedIn = old, old != state, let calls { Task { await calls.endCall() } }
            if old != nil, state == .loggedOut { forgetAccount() }
        }
        follow({ [service] in service.pendingVerificationRequest?.id }) { [weak self] _, id in
            if id != nil, let self, let request = service.pendingVerificationRequest { announce(request) }
        }
        tasks.append(Task { [weak self, service] in
            var shown: UInt?
            for await _ in Observations({ Self.badgeCount(service) }) {
                // Several rooms often change at once.
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                let count = Self.badgeCount(service)
                guard count != shown else { continue }
                shown = count
                self?.showBadge(count > 0 ? "\(count)" : nil)
            }
        })
    }

    /// Calls `change` with the value there is and with each later one.
    private func follow<Value: Equatable & Sendable>(
        _ value: @escaping @MainActor () -> Value, change: @escaping @MainActor (Value?, Value) -> Void
    ) {
        tasks.append(Task {
            var last: Value?
            for await new in Observations({ value() }) where new != last {
                change(last, new)
                last = new
            }
        })
    }

    /// Not while signing out: the client is still there and still reports, but
    /// what it left on this Mac has been removed.
    static func mayNotify(_ state: AuthState) -> Bool {
        if case .loggedIn = state { true } else { false }
    }

    private func forgetAccount() {
        digest.reset()
        forget()
    }

    /// What this Mac keeps of an account outside the service's own stores.
    static func forgetAccount() {
        // Delivered banners hold decrypted text; the last room is the
        // previous account's.
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        InAppBanners.shared.clear()
        MessageBursts.shared.clear()
        UserDefaults.standard.removeObject(forKey: "selectedRoomId")
        // Per-room settings are keyed by room ID, and those IDs are the
        // previous account's too.
        RoomBehaviorStore.shared.removeAll()
        AlertStore.shared.forgetAccount()
        RecentSearches.shared.removeAll()
    }

    static func badgeCount(_ service: any MatrixServiceProtocol) -> UInt {
        service.rooms.reduce(0 as UInt) { total, room in
            guard room.successorRoomId == nil else { return total }
            // No rule of its own: the account's default for its kind.
            let fallback = room.isDirect ? service.defaultDirectNotificationMode : service.defaultGroupNotificationMode
            return switch (room.notificationMode, fallback) {
            case (.mute, _), (nil, .mute): total
            case (.mentionsAndKeywordsOnly, _), (nil, .mentionsAndKeywordsOnly): total + room.highlightCount
            case (.allMessages, _), (nil, .allMessages): total + room.notificationCount
            }
        }
    }

    // MARK: - Notifications

    /// Before the app has finished launching: a click on a banner that launched
    /// it is reported right after, and lost without a delegate.
    func receiveNotifications(for service: MatrixService, actions: AppActions, center: UNUserNotificationCenter = .current()) {
        notificationDelegate.matrixService = service
        notificationDelegate.appActions = actions
        // Until a window has said how to open another: as a click on the Dock
        // icon does.
        if notificationDelegate.openMainWindow == nil {
            notificationDelegate.openMainWindow = {
                NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: .init())
            }
        }
        center.delegate = notificationDelegate
    }

    private func setupNotifications() async {
        let center = UNUserNotificationCenter.current()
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

    private func foregroundRoom(_ matrixService: MatrixService) -> String? {
        guard PlatformActions.isAppActive else { return nil }
        if let room = RoomWindows.shared.focusedRoom(in: matrixService) { return room }
        return MainWindow.window?.isKeyWindow == true ? UserDefaults.standard.string(forKey: "selectedRoomId") : nil
    }

    /// Announces a call that just started in a room: a notification that
    /// opens the room, and for a direct chat a ring, unless the user is
    /// already on a call or has that room in front of them.
    private func handleCallStarted(in room: RoomSummary, _ matrixService: MatrixService) {
        guard Self.mayNotify(matrixService.authState), calls?.hasActiveCall != true,
              matrixService.effectiveNotificationMode(room.notificationMode, isDirect: room.isDirect) != .mute
        else { return }
        let isWatching = foregroundRoom(matrixService) == room.id
        if room.isDirect && !isWatching {
            CallRinger.shared.start()
        }

        let content = UNMutableNotificationContent()
        content.title = NotificationPreview.current.callTitle(
            roomName: room.name, isDirect: room.isDirect, contactName: NotificationContacts.caller(in: room, service: matrixService))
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
    private func handleNotificationEvent(_ event: RoomNotificationEvent, _ matrixService: MatrixService) {
        guard Self.mayNotify(matrixService.authState) else { return }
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

        if event.callEventId == nil, PlatformActions.isAppActive, InAppNotificationStyle.current == .off { return }
        if event.callEventId == nil, !FocusAudience.allows(in: NotificationIcon.defaults,
            owner: matrixService.userId(), sender: event.senderId, room: event.roomId, body: event.focusText) { return }
        // Only what came before this session is gathered into one.
        guard !event.isCatchUp || event.isMention else {
            digest.add(roomID: event.roomId, direct: event.isDirect)
            return
        }
        let preview = UserDefaults.standard.string(forKey: NotificationPreview.key)
            .flatMap(NotificationPreview.init(rawValue:)) ?? .standard
        let kind = MessageAlert(direct: event.isDirect, mention: event.isMention)
        let filter = MessageAlert.Filter.current(in: NotificationIcon.defaults)
        let watching = foregroundRoom(matrixService) == event.roomId && InAppBanners.shared.canShowInApp
        let names = NotificationContacts.names(for: event, service: matrixService, preview: preview)
        if !watching, filter.allows(kind),
           InAppBanners.shared.present(event, names: names, preview: preview, isAppActive: PlatformActions.isAppActive, owner: matrixService.userId()) { return }
        let content = UNMutableNotificationContent()
        let banner = preview.banner(names: names, message: event.messageBody)
        content.title = banner.title
        content.body = banner.body
        let delegated = PlatformActions.isAppActive && InAppNotificationStyle.current == .banner
            && AppleFocusStatus.silencesApp
        content.sound = event.playsSound
            ? AlertStore.shared.choices.sound(room: event.roomId, sender: event.senderId,
                soundEnabled: !delegated || InAppNotificationStyle.playsSound) : nil
        if event.isMention,
           NotificationIcon.defaults?.bool(forKey: MentionNotificationPolicy.focusKey) == true {
            content.interruptionLevel = .timeSensitive
        }
        if event.callEventId == nil { kind.apply(to: content, filter: filter) }
        content.threadIdentifier = event.roomId
        content.userInfo = ["roomId": event.roomId, "userId": matrixService.userId() ?? "",
                            NotificationPreview.limitKey: preview.rawValue]
        content.userInfo["event_id"] = event.messageEventId
        content.userInfo["metrixReactionTarget"] = event.reactionTarget
        content.setReplyRoute(inThread: event.isInThread, root: event.threadRoot,
                              unavailable: event.replacementID != nil || event.reactionTarget != nil)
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
        MacNotificationBanner.post(content, identifier: identifier, for: event, names: names, preview: preview, service: matrixService)
    }

    /// Suggests conversations to macOS only when notifications may name them.
    ///
    /// With No Name or Message chosen, the share sheet's suggestions would
    /// still hand macOS the room and sender names the user chose to withhold.
    func applyNotificationPreview() {
        matrixService?.allowsShareSuggestions = NotificationPreview.current != .nothing
    }

    static func postVerificationNotification(request: IncomingVerificationRequest) {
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
#endif
