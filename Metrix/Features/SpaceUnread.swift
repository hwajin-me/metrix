// SpaceUnread.swift
//
// What is unread in each space, for the badges on the space rail, in the
// Spaces sheet and on the button that opens it. Worked out from the rooms
// at most a few times a second by one index, which the views read, rather
// than in each view's body, which would follow every room of the account.

import RelayInterface
import SwiftUI

extension RoomSummary {
    /// Whether the room has messages the person has not read, muted rooms
    /// and spaces left out.
    var isUnreadForBadge: Bool {
        !isMuted && !isSpace && (notificationCount > 0 || highlightCount > 0 || isMarkedUnread)
    }

    /// Whether it calls for attention: a mention, or a direct conversation.
    var isUrgentUnread: Bool {
        !isMuted && !isSpace && (highlightCount > 0 || (isDirect && notificationCount > 0))
    }
}

struct SpaceUnread: Equatable {
    /// Conversations with unread messages.
    var roomCount = 0
    /// Whether one of them mentions the person, or is a direct conversation.
    var isUrgent = false

    var color: Color? {
        if isUrgent { return .red }
        return roomCount > 0 ? .accentColor : nil
    }

    mutating func add(urgent: Bool) {
        roomCount += 1
        if urgent { isUrgent = true }
    }

    /// The unread rooms, with the spaces each is in: few, however many rooms
    /// the account has.
    struct Snapshot: Equatable {
        var bySpace: [String: SpaceUnread] = [:]
        var rooms: [(id: String, spaces: Set<String>, isUrgent: Bool)] = []

        static func == (lhs: Snapshot, rhs: Snapshot) -> Bool {
            lhs.bySpace == rhs.bySpace && lhs.rooms.map(\.id) == rhs.rooms.map(\.id)
                && lhs.rooms.map(\.isUrgent) == rhs.rooms.map(\.isUrgent)
        }

        /// Unread conversations anywhere but in `selected`, for the button
        /// that opens the spaces: news elsewhere shows without opening each.
        /// - Parameter isShown: Whether a room is in what `selected` shows,
        ///   for a selection that is not one space.
        func elsewhere(selected: String?, isShown: (Set<String>) -> Bool = { _ in false }) -> SpaceUnread {
            // With "All Messages" chosen everything is on screen already.
            guard let selected else { return SpaceUnread() }
            var total = SpaceUnread()
            for room in rooms where !room.spaces.contains(selected) && !isShown(room.spaces) {
                total.add(urgent: room.isUrgent)
            }
            return total
        }
    }

    static func snapshot(_ rooms: [RoomSummary]) -> Snapshot {
        var snapshot = Snapshot()
        for room in rooms where room.isUnreadForBadge {
            let urgent = room.isUrgentUnread
            snapshot.rooms.append((room.id, room.parentSpaceIds, urgent))
            for space in room.parentSpaceIds {
                snapshot.bySpace[space, default: SpaceUnread()].add(urgent: urgent)
            }
        }
        return snapshot
    }
}

/// The unread snapshot of the signed-in account, kept up to date while any
/// view that shows it is on screen.
@MainActor
@Observable
final class SpaceUnreadIndex {
    static let shared = SpaceUnreadIndex()

    private let feed = RoomFeed<ObjectIdentifier, SpaceUnread.Snapshot>(isSame: { $0 == $1 })
    @ObservationIgnored private var followers = 0
    @ObservationIgnored private var token: Int?
    @ObservationIgnored private var service: ObjectIdentifier?

    var snapshot: SpaceUnread.Snapshot { feed.value ?? SpaceUnread.Snapshot() }

    /// Keeps the index for `service` while the calling view is on screen.
    func follow(_ service: any MatrixServiceProtocol) async {
        let id = ObjectIdentifier(service)
        followers += 1
        if self.service != id {
            self.service = id
            token = feed.follow(id) { SpaceUnread.snapshot(service.rooms) }
        }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        followers -= 1
        if followers == 0, let token {
            feed.stop(following: token)
            self.token = nil
            self.service = nil
        }
    }
}

/// A count in a capsule, as on an app icon: red when it calls for
/// attention, the accent color otherwise.
struct UnreadCountBadge: View {
    let unread: SpaceUnread

    var body: some View {
        if unread.roomCount > 0 {
            Text(unread.roomCount > 99 ? "99+" : "\(unread.roomCount)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .frame(minWidth: 20, minHeight: 20)
                .background(Capsule().fill(unread.color ?? .accentColor))
                .accessibilityLabel(Text("^[\(unread.roomCount) unread conversation](inflect: true)"))
        }
    }
}

/// A dot for unread messages, where a count would not fit.
struct UnreadDot: View {
    let unread: SpaceUnread?
    var size: CGFloat = 8

    var body: some View {
        if let color = unread?.color {
            Circle()
                .fill(color)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}
