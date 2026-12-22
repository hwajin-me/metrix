// SpaceMark.swift
//
// Which Space a conversation belongs to, shown in the list of all of them.

import RelayInterface
import SwiftUI

/// How a conversation's Space is shown while the list has every Space in it.
nonisolated enum SpaceMark: String, CaseIterable, Identifiable {
    case off, badge, icon, name, label

    static let key = "appearance.spaceMark"
    static let standard = SpaceMark.badge

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .off: "Off"
        case .badge: "Icon on Picture"
        case .icon: "Icon Beside Name"
        case .name: "Space Name"
        case .label: "Icon and Space Name"
        }
    }

    var symbol: String {
        switch self {
        case .off: "circle.slash"
        case .badge: "person.crop.circle.badge"
        case .icon: "square.grid.2x2"
        case .name: "textformat"
        case .label: "tag"
        }
    }

    /// Whether the Space has a line of its own above the conversation's name.
    var hasLine: Bool { self == .name || self == .label }
}

/// The corner of the picture the Space's icon is in.
nonisolated enum SpaceMarkCorner: String, CaseIterable, Identifiable {
    case topTrailing, bottomTrailing, topLeading, bottomLeading

    static let key = "appearance.spaceMarkCorner"
    static let standard = SpaceMarkCorner.topTrailing

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .topTrailing: "Top Right"
        case .bottomTrailing: "Bottom Right"
        case .topLeading: "Top Left"
        case .bottomLeading: "Bottom Left"
        }
    }

    var alignment: Alignment {
        switch self {
        case .topTrailing: .topTrailing
        case .bottomTrailing: .bottomTrailing
        case .topLeading: .topLeading
        case .bottomLeading: .bottomLeading
        }
    }

    /// Where else on the same side something goes that wanted this corner.
    var opposite: SpaceMarkCorner {
        switch self {
        case .topTrailing: .bottomTrailing
        case .bottomTrailing: .topTrailing
        case .topLeading: .bottomLeading
        case .bottomLeading: .topLeading
        }
    }
}

/// The Spaces by ID, looked up once for a whole list.
struct SpaceMarks {
    private let places: [String: Int]
    private let spaces: [RoomSummary]
    private let selected: String?

    /// Shown in a single or combined Space too, so a row always says where it lives.
    init(_ spaces: [RoomSummary], mark: SpaceMark, selected: String? = nil) {
        self.spaces = mark == .off ? [] : spaces
        self.selected = selected
        places = Dictionary(self.spaces.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The first of the room's Spaces, in the order the Spaces are listed.
    func space(of room: RoomSummary) -> RoomSummary? {
        guard !places.isEmpty else { return nil }
        // The Space being browsed first, when the room is in it.
        if let selected, room.parentSpaceIds.contains(selected), let place = places[selected] { return spaces[place] }
        return room.parentSpaceIds.compactMap { places[$0] }.min().map { spaces[$0] }
    }
}

/// A Space's picture, in the rounded square Spaces have everywhere.
struct SpaceAvatar: View {
    let space: RoomSummary
    let size: CGFloat

    var body: some View {
        AvatarView(name: space.name, mxcURL: space.avatarURL, size: size,
                   shape: AnyShape(.rect(cornerRadius: size * 0.28)), symbol: space.avatarSymbol)
    }
}

/// The Space over the name of a conversation in the list.
struct SpaceMarkLine: View {
    @ScaledMetric(relativeTo: .caption) private var iconSize: CGFloat = 13
    let space: RoomSummary
    let mark: SpaceMark

    var body: some View {
        HStack(spacing: 4) {
            if mark == .label { SpaceAvatar(space: space, size: iconSize) }
            Text(space.name)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Space: \(space.name)")
    }
}

extension View {
    /// Puts a Space's icon in a corner of a round picture of `size` points,
    /// cut out of the picture so that it stands clear on any row background.
    @ViewBuilder
    func spaceBadge(_ space: RoomSummary?, corner: SpaceMarkCorner, size: CGFloat) -> some View {
        if let space {
            let badge = min(26, max(15, (size * 0.38).rounded()))
            let gap: CGFloat = size < 40 ? 1.5 : 2
            let reach = (badge * 0.16).rounded()
            let offsetX = corner.alignment.horizontal == .trailing ? reach : -reach
            let offsetY = corner.alignment.vertical == .top ? -reach : reach
            mask {
                Rectangle()
                    .overlay(alignment: corner.alignment) {
                        RoundedRectangle(cornerRadius: badge * 0.28 + gap)
                            .frame(width: badge + gap * 2, height: badge + gap * 2)
                            .offset(x: offsetX + (offsetX > 0 ? gap : -gap), y: offsetY + (offsetY > 0 ? gap : -gap))
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
            }
            .overlay(alignment: corner.alignment) {
                SpaceAvatar(space: space, size: badge)
                    .offset(x: offsetX, y: offsetY)
                    .help(space.name)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Space: \(space.name)")
            }
        } else {
            self
        }
    }
}

struct SpaceMarkPicker: View {
    @AppStorage(SpaceMark.key) private var mark = SpaceMark.standard

    var body: some View {
        Picker("Show Space", systemImage: "square.grid.2x2", selection: $mark) {
            ForEach(SpaceMark.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
        }
    }
}
