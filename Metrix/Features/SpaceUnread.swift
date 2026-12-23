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
        !isInvited && successorRoomId == nil && !isMuted && !isSpace && (notificationCount > 0 || highlightCount > 0 || isMarkedUnread)
    }

    var unreadMessageTotal: Int {
        isUnreadForBadge ? max(1, Int(clamping: notificationCount), Int(clamping: highlightCount)) : 0
    }

    var unreadMentionTotal: Int { isUnreadForBadge ? Int(clamping: highlightCount) : 0 }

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
    /// Unread messages in them; a conversation marked unread by hand is one.
    var messages = 0
    /// Messages that mention the person.
    var mentions = 0

    var color: Color? {
        if isUrgent { return .red }
        return roomCount > 0 ? .accentColor : nil
    }

    mutating func add(urgent: Bool, messages: Int = 1, mentions: Int = 0) {
        roomCount += 1
        self.messages += messages
        self.mentions += mentions
        if urgent { isUrgent = true }
    }

    /// The unread rooms, with the spaces each is in: few, however many rooms
    /// the account has.
    struct Snapshot: Equatable {
        var bySpace: [String: SpaceUnread] = [:]
        var rooms: [(id: String, spaces: Set<String>, isUrgent: Bool, messages: Int, mentions: Int)] = []

        static func == (lhs: Snapshot, rhs: Snapshot) -> Bool {
            lhs.bySpace == rhs.bySpace && lhs.rooms.elementsEqual(rhs.rooms) { left, right in
                left.id == right.id && left.spaces == right.spaces && left.isUrgent == right.isUrgent
                    && left.messages == right.messages && left.mentions == right.mentions
            }
        }

        /// Unread conversations in any of `spaces`, each counted once however
        /// many of them it is in.
        func together(_ spaces: Set<String>) -> SpaceUnread {
            var total = SpaceUnread()
            for room in rooms where !room.spaces.isDisjoint(with: spaces) {
                total.add(urgent: room.isUrgent, messages: room.messages, mentions: room.mentions)
            }
            return total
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
                total.add(urgent: room.isUrgent, messages: room.messages, mentions: room.mentions)
            }
            return total
        }
    }

    static func snapshot(_ rooms: [RoomSummary]) -> Snapshot {
        var snapshot = Snapshot()
        for room in rooms where room.isUnreadForBadge {
            let urgent = room.isUrgentUnread
            let mentions = room.unreadMentionTotal
            let messages = room.unreadMessageTotal
            snapshot.rooms.append((room.id, room.parentSpaceIds, urgent, messages, mentions))
            for space in room.parentSpaceIds {
                snapshot.bySpace[space, default: SpaceUnread()].add(urgent: urgent, messages: messages, mentions: mentions)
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
            token = feed.follow(id) {
                AlertStore.shared.update(rooms: service.rooms)
                return SpaceUnread.snapshot(service.rooms)
            }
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

/// What a space shows of its unread messages, chosen in the settings.
enum SpaceBadge: String, CaseIterable, Identifiable {
    case both, messages, mentions, dot, off

    static let key = "appearance.spaceBadge"
    static let standard = SpaceBadge.both

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .both: "All"
        case .messages: "Messages"
        case .mentions: "Mentions"
        case .dot: "Dot"
        case .off: "None"
        }
    }

    struct Count: Equatable {
        var number: Int
        var isMention: Bool
    }

    /// The counts it shows, mentions first.
    func counts(of unread: SpaceUnread) -> [Count] {
        let mentions = Count(number: unread.mentions, isMention: true)
        let messages = Count(number: unread.messages, isMention: false)
        return switch self {
        case .both: [mentions, messages].filter { $0.number > 0 }
        case .messages: [messages].filter { $0.number > 0 }
        case .mentions: [mentions].filter { $0.number > 0 }
        case .dot, .off: []
        }
    }
}

struct SpaceBadgePicker: View {
    @AppStorage(SpaceBadge.key) private var badge = SpaceBadge.standard

    var body: some View {
        Picker("Unread in Spaces", selection: $badge) {
            ForEach(SpaceBadge.allCases) { Text($0.title).tag($0) }
        }
    }
}

/// A space's unread messages: counts in capsules, mentions in red with an
/// at sign, or a dot, as the person chose.
struct SpaceUnreadBadge: View {
    let unread: SpaceUnread?
    /// On a picture, where only one small count fits: the mentions when
    /// there are any.
    var isCompact = false
    @AppStorage(SpaceBadge.key) private var badge = SpaceBadge.standard

    var body: some View {
        if let unread, unread.roomCount > 0 {
            if badge == .dot {
                UnreadDot(unread: unread, size: isCompact ? 8 : 10)
            } else if case let counts = badge.counts(of: unread), !counts.isEmpty {
                HStack(spacing: UIArea.spaces.gap(4)) {
                    ForEach(Array((isCompact ? Array(counts.prefix(1)) : counts).enumerated()), id: \.offset) { _, count in
                        capsule(count)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func capsule(_ count: SpaceBadge.Count) -> some View {
        let number = count.number > 99 ? "99+" : "\(count.number)"
        return Text(count.isMention ? "@\(number)" : number)
            .font(isCompact ? .system(size: UIArea.spaces.size(9), weight: .bold).monospacedDigit() : .caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, isCompact ? 4 : 6)
            .frame(minWidth: isCompact ? 15 : 20, minHeight: isCompact ? 15 : 20)
            .background(Capsule().fill(count.isMention ? Color.red : .accentColor))
            .fixedSize()
            .accessibilityLabel(count.isMention ? Text("^[\(count.number) mention](inflect: true)")
                                                : Text("^[\(count.number) unread message](inflect: true)"))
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
