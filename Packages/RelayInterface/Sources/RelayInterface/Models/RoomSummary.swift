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

import Foundation

/// The user's membership state in a Matrix room.
public enum RoomMembership: Sendable, Equatable {
    /// The user has been invited to join but has not yet accepted.
    case invited
    /// The user has joined and is an active member.
    case joined
    /// The user has left the room.
    case left
    /// The user has been banned from the room.
    case banned
}

/// A summary of a Matrix room for display in the room list sidebar.
///
/// ``RoomSummary`` contains just enough information to render a room row in the
/// sidebar -- the room name, avatar, last message preview, unread counts, and
/// whether it is a direct message conversation. The full room state is available
/// via ``RoomDetails``.
///
/// This is an observable reference type so that individual room properties (such as
/// unread counts) can be updated reactively without replacing the entire room list.
@Observable
public final class RoomSummary: Identifiable {
    /// The Matrix room identifier (e.g. `"!abc123:matrix.org"`).
    public let id: String

    /// The display name of the room.
    public var name: String

    /// The room's topic description, if set.
    public var topic: String?

    /// The `mxc://` URL of the room's avatar image, if set.
    public var avatarURL: String?

    /// Some bridges omit the hero photo. Only use the verified room member
    /// matching the sole hero, never the last person who sent a message.
    public var memberPicture: (userID: String, url: String)?
    public var conversationPicture: String? {
        if let avatarURL, !avatarURL.isEmpty { return avatarURL }
        guard let memberPicture, memberPicture.userID == directUserId else { return nil }
        return memberPicture.url
    }

    /// The room's most recent author, if available
    public var lastAuthor: String?

    /// The user ID behind ``lastAuthor``.
    public var lastSenderId: String?
    
    /// A rich text preview of the most recent message in the room.
    ///
    /// The attributed string preserves inline Markdown formatting (bold, italic, code,
    /// strikethrough, links) so the sidebar can render a styled single-line preview.
    public var lastMessage: AttributedString?

    /// Updated immediately for the visible preview.
    public var lastMessageTimestamp: Date?

    /// The latest message preview, excluding membership and other room activity.
    public var latestChatMessage: ChatMessagePreview?

    public struct ChatMessagePreview: Equatable {
        public let timestamp: UInt64
        public let sender: String
        public let author: String?
        public let body: String

        public init(timestamp: UInt64, sender: String, author: String?, body: String) {
            self.timestamp = timestamp
            self.sender = sender
            self.author = author
            self.body = body
        }
    }

    /// Live lists publish ordering keys together. A late preview can fill in
    /// its row without moving the rows the user is already reading.
    public struct ListOrder: Equatable {
        public let timestamp: Date?
        public let muted: Bool
    }

    private var publishedOrder: ListOrder?
    public var listOrder: ListOrder {
        publishedOrder ?? ListOrder(timestamp: lastMessageTimestamp, muted: isMuted)
    }

    public func publishListOrder() {
        let next = ListOrder(timestamp: lastMessageTimestamp, muted: isMuted)
        if publishedOrder != next { publishedOrder = next }
    }

    /// The number of unread notifications in this room.
    ///
    /// Sourced from the SDK's `numUnreadMessages` count, which tracks
    /// "interesting" messages (excluding state events) independently of
    /// push rules. The server-side notification count is not reliably
    /// populated under sliding sync.
    public var notificationCount: UInt

    /// The number of unread highlights (mentions/keywords) in this room.
    ///
    /// Sourced from the SDK's `numUnreadMentions` count.
    public var highlightCount: UInt

    /// Whether this room is a direct message (one-to-one) conversation.
    public var isDirect: Bool

    /// A direct chat with exactly one other person in it.
    public var isOneToOne: Bool { isDirect && directUserId != nil }

    /// The Matrix ID of the one other person in the room, as the server
    /// names them; nil for a room with more people or none. Unlike the
    /// room's name, nobody in the room can set this to someone else's.
    public var directUserId: String?

    /// The canonical alias for the room (e.g. `"#swift:matrix.org"`), if one exists.
    public var canonicalAlias: String?

    /// The event IDs of messages currently pinned in this room.
    public var pinnedEventIds: [String]

    /// Whether this room has any pinned messages.
    public var hasPinnedMessages: Bool { !pinnedEventIds.isEmpty }

    /// The user-defined notification mode for this room, or `nil` if using the default.
    ///
    /// This value comes from the server-side push rules. When `nil`, the effective
    /// notification mode is determined by the global default for this room type
    /// (direct message vs group).
    public var notificationMode: RoomNotificationMode?

    /// Whether this room's effective notification mode is mute.
    ///
    /// A convenience accessor that checks whether the user has explicitly muted this room.
    /// When `true`, the room should not display unread indicators in the sidebar.
    public var isMuted: Bool { notificationMode == .mute }

    /// Whether the user has marked this room as a favourite (pinned).
    ///
    /// Maps to the Matrix `m.favourite` room tag. Favourite rooms are displayed
    /// in a dedicated "Pinned" section at the top of the room list sidebar.
    public var isFavourite: Bool

    /// Whether the room has the `m.lowpriority` tag. Low-priority rooms sort
    /// after every other room in the list.
    public var isLowPriority: Bool = false

    /// Whether someone marked the room unread (MSC2867,
    /// `m.marked_unread`). Shown as unread whatever its counts say, until the
    /// room is opened or marked read.
    public var isMarkedUnread: Bool = false

    /// Whether unread counts were optimistically cleared by ``markAsRead``.
    ///
    /// When `true`, the room list manager should not overwrite the cleared counts
    /// with stale SDK values. The flag is reset when the SDK itself reports zero
    /// notifications, confirming the server has processed the read receipt.
    public var isOptimisticallyCleared: Bool = false

    /// The ``notificationCount`` at the moment the room was optimistically marked
    /// as read. If the SDK later reports a count *higher* than this value, new
    /// messages arrived after the read receipt was sent and the count should be
    /// accepted rather than suppressed.
    public var optimisticClearedBaseline: UInt = 0

    /// The timestamp at which the room was optimistically marked as read.
    ///
    /// Used together with ``isOptimisticallyCleared`` to prevent premature
    /// acceptance of stale SDK unread counts. The guard is only cleared after
    /// a cooldown period has elapsed, giving the server time to fully process
    /// the read receipt.
    public var optimisticClearedAt: Date?

    /// The last SDK-reported unread notification count, unaffected by
    /// optimistic clearing.
    ///
    /// Always tracks the raw value from the SDK's room info updates. Used
    /// by ``MatrixService/makeTimelineViewModel(roomId:)`` to compute the
    /// "New" divider position even when ``notificationCount`` has been
    /// optimistically set to zero.
    public var lastKnownUnreadCount: UInt = 0

    /// The user's current membership state in this room.
    public var membership: RoomMembership

    /// Whether this room has a pending invite that has not been accepted or declined.
    public var isInvited: Bool { membership == .invited }

    /// The display name of the user who sent the invite, if this is an invited room.
    public var inviterName: String?

    /// The `mxc://` avatar URL of the user who sent the invite, if available.
    public var inviterAvatarURL: String?

    /// The Matrix ID of the user who sent the invite, to block them.
    public var inviterUserId: String?

    /// Whether this room is a Matrix space (`m.space` room type).
    ///
    /// Space rooms are containers for organizing other rooms and sub-spaces.
    /// They should not display a message timeline; instead, a space detail view
    /// shows children rooms and space metadata.
    public var isSpace: Bool

    /// The room ID of this room's successor, if the room has been upgraded.
    ///
    /// Populated from the SDK's `RoomInfo.successorRoom` when a
    /// `m.room.tombstone` state event marks this room as replaced. When
    /// non-nil, the user should be seamlessly redirected to the successor
    /// room.
    public var successorRoomId: String?

    /// The IDs of spaces that this room belongs to.
    ///
    /// Populated from the space graph maintained by the SDK's ``SpaceService``.
    /// Used by the sidebar to filter rooms when a space is selected in the
    /// space filter bar.
    public var parentSpaceIds: Set<String>

    /// Whether this room currently has an ongoing MatrixRTC call.
    ///
    /// Mirrors the SDK's `RoomInfo.hasRoomCall`, which is true whenever any
    /// non-expired `m.call.member` state event exists in the room.
    public var ownUserInRoomCall: Bool = false
    public var hasRoomCall: Bool

    /// Creates a new ``RoomSummary`` instance.
    ///
    /// - Parameters:
    ///   - id: The Matrix room identifier.
    ///   - name: The room display name.
    ///   - topic: The room topic description.
    ///   - avatarURL: The `mxc://` URL for the room avatar.
    ///   - lastMessage: A rich text preview of the most recent message.
    ///   - lastMessageTimestamp: The timestamp of the most recent message.
    ///   - notificationCount: The server-side unread notification count.
    ///   - highlightCount: The server-side highlight (mention/keyword) count.
    ///   - isDirect: Whether this is a direct message conversation.
    ///   - canonicalAlias: The canonical alias for the room.
    ///   - pinnedEventIds: The event IDs of pinned messages in this room.
    ///   - notificationMode: The user-defined notification mode, or `nil` for default.
    ///   - isFavourite: Whether the room is marked as a favourite (pinned). Defaults to `false`.
    ///   - membership: The user's membership state. Defaults to `.joined`.
    ///   - inviterName: The display name of the inviter, if this is an invited room.
    ///   - inviterAvatarURL: The avatar URL of the inviter, if available.
    ///   - isSpace: Whether this room is a Matrix space. Defaults to `false`.
    ///   - parentSpaceIds: The IDs of spaces this room belongs to. Defaults to empty.
    public init(
        id: String,
        name: String,
        topic: String? = nil,
        avatarURL: String? = nil,
        lastAuthor: String? = nil,
        lastMessage: AttributedString? = nil,
        lastMessageTimestamp: Date? = nil,
        notificationCount: UInt = 0,
        highlightCount: UInt = 0,
        isDirect: Bool = false,
        canonicalAlias: String? = nil,
        pinnedEventIds: [String] = [],
        notificationMode: RoomNotificationMode? = nil,
        isFavourite: Bool = false,
        membership: RoomMembership = .joined,
        inviterName: String? = nil,
        inviterAvatarURL: String? = nil,
        isSpace: Bool = false,
        parentSpaceIds: Set<String> = [],
        hasRoomCall: Bool = false
    ) {
        self.id = id
        self.name = name
        self.topic = topic
        self.avatarURL = avatarURL
        self.lastAuthor = lastAuthor
        self.lastMessage = lastMessage
        self.lastMessageTimestamp = lastMessageTimestamp
        self.notificationCount = notificationCount
        self.highlightCount = highlightCount
        self.isDirect = isDirect
        self.canonicalAlias = canonicalAlias
        self.pinnedEventIds = pinnedEventIds
        self.notificationMode = notificationMode
        self.isFavourite = isFavourite
        self.membership = membership
        self.inviterName = inviterName
        self.inviterAvatarURL = inviterAvatarURL
        self.isSpace = isSpace
        self.parentSpaceIds = parentSpaceIds
        self.hasRoomCall = hasRoomCall
    }
}
