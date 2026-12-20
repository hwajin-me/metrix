// HomeDashboardView.swift
// Metrix
//
// SPDX-License-Identifier: Apache-2.0

import RelayInterface
import SwiftUI

/// What Home shows while no conversation is open: where things stand, and
/// the conversations most worth opening.
struct HomeDashboardView: View {
    @Binding var selectedRoomId: String?
    @Environment(\.matrixService) private var matrixService
    @Environment(AppActions.self) private var appActions
    @State private var feed = RoomFeed<Set<String>, HomeDigest>()

    var body: some View {
        let hidden = HiddenRooms.shared.ids(account: matrixService.userId())
        let isLarge = matrixService.rooms.count > RoomFeedPace.largeList
        let digest = isLarge ? feed.value(for: hidden) ?? HomeDigest(matrixService.rooms, hidden: hidden)
            : HomeDigest(matrixService.rooms, hidden: hidden)

        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header(unread: digest.unreadCount)

                DashboardTiles {
                    DashboardTile(title: "Unread", value: digest.unreadCount, symbol: "bubble.left.fill", color: .blue)
                    DashboardTile(title: "Mentions", value: digest.mentionCount, symbol: "at", color: .red)
                    DashboardTile(title: "Invitations", value: digest.inviteCount, symbol: "envelope.fill", color: .orange)
                    DashboardTile(title: "Conversations", value: digest.joinedCount, symbol: "person.2.fill", color: .green)
                }

                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button("New Message", systemImage: "square.and.pencil") { appActions.showNewMessage = true }
                        Button("Join Room", systemImage: "plus.bubble") { appActions.showJoinRoom = true }
                        Button("Explore", systemImage: "safari") { appActions.showRoomDirectory = true }
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                }

                if !digest.invites.isEmpty {
                    DashboardSection(title: "Invitations", rooms: digest.invites, selectedRoomId: $selectedRoomId)
                }
                if !digest.mentions.isEmpty {
                    DashboardSection(title: "Mentions", rooms: digest.mentions, selectedRoomId: $selectedRoomId)
                }
                if !digest.unread.isEmpty {
                    DashboardSection(
                        title: "Unread",
                        rooms: digest.unread,
                        selectedRoomId: $selectedRoomId
                    )
                }
                DashboardSection(title: "Recent", rooms: digest.recent, selectedRoomId: $selectedRoomId)
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .task(id: HomeFeedKey(service: ObjectIdentifier(matrixService), hidden: hidden, isLarge: isLarge)) {
            guard isLarge else { return feed.stop() }
            let service = matrixService
            feed.follow(hidden) { HomeDigest(service.rooms, hidden: hidden) }
        }
    }

    private func header(unread: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Self.greeting(at: .now))
                .font(.largeTitle)
                .bold()
            Text(Self.summary(unread: unread))
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    nonisolated static func greeting(at date: Date, calendar: Calendar = .current) -> String {
        switch calendar.component(.hour, from: date) {
        case 5..<12: "Good Morning"
        case 12..<18: "Good Afternoon"
        default: "Good Evening"
        }
    }

    nonisolated static func summary(unread: Int) -> String {
        switch unread {
        case 0: "You're all caught up."
        case 1: "1 conversation is waiting for you."
        default: "\(unread) conversations are waiting for you."
        }
    }
}

private struct HomeFeedKey: Equatable {
    let service: ObjectIdentifier
    let hidden: Set<String>
    let isLarge: Bool
}

/// The few conversations Home shows out of all, found in one pass: it is made
/// again whenever any of them changes.
struct HomeDigest {
    private(set) var invites: [RoomSummary] = []
    private(set) var mentions: [RoomSummary] = []
    /// Waiting, and not among the mentions.
    private(set) var unread: [RoomSummary] = []
    /// The newest first, without what is listed above already.
    private(set) var recent: [RoomSummary] = []
    private(set) var inviteCount = 0
    private(set) var mentionCount = 0
    private(set) var unreadCount = 0
    private(set) var joinedCount = 0

    init(_ rooms: [RoomSummary], hidden: Set<String>) {
        var newest: [(room: RoomSummary, time: Date)] = []
        for room in rooms where !room.isSpace && !hidden.contains(room.id) {
            if room.isInvited {
                inviteCount += 1
                if invites.count < 5 { invites.append(room) }
                continue
            }
            joinedCount += 1
            let isMention = room.highlightCount > 0
            let isMuted = room.isMuted
            let hasNew = room.notificationCount > 0
            if isMention {
                mentionCount += 1
                if mentions.count < 5 { mentions.append(room) }
            }
            if !isMuted, hasNew || room.isMarkedUnread {
                unreadCount += 1
                if !isMention, unread.count < 8 { unread.append(room) }
            }
            guard !isMention, isMuted || !hasNew, let time = room.lastMessageTimestamp else { continue }
            if newest.count == 8, let last = newest.last, last.time >= time { continue }
            newest.insert((room, time), at: newest.firstIndex { $0.time < time } ?? newest.endIndex)
            if newest.count > 8 { newest.removeLast() }
        }
        recent = newest.map(\.room)
    }
}
