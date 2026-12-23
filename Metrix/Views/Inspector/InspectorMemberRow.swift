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

/// A reusable row displaying a room member's avatar, name, and user ID.
///
/// Room creators are marked with a small star icon next to their display name.
struct InspectorMemberRow: View {
    let member: RoomMemberDetails

    var body: some View {
        HStack(spacing: UIArea.info.gap(10)) {
            AvatarView(
                name: member.displayName ?? MatrixName.short(member.userId),
                mxcURL: member.avatarURL,
                size: UIArea.info.size(32),
                colorID: member.userId
            )

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: UIArea.info.gap(4)) {
                    Text(member.displayName ?? MatrixName.short(member.userId))
                        .lineLimit(1)

                    if member.isCreator {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(.purple)
                            .help("Created this room")
                            .accessibilityLabel("Creator")
                    }
                }

                // Names can be anyone's: the address says whose it is.
                Text(member.userId)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 0)
        }
        .help(member.userId)
    }
}

/// A colored capsule badge showing a member's role (Creator, Administrator, or Moderator).
struct MemberRoleBadge: View {
    let role: RoomMemberDetails.Role
    var isCreator = false

    private var label: String {
        isCreator ? "Creator" : role == .user ? "Member" : role.rawValue.capitalized
    }

    private var color: Color {
        if isCreator { return .purple }
        return role == .administrator ? .orange : role == .moderator ? .blue : .secondary
    }

    var body: some View {
        HStack(spacing: UIArea.info.gap(3)) {
            if isCreator {
                Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundStyle(color)
            }
            Text(label)
        }
        .font(.caption.weight(.medium))
        // The role in the text's own colour: a quiet tint says which.
        .foregroundStyle(.secondary)
        .padding(.horizontal, UIArea.info.gap(8))
        .padding(.vertical, 2)
        .background(color.opacity(0.14), in: Capsule())
    }
}
