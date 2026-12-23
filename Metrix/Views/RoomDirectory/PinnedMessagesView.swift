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

/// Displays a compact list of pinned messages for a room.
///
/// ``PinnedMessagesView`` fetches pinned messages via the Matrix service and renders
/// each one as a compact row with sender avatar, name, message preview, and timestamp.
/// It is used both in the toolbar capsule popover and inline in ``RoomInfoView``.
struct PinnedMessagesView: View {
    @Environment(\.matrixService) private var matrixService

    /// The Matrix room identifier to fetch pinned messages for.
    let roomId: String

    /// When `true`, wraps the content in its own `ScrollView`. Set to `false` when
    /// embedding inside another scrollable container (e.g. ``RoomInfoView``).
    var scrollable: Bool = true

    /// Called when a pinned message row is tapped. Passes the event ID so the
    /// caller can scroll the main timeline to that message.
    var onSelectMessage: ((String) -> Void)?

    @State private var pinnedMessages: [TimelineMessage]?

    var body: some View {
        Group {
            if let pinnedMessages {
                if pinnedMessages.isEmpty {
                    emptyState
                } else {
                    messageList(pinnedMessages)
                }
            } else {
                ProgressView()
                    .frame(width: 200, height: 80)
            }
        }
        .task(id: [roomId] + (matrixService.rooms.first { $0.id == roomId }?.pinnedEventIds ?? [])) {
            pinnedMessages = nil
            let messages = await matrixService.pinnedMessages(roomId: roomId)
            guard !Task.isCancelled else { return }
            pinnedMessages = messages
        }
    }

    // MARK: - Message List

    @ViewBuilder
    private func messageList(_ messages: [TimelineMessage]) -> some View {
        let content = VStack(spacing: 2) {
            ForEach(messages) { pinnedMessageRow($0) }
        }

        if scrollable {
            ScrollView {
                content
                    .padding(UIArea.search.gap(8))
            }
            .frame(width: 340)
            .frame(maxHeight: 400)
        } else {
            content
        }
    }

    // MARK: - Row

    @ViewBuilder
    private func pinnedMessageRow(_ message: TimelineMessage) -> some View {
        let content = HStack(alignment: .top, spacing: 8) {
            AvatarView(
                name: message.displayName,
                mxcURL: message.senderAvatarURL,
                size: UIArea.search.size(30),
                colorID: message.senderID
            )
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(message.displayName)
                        .fontWeight(.semibold)
                        .lineLimit(1)

                    Spacer()

                    Text(message.formattedTime)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(Self.previewText(for: message))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.horizontal, UIArea.search.gap(10))
        .padding(.vertical, UIArea.search.gap(8))
        .contentShape(.rect(cornerRadius: Radius.medium, style: .continuous))

        if let onSelectMessage {
            Button {
                onSelectMessage(message.eventID)
            } label: {
                content
            }
            .buttonStyle(HoverRowStyle())
        } else {
            content
        }
    }

    // MARK: - Preview Text

    /// Extracts plain display text from a pinned message, resolving HTML or
    /// Markdown formatting so mention links and other markup render as text.
    private static func previewText(for message: TimelineMessage) -> String {
        let detail = TimelineMessage.ReplyDetail(
            eventID: message.eventID,
            senderID: message.senderID,
            senderDisplayName: message.senderDisplayName,
            body: message.body,
            formattedBody: message.formattedBody
        )
        return ReplyPreviewBubble.replyPreviewText(detail)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        ContentUnavailableView(
            "No Pinned Messages",
            systemImage: "pin",
            description: Text("Messages pinned in this room are listed here.")
        )
        .frame(width: scrollable ? 300 : nil, height: 160)
    }
}

/// A row that lights up under the pointer, as a menu's does.
struct HoverRowStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? AnyShapeStyle(.fill.secondary)
                    : isHovered ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.clear),
                in: .rect(cornerRadius: Radius.medium, style: .continuous)
            )
            .onHover { isHovered = $0 }
    }
}

#Preview("With Messages") {
    PinnedMessagesView(roomId: "!design:matrix.org")
        .environment(\.matrixService, PreviewMatrixService())
}

#Preview("Empty") {
    PinnedMessagesView(roomId: "!hq:matrix.org")
        .environment(\.matrixService, PreviewMatrixService())
}
