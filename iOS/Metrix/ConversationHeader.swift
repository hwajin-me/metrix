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
    @ScaledMetric(relativeTo: .footnote) private var initialHeight: CGFloat = 32
    /// The picture reaches below the bar, as in Messages, and the name sits
    /// just under it in small type, on nothing but the fade of the bar.
    private static let avatarSize: CGFloat = 40
    private static let avatarDrop: CGFloat = 4
    private static let nameLift: CGFloat = 2
    @State private var measuredHeight: CGFloat?
    private var nameHeight: CGFloat { measuredHeight ?? initialHeight }

    func body(content: Content) -> some View {
        content
            .environment(\.timelineTopInset, nameHeight)
            // The bar's fade reaches down behind the name, so it reads over
            // the conversation without a plate of its own.
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(.background)
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.45),
                                                 .init(color: .clear, location: 1)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(height: nameHeight + Self.avatarDrop + 10)
                    .ignoresSafeArea(edges: .top)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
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
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(minWidth: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 280)
                .accessibilityHint("Shows the conversation\u{2019}s info")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
                .offset(y: Self.avatarDrop - Self.nameLift)
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationTitle(room.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Button(action: onAvatar) { ContactAvatarView(room: room, size: Self.avatarSize) }
                        .buttonStyle(.plain)
                        .offset(y: Self.avatarDrop)
                        .accessibilityLabel(room.isOneToOne ? "Show profile" : "Conversation info")
                }
            }
    }
}
