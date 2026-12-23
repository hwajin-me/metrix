// DashboardParts.swift
// Metrix
//
// SPDX-License-Identifier: Apache-2.0

import RelayInterface
import SwiftUI

/// The four figures of a dashboard: in a row, or two by two where it is
/// narrow.
struct DashboardTiles<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: UIArea.spaces.gap(10)) { content }
            LazyVGrid(columns: Array(repeating: GridItem(spacing: UIArea.spaces.gap(10)), count: 2), spacing: UIArea.spaces.gap(10)) { content }
        }
    }
}

/// One figure of the summary; a button where it leads somewhere.
struct DashboardTile: View {
    let title: LocalizedStringKey
    let value: Int
    let symbol: String
    let color: Color
    var action: (() -> Void)?

    var body: some View {
        if let action {
            Button(action: action) { tile }
                .buttonStyle(.plain)
        } else {
            tile
        }
    }

    private var tile: some View {
        VStack(alignment: .leading, spacing: UIArea.spaces.gap(6)) {
            HStack {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(value > 0 ? AnyShapeStyle(color) : AnyShapeStyle(.tertiary))
                    .frame(height: UIArea.spaces.size(24))
                    .accessibilityHidden(true)
                Spacer()
                Text(value, format: .number)
                    .font(.system(.title2, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(value > 0 ? .primary : .secondary)
                    .contentTransition(.numericText())
            }
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(UIArea.spaces.gap(12))
        .frame(minWidth: 124, maxWidth: .infinity)
        .groupedCard()
        .contentShape(.rect(cornerRadius: Radius.large, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Rows on one rounded ground under a heading.
struct DashboardCard<Accessory: View, Rows: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: UIArea.spaces.gap(8)) {
            HStack {
                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                accessory
            }
            .padding(.horizontal, UIArea.spaces.gap(4))
            LazyVStack(spacing: 0) { rows }
                .padding(UIArea.spaces.gap(4))
                .groupedCard()
        }
    }
}

/// A short list of conversations under a heading.
struct DashboardSection: View {
    let title: LocalizedStringKey
    let rooms: [RoomSummary]
    @Binding var selectedRoomId: String?

    var body: some View {
        if !rooms.isEmpty {
            DashboardCard(title: title) {
                EmptyView()
            } rows: {
                ForEach(rooms) { room in
                    Button { selectedRoomId = room.id } label: { DashboardRoomRow(room: room) }
                        .buttonStyle(DashboardRowStyle())
                }
            }
        }
    }
}

/// Lights a row under the pointer, as a list's selection would.
struct DashboardRowStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, UIArea.spaces.gap(8))
            .padding(.vertical, UIArea.spaces.gap(7))
            .contentShape(.rect)
            .background(
                configuration.isPressed ? AnyShapeStyle(.fill.secondary)
                    : isHovered ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.clear),
                in: .rect(cornerRadius: Radius.medium, style: .continuous)
            )
            .onHover { isHovered = $0 }
    }
}

/// A conversation: who it is with, the last thing said, and what is unread.
struct DashboardRoomRow: View {
    let room: RoomSummary

    var body: some View {
        HStack(spacing: UIArea.spaces.gap(12)) {
            AvatarView(name: room.name, mxcURL: room.avatarURL, size: UIArea.spaces.size(36), symbol: room.avatarSymbol)
            VStack(alignment: .leading, spacing: 2) {
                Text(room.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if room.isInvited {
                    Text(room.inviterName.map { "Invited by \($0)" } ?? "Invitation")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    RoomPreviewLine(room: room)
                }
            }
            Spacer(minLength: 8)
            RoomStatus(room: room)
        }
    }
}

/// The last thing said in a room, with who said it.
struct RoomPreviewLine: View {
    let room: RoomSummary

    var body: some View {
        if let message = room.lastMessage {
            Group {
                if let author = room.lastAuthor, !room.isDirect {
                    Text("\(MatrixName.short(author)): \(Text(message))")
                } else {
                    Text(message)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }
}

/// When a room last had something, and how much of it is unread.
struct RoomStatus: View {
    let room: RoomSummary

    var body: some View {
        HStack(spacing: UIArea.spaces.gap(8)) {
            if let date = room.lastMessageTimestamp {
                Text(date, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            if room.notificationCount > 0 {
                Text(room.notificationCount, format: .number)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, UIArea.spaces.gap(7))
                    .padding(.vertical, 2)
                    .background(
                        room.highlightCount > 0 ? Color.red : room.isMuted ? Color.gray : Color.accentColor, in: .capsule
                    )
                    .accessibilityLabel("\(Int(room.notificationCount)) unread")
            }
        }
        .fixedSize()
    }
}
