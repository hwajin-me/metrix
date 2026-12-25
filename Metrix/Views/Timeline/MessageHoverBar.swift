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

#if os(macOS)
import RelayInterface
import SwiftUI

/// The actions used most, over the message under the pointer. Everything here
/// is in the context menu too, which keyboard and VoiceOver users have.
struct MessageHoverBar: ViewModifier {
    let message: TimelineMessage
    let actions: TimelineActions
    let bubble: () -> CGRect
    @State private var isHovering = false
    /// Taken as the pointer arrives: using one moves it to the front, and the
    /// next click would land on another.
    @State private var quickEmoji: [String] = []

    func body(content: Content) -> some View {
        content
            .contentShape(.rect)
            .onHover { inside in
                if inside, !isHovering { quickEmoji = Array(RecentEmojiStore.shared.recentEmoji.prefix(3)) }
                isHovering = inside
            }
            // On the side the bubble is not.
            .overlay(alignment: message.isOutgoing ? .topLeading : .topTrailing) {
                if isHovering { bar }
            }
    }

    @ViewBuilder
    private var bar: some View {
        let entries = TimelineMessageContextMenu.entries(for: message, permissions: actions.permissions, inThread: actions.inThread)
        if entries.contains(.reply) || entries.contains(.addReaction) {
            HStack(spacing: 2) {
                if entries.contains(.addReaction) {
                    ForEach(quickEmoji, id: \.self) { emoji in
                        button("React with \(emoji)") {
                            RecentEmojiStore.shared.recordUsage(emoji)
                            actions.toggleReaction(message.eventID, emoji)
                        } label: {
                            Text(emoji)
                        }
                    }
                    button("Add Reaction") {
                        actions.presentReactionPicker(message.eventID, bubble(), message.isOutgoing)
                    } label: {
                        Image(systemName: "face.smiling")
                    }
                }
                if entries.contains(.reply) {
                    button("Reply") { actions.contextAction(.reply(message)) } label: {
                        Image(systemName: "arrowshape.turn.up.left")
                    }
                }
                if entries.contains(.replyInThread) {
                    button("Reply in Thread") { actions.contextAction(.replyInThread(message)) } label: {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                    }
                }
                if entries.contains(.edit) {
                    button("Edit Message") { actions.contextAction(.edit(message)) } label: {
                        Image(systemName: "pencil")
                    }
                }
            }
            .padding(.horizontal, 4)
            .background(.regularMaterial, in: .capsule)
            .overlay(Capsule().strokeBorder(.separator))
        }
    }

    private func button(_ title: LocalizedStringKey, action: @escaping () -> Void,
                        @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            label().frame(width: 24, height: 22).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}
#endif
