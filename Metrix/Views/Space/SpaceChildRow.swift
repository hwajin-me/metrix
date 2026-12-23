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

/// A room or sub-space of a space: the last thing said where the account is
/// in the room, else what the room is about and a way in.
struct SpaceChildRow: View {
    let child: SpaceChild
    /// The room as the room list has it, once joined.
    var summary: RoomSummary?
    var onJoin: (() -> Void)?
    var onTap: (() -> Void)?

    private var isSpace: Bool { child.roomType == .space }

    var body: some View {
        HStack(spacing: 0) {
            Button { onTap?() } label: {
                HStack(spacing: UIArea.spaces.gap(12)) {
                    AvatarView(
                        name: MatrixName.short(child.name), mxcURL: child.avatarURL, size: UIArea.spaces.size(36),
                        shape: isSpace ? AnyShape(.rect(cornerRadius: Radius.medium, style: .continuous)) : AnyShape(.circle),
                        symbol: isSpace ? "square.grid.2x2.fill" : "person.2.fill"
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(MatrixName.short(child.name))
                            .fontWeight(.medium)
                            .lineLimit(1)
                        subtitle
                    }
                    Spacer(minLength: 8)
                    if let summary {
                        RoomStatus(room: summary)
                    } else if isSpace {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
            }
            .buttonStyle(DashboardRowStyle())

            if let onJoin, !child.isJoined {
                Button(child.joinRule == .knock ? "Request" : "Join", action: onJoin)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .padding(.horizontal, UIArea.spaces.gap(8))
            }
        }
    }

    @ViewBuilder
    private var subtitle: some View {
        if let summary, summary.lastMessage != nil {
            RoomPreviewLine(room: summary)
        } else {
            Group {
                if isSpace, child.childrenCount > 0 {
                    Text(child.childrenCount == 1 ? "1 room" : "\(child.childrenCount) rooms")
                } else if let topic = child.topic, !topic.isEmpty {
                    Text(topic)
                } else if child.memberCount > 0 {
                    Text(child.memberCount == 1 ? "1 member" : "\(child.memberCount) members")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }
}

// MARK: - Previews

#Preview("Joined Room") {
    SpaceChildRow(
        child: SpaceChild(
            roomId: "!room1:matrix.org",
            name: "General",
            topic: "General discussion for the team",
            memberCount: 42,
            isJoined: true,
            canonicalAlias: "#general:matrix.org"
        ),
        onTap: {}
    )
    .environment(\.matrixService, PreviewMatrixService())
    .padding()
}

#Preview("Unjoined Room") {
    SpaceChildRow(
        child: SpaceChild(
            roomId: "!room2:matrix.org",
            name: "Design",
            topic: "UI/UX design discussion",
            memberCount: 15,
            joinRule: .public
        ),
        onJoin: {}
    )
    .environment(\.matrixService, PreviewMatrixService())
    .padding()
}

#Preview("Sub-Space") {
    SpaceChildRow(
        child: SpaceChild(
            roomId: "!space1:matrix.org",
            name: "Engineering",
            memberCount: 30,
            roomType: .space,
            childrenCount: 5
        ),
        onTap: {}
    )
    .environment(\.matrixService, PreviewMatrixService())
    .padding()
}
