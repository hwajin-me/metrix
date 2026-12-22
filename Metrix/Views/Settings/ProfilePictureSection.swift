// ProfilePictureSection.swift
//
// How pictures look in lists: for whoever has none, and with their Space.

import RelayInterface
import SwiftUI

struct ProfilePictureSection: View {
    @AppStorage(AvatarStyle.key) private var style = AvatarStyle.standard
    @AppStorage(AvatarContent.key) private var content = AvatarContent.standard
    @AppStorage(SpaceMark.key) private var mark = SpaceMark.standard
    @AppStorage(SpaceMarkCorner.key) private var corner = SpaceMarkCorner.standard

    var body: some View {
        Section {
            HStack(spacing: 0) {
                ForEach(AvatarStyle.allCases) { option in
                    Button { style = option } label: { swatch(option) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(option.title))
                        .accessibilityAddTraits(style == option ? .isSelected : [])
                }
            }
            .padding(.vertical, 4)
            Picker("Show", selection: $content) {
                ForEach(AvatarContent.allCases) { Text($0.title).tag($0) }
            }
        } header: {
            Text("Default Profile Picture")
        } footer: {
            Text("For people, rooms and Spaces without a picture of their own.")
        }

        Section {
            RoomListRow(room: Self.room, space: mark == .off ? nil : Self.space)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            SpaceMarkPicker()
            SpaceBadgePicker()
            if mark == .badge {
                Picker("Corner", selection: $corner) {
                    ForEach(SpaceMarkCorner.allCases) { Text($0.title).tag($0) }
                }
            }
        } header: {
            Text("Spaces in the Conversation List")
        } footer: {
            Text("Shown while the list has the conversations of every Space.")
        }
    }

    private func swatch(_ option: AvatarStyle) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: -4) {
                ForEach(["Zoe Park", "Sam Rivera", "Jiwoo Han"], id: \.self) { name in
                    Circle()
                        .fill(option.fill(for: name))
                        .overlay {
                            Group {
                                if let text = content.text(for: name) { Text(text) } else { Image(systemName: "person.fill") }
                            }
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(option.ink(for: name))
                        }
                        .frame(width: 32, height: 32)
                        .overlay { Circle().strokeBorder(.background, lineWidth: 1) }
                }
            }
            .padding(6)
            .overlay {
                Capsule().strokeBorder(style == option ? Color.accentColor : .clear, lineWidth: 2)
            }
            Text(option.title)
                .font(.callout)
                .foregroundStyle(style == option ? .primary : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .contentShape(.rect)
    }

    private static let space = RoomSummary(id: "!preview-space", name: "Design Team", isSpace: true)
    private static let room = RoomSummary(
        id: "!preview-room", name: "Weekly Plan", lastAuthor: "Zoe", lastMessage: AttributedString("See you at ten."),
        lastMessageTimestamp: .now, parentSpaceIds: ["!preview-space"]
    )
}
