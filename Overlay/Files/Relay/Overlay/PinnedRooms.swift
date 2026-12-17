// PinnedRooms.swift (this fork's overlay)
//
// Pinned conversations as large pictures above the list, the way Messages has
// them, in a layout of the person's choice
// (Overlay/Patches/0013-pinned-layouts.patch). What is pinned is Matrix's
// favourite tag, shared by all devices; layout and order are this device's.

import RelayInterface
import SwiftUI

nonisolated enum PinnedStyle: String, CaseIterable {
    case messages, strip, four, three, one, list

    static let storageKey = "pinnedRoomStyle"

    var label: String {
        switch self {
        case .messages: "Messages"
        case .strip: "1 × 16"
        case .four: "4 × 4"
        case .three: "3 × 3"
        case .one: "1 × 1 with Details"
        case .list: "List"
        }
    }

    var icon: String {
        switch self {
        case .messages: "circle.grid.3x3.fill"
        case .strip: "ellipsis"
        case .four: "square.grid.4x3.fill"
        case .three: "square.grid.3x3"
        case .one: "person.text.rectangle"
        case .list: "list.bullet"
        }
    }

    /// How many are side by side, for so many in all and so much room.
    func columns(count: Int, width: CGFloat) -> Int {
        let wanted = switch self {
        // One or two take the whole width and grow, as in Messages.
        case .messages: min(3, max(count, 1))
        case .strip: 16
        case .four: 4
        case .three: 3
        case .one, .list: 1
        }
        // The Mac's sidebar can be narrower than any phone.
        return max(1, min(wanted, Int(width / 56)))
    }

    /// How many there are before the next page.
    var pageSize: Int {
        switch self {
        case .messages, .three: 9
        case .strip, .four: 16
        case .one, .list: 1
        }
    }

    func avatarSize(tileWidth: CGFloat) -> CGFloat {
        let largest: CGFloat = switch self {
        case .messages: 112
        case .three: 68
        case .four: 56
        case .one: 84
        case .strip, .list: 48
        }
        return max(32, min(largest, tileWidth - 12))
    }

    func pages<Element>(_ items: [Element]) -> [[Element]] {
        stride(from: 0, to: items.count, by: pageSize).map { Array(items[$0..<min($0 + pageSize, items.count)]) }
    }
}

/// The order the pinned rooms were put in, kept as one line per room ID.
/// Without it they would change places with every message.
nonisolated struct PinnedOrder: RawRepresentable, Equatable {
    static let storageKey = "pinnedRoomOrder"

    private(set) var ids: [String]

    init(ids: [String] = []) { self.ids = ids }
    init(rawValue: String) { ids = rawValue.split(separator: "\n").map(String.init) }
    var rawValue: String { ids.joined(separator: "\n") }

    /// New ones come last, in the order given.
    func arrange<Element: Identifiable>(_ items: [Element]) -> [Element] where Element.ID == String {
        let places = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return items.enumerated().sorted {
            (places[$0.element.id] ?? Int.max, $0.offset) < (places[$1.element.id] ?? Int.max, $1.offset)
        }.map(\.element)
    }

    mutating func add(_ new: [String]) {
        let known = Set(ids)
        ids += new.filter { !known.contains($0) }
    }

    /// Trades places with the neighbour on screen. Others between them, hidden
    /// by a space or a filter, stay where they are.
    mutating func move(_ id: String, by step: Int, shown: [String]) {
        add(shown)
        guard let place = shown.firstIndex(of: id), shown.indices.contains(place + step),
              let one = ids.firstIndex(of: id), let other = ids.firstIndex(of: shown[place + step]) else { return }
        ids.swapAt(one, other)
    }
}

/// The row above the list that holds them all.
struct PinnedRooms<MenuItems: View>: View {
    /// In the order to show them.
    let rooms: [RoomSummary]
    let style: PinnedStyle
    @Binding var order: PinnedOrder
    @Binding var selectedRoomId: String?
    @ViewBuilder let menuItems: (RoomSummary) -> MenuItems

    @State private var width: CGFloat = 0
    @State private var page: Int?

    var body: some View {
        VStack(spacing: 4) {
            // An avatar loads its picture for the size it first has.
            if width > 0 { layout }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .padding(.vertical, 6)
        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .selectionDisabled()
        .onChange(of: rooms.map(\.id), initial: true) { _, ids in order.add(ids) }
        .onChange(of: style) { page = nil }
    }

    @ViewBuilder
    private var layout: some View {
        let pages = style.pages(rooms)
        if style == .strip {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(rooms) { tile($0, width: 64) }
                }
            }
            .scrollIndicators(.hidden)
        } else if pages.count == 1 {
            grid(pages[0])
        } else {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(pages.indices, id: \.self) { grid(pages[$0]).frame(width: width) }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $page)
            .scrollIndicators(.hidden)
            dots(pages.count)
        }
    }

    private func grid(_ rooms: [RoomSummary]) -> some View {
        // The count of all, so a last page with one is not larger than the others.
        let columns = style.columns(count: self.rooms.count, width: width)
        let tileWidth = width / CGFloat(columns)
        let rows = stride(from: 0, to: rooms.count, by: columns).map { Array(rooms[$0..<min($0 + columns, rooms.count)]) }
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(rows, id: \.first?.id) { row in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(row) { tile($0, width: tileWidth) }
                }
            }
        }
        .frame(width: width, alignment: .leading)
    }

    private func dots(_ count: Int) -> some View {
        let current = min(page ?? 0, count - 1)
        return HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                Button { withAnimation { page = index } } label: {
                    Circle()
                        .fill(index == current ? Color.secondary : Color.secondary.opacity(0.3))
                        .frame(width: 7, height: 7)
                        .frame(width: 20, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Page \(index + 1) of \(count)")
                .accessibilityAddTraits(index == current ? .isSelected : [])
            }
        }
    }

    private func tile(_ room: RoomSummary, width: CGFloat) -> some View {
        let shown = rooms.map(\.id)
        return Button { selectedRoomId = room.id } label: {
            PinnedTile(
                room: room, style: style, avatarSize: style.avatarSize(tileWidth: width),
                isSelected: selectedRoomId == room.id
            )
            .frame(width: width)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if room.id != shown.first {
                Button("Move Earlier", systemImage: "arrow.backward") { move(room, by: -1) }
            }
            if room.id != shown.last {
                Button("Move Later", systemImage: "arrow.forward") { move(room, by: 1) }
            }
            menuItems(room)
        }
    }

    private func move(_ room: RoomSummary, by step: Int) {
        withAnimation { order.move(room.id, by: step, shown: rooms.map(\.id)) }
    }
}

private struct PinnedTile: View {
    let room: RoomSummary
    let style: PinnedStyle
    let avatarSize: CGFloat
    let isSelected: Bool

    private var isUnread: Bool { !room.isMuted && (room.notificationCount > 0 || room.isMarkedUnread) }

    private var badgeColor: Color { room.highlightCount > 0 || room.isDirect ? .red : .accentColor }

    var body: some View {
        Group {
            if style == .one { card } else { stack }
        }
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.2) : .clear, in: .rect(cornerRadius: 14))
        .opacity(room.successorRoomId != nil ? 0.5 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var stack: some View {
        VStack(spacing: 4) {
            avatar
                .overlay(alignment: .top) {
                    if style == .messages, isUnread, let message = room.lastMessage {
                        // The latest message, over the picture until it is read.
                        Text(message.visualizeLinksOnly())
                            .font(.caption)
                            .lineLimit(2)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.regularMaterial, in: .rect(cornerRadius: 14))
                            .frame(maxWidth: avatarSize + 8)
                            .offset(y: -4)
                    }
                }
            Text(room.name)
                .font(style == .messages ? .footnote : .caption2)
                .fontWeight(isUnread ? .semibold : .regular)
                .foregroundStyle(isUnread ? .primary : .secondary)
                .lineLimit(1)
                .padding(.horizontal, 4)
        }
        .help(room.name)
    }

    /// One at a time leaves room for what a row says, and more of it.
    private var card: some View {
        HStack(spacing: 14) {
            avatar
            VStack(alignment: .leading, spacing: 4) {
                Text(room.name).font(.headline).lineLimit(2)
                if let message = room.lastMessage {
                    Text(RoomListRow.formatAuthor(room.lastAuthor) + message.visualizeLinksOnly())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                if let time = room.lastMessageTimestamp {
                    Text(RoomListRow.formatTimestamp(time)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
    }

    private var avatar: some View {
        AvatarView(name: room.name, mxcURL: room.avatarURL, size: avatarSize)
            // Again, for a picture of the right size, when the size changes much.
            .id(Int(avatarSize / 30))
            .overlay(alignment: .bottomTrailing) {
                if room.isMuted {
                    Image(systemName: "bell.slash.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(.gray, in: .circle)
                } else if room.notificationCount > 0 {
                    Text(room.notificationCount, format: .number)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(badgeColor, in: .capsule)
                } else if room.isMarkedUnread {
                    Circle().fill(Color.accentColor).frame(width: 14, height: 14)
                }
            }
    }

    private var spoken: String {
        var parts = [room.name, "Pinned"]
        if room.isMuted { parts.append("Muted") }
        if !room.isMuted, room.notificationCount > 0 {
            parts.append("\(room.notificationCount) unread")
        } else if isUnread {
            parts.append("Unread")
        }
        if let message = room.lastMessage { parts.append(String(message.characters)) }
        return parts.joined(separator: ", ")
    }
}

/// In the list's sort menu.
struct PinnedStylePicker: View {
    @AppStorage(PinnedStyle.storageKey) private var style: PinnedStyle = .messages

    var body: some View {
        Picker("Pinned Conversations", systemImage: "pin", selection: $style.animation()) {
            ForEach(PinnedStyle.allCases, id: \.self) { Label($0.label, systemImage: $0.icon).tag($0) }
        }
        .pickerStyle(.menu)
    }
}
