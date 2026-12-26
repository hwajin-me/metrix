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

    @ObservationIgnored private var placeholders: [String: UUID] = [:]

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
        // Earlier builds posted a second, generic banner after replaying sync.
        center.removePendingNotificationRequests(withIdentifiers: [CatchUpDigest.identifier])
        center.removeDeliveredNotifications(withIdentifiers: [CatchUpDigest.identifier])

        observeOpenRoom()
        registerCategories()

        matrixService.onNotificationEvent = { [weak self] event in
            guard let self, let owner = self.matrixService?.userId() else { return }
            if let id = event.removesID { self.placeholders[id] = nil }
            let ticket = UUID()
            if let id = event.replacementID { self.placeholders[id] = ticket }
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if let id = event.replacementID, self.placeholders[id] == ticket { self.placeholders[id] = nil }
                }
                guard self.matrixService?.userId() == owner else { return }
                await self.post(event, ticket: ticket)
            }
        }
        // Not every call rings: one in a group, or from another app, is only
        // seen to have begun. Its ring, if there is one, comes first.
        matrixService.onCallStarted = { [weak self, weak matrixService] started in
            guard let owner = matrixService?.userId() else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                // Signed out, another account or no longer in the room: a
                // call there is not announced.
                guard let matrixService, matrixService.userId() == owner,
                      let room = matrixService.publishedRoom(started.id) else { return }
                guard room.hasRoomCall, !room.ownUserInRoomCall, !CallCenter.shared.rangLately(in: room.id) else { return }
                self?.announceCall(in: room, ring: nil)
            }
        }
        CallCenter.shared.postMissed = { [weak self] roomId in
            guard let self else { return }
            let room = self.matrixService?.publishedRoom(roomId)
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
    nonisolated static func prefersRemoteProducer(
        isAppActive: Bool,
        supportsNativePushPresentation: Bool,
        expectsRemoteAlert: Bool,
        duringWake: Bool
    ) -> Bool {
        guard !isAppActive || supportsNativePushPresentation else { return false }
        return expectsRemoteAlert || (!isAppActive && duringWake)
    }

    nonisolated static func canonicalEventID(messageEventId: String?, bridgeEventID: String?) -> String? {
        if let messageEventId, !messageEventId.isEmpty { return messageEventId }
        if let bridgeEventID, !bridgeEventID.isEmpty { return bridgeEventID }
        return nil
    }

    private func post(_ event: RoomNotificationEvent, ticket: UUID) async {
        if let placeholder = event.removesID {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: DeliveredNotifications.names(of: placeholder))
        }
        if let eventId = event.callEventId, let expiry = event.callExpiresAt,
           let room = matrixService?.publishedRoom(event.roomId) {
            CallCenter.shared.noteRing(in: room.id)
            announceCall(in: room, ring: CallPush(eventId: eventId, roomId: room.id, expiresAt: min(expiry, .now + CallPush.longestRing),
                isVideo: event.callIsVideo, callerName: NotificationPreview.current.callName(
                    roomName: room.name, contactName: NotificationContacts.caller(in: room, service: matrixService, sender: event.senderId))))
            return
        }
        var event = event
        guard let service = matrixService, let account = service.userId() else { return }
        guard PushWait.lets(mode(for: event), isMention: event.isMention) else { return }
        let kind = MessageAlert(direct: event.isDirect, mention: event.isMention)
        if event.callEventId == nil, !MessageAlert.Filter.current(in: NotificationIcon.defaults).allows(kind) { return }
        let bridgeIDs = await push?.bridges(service: service, owner: account, event: event.messageEventId ?? event.bridgeEventID,
                                            sender: event.senderId ?? "")
        guard !Task.isCancelled, account == service.userId() else { return }
        if let id = event.replacementID, placeholders[id] != ticket { return }
        // Before the wait for the push, during which the rules can change.
        let policyRevision = push?.policyRevision
        var presentation = push?.presentation(owner: account, room: event.roomId, sender: event.senderId ?? "",
            bridges: bridgeIDs, spaces: Array(service.publishedRoom(event.roomId)?.parentSpaceIds ?? []))
        if presentation?.alert == .blocked { return }
        if presentation?.alert == .silent { event.playsSound = false }
        // Prefer APNs as the single producer when the route is proven, including
        // in the foreground when native push presentation handles the alert.
        let isActive = UIApplication.shared.applicationState == .active
        let wake = isActive ? false : BackgroundFetch.shared.refreshingFromPush
        let supportsNativePush = !isActive || UNUserNotificationCenter.current().delegate === self
        let expectsRemote = push?.expectsRemoteAlert(
            for: account, generic: presentation?.generic == true, duringWake: wake
        ) ?? false
        if Self.prefersRemoteProducer(
            isAppActive: isActive,
            supportsNativePushPresentation: supportsNativePush,
            expectsRemoteAlert: expectsRemote,
            duringWake: wake
        ) {
            // In front a push can fail without a trace: late, lost, or one the
            // extension could not read, which willPresent does not show.
            guard isActive, await pushFailed(event), account == service.userId() else { return }
            if let id = event.replacementID, placeholders[id] != ticket { return }
        }

        if event.callEventId == nil, NotificationPriority.quiet(matrixService?.userId()) {
            return
        }

        if event.callEventId == nil, UIApplication.shared.applicationState == .active, InAppNotificationStyle.current == .off { return }
        let checkedRevision = NotificationIcon.defaults?.string(forKey: FocusAudience.revisionKey)
        if event.callEventId == nil, !kind.allowsDelivery(in: NotificationIcon.defaults,
            owner: matrixService?.userId(), sender: event.senderId, room: event.roomId, body: event.focusText) { return }
        // APNs handles background messages. Never replay them as a local digest.
        guard !event.isCatchUp || event.isMention || event.callEventId != nil else { return }
        let deliveryEventId = Self.canonicalEventID(messageEventId: event.messageEventId,
                                                    bridgeEventID: event.bridgeEventID)
        if event.callEventId == nil, let id = deliveryEventId {
            let receipt = await MessageDelivery.reserveFromSync(
                owner: account, room: event.roomId, event: id, directory: AppGroup.containerURL,
                provisional: event.replacementID != nil)
            guard receipt != .duplicate, !Task.isCancelled, account == matrixService?.userId() else { return }
            if receipt == .upgrade {
                if await MessageDelivery.removeProvisional(owner: account, room: event.roomId, event: id) {
                    event.playsSound = false
                }
                guard !Task.isCancelled, account == matrixService?.userId() else { return }
            }
            if let placeholder = event.replacementID, placeholders[placeholder] != ticket { return }
        }
        if push?.policyRevision != policyRevision {
            // Account rules can change during the cross-process receipt claim.
            presentation = push?.presentation(owner: account, room: event.roomId, sender: event.senderId ?? "",
                bridges: nil, spaces: Array(service.publishedRoom(event.roomId)?.parentSpaceIds ?? []))
            if presentation?.alert == .blocked { return }
            if presentation?.alert == .silent { event.playsSound = false }
        }
        let preview: NotificationPreview = presentation?.generic == true ? .nothing : UserDefaults.standard.string(forKey: NotificationPreview.key)
            .flatMap(NotificationPreview.init(rawValue:)) ?? .standard
        // A delivery claim can suspend while Focus changes. Bind the recheck
        // to the revision so foreground presentation never needs the message body.
        let store = NotificationIcon.defaults
        let revision = store?.string(forKey: FocusAudience.revisionKey)
        let alreadyChecked = checkedRevision != nil && checkedRevision == revision
        if event.callEventId == nil, !kind.allowsDelivery(
            in: store, owner: account, sender: event.senderId, room: event.roomId,
            body: alreadyChecked ? nil : event.focusText, checkedRevision: checkedRevision
        ) { return }
        let filter = MessageAlert.Filter.current(in: store)
        let watching = isWatching(event.roomId)
        let names = NotificationContacts.names(for: event, service: service, preview: preview)
        if !watching, filter.allows(kind),
           InAppBanners.shared.present(event, names: names, preview: preview, isAppActive: UIApplication.shared.applicationState == .active, owner: matrixService?.userId()) { return }
        let banner = preview.banner(names: names, message: event.messageBody)
        let content = UNMutableNotificationContent()
        content.title = banner.title
        content.body = banner.body
        let delegated = UIApplication.shared.applicationState == .active && InAppNotificationStyle.current == .banner
            && AppleFocusStatus.silencesApp
        content.sound = event.playsSound
            ? AlertStore.shared.choices.sound(room: event.roomId, sender: event.senderId,
                soundEnabled: !delegated || InAppNotificationStyle.playsSound,
                hapticsEnabled: !delegated || InAppNotificationStyle.vibrates) : nil
        content.subtitle = event.isMention && preview != .nothing ? "Mentioned you" : ""
        content.relevanceScore = event.isMention ? 1 : 0.5
        if event.isMention,
           UserDefaults(suiteName: AppGroup.identifier)?.bool(forKey: "notifications.mentionsBreakThroughFocus") == true {
            content.interruptionLevel = .timeSensitive
        }
        if event.callEventId == nil { kind.apply(to: content, filter: filter) }
        content.threadIdentifier = event.roomId
        content.userInfo = ["roomId": event.roomId, "userId": matrixService?.userId() ?? "",
                            NotificationPreview.limitKey: preview.rawValue]
        content.userInfo["event_id"] = deliveryEventId
        if event.replacementID != nil, let deliveryEventId {
            content.userInfo[MessageDelivery.provisionalKey] = MessageDelivery.token(
                owner: account, room: event.roomId, event: deliveryEventId)
        }
        content.userInfo["metrixSender"] = event.senderId
        content.userInfo["metrixReactionTarget"] = event.reactionTarget
        content.setReplyRoute(inThread: event.isInThread, root: event.threadRoot,
                              unavailable: event.replacementID != nil || event.reactionTarget != nil)
        if event.callEventId == nil { content.userInfo[FocusAudience.matchedKey] = revision }
        content.categoryIdentifier = Self.roomMessageCategory
        if watching { content.interruptionLevel = .passive }

        if event.callEventId == nil, event.replacementID == nil, event.removesID == nil,
           content.interruptionLevel != .passive,
           // Out of sight the timer may not run: each alert goes out by itself.
           UIApplication.shared.applicationState == .active,
           MessageBursts.shared.collect(owner: matrixService?.userId(), room: event.roomId,
                                        kind: kind, seconds: MessageBursts.window) { return }
        let requestID = event.replacementID
            ?? deliveryEventId.map { "room-\(event.roomId)-\($0)" }
            ?? "room-\(event.roomId)-\(Date.now.timeIntervalSince1970)"
        // A local fallback should carry the same verified contact as an
        // expanded push. Never put a Contacts identifier in userInfo.
        var outgoing: UNNotificationContent = content
        if !watching, names.contactID != nil, let sender = event.senderId,
           AlertStore.shared.choices.icon(room: event.roomId, defaults: store) != .appIcon {
            let styled = await BannerSupport.communicating(
                content, conversation: event.roomId, names: names, senderId: sender,
                senderImage: nil, roomImage: nil, ownUserId: account, donates: false)
            guard !Task.isCancelled, matrixService?.userId() == account,
                  PushWait.lets(mode(for: event), isMention: event.isMention),
                  kind.allowsDelivery(in: store, owner: account, sender: sender, room: event.roomId,
                                      body: event.focusText) else { return }
            let current = NotificationPreview.current
            let stale = NotificationContacts.names(for: event, service: service, preview: current) != names
            if push?.policyRevision != policyRevision {
                let latest = push?.presentation(owner: account, room: event.roomId, sender: sender,
                    bridges: nil, spaces: Array(service.publishedRoom(event.roomId)?.parentSpaceIds ?? []))
                guard latest?.alert != .blocked else { return }
                if latest?.alert == .silent { content.sound = nil }
                outgoing = NotificationPreview.nothing.limitedContent(content)
            } else if stale || current.tightens(preview) {
                outgoing = (stale ? NotificationPreview.nothing : current).limitedContent(content)
            } else {
                outgoing = styled ?? content
            }
        }
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: requestID,
            content: outgoing, trigger: nil
        ))
    }

    /// The room's mode as it is now, not as it was when the message came.
    private func mode(for event: RoomNotificationEvent) -> DefaultNotificationMode {
        guard let matrixService else { return .mentionsAndKeywordsOnly }
        let room = matrixService.publishedRoom(event.roomId)
        return matrixService.effectiveNotificationMode(room.map { $0.notificationMode } ?? event.notificationMode,
                                                       isDirect: event.isDirect)
    }

    private func pushFailed(_ event: RoomNotificationEvent) async -> Bool {
        guard let id = Self.canonicalEventID(messageEventId: event.messageEventId, bridgeEventID: event.bridgeEventID)
        else { return false }
        let arrived = Date.now
        // Leaving ends the wait: a push that failed in front does not come
        // again, and one still on its way finds the message claimed.
        guard let waited = await PushWait.wait(isWatching: { isWatching(event.roomId) },
                                               hasLeft: { UIApplication.shared.applicationState == .background })
        else { return false }
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        let room = matrixService?.publishedRoom(event.roomId)
        return PushWait.tells(
            waited: waited, isWatching: isWatching(event.roomId),
            isDelivered: delivered.contains {
                let info = $0.request.content.userInfo
                return info["event_id"] as? String == id && info["roomId"] as? String == event.roomId
                    && info["userId"] as? String == matrixService?.userId()
                    && info[MessageDelivery.provisionalKey] == nil && info["metrixDuplicate"] as? Bool != true
            },
            isRead: room.map {
                PushWait.isRead(unread: $0.notificationCount + $0.highlightCount, clearedAt: $0.optimisticClearedAt, arrived: arrived,
                                waited: waited, isCounted: !event.isInThread && event.reactionTarget == nil && event.replacementID == nil)
            } ?? false,
            mode: mode(for: event), isMention: event.isMention)
    }

    // MARK: - What Was Read

    /// The messages the icon badge counts, by conversation: the unread
    /// messages the room list shows that their notification mode lets
    /// through. Reactions and edits are not messages, and are not counted.
    /// Nil until the rooms are known: nothing counted is not nothing unread.
    var unreadCounts: [String: UInt]? {
        guard let matrixService, matrixService.hasLoadedRooms else { return nil }
        var counts: [String: UInt] = [:]
        for room in matrixService.rooms where room.successorRoomId == nil {
            let count: UInt = switch matrixService.effectiveNotificationMode(room.notificationMode, isDirect: room.isDirect) {
            case .mute: 0
            case .mentionsAndKeywordsOnly: room.highlightCount
            case .allMessages: room.notificationCount
            }
            if count > 0 { counts[room.id] = count }
        }
        return counts
    }

    /// Shows the number of unread messages on the icon, and leaves them
    /// where the notification service extension counts from.
    func showBadge(without roomId: String? = nil) async {
        if let roomId { UnreadBadge.markRead(roomId) }
        // Rooms from the disk, or half a list, are older than what the
        // extension counted.
        if let matrixService, matrixService.hasWholeRoomList, var counts = unreadCounts {
            if let roomId { counts[roomId] = nil }
            let settled = matrixService.settledEventIDs
            let read = matrixService.rooms.filter { DeliveredNotifications.isRead($0) }.map { ($0.id, settled[$0.id] ?? []) }
            UnreadBadge.store(counts, countedEventIDs: matrixService.syncedEventIDs,
                              readEventIDs: Dictionary(read, uniquingKeysWith: { first, _ in first }),
                              answered: answeredUntil)
        } else if roomId == nil { return }
        guard let count = UnreadBadge.current else { return }
        try? await UNUserNotificationCenter.current().setBadgeCount(count)
    }

    @ObservationIgnored private var questions = SyncQuestions()
    /// The rooms have everything from before this.
    @ObservationIgnored private var answeredUntil: Date?
    @ObservationIgnored private var reconciling = false

    /// What the server has now is known once it answers a sync from after this.
    func askServer() {
        guard let matrixService else { return }
        let now = Date.now
        questions.ask(SyncQuestion(asked: now, mark: matrixService.syncMark()))
    }

    /// Asks, and waits for the answer for as long as Metrix is open.
    func reconcileSoon() {
        askServer()
        guard !reconciling else { return }
        reconciling = true
        Task { @MainActor in
            defer { reconciling = false }
            // The duplicate markers do not need a successful sync.
            if let owner = matrixService?.userId() {
                let center = UNUserNotificationCenter.current()
                let delivered = await center.deliveredNotifications()
                if owner == matrixService?.userId() {
                    let extra = DeliveredNotifications.redundant(
                        delivered.map { .init(id: $0.request.identifier, date: $0.date, content: $0.request.content) },
                        owner: owner)
                    if !extra.isEmpty { center.removeDeliveredNotifications(withIdentifiers: extra) }
                }
            }
            while !questions.open.isEmpty, UIApplication.shared.applicationState != .background {
                if await !reconcile(settle: .seconds(5)) { try? await Task.sleep(for: .seconds(1)) }
            }
        }
    }

    /// The same in the background, where there is less time. What is not
    /// answered by then is left for the next time.
    func reconcile(until limit: ContinuousClock.Instant) async {
        while !questions.open.isEmpty, !Task.isCancelled, ContinuousClock.now + .seconds(2) < limit {
            if await !reconcile(settle: .seconds(2)) { try? await Task.sleep(for: .milliseconds(250)) }
        }
    }

    /// Brings the icon and Notification Center in line with the rooms: what
    /// was read on another device is no longer news here. Not before the server
    /// has answered for the whole list: old rooms would call new messages read.
    /// - Parameter settle: What the SDK has to put the answer into the rooms.
    /// - Returns: Whether there was an answer to go by.
    private func reconcile(settle: Duration) async -> Bool {
        guard let matrixService, matrixService.hasWholeRoomList,
              let question = questions.answered(matrixService.hasAnswered) else { return false }
        try? await Task.sleep(for: settle)
        // Started anew meanwhile: that answer may never have come through.
        guard matrixService.hasWholeRoomList, matrixService.hasAnswered(since: question.mark),
              case .loggedIn(let owner) = matrixService.authState else { return false }
        questions.close(question)
        answeredUntil = max(answeredUntil ?? question.asked, question.asked)
        await showBadge()
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        // Signed out meanwhile: what is there now is not this account's.
        guard matrixService.authState == .loggedIn(userId: owner) else { return true }
        let ids = DeliveredNotifications.read(
            delivered.map { .init(id: $0.request.identifier, date: $0.date, content: $0.request.content) },
            before: question.asked, owner: owner
        ) { id, sent in matrixService.publishedRoom(id).map { DeliveredNotifications.isRead($0, sent: sent) } ?? false }
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        return true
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
        if push?.acceptsVisiblePush(for: matrixService.userId()) == true, UIApplication.shared.applicationState != .active { return }
        let watching = isWatching(room.id)
        switch SystemCallState.ringNotice(room: room.id, currentRoom: callManager?.callRoomId,
                                         busy: callManager?.isBusy == true) {
        case .none: return
        case .silent:
            postCallNotice(in: room, watching: watching, silent: true)
            return
        case .ring: break
        }
        if room.isDirect, ring != nil || !watching {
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
        let preview = NotificationPreview.current
        content.title = preview.callTitle(roomName: room.name, isDirect: room.isDirect, missed: missed,
                                          contactName: NotificationContacts.caller(in: room, service: matrixService))
        content.body = missed ? "Missed call." : "Open the room to join."
        content.sound = silent || room.isDirect ? nil : .default
        content.threadIdentifier = room.id
        content.userInfo = ["roomId": room.id, "userId": matrixService.userId() ?? "",
                            NotificationPreview.limitKey: preview.rawValue,
                            "metrixCall": (missed ? NotificationPreview.CallState.missed : .incoming).rawValue]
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
        placeholders.removeAll()
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.setBadgeCount(0)
        UnreadBadge.clear()
        questions = SyncQuestions()
        answeredUntil = nil
        CallRinger.shared.stop()
        InAppBanners.shared.clear()
    }

    // MARK: - UNUserNotificationCenterDelegate

    // Both on the main actor: iOS requires its completion on the main
    // thread, and answering from another one ends the app.

    /// A verified push may win the race with sync. Honor the same foreground
    /// settings whichever path wins. Unexpanded pushes have no verified owner.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        if notification.request.trigger is UNPushNotificationTrigger {
            // The homeserver's APNs test has a fixed alert and no Matrix event.
            if content.categoryIdentifier.isEmpty, content.userInfo["event_id"] == nil,
               content.userInfo["roomId"] == nil, ["Metrix", "Plic"].contains(content.title), content.body == "Test notification" {
                return [.banner, .list, .sound]
            }
            _ = await BackgroundFetch.shared.receivePush(content.userInfo, active: true)
            guard content.categoryIdentifier == Self.roomMessageCategory,
                  content.userInfo["metrixDuplicate"] as? Bool != true,
                  let owner = content.userInfo["userId"] as? String, !owner.isEmpty,
                  owner == matrixService?.userId(),
                  let room = content.userInfo["roomId"] as? String,
                  let kind = MessageAlert.allCases.first(where: { $0.criteria == content.filterCriteria }),
                  FocusAudience.allows(in: NotificationIcon.defaults, owner: owner,
                                       sender: content.userInfo["metrixSender"] as? String, room: room,
                                       checkedRevision: content.userInfo[FocusAudience.matchedKey] as? String),
                  InAppNotificationStyle.current != .off, !isWatching(room),
                  MessageAlert.Filter.current(in: NotificationIcon.defaults).allows(kind)
            else { return [] }
            let sender = content.userInfo["metrixSender"] as? String ?? ""
            let revision = push?.policyRevision
            let bridges: [String]?
            if let matrixService {
                bridges = await push?.bridges(service: matrixService, owner: owner,
                                              event: content.userInfo["event_id"] as? String, sender: sender)
            } else { return [] }
            guard owner == matrixService?.userId(), !isWatching(room),
                  InAppNotificationStyle.current != .off,
                  FocusAudience.allows(in: NotificationIcon.defaults, owner: owner, sender: sender,
                                       room: room, checkedRevision: content.userInfo[FocusAudience.matchedKey] as? String),
                  MessageAlert.Filter.current(in: NotificationIcon.defaults).allows(kind) else { return [] }
            let summary = matrixService?.publishedRoom(room)
            if let summary, let mode = matrixService?.effectiveNotificationMode(
                summary.notificationMode, isDirect: summary.isDirect) {
                if mode == .mute || (mode == .mentionsAndKeywordsOnly && kind != .mention) { return [] }
            }
            let local = push?.presentation(owner: owner, room: room, sender: sender,
                bridges: revision == push?.policyRevision ? bridges : nil, spaces: Array(summary?.parentSpaceIds ?? []))
            guard local?.alert != .blocked else { return [] }
            let preview: NotificationPreview = local?.generic == true ? .nothing : .current
            let safe = preview.limitedContent(content)
            let passive = content.interruptionLevel == .passive
            let delegated = InAppNotificationStyle.current == .banner && AppleFocusStatus.silencesApp
            let audible = !passive && local?.alert != .silent && content.sound != nil
                && (!delegated || InAppNotificationStyle.playsSound)
            if !passive, let summary, InAppBanners.shared.presentRemote(safe, owner: owner, room: room, summary: summary,
                                                 kind: kind, playsSound: audible,
                                                 identifier: notification.request.identifier) { return [] }
            // willPresent can only choose presentation options for the original.
            // Suppress it and submit the redacted local copy instead.
            if safe !== content {
                guard let copy = safe.mutableCopy() as? UNMutableNotificationContent else { return [] }
                if !audible { copy.sound = nil }
                copy.userInfo["metrixRedacted"] = true
                try? await center.add(UNNotificationRequest(identifier: "private-" + notification.request.identifier,
                                                             content: copy, trigger: nil))
                return []
            }
            if passive { return [.list] }
            return audible ? [.banner, .list, .sound] : [.banner, .list]
        }
        if content.categoryIdentifier == Self.roomMessageCategory,
           !notification.request.identifier.hasPrefix("reply-failed-") {
            guard let owner = content.userInfo["userId"] as? String, owner == matrixService?.userId(),
                  let room = content.userInfo["roomId"] as? String else { return [] }
            let call = (content.userInfo["metrixCall"] as? String).flatMap(NotificationPreview.CallState.init(rawValue:))
            let sender = content.userInfo["metrixSender"] as? String ?? ""
            if call == nil {
                guard let kind = MessageAlert.allCases.first(where: { $0.criteria == content.filterCriteria }),
                      kind.allowsDelivery(in: NotificationIcon.defaults, owner: owner, sender: sender,
                                          room: room, checkedRevision: content.userInfo[FocusAudience.matchedKey] as? String)
                else { return [] }
            }
            let policy = push?.presentation(owner: owner, room: room, sender: sender,
                bridges: push?.cachedBridges(owner: owner, sender: sender),
                spaces: Array(matrixService?.publishedRoom(room)?.parentSpaceIds ?? []))
            if call == nil, InAppNotificationStyle.current == .off || policy?.alert == .blocked { return [] }
            if content.userInfo["burstSummary"] as? Bool == true { return [.list] }
            let preview: NotificationPreview = policy?.generic == true ? .nothing : .current
            if call == nil, content.interruptionLevel != .passive,
               let kind = MessageAlert.allCases.first(where: { $0.criteria == content.filterCriteria }),
               InAppBanners.shared.canShowInApp {
                guard !isWatching(room) else { return [] }
                if InAppBanners.shared.presentRemote(preview.limitedContent(content), owner: owner, room: room,
                    summary: matrixService?.publishedRoom(room), kind: kind, playsSound: content.sound != nil && policy?.alert != .silent,
                    identifier: notification.request.identifier) { return [] }
            }
            let original = (content.userInfo[NotificationPreview.limitKey] as? String)
                .flatMap(NotificationPreview.init(rawValue:)) ?? .nameAndMessage
            if preview.tightens(original), call == nil || preview == .nothing {
                guard let copy = preview.limitedContent(content, call: call).mutableCopy() as? UNMutableNotificationContent else { return [] }
                copy.userInfo["metrixRedacted"] = true
                copy.userInfo["metrixCall"] = call?.rawValue
                if policy?.alert == .silent { copy.sound = nil }
                try? await center.add(UNNotificationRequest(identifier: "private-" + notification.request.identifier,
                                                             content: copy, trigger: nil))
                return []
            }
            if content.userInfo["metrixRedacted"] as? Bool == true {
                guard !isWatching(room) else { return [] }
                return ForegroundPresentation.onPhone(content, isRedacted: true, isSilenced: policy?.alert == .silent)
            }
            return ForegroundPresentation.onPhone(content, isSilenced: call == nil && policy?.alert == .silent)
        }
        return ForegroundPresentation.onPhone(content)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let reply = (response as? UNTextInputNotificationResponse)?.userText
        if let notice = await act(response.actionIdentifier, reply: reply, banner: response.notification.request.content) {
            try? await center.add(UNNotificationRequest(
                identifier: "reply-failed-\(UUID().uuidString)", content: notice, trigger: nil))
        }
    }

    /// Does what the person chose in a banner.
    /// - Returns: What to tell them if it could not be done.
    func act(_ action: String, reply: String?, banner: UNNotificationContent) async -> UNMutableNotificationContent? {
        guard let matrixService else { return nil }
        let marksRead = action == Self.markReadAction
        let text = action == Self.replyAction ? reply?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let notDone = DeliveredNotifications.notDone(reply: text, marksRead: marksRead, banner: banner)
        return await matrixService.withStores {
            if matrixService.authState == .unknown || matrixService.authState == .keychainUnavailable {
                await matrixService.restoreSession()
            }
            // "Keep Me Signed In" is off, or the Keychain cannot be read.
            guard case .loggedIn = matrixService.authState else { return notDone }
            // A banner left from an account signed out since opens nothing here.
            let owner = banner.userInfo["userId"] as? String ?? ""
            let isOwnAccount = NotificationOwnerPolicy.matches(owner, currentUser: matrixService.userId())
            let roomId = isOwnAccount ? banner.userInfo["roomId"] as? String : nil

            if marksRead {
                guard let roomId, await markRead(roomId, expectedOwner: owner) else { return notDone }
                return nil
            }
            if let text {
                guard !text.isEmpty else { return nil }
                guard let roomId, let notDone else { return notDone }
                return await sendReply(text, to: roomId, expectedOwner: owner, target: banner.quickReplyTarget, notDone: notDone)
            }
            if banner.categoryIdentifier == Self.verificationCategory {
                matrixService.shouldPresentVerificationSheet = true
            } else if banner.categoryIdentifier == Self.roomMessageCategory, let roomId {
                if action == UNNotificationDefaultActionIdentifier,
                   let uri = InAppMessage.destination(room: roomId, event: banner.notificationDestinationID) {
                    matrixService.pendingDeepLink = uri
                } else {
                    appActions?.pendingRoomId = roomId
                }
            }
            return nil
        }
    }

    /// Marks the conversation read from its banner, without opening the app,
    /// and takes its other banners away.
    private func markRead(_ roomId: String, expectedOwner: String) async -> Bool {
        guard let matrixService else { return false }
        let didRecord = await matrixService.withStores {
            if matrixService.authState == .unknown || matrixService.authState == .keychainUnavailable {
                await matrixService.restoreSession()
            }
            guard case .loggedIn = matrixService.authState,
                  let owner = matrixService.userId(), owner == expectedOwner else { return false }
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
            let sendReceipt = ConversationPreferences.publicReceipts(account: owner, room: roomId)
            guard await matrixService.markAsReadSuccessfully(roomId: roomId, sendPublicReceipt: sendReceipt) else { return false }
            return matrixService.canSendReadMarkers && matrixService.userId() == owner && !Task.isCancelled
        }
        guard didRecord else { return false }
        let center = UNUserNotificationCenter.current()
        MessageBursts.shared.remove(room: roomId)
        await showBadge(without: roomId)
        let delivered = await center.deliveredNotifications()
        center.removeDeliveredNotifications(withIdentifiers: delivered
            .filter { DeliveredNotifications.belongs($0.request.content, to: roomId) }
            .map(\.request.identifier))
        return true
    }

    /// Sends a reply typed into a banner, and returns only once it has
    /// reached the server: iOS keeps the app running until then and no longer.
    private func sendReply(_ text: String, to roomId: String, expectedOwner: String,
                           target: MatrixService.QuickReplyTarget, notDone: UNMutableNotificationContent) async -> UNMutableNotificationContent? {
        // An older banner still offers it after the app lock was turned on.
        guard let matrixService, !UserDefaults.standard.bool(forKey: AppLock.key) else { return notDone }
        // Started for this alone, nothing else would turn a queue that an
        // earlier failure stopped on again.
        matrixService.startSyncIfNeeded()
        switch await matrixService.sendTextNow(roomId: roomId, text: text, expectedOwner: expectedOwner, target: target) {
        case .sent: return nil
        case .queued:
            notDone.title = "Reply will send when online"
            notDone.body = "Your reply is in the send queue."
        case .failed(let reason):
            // Signed out meanwhile, the reason is not the next person's to read.
            if matrixService.userId() == expectedOwner { notDone.body = reason.prefix(120) + "\n" + notDone.body }
        }
        return notDone
    }
}
