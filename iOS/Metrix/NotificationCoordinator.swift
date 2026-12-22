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
import SwiftUI
import UIKit
import UserNotifications

/// The conversation on screen, so a message arriving there plays its sound
/// without a banner, and a call there does not ring.
@Observable
final class ConversationFocus {
    var roomId: String?
}

/// Local notifications for Metrix on iPhone and iPad, while the app runs.
///
/// The Mac app posts them from its app delegate; this is the same behaviour
/// for iOS: a banner for each message the room's notification mode lets
/// through, a ring for a direct call, a banner for a verification request,
/// a reply typed into the banner, and the conversation opened on a tap.
/// With the app closed, the homeserver's push notifications take over
/// (see ``PushRegistration``).
@Observable
final class NotificationCoordinator: NSObject, @preconcurrency UNUserNotificationCenterDelegate {
    nonisolated static let verificationCategory = "VERIFICATION_REQUEST"
    nonisolated static let acceptAction = "ACCEPT_VERIFICATION"
    nonisolated static let roomMessageCategory = "ROOM_MESSAGE"
    nonisolated static let replyAction = "REPLY_TO_ROOM"
    nonisolated static let markReadAction = "MARK_ROOM_READ"

    @ObservationIgnored private weak var matrixService: MatrixService?
    @ObservationIgnored private weak var appActions: AppActions?
    @ObservationIgnored private weak var focus: ConversationFocus?
    @ObservationIgnored private weak var callManager: CallManager?
    @ObservationIgnored private weak var push: PushRegistration?

    private let catchUpDigest = CatchUpDigest()

    /// Registers the banner actions and listens to the engine's message and
    /// call events. Permission is asked once the user has signed in.
    ///
    /// Called as the app launches, before any window: iOS hands a reply
    /// typed into a banner to an app it started in the background, with no
    /// window, and only a delegate already in place receives it.
    func start(
        matrixService: MatrixService,
        appActions: AppActions,
        focus: ConversationFocus,
        callManager: CallManager,
        push: PushRegistration
    ) {
        self.matrixService = matrixService
        self.appActions = appActions
        self.focus = focus
        self.callManager = callManager
        self.push = push

        let center = UNUserNotificationCenter.current()
        center.delegate = self

        observeOpenRoom()
        observeAuthentication()
        registerCategories()

        matrixService.onNotificationEvent = { [weak self] event in
            Task { @MainActor in self?.post(event) }
        }
        // Not every call rings: one in a group, or from another app, is only
        // seen to have begun. Its ring, if there is one, comes first.
        matrixService.onCallStarted = { [weak self] room in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !CallCenter.shared.rangLately(in: room.id) else { return }
                self?.announceCall(in: room, ring: nil)
            }
        }
        CallCenter.shared.postMissed = { [weak self] roomId in
            guard let self else { return }
            let room = self.matrixService?.rooms.first(where: { $0.id == roomId })
                ?? RoomSummary(id: roomId, name: "Metrix Call", isDirect: true)
            self.postCallNotice(in: room, watching: self.isWatching(roomId), silent: true, missed: true)
        }
    }

    private func observeOpenRoom() {
        withObservationTracking {
            if let room = focus?.roomId, isWatching(room) {
                Task { @MainActor in
                    let center = UNUserNotificationCenter.current()
                    let delivered = await center.deliveredNotifications()
                    guard self.isWatching(room) else { return }
                    center.removeDeliveredNotifications(withIdentifiers: delivered.filter {
                        $0.request.content.threadIdentifier == room &&
                        $0.request.identifier.hasPrefix("missed-call-")
                    }.map(\.request.identifier))
                }
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeOpenRoom() }
        }
    }

    private func observeAuthentication() {
        guard let matrixService else { return }
        withObservationTracking {
            if matrixService.authState == .loggedOut { catchUpDigest.reset() }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeAuthentication() }
        }
    }

    /// What a banner offers. With Metrix behind Face ID, not a reply: it would
    /// go out without anyone having unlocked the app.
    func registerCategories() {
        let isLockEnabled = UserDefaults.standard.bool(forKey: AppLock.key)
        let accept = UNNotificationAction(identifier: Self.acceptAction, title: "Accept", options: [.foreground])
        let reply = UNTextInputNotificationAction(
            identifier: Self.replyAction, title: "Reply", options: [],
            textInputButtonTitle: "Send", textInputPlaceholder: "Message"
        )
        // Says nothing of the conversation: offered behind Face ID too.
        let markRead = UNNotificationAction(
            identifier: Self.markReadAction, title: String(localized: "Mark as Read"), options: [],
            icon: UNNotificationActionIcon(systemImageName: "checkmark.message"))
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: Self.verificationCategory, actions: [accept], intentIdentifiers: []),
            UNNotificationCategory(
                identifier: Self.roomMessageCategory,
                actions: isLockEnabled ? [markRead] : [reply, markRead], intentIdentifiers: []),
        ])
    }

    /// Asks for permission to notify, the first time only, and once it is
    /// given asks Apple for a device token so messages arrive with the app
    /// closed.
    func requestAuthorization() async {
        let granted = (try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        if granted { UIApplication.shared.registerForRemoteNotifications() }
    }

    /// Whether the user has this room in front of them.
    private func isWatching(_ roomId: String) -> Bool {
        // Behind Face ID, nothing is on screen: the banner is the system's.
        UIApplication.shared.applicationState == .active && focus?.roomId == roomId
            && !InAppBanners.shared.isCovered
    }

    // MARK: - Messages

    /// A banner for a new message, if the room's notification mode lets it
    /// through. A room with no rule of its own follows the account's default
    /// for its kind, as the icon badge does.
    private func post(_ event: RoomNotificationEvent) {
        if let eventId = event.callEventId, let expiry = event.callExpiresAt,
           let room = matrixService?.rooms.first(where: { $0.id == event.roomId }) {
            CallCenter.shared.noteRing(in: room.id)
            announceCall(in: room, ring: CallPush(eventId: eventId, roomId: room.id, expiresAt: min(expiry, .now + CallPush.longestRing),
                isVideo: event.callIsVideo, callerName: NotificationPreview.current.callName(roomName: room.name)))
            return
        }
        let mode = matrixService?.effectiveNotificationMode(event.notificationMode, isDirect: event.isDirect)
            ?? .mentionsAndKeywordsOnly
        guard mode != .mute else { return }
        if mode == .mentionsAndKeywordsOnly, !event.isMention { return }
        // Out of sight, the push brings this message in; a banner from here
        // too would show it twice.
        if push?.isDelivering == true, UIApplication.shared.applicationState != .active { return }

        // Only what came before this session is gathered into one.
        guard !event.isCatchUp || event.isMention else {
            catchUpDigest.add(roomID: event.roomId)
            return
        }
        let preview = UserDefaults.standard.string(forKey: NotificationPreview.key)
            .flatMap(NotificationPreview.init(rawValue:)) ?? .standard
        let banner = preview.banner(
            roomName: event.roomName, author: event.messageAuthor,
            message: event.messageBody, isDirect: event.isDirect
        )
        let content = UNMutableNotificationContent()
        content.title = banner.title
        content.body = banner.body
        content.sound = event.playsSound
            ? AlertStore.shared.choices.sound(room: event.roomId, sender: event.senderId) : nil
        content.subtitle = event.isMention && preview != .nothing ? "Mentioned you" : ""
        content.relevanceScore = event.isMention ? 1 : 0.5
        if event.isMention,
           UserDefaults(suiteName: AppGroup.identifier)?.bool(forKey: "notifications.mentionsBreakThroughFocus") == true {
            content.interruptionLevel = .timeSensitive
        }
        content.threadIdentifier = event.roomId
        content.userInfo = ["roomId": event.roomId, "userId": matrixService?.userId() ?? ""]
        content.categoryIdentifier = Self.roomMessageCategory
        if isWatching(event.roomId) {
            content.interruptionLevel = .passive
        } else if InAppBanners.shared.present(
            event, preview: preview, isAppActive: UIApplication.shared.applicationState == .active) {
            // In front: the app's own banner, not the system's.
            return
        }

        if let placeholder = event.removesID {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [placeholder])
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: event.replacementID ?? "room-\(event.roomId)-\(Date.now.timeIntervalSince1970)",
            content: content, trigger: nil
        ))
    }

    // MARK: - Calls

    /// A banner for a call that just started, and a ring for a direct one,
    /// unless the user is already on a call or has the room in front of them.
    private func announceCall(in room: RoomSummary, ring: CallPush?) {
        guard let matrixService,
              matrixService.effectiveNotificationMode(room.notificationMode, isDirect: room.isDirect) != .mute
        else { return }
        // Out of sight, the push rings for it; ringing from here too would
        // announce the call twice.
        if push?.isDelivering == true, UIApplication.shared.applicationState != .active { return }
        let watching = isWatching(room.id)
        switch SystemCallState.ringNotice(room: room.id, currentRoom: callManager?.callRoomId,
                                         busy: callManager?.isBusy == true) {
        case .none: return
        case .silent:
            postCallNotice(in: room, watching: watching, silent: true)
            return
        case .ring: break
        }
        if room.isDirect, !watching {
            CallCenter.shared.receive(room: room, ring: ring, missed: { [weak self] in
                self?.postCallNotice(in: room, watching: watching, silent: true, missed: true)
            }, busy: { [weak self] in
                self?.postCallNotice(in: room, watching: watching, silent: true)
            }) { [weak self] in
                self?.postCallNotice(in: room, watching: watching)
            }
            return
        }
        postCallNotice(in: room, watching: watching)
    }

    private func postCallNotice(in room: RoomSummary, watching: Bool, silent: Bool = false, missed: Bool = false) {
        guard let matrixService else { return }
        if room.isDirect, !watching, !silent { CallRinger.shared.start() }

        let content = UNMutableNotificationContent()
        content.title = NotificationPreview.current.callTitle(roomName: room.name, isDirect: room.isDirect)
        content.body = missed ? "Missed call." : "Open the room to join."
        content.sound = silent || room.isDirect ? nil : .default
        content.threadIdentifier = room.id
        content.userInfo = ["roomId": room.id, "userId": matrixService.userId() ?? ""]
        content.categoryIdentifier = Self.roomMessageCategory
        content.interruptionLevel = silent || watching ? .passive : .timeSensitive

        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "\(missed ? "missed-call" : "call")-\(room.id)-\(Date.now.timeIntervalSince1970)",
            content: content, trigger: nil
        ))
    }

    // MARK: - Verification

    /// A banner for another device asking to verify this session.
    func announceVerification(fromDevice deviceId: String, flowId: String) {
        let content = UNMutableNotificationContent()
        content.title = "Verification Request"
        content.body = "Another device (\(deviceId)) wants to verify this session."
        content.sound = .default
        content.categoryIdentifier = Self.verificationCategory
        content.userInfo = ["flowId": flowId]
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "verification-\(flowId)", content: content, trigger: nil
        ))
    }

    // MARK: - Signing Out

    /// Delivered banners hold decrypted text from the account that left.
    func clearForSignOut() {
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.setBadgeCount(0)
        UnreadBadge.store([:])
        CallRinger.shared.stop()
        InAppBanners.shared.clear()
    }

    // MARK: - UNUserNotificationCenterDelegate

    // Both on the main actor: iOS requires its completion on the main
    // thread, and answering from another one ends the app.

    /// In the foreground too; a passive banner, for the room on screen,
    /// only plays its sound. A pushed message is left out: the app, running,
    /// has posted its own banner for it.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        if notification.request.trigger is UNPushNotificationTrigger { return [] }
        return notification.request.content.interruptionLevel == .passive ? [.sound] : [.banner, .list, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        let category = content.categoryIdentifier
        guard let matrixService else { return }
        if matrixService.authState == .unknown || matrixService.authState == .keychainUnavailable {
            await matrixService.restoreSession()
        }
        guard case .loggedIn = matrixService.authState else { return }
        // A banner left from an account signed out since opens nothing here.
        let owner = content.userInfo["userId"] as? String ?? ""
        let isOwnAccount = NotificationOwnerPolicy.matches(owner, currentUser: matrixService.userId())
        let roomId = isOwnAccount ? content.userInfo["roomId"] as? String : nil
        let replyText = (response as? UNTextInputNotificationResponse)
            .flatMap { response.actionIdentifier == Self.replyAction ? $0.userText : nil }?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if response.actionIdentifier == Self.markReadAction {
            if let roomId { await markRead(roomId) }
            return
        }
        await respond(category: category, roomId: roomId, replyText: replyText, expectedOwner: owner)
    }

    /// Marks the conversation read from its banner, without opening the app,
    /// and takes its other banners away.
    private func markRead(_ roomId: String) async {
        guard let matrixService else { return }
        let didRecord = await matrixService.withStores {
            if matrixService.authState == .unknown || matrixService.authState == .keychainUnavailable {
                await matrixService.restoreSession()
            }
            guard case .loggedIn = matrixService.authState,
                  let owner = matrixService.userId() else { return false }
            // Recorded only when reachable: started from the banner, the sync
            // is brought up first, for a few seconds at most.
            matrixService.startSyncIfNeeded()
            let deadline = ContinuousClock.now + .seconds(8)
            while !matrixService.canSendReadMarkers || !matrixService.rooms.contains(where: { $0.id == roomId }) {
                guard ContinuousClock.now < deadline, !Task.isCancelled,
                      matrixService.userId() == owner else { return false }
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch { return false }
            }
            guard matrixService.canSendReadMarkers, !Task.isCancelled,
                  matrixService.userId() == owner,
                  matrixService.rooms.contains(where: { $0.id == roomId }) else { return false }
            let sendReceipt = UserDefaults.standard.object(forKey: "safety.sendReadReceipts") as? Bool ?? true
            guard await matrixService.markAsReadSuccessfully(roomId: roomId, sendPublicReceipt: sendReceipt) else { return false }
            return matrixService.canSendReadMarkers && matrixService.userId() == owner && !Task.isCancelled
        }
        guard didRecord else { return }
        let center = UNUserNotificationCenter.current()
        var counts: [String: UInt] = [:]
        for room in matrixService.rooms where room.successorRoomId == nil && room.id != roomId {
            let mode: DefaultNotificationMode = switch room.notificationMode {
            case .mute: .mute
            case .mentionsAndKeywordsOnly: .mentionsAndKeywordsOnly
            case .allMessages: .allMessages
            case nil:
                room.isDirect
                    ? matrixService.defaultDirectNotificationMode
                    : matrixService.defaultGroupNotificationMode
            }
            let count: UInt = switch mode {
            case .mute: 0
            case .mentionsAndKeywordsOnly: room.highlightCount
            case .allMessages: room.notificationCount
            }
            if count > 0 { counts[room.id] = count }
        }
        UnreadBadge.store(counts, countedEventIDs: matrixService.syncedEventIDs)
        try? await center.setBadgeCount(Int(counts.values.reduce(0, +)))
        let delivered = await center.deliveredNotifications()
        center.removeDeliveredNotifications(withIdentifiers: delivered
            .filter { $0.request.content.threadIdentifier == roomId }
            .map(\.request.identifier))
    }

    private func respond(category: String, roomId: String?, replyText: String?, expectedOwner: String) async {
        switch category {
        case Self.verificationCategory:
            matrixService?.shouldPresentVerificationSheet = true
        case Self.roomMessageCategory:
            guard let roomId else { return }
            if let replyText {
                // Typed into the banner: sent without opening the app. Not
                // while Metrix is locked, whatever an older category offered.
                guard !replyText.isEmpty, !UserDefaults.standard.bool(forKey: AppLock.key) else { return }
                await sendReply(replyText, to: roomId, expectedOwner: expectedOwner)
            } else {
                appActions?.pendingRoomId = roomId
            }
        default:
            break
        }
    }

    /// Sends a reply typed into a banner, and returns only once it has
    /// reached the server: iOS keeps the app running until then and no
    /// longer. With the app closed, iOS starts it without a window, so the
    /// session is restored here. A reply that cannot go out says so.
    private func sendReply(_ text: String, to roomId: String, expectedOwner: String) async {
        guard let matrixService else { return }
        await matrixService.withStores { await sendReply(text, to: roomId, with: matrixService, expectedOwner: expectedOwner) }
    }

    private func sendReply(_ text: String, to roomId: String, with matrixService: MatrixService, expectedOwner: String) async {
        if matrixService.authState == .unknown {
            await matrixService.restoreSession()
        }
        guard let owner = matrixService.userId(), owner == expectedOwner, !owner.isEmpty else { return }
        var queued = false
        var reason: String?
        do {
            // From a banner that was there before the lock was turned on.
            guard !UserDefaults.standard.bool(forKey: AppLock.key) else { throw RelayError.notLoggedIn }
            guard case .loggedIn = matrixService.authState else { throw RelayError.notLoggedIn }
            // Started for this alone, nothing else would turn a queue that an
            // earlier failure stopped on again.
            matrixService.startSyncIfNeeded()
            switch await matrixService.sendTextNow(roomId: roomId, text: text, expectedOwner: expectedOwner) {
            case .sent: return
            case .queued: queued = true
            case .failed(let why): reason = why; throw RelayError.messageSendFailed(why)
            }
            throw RelayError.messageSendFailed("Queued")
        } catch {
            let content = UNMutableNotificationContent()
            guard matrixService.userId() == owner, !Task.isCancelled else { return }
            content.title = queued ? "Reply will send when online" : "Reply Not Sent"
            content.body = queued ? "Your reply is in the send queue."
                : [reason.map { String($0.prefix(120)) }, "Open the conversation to send it again."].compactMap(\.self).joined(separator: "\n")
            content.sound = .default
            content.threadIdentifier = roomId
            content.userInfo = ["roomId": roomId, "userId": owner]
            content.categoryIdentifier = Self.roomMessageCategory
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "reply-failed-\(roomId)-\(Date.now.timeIntervalSince1970)",
                content: content, trigger: nil
            ))
        }
    }
}
