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

import RelayInterface
import SwiftUI

/// A single room row in the sidebar list, showing the avatar, name, last message preview,
/// unread indicator, and notification mode state.
struct RoomListRow: View {
    @AppStorage(AppearanceColor.listFontKey) private var listFont = MessageFontStyle.system
    @AppStorage(ListTextSize.key) private var listSize = ListTextSize.standard
    @AppStorage(ListNameWeight.key) private var nameWeight = ListNameWeight.automatic
    @AppStorage(ListUnreadStyle.key) private var unreadStyle = ListUnreadStyle.automatic
    @AppStorage(ListTimeStyle.key) private var timeStyle = ListTimeStyle.automatic
    let room: RoomSummary
    /// How many other conversations with the same person are folded into this row.
    var foldedCount = 0
    /// Shows or hides those conversations under this row.
    var onToggleFolded: (() -> Void)?
    /// The Space to show the room as part of, where the list has all of them.
    var space: RoomSummary?

    @AppStorage(SpaceMark.key) private var spaceMark = SpaceMark.standard
    @AppStorage(SpaceMarkCorner.key) private var spaceCorner = SpaceMarkCorner.standard
    @Environment(\.hasSpaceRail) private var hasSpaceRail
    @Environment(\.matrixService) private var matrixService
    /// The picture grows with the text beside it.
    @ScaledMetric(relativeTo: .caption2) private var badgeSize: CGFloat = 11
    @ScaledMetric(relativeTo: .headline) private var textScale: CGFloat = 1
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var widthBand = RoomRowWidth.regular

    private var isCompact: Bool {
        #if os(iOS)
        false
        #else
        widthBand.isCompact(hasSpaceRail: hasSpaceRail)
        #endif
    }

    /// Whether the room name should appear bold (has notification-worthy unread activity).
    private var hasVisibleUnread: Bool {
        if room.isMarkedUnread { return true }
        guard !room.isMuted else { return false }
        return room.notificationCount > 0
    }

    /// Whether the trailing unread badge should be visible.
    private var showBadge: Bool { unreadStyle != .hidden && hasVisibleUnread }

    /// The color of the unread notification badge.
    ///
    /// - Red: highlights (mentions/keywords), what asks for the user
    /// - Accent (blue): any other new message, as in Messages
    private var badgeColor: Color {
        if room.highlightCount > 0 {
            return .red
        }
        return .accentColor
    }

    private var layout: AppearanceLayout { .shared }

    var body: some View {
        #if os(iOS)
        phoneBody.fontDesign(listFont.design)
            .modifier(ConversationVisibility(room: room))
        #else
        // One view whatever is in it, with nothing animated around it: the
        // list would otherwise make every row to learn how many there are.
        ZStack {
            if isCompact { compactBody } else { fullBody }
        }
        .fontDesign(listFont.design)
        .modifier(ConversationVisibility(room: room))
        .onGeometryChange(for: RoomRowWidth.self) { proxy in
            RoomRowWidth(width: proxy.size.width, threshold: 100)
        } action: { widthBand = $0 }
        #endif
    }

    #if os(iOS)
    /// The row of Messages: the unread dot, the picture, the name and time,
    /// and two lines of the last message.
    private var phoneBody: some View {
        let avatar = (layout[.listPicture] * min(max(textScale, 0.95), 1.25)).rounded()
        let gutter: CGFloat = 22
        let gap = UIArea.list.gap(layout[.rowSpacing])
        return HStack(alignment: typeSize.isAccessibilitySize ? .top : .center, spacing: 0) {
            ZStack {
                Color.clear
                if showBadge && !unreadStyle.showsCount {
                    Image(systemName: room.highlightCount > 0 && !room.isDirect ? "at.circle.fill" : "circle.fill")
                        .font(.system(size: room.highlightCount > 0 && !room.isDirect ? 14 : 10))
                        .foregroundStyle(badgeColor)
                        .accessibilityLabel(
                            room.notificationCount > 0 ? "^[\(room.notificationCount) unread message](inflect: true)" : "Unread"
                        )
                }
            }
            .frame(width: gutter, height: typeSize.isAccessibilitySize ? avatar : 20)

            ContactAvatarView(room: room, size: avatar)
                .overlay(alignment: .bottomLeading) { failedSendBadge }
                .spaceBadge(spaceMark == .badge ? space : nil, corner: spaceCorner, size: avatar)
                .padding(.trailing, gap)

            VStack(alignment: .leading, spacing: 2) {
                spaceLine
                HStack(alignment: .firstTextBaseline, spacing: UIArea.list.gap(5)) {
                    spaceNameIcon
                    ContactNameText(room: room)
                        .font(listSize.nameFont)
                        .fontWeight(nameWeight.weight(unread: hasVisibleUnread))
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    foldedButton
                    if layout[.previewLines] == 0 { mutedMark }
                    Spacer(minLength: 8)
                    if layout[.listTime], !typeSize.isAccessibilitySize, let time = room.lastMessageTimestamp {
                        timeStyle.text(time)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    if unreadStyle.showsCount && layout[.previewLines] == 0 { notificationBadge }
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                if layout[.listTime], typeSize.isAccessibilitySize, let time = room.lastMessageTimestamp {
                    timeStyle.text(time)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if layout[.previewLines] > 0 { HStack(alignment: .top, spacing: UIArea.list.gap(8)) {
                    Text(phonePreview)
                        .font(listSize.previewFont)
                        .foregroundStyle(.secondary)
                        // The room both lines take, so the row does not grow
                        // when the message arrives.
                        .lineLimit(Int(layout[.previewLines]), reservesSpace: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    mutedMark
                    if unreadStyle.showsCount { notificationBadge.frame(maxHeight: .infinity, alignment: .bottom) }
                } }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in gutter + avatar + gap }
        .contentShape(Rectangle())
        .padding(.vertical, layout[.listPadding])
        .frame(minHeight: 48)
        .opacity(room.successorRoomId != nil ? 0.5 : 1)
    }

    @ViewBuilder
    private var mutedMark: some View {
        if room.isMuted {
            Image(systemName: "bell.slash.fill")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .accessibilityLabel("Muted")
        }
    }

    /// The last message, after its sender's name in a group.
    private var phonePreview: AttributedString {
        guard let message = room.lastMessage else { return AttributedString(" ") }
        // Rich text can override line heights and turn previews into tappable links.
        let preview = String(message.characters.prefix(320))
            .split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        let text = AttributedString(preview.isEmpty ? " " : preview)
        guard layout[.listAuthor] else { return text }
        if let sender = room.lastSenderId, sender == matrixService.userId() {
            return room.isDirect ? text : AttributedString("You: ") + text
        }
        guard !room.isDirect, let author = room.lastAuthor else { return text }
        return AttributedString("\(author): ") + text
    }
    #endif

    @ViewBuilder
    private var failedSendBadge: some View {
        if matrixService.roomsWithFailedSends.contains(room.id) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: UIArea.list.size(16), weight: .semibold))
                .foregroundStyle(.red)
                .background(.background, in: Circle())
                .accessibilityLabel("Message not sent")
        }
    }

    private var compactBody: some View {
        // With no name beside the picture, its corner is the one place for a Space.
        ContactAvatarView(room: room, size: UIArea.list.size(60))
            .overlay(alignment: .bottomLeading) { failedSendBadge }
            .spaceBadge(space, corner: spaceCorner, size: UIArea.list.size(60))
            .overlay(alignment: statusCorner(hasBadge: space != nil)) {
                if unreadStyle.showsCount {
                    notificationBadge
                } else if showBadge {
                    Circle()
                        .fill(badgeColor)
                        .frame(width: UIArea.list.size(12), height: UIArea.list.size(12))
                        .padding(1)
                        .background(.background, in: .circle)
                }
                muteIndicator
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, UIArea.list.gap(4))
            .opacity(room.successorRoomId != nil ? 0.5 : 1)
            .help(room.name)
    }

    private var fullBody: some View {
        HStack(spacing: UIArea.list.gap(layout[.rowSpacing])) {
            ContactAvatarView(room: room, size: layout[.listPicture] - 2)
                .overlay(alignment: .bottomLeading) { failedSendBadge }
                .spaceBadge(spaceMark == .badge ? space : nil, corner: spaceCorner, size: layout[.listPicture] - 2)
                .overlay(alignment: statusCorner(hasBadge: spaceMark == .badge && space != nil)) {
                    muteIndicator
                }

            VStack(alignment: .leading, spacing: UIArea.list.gap(4)) {
                spaceLine
                HStack {
                    spaceNameIcon
                    ContactNameText(room: room)
                        .font(listSize.nameFont)
                        .fontWeight(nameWeight.weight(unread: hasVisibleUnread))
                        .lineLimit(1)

                    foldedButton

                    Spacer()

                    // swiftlint:disable:next identifier_name
                    if layout[.listTime], let ts = room.lastMessageTimestamp {
                        timeStyle.text(ts)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    if layout[.previewLines] == 0 {
                        EmptyView()
                    } else if let msg = room.lastMessage {
                        let author = layout[.listAuthor] ? RoomListRow.formatAuthor(room.lastAuthor) : AttributedString("")
                        Text(author + msg.visualizeLinksOnly())
                            .font(listSize.previewFont)
                            .foregroundStyle(.secondary)
                            .lineLimit(Int(layout[.previewLines]))
                            .truncationMode(.tail)
                    } else {
                        #if os(iOS)
                        // The line the last message will take, so the row
                        // does not grow when it arrives.
                        Text(verbatim: " ")
                            .font(listSize.previewFont)
                            .accessibilityHidden(true)
                        #endif
                    }

                    Spacer()

                    notificationBadge
                }
            }
            .padding(UIArea.list.gap(4))
            .transition(.opacity)
        }
        .padding(.vertical, layout[.listPadding])
        .frame(minHeight: 48)
        .opacity(room.successorRoomId != nil ? 0.5 : 1)
    }

    /// The unread and mute marks keep to the corner the Space leaves free.
    private func statusCorner(hasBadge: Bool) -> Alignment {
        hasBadge && spaceCorner == .topTrailing ? spaceCorner.opposite.alignment : .topTrailing
    }

    @ViewBuilder
    private var spaceLine: some View {
        if let space, spaceMark.hasLine { SpaceMarkLine(space: space, mark: spaceMark) }
    }

    @ViewBuilder
    private var spaceNameIcon: some View {
        if let space, spaceMark == .icon {
            SpaceAvatar(space: space, size: UIArea.list.size(16))
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                .help(space.name)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Space: \(space.name)")
        }
    }

    /// How many other conversations with this person there are, which shows
    /// or hides them.
    @ViewBuilder
    private var foldedButton: some View {
        if foldedCount > 0 {
            Button { onToggleFolded?() } label: {
                Text("+\(foldedCount)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, UIArea.list.gap(5))
                    .padding(.vertical, 1)
                    .background(.fill.tertiary, in: .capsule)
            }
            .buttonStyle(.plain)
            .help("Show or hide the other conversations with this person")
            .accessibilityLabel("\(foldedCount) more conversations with this person")
        }
    }

    /// A mute icon overlay on the avatar for muted rooms.
    @ViewBuilder
    private var muteIndicator: some View {
        if room.isMuted {
            Image(systemName: "bell.slash.fill")
                .font(.system(size: UIArea.list.size(8)))
                .foregroundStyle(.white)
                .frame(width: UIArea.list.size(14), height: UIArea.list.size(14))
                .background(.gray, in: .circle)
        }
    }

    /// A numeric badge at the trailing edge of the row showing the notification count.
    @ViewBuilder
    private var notificationBadge: some View {
        if showBadge && (room.notificationCount == 0 || unreadStyle == .dot) {
            // Marked unread with nothing to count: Messages' plain dot.
            Circle()
                .fill(badgeColor)
                .frame(width: UIArea.list.size(10), height: UIArea.list.size(10))
                .frame(minWidth: 18, minHeight: 18)
        } else if showBadge {
            Text(verbatim: ListUnreadStyle.label(room.notificationCount))
                .accessibilityLabel(Text("^[\(room.notificationCount) unread message](inflect: true)"))
                .font(.system(size: UIArea.list.size(badgeSize), weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, UIArea.list.gap(5))
                .frame(minWidth: 18, minHeight: 18)
                .background(badgeColor, in: .capsule)
        }
    }
}

// MARK: - Helpers

extension RoomListRow {
    /// Formats a message timestamp for display in the room list.
    ///
    /// - Today: "11:54 AM"
    /// - Yesterday: "Yesterday"
    /// - Within the last week: "Wednesday"
    /// - Older: "Apr 3"
    static func formatTimestamp(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        } else if calendar.isDateInYesterday(date) {
            return "Yesterday"
        } else if let daysAgo = calendar.dateComponents([.day], from: date, to: .now).day, daysAgo < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        } else {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
    }
    
    /// Formats an author for preview in the roomlist, always adds a ": " at the end of the name, for easier concatination with the message
    static func formatAuthor(_ author: String?) -> AttributedString {
        var name = AttributedString(author.map(MatrixName.short) ?? "Unknown Sender")
        name.inlinePresentationIntent = .stronglyEmphasized
        return name + AttributedString(": ")
    }
}

// MARK: - AttributedString Extension

extension AttributedString {
    /// Returns a copy of the attributed string where links are stripped of their
    /// interaction but keep their accent color.
    func visualizeLinksOnly() -> AttributedString {
        var result = self
        var linkRanges: [Range<AttributedString.Index>] = []
        
        for run in result.runs {
            if run.attributes.link != nil {
                linkRanges.append(run.range)
            }
        }
        
        for range in linkRanges {
            result[range].link = nil
        }
        
        return result
    }
}

// MARK: - Previews

#Preview("Highlights") {
    RoomListRow(room: RoomSummary(
        id: "!design:matrix.org",
        name: "Design Team",
        lastAuthor: "Alice",
        lastMessage: AttributedString("Let's finalize the mockups tomorrow"),
        lastMessageTimestamp: .now.addingTimeInterval(-300),
        notificationCount: 3,
        highlightCount: 1
    ))
    .frame(width: 300)
}

#Preview("Muted Room") {
    RoomListRow(room: RoomSummary(
        id: "!hq:matrix.org",
        name: "Matrix HQ",
        lastAuthor: "Bob",
        lastMessage: AttributedString("General discussion"),
        lastMessageTimestamp: .now.addingTimeInterval(-7200),
        notificationCount: 42,
        notificationMode: .mute
    ))
    .frame(width: 300)
}

#Preview("Mentions Only — No Highlights") {
    RoomListRow(room: RoomSummary(
        id: "!dev:matrix.org",
        name: "Development",
        lastAuthor: "Alice",
        lastMessage: AttributedString("Merged the refactor PR"),
        lastMessageTimestamp: .now.addingTimeInterval(-600),
        notificationCount: 5,
        notificationMode: .mentionsAndKeywordsOnly
    ))
    .frame(width: 300)
}

#Preview("Notifications") {
    RoomListRow(room: RoomSummary(
        id: "!general:matrix.org",
        name: "General",
        lastAuthor: "Charlie",
        lastMessage: AttributedString("Has anyone tried the new build?"),
        lastMessageTimestamp: .now.addingTimeInterval(-1800),
        notificationCount: 7
    ))
    .frame(width: 300)
}

#Preview("Unread DM") {
    RoomListRow(room: RoomSummary(
        id: "!bob:matrix.org",
        name: "Bob",
        lastAuthor: "Bob",
        lastMessage: AttributedString("Hey, are you free for a call?"),
        lastMessageTimestamp: .now.addingTimeInterval(-120),
        notificationCount: 2,
        isDirect: true
    ))
    .frame(width: 300)
}

#Preview("No Unread") {
    RoomListRow(room: RoomSummary(
        id: "!alice:matrix.org",
        name: "Alice",
        lastAuthor: "Alice",
        lastMessage: AttributedString("Sounds good, talk soon!"),
        lastMessageTimestamp: .now.addingTimeInterval(-7200),
        isDirect: true
    ))
    .frame(width: 300)
}

#Preview("Compact") {
    HStack(spacing: 0) {
        RoomListRow(room: RoomSummary(
            id: "!design:matrix.org",
            name: "Design Team",
            notificationCount: 3,
            highlightCount: 1
        ))

        RoomListRow(room: RoomSummary(
            id: "!hq:matrix.org",
            name: "Matrix HQ",
            notificationMode: .mute
        ))

        RoomListRow(room: RoomSummary(
            id: "!dev:matrix.org",
            name: "Development"
        ))
    }
    .frame(width: 240)
}

/// Keep only the breakpoints so resizing within a band never publishes
/// per-point width changes. The rail can toggle without a geometry change.
nonisolated enum RoomRowWidth: Equatable, Sendable {
    case compact, dependsOnRail, regular

    init(width: CGFloat, threshold: CGFloat) {
        if width <= 0 || width >= threshold + SpaceRail.width { self = .regular }
        else if width < threshold { self = .compact }
        else { self = .dependsOnRail }
    }

    func isCompact(hasSpaceRail: Bool) -> Bool {
        self == .compact || (self == .dependsOnRail && !hasSpaceRail)
    }
}
