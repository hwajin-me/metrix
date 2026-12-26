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

import Foundation
import RelayInterface
import UserNotifications

/// Removes delivered notifications once their room has been read.
enum DeliveredNotifications {
    /// APNs may omit the grouping ID or use an opaque one. The extension
    /// sets roomId, while unexpanded gateway alerts retain room_id.
    nonisolated static func belongs(_ content: UNNotificationContent, to roomId: String) -> Bool {
        guard !roomId.isEmpty else { return false }
        let room = content.userInfo["roomId"] as? String
            ?? content.userInfo["room_id"] as? String
            ?? content.threadIdentifier
        return room == roomId
    }

    /// A banner in Notification Center.
    nonisolated struct Delivered {
        let id: String
        let date: Date
        let content: UNNotificationContent
    }

    /// The notification extension may only make a duplicate passive. When
    /// the app resumes, remove these copies even if the room is still unread.
    /// Never infer duplicates from text, sender, a timestamp or a room alone.
    nonisolated static func redundant(_ delivered: [Delivered], owner: String) -> [String] {
        guard !owner.isEmpty else { return [] }
        var winners: [String: (id: String, provisional: Bool)] = [:]
        var remove = Set<String>()
        for item in delivered.sorted(by: { $0.date > $1.date }) {
            let info = item.content.userInfo
            guard info["metrixCall"] == nil, info["burstSummary"] == nil,
                  !plain(item.id).hasPrefix("reply-failed-"),
                  let room = roomId(of: item.content), !room.isEmpty,
                  let event = info["event_id"] as? String, !event.isEmpty else { continue }
            let token = MessageDelivery.token(owner: owner, room: room, event: event)
            let marked = info[MessageDelivery.provisionalKey] as? String == token
            if let user = info["userId"] as? String {
                guard user == owner else { continue }
            } else if !marked { continue }
            if info["metrixDuplicate"] as? Bool == true {
                remove.insert(item.id)
                continue
            }
            let provisional = marked || placeholder(item.id) != nil
            if let winner = winners[token] {
                guard winner.id != item.id else { continue }
                if !winner.provisional || provisional {
                    remove.insert(item.id)
                    continue
                }
                remove.insert(winner.id)
            }
            winners[token] = (item.id, provisional)
        }
        return remove.sorted()
    }

    /// The banners of messages read since, here or on another device, going by
    /// a sync that began at `before`: what came later may not be in it.
    nonisolated static func read(_ delivered: [Delivered], before: Date, owner: String,
                                 isRead: (_ room: String, _ sent: Date?) -> Bool) -> [String] {
        delivered.filter { banner in
            guard banner.date < before, isMessage(banner), let room = roomId(of: banner.content) else { return false }
            let user = banner.content.userInfo["userId"] as? String
            // By the sender's server, whose clock may be ahead.
            let sent = (banner.content.userInfo["metrixSent"] as? Double).map { min(Date(timeIntervalSince1970: $0), banner.date) }
            return (user == nil || user == owner) && isRead(room, sent)
        }.map(\.id)
    }

    /// Calls, missed calls and replies that were not sent are not read with
    /// their room. Nor is a thread's message: the room's count leaves it out.
    nonisolated private static func isMessage(_ banner: Delivered) -> Bool {
        let info = banner.content.userInfo
        guard info["metrixCall"] == nil, info["metrixThread"] as? Bool != true,
              info["metrixReactionTarget"] == nil, info["metrixIncludesThread"] as? Bool != true else { return false }
        // Not decrypted yet: not in the room's count either.
        return !plain(banner.id).hasPrefix("reply-failed-") && placeholder(banner.id) == nil
    }

    nonisolated private static func plain(_ id: String) -> String {
        id.hasPrefix("private-") ? String(id.dropFirst("private-".count)) : id
    }

    /// The names a notification may stand under: its own, and that of the copy
    /// with less of the message in it.
    nonisolated static func names(of id: String) -> [String] { [id, "private-" + id] }

    /// The identifier, if it is that of a message not decrypted yet.
    nonisolated static func placeholder(_ id: String) -> String? {
        plain(id).hasPrefix("utd-") ? plain(id) : nil
    }

    nonisolated private static func roomId(of content: UNNotificationContent) -> String? {
        content.userInfo["roomId"] as? String ?? content.userInfo["room_id"] as? String
    }

    /// Whether the room has nothing unread, up to a message `sent` then where
    /// that is known: a long room list comes in several answers. An invite
    /// counts nothing, and is not read. Nor is a count trusted that Metrix set
    /// to zero itself: a newer message can hide behind it.
    static func isRead(_ room: RelayInterface.RoomSummary, sent: Date? = nil) -> Bool {
        guard !room.isInvited, room.notificationCount == 0, room.highlightCount == 0,
              !room.isMarkedUnread, !room.isOptimisticallyCleared else { return false }
        guard let sent else { return true }
        return room.lastMessageTimestamp.map { $0 > sent - 1 } ?? false
    }

    /// Says that a reply, or a mark as read, from a banner went nowhere: no
    /// account to act for, another one, or no answer. The text is not
    /// repeated, as the person may be signed out.
    nonisolated static func notDone(reply: String?, marksRead: Bool,
                                    banner: UNNotificationContent) -> UNMutableNotificationContent? {
        let isReply = reply?.isEmpty == false
        guard isReply || marksRead else { return nil }
        let content = UNMutableNotificationContent()
        content.title = isReply ? "Reply Not Sent" : "Not Marked as Read"
        content.body = isReply ? "Open the conversation to send it again." : "Open the conversation to read it."
        if isReply { content.sound = .default } else { content.interruptionLevel = .passive }
        content.threadIdentifier = roomId(of: banner) ?? ""
        content.userInfo["roomId"] = banner.userInfo["roomId"]
        content.userInfo["userId"] = banner.userInfo["userId"]
        for key in ["metrixThread", "metrixThreadRoot", "metrixNoReply"] {
            content.userInfo[key] = banner.userInfo[key]
        }
        content.categoryIdentifier = "ROOM_MESSAGE"
        return content
    }

    static func remove(forRoom roomId: String) {
        MessageBursts.shared.remove(room: roomId)
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let identifiers = delivered
                .filter { belongs($0.request.content, to: roomId) }
                .map(\.request.identifier)
            guard !identifiers.isEmpty else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }
}
