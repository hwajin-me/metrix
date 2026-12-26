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
import UserNotifications

extension UNMutableNotificationContent {
    /// Keep the thread marker even when its root is missing. Such a notification
    /// must never become a room reply after redaction or a handoff.
    nonisolated func setReplyRoute(inThread: Bool, root: String?, unavailable: Bool = false) {
        userInfo["metrixThread"] = inThread ? true : nil
        userInfo["metrixThreadRoot"] = inThread ? root : nil
        userInfo["metrixNoReply"] = unavailable ? true : nil
    }
}

/// What a message notification may reveal.
///
/// A banner's text leaves Metrix: macOS shows it on screen, and keeps it in its
/// own notification database — unencrypted by Metrix, out of its reach, and
/// still there after signing out. For a message from an encrypted room that
/// is the decrypted text. This lets the user decide how much of it goes.
enum NotificationPreview: String, CaseIterable, Identifiable {
    case nameAndMessage
    case nameOnly
    case nothing

    static let key = "notifications.preview"

    func permitsMedia(enabled: Bool, locked: Bool, gatewayAllows: Bool) -> Bool {
        self == .nameAndMessage && enabled && !locked && gatewayAllows
    }

    /// Unchanged from before the setting existed, so nobody's notifications
    /// change without them asking.
    static let standard = NotificationPreview.nameAndMessage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nameAndMessage: "Name and Message"
        case .nameOnly: "Name Only"
        case .nothing: "No Name or Message"
        }
    }

    /// The banner's title for a call under this setting: a call names the
    /// conversation no more than a message would.
    func callTitle(roomName: String, isDirect: Bool, missed: Bool = false, contactName: String? = nil) -> String {
        guard self != .nothing else { return missed ? "Missed Call" : "Incoming Call" }
        let name = callName(roomName: roomName, contactName: isDirect ? contactName : nil)
        if missed { return isDirect ? "Missed call from \(name)" : "Missed call in \(name)" }
        return isDirect ? "\(name) is calling" : "Call in \(name)"
    }

    func callName(roomName: String, author: String? = nil, contactName: String? = nil) -> String {
        guard self != .nothing else { return "Metrix Call" }
        return NotificationNames(roomName: roomName, author: author, isDirect: true, contactName: contactName).sender
    }

    /// The setting as it is stored now.
    static var current: NotificationPreview {
        UserDefaults.standard.string(forKey: key).flatMap(NotificationPreview.init(rawValue:)) ?? .standard
    }

    /// Rebuild restricted alerts from plain routing fields. A mutable copy of
    /// a communication notification can still contain the sender and artwork.
    enum CallState: String {
        case incoming = "Incoming call", started = "A call started", missed = "Missed call"
    }

    /// Local alerts record the limit at creation so willPresent can safely
    /// replace a stale notification without repeatedly scheduling copies.
    nonisolated static let limitKey = "metrixPreviewLimit"
    /// Set on one of Metrix's own banners that became the system's. One that
    /// already showed is passive: it goes into the list alone.
    nonisolated static let handedOverKey = "metrixHandedOver"
    func tightens(_ original: Self) -> Bool {
        self != original && (self == .nothing || original == .nameAndMessage)
    }

    func limitedContent(_ source: UNNotificationContent, call: CallState? = nil) -> UNNotificationContent {
        guard self != .nameAndMessage, !(call != nil && self == .nameOnly) else { return source }
        let safe = UNMutableNotificationContent()
        safe.title = self == .nothing ? "Metrix" : source.title
        safe.body = call?.rawValue ?? "New message"
        safe.userInfo[Self.limitKey] = rawValue
        safe.sound = source.sound
        safe.badge = source.badge
        safe.categoryIdentifier = source.categoryIdentifier
        safe.threadIdentifier = source.threadIdentifier
        safe.filterCriteria = source.filterCriteria
        safe.interruptionLevel = source.interruptionLevel
        safe.relevanceScore = source.relevanceScore
        for key in ["roomId", "userId", "event_id", "room_id", "metrixSender",
                    MessageDelivery.provisionalKey, "metrixDuplicate", "metrixCall", "metrixThread", "metrixThreadRoot", "metrixReactionTarget", "metrixIncludesThread", "metrixNoReply", "metrixSent", FocusAudience.matchedKey,
                    Self.handedOverKey] {
            safe.userInfo[key] = source.userInfo[key]
        }
        return safe
    }

    /// The banner's title and body for a message under this setting.
    func banner(roomName: String, author: String?, message: String?, isDirect: Bool) -> (title: String, body: String) {
        banner(names: NotificationNames(roomName: roomName, author: author, isDirect: isDirect), message: message)
    }

    func banner(names: NotificationNames, message: String?) -> (title: String, body: String) {
        guard self != .nothing else { return ("Metrix", "New message") }
        let who = names.title
        guard self == .nameAndMessage, let message, message.contains(where: { !$0.isWhitespace }) else {
            return (who, "New message")
        }
        return (who, message)
    }
}

/// The picture a message's banner shows beside it. Kept in the app group,
/// where the notification service extension reads it.
nonisolated enum NotificationIcon: String, CaseIterable, Identifiable, Codable, Sendable {
    /// The sender's profile picture, the conversation's for a group.
    case profile
    /// The picture of the Space the conversation is in.
    case space
    /// Metrix's own icon: a plain banner.
    case appIcon
    /// A photo that was sent, the sender's picture otherwise.
    case photo

    static let mediaKey = "notifications.mediaPreviews"
    static let key = "notifications.icon"
    /// The rooms' Space pictures, written by the app for the extension.
    static let spacePicturesKey = "notifications.spacePictures"
    static let standard = NotificationIcon.profile

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .profile: "Profile Picture"
        case .space: "Space Icon"
        case .appIcon: "App Icon"
        case .photo: "Received Photo"
        }
    }

    /// The setting as kept in the given app group's defaults.
    static func stored(in defaults: UserDefaults?) -> NotificationIcon {
        defaults?.string(forKey: key).flatMap(NotificationIcon.init(rawValue:)) ?? .standard
    }

    /// Selects the same source for the in-app banner as the system alert.
    /// Space pictures are maintained in the shared defaults by the app.
    func bannerPicture(roomID: String, senderName: String, roomName: String,
                       senderURL: String?, roomURL: String?, photoURL: String?,
                       isDirect: Bool = false, spaceURL: String? = nil) -> (name: String, url: String?, id: String?, symbol: String) {
        let names = NotificationNames(roomName: roomName, author: senderName, isDirect: false)
        switch self {
        case .profile:
            return (names.sender, isDirect ? senderURL ?? roomURL : roomURL ?? senderURL, roomID, "person.fill")
        case .space:
            return (names.group ?? names.sender, spaceURL ?? roomURL, roomID, "person.2.fill")
        case .appIcon:
            return ("Metrix", nil, "Metrix", "app-icon")
        case .photo:
            return (names.sender, photoURL ?? (isDirect ? senderURL ?? roomURL : roomURL ?? senderURL), roomID, "person.fill")
        }
    }
}
