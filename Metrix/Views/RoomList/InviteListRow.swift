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

/// A sidebar row for a room the user has been invited to but not yet joined.
///
/// ``InviteListRow`` is visually distinct from ``RoomListRow``, showing the room
/// avatar, name, inviter information, and inline Join and Decline buttons. The
/// sidebar also offers both as swipe actions; the buttons exist because a
/// trackpad swipe is neither discoverable nor available to a mouse user.
struct InviteListRow: View {
    @AppStorage(ListTextSize.key) private var textSize = ListTextSize.standard
    @AppStorage(AppearanceColor.listFontKey) private var listFont = MessageFontStyle.system
    private var layout: AppearanceLayout { .shared }
    let room: RoomSummary
    /// Async so the row can show progress until the join settles and clear it
    /// either way — a fire-and-forget callback would leave the spinner running
    /// forever when the server refuses.
    let onAccept: () async -> Void
    let onDecline: () -> Void

    @State private var isAccepting = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.hasSpaceRail) private var hasSpaceRail
    @State private var rowWidth: CGFloat = 0

    private static let compactThreshold: CGFloat = 140

    private var isCompact: Bool {
        #if os(iOS)
        false
        #else
        let effectiveWidth = hasSpaceRail ? rowWidth : rowWidth - SpaceRail.width
        // Not yet measured is not narrow: the row would be made twice.
        return rowWidth > 0 && effectiveWidth < Self.compactThreshold
        #endif
    }

    var body: some View {
        Group {
            if isCompact {
                compactBody
            } else {
                fullBody
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newValue in
            rowWidth = newValue
        }
        .animation(.default, value: isCompact)
    }

    private var compactBody: some View {
        AvatarView(name: room.name, mxcURL: room.avatarURL, size: UIArea.list.size(60), symbol: room.avatarSymbol)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "envelope.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(.white)
                    .frame(width: UIArea.list.size(14), height: UIArea.list.size(14))
                    .background(.accent, in: .circle)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, UIArea.list.gap(4))
            .help(room.name)
    }

    private var fullBody: some View {
        HStack(alignment: .top, spacing: UIArea.list.gap(layout[.rowSpacing])) {
            AvatarView(name: room.name, mxcURL: room.avatarURL, size: layout[.listPicture] - 2, symbol: room.avatarSymbol)
            // Under the text: beside it a sidebar has no room for either.
            answerLayout {
                descriptionLabel
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isAccepting {
                    ProgressView().controlSize(.small)
                } else {
                    inviteActions.fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, UIArea.list.gap(4))
                }
            }
        }
        .padding(.vertical, layout[.listPadding])
        .fontDesign(listFont.design)
    }

    private var answerLayout: AnyLayout {
        #if os(iOS)
        if !typeSize.isAccessibilitySize { return AnyLayout(HStackLayout(spacing: UIArea.list.gap(10))) }
        #endif
        return AnyLayout(VStackLayout(alignment: .leading, spacing: UIArea.list.gap(6)))
    }

    private var descriptionLabel: some View {
        Group {

            VStack(alignment: .leading, spacing: UIArea.list.gap(4)) {
                HStack(spacing: UIArea.list.gap(4)) {
                    if room.isSpace {
                        Image(systemName: "square.stack.3d.up")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(room.name)
                        .font(textSize.nameFont)
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                }

                if let inviterName = room.inviterName {
                    Text("Invited by **\(inviterName)**")
                        .font(textSize.previewFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                } else {
                    Text("Pending invitation")
                        .font(textSize.previewFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                }
            }
            .padding(UIArea.list.gap(4))
            .transition(.opacity)
        }
    }

    /// Accept and decline, inline on the row.
    ///
    /// The swipe actions in the sidebar cover the same two commands, but a
    /// trackpad swipe is not a discoverable way to answer an invitation and is
    /// unavailable with a mouse. Only the full-width row carries them: the
    /// compact sidebar shows the avatar alone, where there is no space and the
    /// swipe remains the answer.
    private var inviteActions: some View {
        HStack(spacing: UIArea.list.gap(6)) {
            Button("Join") {
                Task {
                    isAccepting = true
                    await onAccept()
                    isAccepting = false
                }
            }
            .buttonStyle(.borderedProminent)

            Button("Decline", systemImage: "xmark") {
                onDecline()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .accessibilityLabel("Decline invitation")
            .help("Decline invitation")
        }
        .controlSize(.small)
        .buttonBorderShape(.capsule)
    }
}

// MARK: - Previews

#Preview("Invite Row") {
    InviteListRow(
        room: RoomSummary(
            id: "!invite:matrix.org",
            name: "Design Team",
            membership: .invited,
            inviterName: "Alice"
        ),
        onAccept: {},
        onDecline: {}
    )
    .frame(width: 300)
}

#Preview("Invite Row - No Inviter") {
    InviteListRow(
        room: RoomSummary(
            id: "!invite2:matrix.org",
            name: "Engineering",
            membership: .invited
        ),
        onAccept: {},
        onDecline: {}
    )
    .frame(width: 300)
}

#Preview("Invite Row - DM") {
    InviteListRow(
        room: RoomSummary(
            id: "!dm-invite:matrix.org",
            name: "Bob",
            isDirect: true,
            membership: .invited,
            inviterName: "Bob"
        ),
        onAccept: {},
        onDecline: {}
    )
    .frame(width: 300)
}
#Preview("Compact") {
    HStack(spacing: 0) {
        InviteListRow(
            room: RoomSummary(
                id: "!invite:matrix.org",
                name: "Design Team",
                membership: .invited,
                inviterName: "Alice"
            ),
            onAccept: {},
            onDecline: {}
        )

        InviteListRow(
            room: RoomSummary(
                id: "!dm-invite:matrix.org",
                name: "Bob",
                isDirect: true,
                membership: .invited,
                inviterName: "Bob"
            ),
            onAccept: {},
            onDecline: {}
        )
    }
    .frame(width: 200)
}

