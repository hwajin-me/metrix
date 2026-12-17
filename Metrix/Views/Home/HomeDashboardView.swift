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

    private var rooms: [RoomSummary] {
        let hidden = HiddenRooms.shared.ids(account: matrixService.userId())
        return matrixService.rooms.filter { !$0.isSpace && !hidden.contains($0.id) }
    }

    var body: some View {
        let rooms = rooms
        let joined = rooms.filter { !$0.isInvited }
        let invites = rooms.filter(\.isInvited)
        let unread = joined.filter { !$0.isMuted && ($0.notificationCount > 0 || $0.isMarkedUnread) }
        let mentions = joined.filter { $0.highlightCount > 0 }
        let favourites = joined.filter(\.isFavourite)
        let recent = joined
            .filter { $0.lastMessageTimestamp != nil }
            .sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }

        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header(unread: unread.count)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                    HomeTile(title: "Unread", value: unread.count, symbol: "bubble.left.fill", color: .blue)
                    HomeTile(title: "Mentions", value: mentions.count, symbol: "at", color: .red)
                    HomeTile(title: "Invitations", value: invites.count, symbol: "envelope.fill", color: .orange)
                    HomeTile(title: "Conversations", value: joined.count, symbol: "person.2.fill", color: .green)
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

                if !invites.isEmpty {
                    HomeSection(title: "Invitations", rooms: Array(invites.prefix(5)), selectedRoomId: $selectedRoomId)
                }
                if !mentions.isEmpty {
                    HomeSection(title: "Mentions", rooms: Array(mentions.prefix(5)), selectedRoomId: $selectedRoomId)
                }
                if !unread.isEmpty {
                    HomeSection(
                        title: "Unread",
                        rooms: Array(unread.filter { $0.highlightCount == 0 }.prefix(8)),
                        selectedRoomId: $selectedRoomId
                    )
                }
                if !favourites.isEmpty {
                    HomeSection(title: "Favourites", rooms: Array(favourites.prefix(6)), selectedRoomId: $selectedRoomId)
                }
                HomeSection(title: "Recent", rooms: Array(recent.prefix(8)), selectedRoomId: $selectedRoomId)
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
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

/// One figure of the summary.
private struct HomeTile: View {
    let title: String
    let value: Int
    let symbol: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: symbol)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(color.gradient, in: .circle)
            VStack(alignment: .leading, spacing: 0) {
                Text(value, format: .number)
                    .font(.system(.title, design: .rounded, weight: .bold))
                    .contentTransition(.numericText())
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }
}

/// A short list of conversations under a heading.
private struct HomeSection: View {
    let title: String
    let rooms: [RoomSummary]
    @Binding var selectedRoomId: String?

    var body: some View {
        if !rooms.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.headline)
                    .padding(.leading, 4)
                VStack(spacing: 0) {
                    ForEach(rooms) { room in
                        Button { selectedRoomId = room.id } label: { HomeRoomRow(room: room) }
                            .buttonStyle(.plain)
                        if room.id != rooms.last?.id {
                            Divider().padding(.leading, 60)
                        }
                    }
                }
                .background(.fill.quinary, in: .rect(cornerRadius: 16))
            }
        }
    }
}

private struct HomeRoomRow: View {
    let room: RoomSummary

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(name: room.name, mxcURL: room.avatarURL, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(room.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if room.isInvited {
                    Text(room.inviterName.map { "Invited by \($0)" } ?? "Invitation")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let message = room.lastMessage {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let date = room.lastMessageTimestamp {
                Text(date, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            if room.notificationCount > 0 {
                Text(room.notificationCount, format: .number)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(room.highlightCount > 0 ? Color.red : Color.accentColor, in: .capsule)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(.rect)
    }
}
