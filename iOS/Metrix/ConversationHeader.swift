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
    func conversationHeader(for room: RoomSummary, onTap: @escaping () -> Void) -> some View {
        modifier(ConversationHeader(room: room, onTap: onTap))
    }
}

private struct ConversationHeader: ViewModifier {
    let room: RoomSummary
    let onTap: () -> Void

    /// How far the name reaches into the conversation.
    @State private var nameHeight: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.timelineTopInset, nameHeight)
            .overlay(alignment: .top) {
                // A fixed height would not reach up into the safe area.
                Color.clear.frame(height: nameHeight + 8).background { fade }.allowsHitTesting(false)
            }
            .overlay(alignment: .top) {
                Button(action: onTap) {
                    HStack(spacing: 3) {
                        ContactNameText(room: room)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                .frame(maxWidth: 240)
                .accessibilityHint("Shows the conversation\u{2019}s info")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { nameHeight = $0 }
            }
            .navigationTitle(room.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Button(action: onTap) { ContactAvatarView(room: room, size: 44) }
                        .buttonStyle(.plain)
                        .accessibilityHidden(true)
                }
            }
    }

    /// The conversation fades out under the bar, where the system's own edge
    /// effect cannot be had: the table is upside down.
    private var fade: some View {
        Rectangle()
            .fill(.background)
            .mask {
                LinearGradient(
                    stops: [.init(color: .black.opacity(0.95), location: 0), .init(color: .black.opacity(0.8), location: 0.5),
                            .init(color: .clear, location: 1)],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
    }
}
