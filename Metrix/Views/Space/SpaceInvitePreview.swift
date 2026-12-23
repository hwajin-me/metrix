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

/// A centered preview view for space invitations showing metadata and accept/decline buttons.
struct SpaceInvitePreview: View {
    let invite: RoomSummary
    let onAccept: () -> Void
    let onDecline: () -> Void

    var body: some View {
        VStack(spacing: UIArea.spaces.gap(24)) {
            AvatarView(
                name: invite.name, mxcURL: invite.avatarURL, size: UIArea.spaces.size(112),
                shape: AnyShape(.rect(cornerRadius: Radius.scaled(30), style: .continuous)), symbol: invite.avatarSymbol
            )

            VStack(spacing: UIArea.spaces.gap(6)) {
                Text(invite.name)
                    .font(.largeTitle.bold())
                    .multilineTextAlignment(.center)

                Text(invite.inviterName.map { "\($0) invited you to this space" } ?? "You are invited to this space")
                    .font(.title3)
                    .foregroundStyle(.secondary)

                if let topic = invite.topic, !topic.isEmpty {
                    Text(topic)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .padding(.top, UIArea.spaces.gap(6))
                }
            }
            .frame(maxWidth: 440)

            HStack(spacing: UIArea.spaces.gap(12)) {
                Button("Decline", role: .destructive, action: onDecline)
                    .buttonStyle(.bordered)
                Button("Accept", action: onAccept)
                    .buttonStyle(.borderedProminent)
            }
            .buttonBorderShape(.capsule)
            .controlSize(.extraLarge)
        }
        .padding(UIArea.spaces.gap(24))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
