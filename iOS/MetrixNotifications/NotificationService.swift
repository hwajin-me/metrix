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
/// generic banner goes out as it came: a message is never lost to an error.
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    /// The banner being prepared, and where to hand it once it is ready.
    private struct Pending: @unchecked Sendable {
        let content: UNMutableNotificationContent
        let deliver: (UNNotificationContent) -> Void
        let eventId: String
        let roomId: String
        /// The homeserver's count of unread conversations.
        let serverUnread: Int?
        /// Whether this message is in the app's badge yet: a badge the
        /// gateway put in the push is the server's, and is replaced.
        var counted = false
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
        guard let roomId = userInfo["room_id"] as? String,
              let eventId = userInfo["event_id"] as? String else {
            contentHandler(content)
            return
        }

        // What the app needs to open the room, or send a reply, from the banner.
        content.threadIdentifier = roomId
        content.categoryIdentifier = "ROOM_MESSAGE"
        content.userInfo["roomId"] = roomId

        pending.withLock {
            $0 = Pending(
                content: content,
                deliver: contentHandler,
                eventId: eventId,
                roomId: roomId,
                serverUnread: userInfo["unread_count"] as? Int
            )
        }

        let task = Task {
            // The words go into the banner as soon as they are known: if time
            // runs out while its pictures load, it still says them.
            let fetched = await NotificationMessage.fetch(roomId: roomId, eventId: eventId) { [weak self] message in
                guard NotificationMessage.preview != .nothing || message.call != nil else { return }
                self?.pending.withLock { pending in
                    if let content = pending?.content { message.apply(to: content) }
                }
            }
            switch fetched {
            case .filteredOut:
                // Nothing to tell. Without Apple's filtering entitlement the system
                // may still show something, so it arrives quietly: passive, silent,
                // without the message, and with the badge as it was.
                // Nor a way into the room, or to reply to it.
                let quiet = UNMutableNotificationContent()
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
                if CallPush.ringsClosedApp, let call = message.call, call.rings, !call.hasExpired,
                   message.senderId != message.ownUserId, message.isDirect, message.isNoisy {
                    let payload = CallPush(eventId: eventId, roomId: roomId, expiresAt: min(call.expiresAt, .now + CallPush.longestRing),
                                           isVideo: call.isVideo,
                                           callerName: Self.callName(message))
                    // Add com.apple.developer.usernotifications.filtering after Apple grants it.
                    // Any error leaves the existing ringing banner intact.
                    CXProvider.reportNewIncomingVoIPPushPayload(payload.dictionary) { [weak self] error in
                        guard error == nil else { self?.countInBadge(); self?.finish(); return }
                        let quiet = UNMutableNotificationContent()
                        quiet.interruptionLevel = .passive
                        quiet.relevanceScore = 0
                        self?.finish(with: quiet)
                    }
                    return
                }
                countInBadge()
                guard reveals || message.call != nil else { break }
                // A copy to style: the original may be handed over meanwhile,
                // as time runs out.
                let content = pending.withLock { pending -> UNMutableNotificationContent? in
                    guard let content = pending?.content else { return nil }
                    message.apply(to: content)
                    return content.mutableCopy() as? UNMutableNotificationContent
                }
                if reveals, let content {
                    let styled = await message.communicating(content, roomId: roomId) ?? content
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
        NotificationMessage.preview.callName(roomName: message.author ?? message.roomName)
    }

    override func serviceExtensionTimeWillExpire() {
        work.withLock { $0?.cancel() }
        finish()
    }

    /// Counts the banner's conversation in the icon badge, once.
    private func countInBadge() {
        pending.withLock { pending in
            guard pending?.counted == false, let current = pending else { return }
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
        ready.deliver(replacement ?? ready.content)
    }
}
