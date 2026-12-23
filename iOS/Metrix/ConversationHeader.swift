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
    /// just under it on a capsule of glass that touches it.
    private var avatarSize: CGFloat {
        let size = AppearanceLayout.shared[LayoutValue.headerPicture]
        // A phone on its side has a low bar and little room under it.
        return verticalSizeClass == .compact ? min(size, LayoutValue.headerPicture.standard) : size
    }
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private static let avatarDrop: CGFloat = 5
    /// What a picture larger than the usual one takes below it.
    private var extraDrop: CGFloat {
        guard AppearanceLayout.shared[LayoutFlag.headerPicture] else { return 0 }
        return max(0, (avatarSize - LayoutValue.headerPicture.standard) / 2)
    }
    @State private var measuredHeight: CGFloat?
    private var nameHeight: CGFloat { measuredHeight ?? initialHeight }

    func body(content: Content) -> some View {
        content
            .environment(\.timelineTopInset, nameHeight + extraDrop)
            // Messages blur away under the bar and the name, as in Messages,
            // instead of ending at an edge.
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black.opacity(0.95), location: 0.7),
                                                 .init(color: .clear, location: 1)],
                                         startPoint: .top, endPoint: .bottom))
                    // In this order it reaches up under the bar and the
                    // status bar too, and to the sides of a phone on its side.
                    .ignoresSafeArea(edges: verticalSizeClass == .compact ? [.top, .horizontal] : .top)
                    .frame(height: nameHeight + Self.avatarDrop + extraDrop)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .top) {
                Button(action: onTap) {
                    ConversationNamePill(room: room)
                    .frame(minHeight: 44, alignment: .top)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 280)
                .accessibilityHint("Shows the conversation\u{2019}s info")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
                .offset(y: Self.avatarDrop - 3 + extraDrop)
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationTitle(room.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if AppearanceLayout.shared[.headerPicture] { Button(action: onAvatar) {
                        // Solid behind: messages pass under it.
                        ContactAvatarView(room: room, size: avatarSize)
                            .background(Color(uiColor: .systemBackground), in: .circle)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.circle)
                    }
                        .buttonStyle(.plain)
                        .offset(y: Self.avatarDrop)
                        .accessibilityLabel(room.isOneToOne ? "Show profile" : "Conversation info")
                    } else {
                        // Not the title, which the name under the bar already is.
                        Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                    }
                }
            }
    }
}

/// The name under the picture, on glass. Settings shows it too.
struct ConversationNamePill: View {
    let room: RoomSummary

    var body: some View {
        HStack(spacing: UIArea.header.gap(3)) {
            ContactNameText(room: room)
                .lineLimit(1)
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.primary)
        .padding(.horizontal, UIArea.header.gap(12))
        .padding(.vertical, UIArea.header.gap(5))
        .frame(minWidth: 44)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}
