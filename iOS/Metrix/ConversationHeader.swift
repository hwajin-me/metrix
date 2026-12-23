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
    // Large pictures need extra clearance below the status bar during a push.
    private var clearance: CGFloat { max(0, (avatarSize - 54) / 2) }
    /// What a picture larger than the usual one takes below it.
    private var extraDrop: CGFloat {
        guard AppearanceLayout.shared[LayoutFlag.headerPicture] else { return 0 }
        return clearance + max(0, (avatarSize - LayoutValue.headerPicture.standard) / 2)
    }
    @AppStorage(ConversationGround.Depth.key) private var depth = ConversationGround.Depth.standard
    @State private var measuredHeight: CGFloat?
    private var fadeLength: CGFloat { AppearanceLayout.shared[.fadeLength] }
    private var nameHeight: CGFloat { measuredHeight ?? initialHeight }

    func body(content: Content) -> some View {
        content
            .environment(\.timelineTopInset, nameHeight + extraDrop)
            .overlay(alignment: .top) {
                // The table extends under the status bar. Keep text out of the
                // controls even when the optional fade is completely off.
                ConversationGround(depth: depth)
                    .ignoresSafeArea(edges: verticalSizeClass == .compact ? [.top, .horizontal] : .top)
                    .frame(height: nameHeight + extraDrop)
                    .overlay(alignment: .bottom) {
                        ConversationHeaderFade()
                            .frame(height: fadeLength)
                            .offset(y: fadeLength)
                    }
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
                .frame(maxWidth: AppearanceLayout.shared[.titleWidth])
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
                            .frame(width: max(44, avatarSize), height: max(44, avatarSize))
                            .contentShape(.circle)
                    }
                        .buttonStyle(.plain)
                        .offset(y: Self.avatarDrop + clearance)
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
            if AppearanceLayout.shared[.titleChevron] {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.primary)
        .padding(.horizontal, UIArea.header.gap(12))
        .padding(.vertical, UIArea.header.gap(5))
        .frame(minWidth: 44)
        .glassEffect(AppearanceLayout.shared[.titleGlass] ? .regular.interactive() : .identity, in: .capsule)
    }
}

/// Keep the system glass clear by default. Only draw a scrim when requested.
struct ConversationHeaderFade: View {
    var body: some View {
        let strength = AppearanceLayout.shared[.headerFade]
        if strength > 0 {
            LinearGradient(colors: [Color(uiColor: .systemBackground), .clear],
                           startPoint: .top, endPoint: .bottom)
                .opacity(Double(strength))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
