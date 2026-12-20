// Copyright 2026 Denis Florent Media Group SRL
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

extension View {
    /// The title of a conversation as Messages has it: the picture in the
    /// bar, and the name under it, both opening the conversation's info.
    func conversationHeader(for room: RoomSummary, onAvatar: @escaping () -> Void, onTap: @escaping () -> Void) -> some View {
        modifier(ConversationHeader(room: room, onAvatar: onAvatar, onTap: onTap))
    }
}

private struct ConversationHeader: ViewModifier {
    let room: RoomSummary
    let onAvatar: () -> Void
    let onTap: () -> Void

    /// How far the name reaches into the conversation.
    @ScaledMetric(relativeTo: .footnote) private var initialHeight: CGFloat = 44
    @State private var measuredHeight: CGFloat?
    private var nameHeight: CGFloat { measuredHeight ?? initialHeight }

    func body(content: Content) -> some View {
        content
            .environment(\.timelineTopInset, nameHeight)
            .overlay(alignment: .top) {
                Button(action: onTap) {
                    HStack(spacing: 3) {
                        ContactNameText(room: room)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 280)
                .accessibilityHint("Shows the conversation\u{2019}s info")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationTitle(room.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Button(action: onAvatar) { ContactAvatarView(room: room, size: 44) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(room.isOneToOne ? "Show profile" : "Conversation info")
                }
            }
    }
}
