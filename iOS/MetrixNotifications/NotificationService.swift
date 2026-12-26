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

import Synchronization
import CallKit
import UserNotifications

/// Turns the generic banner Apple delivers into the message it stands for.
///
/// The push carries only a room and an event ID. This opens the app's
/// stores, fetches the event and decrypts it, then shows who wrote what, as
/// far as the user's preview setting allows. An event the user's push rules
/// keep quiet, once decrypted, shows nothing. When anything stands in the
/// way — the device locked, the network gone, time running out — the
/// extension returns a generic banner without room actions.
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    /// The banner being prepared, and where to hand it once it is ready.
    private struct Pending: @unchecked Sendable {
        let content: UNMutableNotificationContent
        let deliver: (UNNotificationContent) -> Void
        let eventId: String
        let roomId: String
        /// The homeserver's count of unread conversations.
        let serverUnread: Int?
        let presentation: PushPresentation
        var routingOwner: String?
        var call: NotificationMessage.Call?
        var linkedContact: NotificationMessage.LinkedContact?
        // Only for a changed filter while styling. Never copied into userInfo.
        var focusText: String?
        /// Whether this message is in the app's badge yet: a badge the
        /// gateway put in the push is the server's, and is replaced.
        var counted = false
        var skipArtwork = false
        var burstEligible = false
        var receipt: MessageDelivery.Decision?
    }

    private let pending = Mutex<Pending?>(nil)
    private let work = Mutex<Task<Void, Never>?>(nil)

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        let userInfo = request.content.userInfo
        let presentation = PushPresentation(userInfo)
        presentation.prepare(content)
        guard let roomId = userInfo["room_id"] as? String, !roomId.isEmpty,
              let eventId = userInfo["event_id"] as? String, !eventId.isEmpty else {
            let store = UserDefaults(suiteName: AppGroup.identifier)
            if store?.string(forKey: FocusAudience.activeKey) != nil || MessageAlert.Filter.current(in: store) != .standard {
                content.filterCriteria = FocusAudience.suppressed
                presentation.restrict(content, quiet: true)
            }
            contentHandler(content)
            return
        }

        pending.withLock {
            $0 = Pending(
                content: content,
                deliver: contentHandler,
                eventId: eventId,
                roomId: roomId,
                serverUnread: userInfo["unread_count"] as? Int, presentation: presentation
            )
        }

        let task = Task {
            // The words go into the banner as soon as they are known: if time
            // runs out while its pictures load, it still says them.
            let fetched = await NotificationMessage.fetch(roomId: roomId, eventId: eventId, presentation: presentation) { [weak self] message in
                let owner = message.call == nil ? message.ownUserId : nil
                if owner != nil, let store = UserDefaults(suiteName: AppGroup.identifier),
                   store.data(forKey: NotificationRouting.Session.key) != nil,
                   !MessageAlert.Filter.restrictsPriority(in: store) {
                    NSUbiquitousKeyValueStore.default.synchronize()
                }
                return self?.pending.withLock { pending in
                    // An expiry that already took the pending request must
                    // not leave a final claim for content it never delivered.
                    guard pending != nil else { return false }
                    let receipt = owner.map {
                        MessageDelivery.reserve(owner: $0, room: roomId, event: eventId,
                                                directory: AppGroup.containerURL, provisional: false)
                    }
                    pending?.routingOwner = owner
                    pending?.receipt = receipt
                    pending?.call = message.call
                    pending?.linkedContact = message.linkedContact
                    pending?.focusText = message.focusText
                    guard let content = pending?.content else { return false }
                    if receipt == .duplicate {
                        pending?.skipArtwork = true
                        return false
                    }
                    PushPresentation.bind(content, room: roomId, owner: message.ownUserId)
                    message.apply(to: content)
                    if owner != nil { content.userInfo["metrixSender"] = message.senderId }
                    content.setReplyRoute(inThread: message.isInThread, root: message.threadRoot,
                                          unavailable: message.replyUnavailable)
                    content.userInfo["metrixReactionTarget"] = message.reactionTarget
                    content.userInfo["metrixSent"] = message.sentAt?.timeIntervalSince1970
                    pending?.burstEligible = owner != nil && !message.isMention && message.isNoisy
                        && !presentation.silent && content.interruptionLevel != .passive
                    let skip = message.call == nil && (content.interruptionLevel == .passive || presentation.silent)
                    pending?.skipArtwork = skip
                    return !skip
                } ?? false
            }
            switch fetched {
            case .filteredOut:
                // Nothing to tell. Without Apple's filtering entitlement the system
                // may still show something, so it arrives quietly: passive, silent,
                // without the message, and with the badge as it was.
                // Nor a way into the room, or to reply to it.
                let quiet = UNMutableNotificationContent()
                quiet.filterCriteria = FocusAudience.suppressed
                // Not the server's total, which counts muted rooms too.
                if let badge = UnreadBadge.current { quiet.badge = NSNumber(value: badge) }
                quiet.interruptionLevel = .passive
                quiet.relevanceScore = 0
                finish(with: quiet)
                return
            case .unavailable:
                break
            case .message(let message):
                // With previews off, the banner shows nothing of the message. A
                // call still rings, without saying whose it is.
                let reveals = NotificationMessage.preview != .nothing
                if !presentation.silent, CallPush.ringsClosedApp, message.isEncryptedRoom, let call = message.call, call.rings, !call.hasExpired,
                   message.senderId != message.ownUserId, message.isDirect, message.isNoisy {
                    let payload = CallPush(eventId: eventId, roomId: roomId, expiresAt: min(call.expiresAt, .now + CallPush.longestRing),
                                           isVideo: call.isVideo,
                                           callerName: Self.callName(message))
                    // Any error leaves the existing ringing banner intact.
                    CXProvider.reportNewIncomingVoIPPushPayload(payload.dictionary) { [weak self] error in
                        guard error == nil else { self?.countInBadge(); self?.finish(); return }
                        self?.finish(with: UNNotificationContent())
                    }
                    return
                }
                let receipt = pending.withLock { $0?.receipt }
                if receipt == .upgrade {
                    _ = await MessageDelivery.removeProvisional(owner: message.ownUserId, room: roomId, event: eventId)
                }
                if receipt == .duplicate {
                    finish()
                    return
                }
                countInBadge()
                guard reveals || message.call != nil, !pending.withLock({ $0?.skipArtwork ?? true }) else { break }
                // A copy to style: the original may be handed over meanwhile,
                // as time runs out.
                let content = pending.withLock { pending -> UNMutableNotificationContent? in
                    guard let content = pending?.content else { return nil }
                    message.apply(to: content)
                    return content.mutableCopy() as? UNMutableNotificationContent
                }
                if reveals, let content {
                    let styled = presentation.showIcon ? await message.communicating(content, roomId: roomId) ?? content : content
                    // Nothing more to write once the banner has gone out.
                    guard pending.withLock({ $0 != nil }) else { return }
                    finish(with: message.attachingPhoto(to: styled))
                    return
                }
            }
            finish()
        }
        work.withLock { $0 = task }
    }

    private static func callName(_ message: NotificationMessage) -> String {
        let contact = message.linkedContact
        return NotificationMessage.preview.callName(roomName: message.roomName, author: message.author,
                                                    contactName: contact?.isCurrent == true ? contact?.name : nil)
    }

    override func serviceExtensionTimeWillExpire() {
        work.withLock { $0?.cancel() }
        finish()
    }

    /// Counts the banner's conversation in the icon badge, once.
    private func countInBadge() {
        pending.withLock { pending in
            guard pending?.counted == false, let current = pending, !current.presentation.hideBadge else { return }
            pending?.counted = true
            current.content.badge = NSNumber(
                value: UnreadBadge.adding(current.roomId, eventId: current.eventId, serverUnread: current.serverUnread)
            )
        }
    }

    /// Hands the banner over, once: either when the message is ready or when
    /// the system's time runs out, whichever comes first.
    private func finish(with replacement: UNNotificationContent? = nil) {
        let ready = pending.withLock { pending in
            defer { pending = nil }
            return pending
        }
        guard let ready else { return }
        let candidate = replacement ?? ready.content
        // Recheck after media work and on the expiry path. Never turn a
        // deliberately empty call/duplicate notification into a visible one.
        let verified = ready.content.userInfo["userId"] != nil
        let callState: NotificationPreview.CallState? = ready.call.map { call in
            if call.hasExpired { return .missed }
            return call.rings ? .incoming : .started
        }
        let preview: NotificationPreview = ready.linkedContact?.isCurrent == false ? .nothing : NotificationMessage.preview
        let result = verified && (!candidate.title.isEmpty || !candidate.body.isEmpty)
            ? preview.limitedContent(candidate, call: callState)
            : candidate
        var receipt = ready.receipt
        if receipt == nil, ready.call == nil, replacement == nil,
           let owner = NotificationMessage.signedInUser, !owner.isEmpty {
            // A second failed expansion is not a second alert. The real
            // message can still replace this generic notification later.
            receipt = MessageDelivery.reserve(owner: owner, room: ready.roomId, event: ready.eventId,
                                              directory: AppGroup.containerURL, provisional: true)
            ready.content.userInfo[MessageDelivery.provisionalKey] = MessageDelivery.token(
                owner: owner, room: ready.roomId, event: ready.eventId)
        }
        let hasPlaceholder = receipt == .upgrade
        let duplicate = receipt == .duplicate
        // Late, for a message read meanwhile: known by the app's own count,
        // which leaves out calls and threads.
        let isRead = ready.routingOwner != nil && ready.content.userInfo["metrixThread"] == nil
            && ready.content.userInfo["metrixReactionTarget"] == nil
            && UnreadBadge.isRead(ready.roomId, eventId: ready.eventId)
        if duplicate || isRead {
            // Production lacks the filtering entitlement, so keep the prepared
            // generic fallback quiet rather than delivering blank content.
            let quietCopy = (ready.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
            quietCopy.filterCriteria = FocusAudience.suppressed
            quietCopy.userInfo["metrixDuplicate"] = true
            if let owner = ready.routingOwner {
                quietCopy.userInfo[MessageDelivery.provisionalKey] = MessageDelivery.token(
                    owner: owner, room: ready.roomId, event: ready.eventId)
            }
            ready.presentation.restrict(quietCopy, quiet: true)
            if !ready.presentation.hideBadge, let badge = UnreadBadge.current {
                quietCopy.badge = NSNumber(value: badge)
            }
            ready.deliver(quietCopy)
            return
        }
        let store = UserDefaults(suiteName: AppGroup.identifier)
        // A generic alert has no trusted sender. A verified call has a bound
        // owner but deliberately no routingOwner and stays outside the filter.
        let unidentified = ready.content.userInfo["userId"] == nil && replacement == nil
        // Focus may change while decrypting or loading the avatar.
        let restricted: Bool
        let revision = store?.string(forKey: FocusAudience.revisionKey)
        let matched = ready.content.userInfo[FocusAudience.matchedKey] as? String
        if let owner = ready.routingOwner {
            let kind = MessageAlert.allCases.first { $0.criteria == ready.content.filterCriteria }
            let same = matched != nil && matched == revision
            restricted = kind?.allowsDelivery(in: store, owner: owner,
                sender: ready.content.userInfo["metrixSender"] as? String, room: ready.roomId,
                body: same ? nil : ready.focusText, checkedRevision: matched) != true
        } else {
            restricted = unidentified && (store?.string(forKey: FocusAudience.activeKey) != nil
                || MessageAlert.Filter.current(in: store) != .standard)
        }
        var quiet = restricted || duplicate || (ready.routingOwner.map(Self.routeQuietly) ?? false)
        // A duplicate or routed-away push must not silence the next eligible alert.
        if !quiet, ready.burstEligible, let owner = ready.routingOwner {
            quiet = RemoteMessageBurst.followUp(owner: owner, thread: result.threadIdentifier, store: store)
        }
        let removeMedia = !result.attachments.isEmpty && !NotificationMessage.allowsMedia(ready.presentation)
        if hasPlaceholder || removeMedia || quiet || ready.presentation.silent || ready.presentation.hideBadge || (ready.routingOwner != nil && matched != revision),
           let copy = result.mutableCopy() as? UNMutableNotificationContent {
            if ready.routingOwner != nil { copy.userInfo[FocusAudience.matchedKey] = restricted ? nil : revision }
            if removeMedia { copy.attachments = [] }
            // The words now, but the person was told of it already.
            if hasPlaceholder { copy.sound = nil }
            if restricted { copy.filterCriteria = FocusAudience.suppressed }
            if duplicate { copy.userInfo["metrixDuplicate"] = true }
            ready.presentation.restrict(copy, quiet: quiet)
            ready.deliver(copy)
        } else {
            ready.deliver(result)
        }
    }

    private static func routeQuietly(_ owner: String) -> Bool {
        let store = UserDefaults(suiteName: AppGroup.identifier)
        guard !MessageAlert.Filter.restrictsPriority(in: store),
              let session = NotificationRouting.Session.load(from: store, account: owner) else { return false }
        let now = Date.now.timeIntervalSince1970
        return session.receivingAlert(at: now).quiet(store: store, now: now)
    }
}
