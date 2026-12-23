// HomeDashboardView.swift
// Metrix
//
// SPDX-License-Identifier: Apache-2.0

import Observation
import RelayInterface
import SwiftUI

/// What Home shows while no conversation is open: where things stand, and
/// the conversations most worth opening.
struct HomeDashboardView: View {
    @Binding var selectedRoomId: String?
    @Environment(\.matrixService) private var matrixService
    @Environment(AppActions.self) private var appActions
    @State private var feed = HomeDashboardModel()

    var body: some View {
        let hidden = HiddenRooms.shared.ids(account: matrixService.userId())
        let digest = feed.snapshot

        ScrollView {
            VStack(alignment: .leading, spacing: UIArea.spaces.gap(24)) {
                header(unread: digest.unreadRooms)

                DashboardTiles {
                    DashboardTile(title: "Unread", value: digest.unreadCount, symbol: "bubble.left.fill", color: .blue)
                    DashboardTile(title: "Mentions", value: digest.mentionCount, symbol: "at", color: .red)
                    DashboardTile(title: "Invitations", value: digest.inviteCount, symbol: "envelope.fill", color: .orange)
                    DashboardTile(title: "Conversations", value: digest.joinedCount, symbol: "person.2.fill", color: .green)
                }

                HStack(spacing: UIArea.spaces.gap(12)) {
                    Button("New Message", systemImage: "square.and.pencil") { appActions.showNewMessage = true }
                    Button("Join Room", systemImage: "plus.bubble") { appActions.showJoinRoom = true }
                    Button("Explore", systemImage: "safari") { appActions.showRoomDirectory = true }
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)

                if let account = matrixService.userId() {
                    MessageHistoryButton(account: account)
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
            .padding(UIArea.spaces.gap(24))
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .task(id: HomeFeedKey(service: ObjectIdentifier(matrixService), hidden: hidden)) {
            let service = matrixService
            feed.start { HomeDigest.compute(service.rooms, hidden: hidden) }
        }
        .onDisappear { feed.stop() }
    }

    private func header(unread: Int) -> some View {
        VStack(alignment: .leading, spacing: UIArea.spaces.gap(4)) {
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
}

/// The bounded sections and counts computed in one pass.
struct HomeDigest: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inviteCount == rhs.inviteCount && lhs.mentionCount == rhs.mentionCount
            && lhs.unreadRooms == rhs.unreadRooms && lhs.unreadCount == rhs.unreadCount && lhs.joinedCount == rhs.joinedCount
            && lhs.invites.elementsEqual(rhs.invites, by: { $0 === $1 })
            && lhs.mentions.elementsEqual(rhs.mentions, by: { $0 === $1 })
            && lhs.unread.elementsEqual(rhs.unread, by: { $0 === $1 })
            && lhs.recent.elementsEqual(rhs.recent, by: { $0 === $1 })
    }

    private(set) var invites: [RoomSummary] = []
    private(set) var mentions: [RoomSummary] = []
    /// Waiting, and not among the mentions.
    private(set) var unread: [RoomSummary] = []
    /// The newest first, without what is listed above already.
    private(set) var recent: [RoomSummary] = []
    private(set) var inviteCount = 0
    private(set) var mentionCount = 0
    private(set) var unreadCount = 0
    private(set) var unreadRooms = 0
    private(set) var joinedCount = 0

    init() {}

    init(_ rooms: [RoomSummary], hidden: Set<String>) {
        self = Self.compute(rooms, hidden: hidden)
    }

    static func compute(_ rooms: [RoomSummary], hidden: Set<String>) -> HomeDigest {
        var result = HomeDigest()
        var newest: [(room: RoomSummary, time: Date)] = []
        for room in rooms where !room.isSpace && !hidden.contains(room.id) {
            if room.isInvited {
                result.inviteCount += 1
                if result.invites.count < 5 { result.invites.append(room) }
                continue
            }
            result.joinedCount += 1
            let isMention = room.unreadMentionTotal > 0
            let isMuted = room.isMuted
            let hasNew = room.isUnreadForBadge
            if isMention {
                result.mentionCount += room.unreadMentionTotal
                if result.mentions.count < 5 { result.mentions.append(room) }
            }
            if !isMuted, hasNew {
                result.unreadCount += room.unreadMessageTotal
                result.unreadRooms += 1
                if !isMention, result.unread.count < 8 { result.unread.append(room) }
            }
            guard !isMention, isMuted || !hasNew, let time = room.lastMessageTimestamp else { continue }
            if newest.count == 8, let last = newest.last, last.time >= time { continue }
            newest.insert((room, time), at: newest.firstIndex { $0.time < time } ?? newest.endIndex)
            if newest.count > 8 { newest.removeLast() }
        }
        result.recent = newest.map(\.room)
        return result
    }
}

/// Polling keeps room reads outside SwiftUI's observation tracking.
@MainActor
@Observable
final class HomeDashboardModel {
    private(set) var snapshot = HomeDigest()
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    func start(make: @escaping @MainActor () -> HomeDigest) {
        stop()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                let next = make()
                if self?.snapshot != next { self?.snapshot = next }
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
            }
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    deinit { refreshTask?.cancel() }
}
