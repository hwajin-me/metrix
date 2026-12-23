// PinnedRooms.swift
//
// Pinned conversations as large pictures above the list, the way Messages has
// them, in a layout of the person's choice
//. What is pinned is Matrix's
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
        return width.isFinite ? max(1, min(wanted, Int(width / 56))) : wanted
    }

    /// How many there are before the next page.
    var pageSize: Int {
        switch self {
        case .messages, .three: 9
        case .strip, .four: 16
        case .one, .list: 1
        }
    }

    func avatarSize(tileWidth: CGFloat, scale: CGFloat = 1) -> CGFloat {
        let largest: CGFloat = switch self {
        case .messages: 112
        case .three: 68
        case .four: 56
        case .one: 84
        case .strip, .list: 48
        }
        return max(32, min(largest * scale, tileWidth - 12))
    }

    /// Changes with the height of the tiles. On the Mac a list keeps the height
    /// this row first had, so a new height needs a new row.
    func layoutID(count: Int, width: CGFloat, mark: SpaceMark, scale: CGFloat = 1, gap: CGFloat = 1) -> String {
        guard width > 0 else { return "unmeasured" }
        let columns = columns(count: count, width: width)
        // In steps, so that dragging the sidebar does not make a row for every point.
        let size = (avatarSize(tileWidth: width / CGFloat(columns), scale: scale) / 8).rounded(.up)
        return "\(rawValue) \(columns) \((count + columns - 1) / columns) \(size) \(mark) \(scale) \(gap)"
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
    let spaces: SpaceMarks
    @Binding var order: PinnedOrder
    @Binding var selectedRoomId: String?
    /// Kept by the list, which gives the row a new identity with
    /// ``PinnedStyle/layoutID(count:width:mark:)``.
    @Binding var width: CGFloat
    @ViewBuilder let menuItems: (RoomSummary) -> MenuItems

    @State private var page: Int?

    var body: some View {
        VStack(spacing: UIArea.pins.gap(4)) {
            // An avatar loads its picture for the size it first has.
            if width > 0 { layout }
        }
        // The least lets it follow a sidebar narrower than the tiles it has.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .padding(.vertical, UIArea.pins.gap(6))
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
        return VStack(alignment: .leading, spacing: UIArea.pins.gap(8)) {
            ForEach(rows, id: \.first?.id) { row in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(row) { tile($0, width: tileWidth) }
                }
            }
        }
        .frame(width: width, alignment: .leading)
    }

    @ViewBuilder
    private func dots(_ count: Int) -> some View {
        let current = min(page ?? 0, count - 1)
        let room = min(20, width / CGFloat(count))
        if room < 11 {
            // More pages than there is room for dots.
            HStack(spacing: UIArea.pins.gap(8)) {
                Button("Previous Page", systemImage: "chevron.left") { withAnimation { page = current - 1 } }
                    .disabled(current == 0)
                Text("\(current + 1) of \(count)")
                    .monospacedDigit()
                Button("Next Page", systemImage: "chevron.right") { withAnimation { page = current + 1 } }
                    .disabled(current == count - 1)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(height: UIArea.pins.size(24))
        } else {
            dotRow(count, current: current, spacing: room)
        }
    }

    private func dotRow(_ count: Int, current: Int, spacing: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                Button { withAnimation { page = index } } label: {
                    Circle()
                        .fill(index == current ? Color.secondary : Color.secondary.opacity(0.3))
                        .frame(width: 7, height: 7)
                        .frame(width: spacing, height: 24)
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
                room: room, style: style, avatarSize: style.avatarSize(tileWidth: width, scale: AppearanceLayout.shared[.pinsSize]),
                isSelected: selectedRoomId == room.id, space: spaces.space(of: room)
            )
            .frame(width: width)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .modifier(ConversationVisibility(room: room))
        #endif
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
    @Environment(\.dynamicTypeSize) private var typeSize
    let room: RoomSummary
    let style: PinnedStyle
    let avatarSize: CGFloat
    let isSelected: Bool
    let space: RoomSummary?
    @AppStorage(SpaceMark.key) private var spaceMark = SpaceMark.standard
    @AppStorage(SpaceMarkCorner.key) private var spaceCorner = SpaceMarkCorner.standard

    private var isUnread: Bool { !room.isMuted && (room.notificationCount > 0 || room.isMarkedUnread) }

    private var badgeColor: Color { room.highlightCount > 0 ? .red : .accentColor }

    var body: some View {
        Group {
            if style == .one { card } else { stack }
        }
        .padding(.vertical, UIArea.pins.gap(6))
        .background(isSelected ? Color.accentColor.opacity(0.2) : .clear, in: .rect(cornerRadius: Radius.medium, style: .continuous))
        .opacity(room.successorRoomId != nil ? 0.5 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var stack: some View {
        VStack(spacing: UIArea.pins.gap(4)) {
            avatar
                .overlay(alignment: .top) {
                    if let message = newMessage {
                        // The latest message, over the picture until it is read.
                        Text(message.visualizeLinksOnly())
                            .font(.caption)
                            .lineLimit(2)
                            .padding(.horizontal, UIArea.pins.gap(10))
                            .padding(.vertical, UIArea.pins.gap(5))
                            .background(.regularMaterial, in: .rect(cornerRadius: Radius.medium, style: .continuous))
                            .frame(maxWidth: avatarSize + 8)
                            .offset(y: -4)
                    }
                }
            HStack(spacing: UIArea.pins.gap(4)) {
                if let space, spaceMark == .icon || spaceMark == .label { SpaceAvatar(space: space, size: UIArea.pins.size(13)) }
                ContactNameText(room: room)
                    .font(style == .messages ? .footnote : .caption2)
                    .fontWeight(isUnread ? .semibold : .regular)
                    .foregroundStyle(isUnread ? .primary : .secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }
            .padding(.horizontal, UIArea.pins.gap(4))
            if let space, spaceMark == .name {
                Text(space.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1).padding(.horizontal, UIArea.pins.gap(4))
            }
        }
        .help(room.name)
    }

    /// One at a time leaves room for what a row says, and more of it.
    private var card: some View {
        HStack(spacing: UIArea.pins.gap(14)) {
            avatar
            VStack(alignment: .leading, spacing: UIArea.pins.gap(4)) {
                if let space, spaceMark.hasLine { SpaceMarkLine(space: space, mark: spaceMark) }
                HStack(spacing: UIArea.pins.gap(5)) {
                    if let space, spaceMark == .icon { SpaceAvatar(space: space, size: UIArea.pins.size(16)) }
                    Text(room.name).font(.headline).lineLimit(2)
                }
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
        .padding(.horizontal, UIArea.pins.gap(8))
    }

    /// What is said over the picture until it is read.
    private var newMessage: AttributedString? {
        !typeSize.isAccessibilitySize && style == .messages && isUnread ? room.lastMessage : nil
    }

    /// A new message covers the top of the picture, and the count its bottom right.
    private var badgeCorner: SpaceMarkCorner { newMessage == nil ? spaceCorner : .bottomLeading }

    private var avatar: some View {
        ContactAvatarView(room: room, size: avatarSize)
            .spaceBadge(spaceMark == .badge ? space : nil, corner: badgeCorner, size: avatarSize)
            .overlay(alignment: badgeCorner == .bottomTrailing && spaceMark == .badge && space != nil ? .topTrailing : .bottomTrailing) {
                if room.isMuted {
                    Image(systemName: "bell.slash.fill")
                        .font(.system(size: UIArea.pins.size(9)))
                        .foregroundStyle(.white)
                        .frame(width: UIArea.pins.size(18), height: UIArea.pins.size(18))
                        .background(.gray, in: .circle)
                } else if room.notificationCount > 0 {
                    Text(room.notificationCount, format: .number)
                        .font(.system(size: UIArea.pins.size(11), weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, UIArea.pins.gap(5))
                        .frame(minWidth: 18, minHeight: 18)
                        .background(badgeColor, in: .capsule)
                } else if room.isMarkedUnread {
                    Circle().fill(Color.accentColor).frame(width: UIArea.pins.size(14), height: UIArea.pins.size(14))
                }
            }
    }

    private var spoken: String {
        var parts = [room.name, "Pinned"]
        if let space { parts.append("Space: \(space.name)") }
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
