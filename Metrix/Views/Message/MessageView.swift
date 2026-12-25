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

/// Reaction actions read this on demand. Moving a bubble during a scroll
/// should not invalidate either the message or its enclosing row.
final class BubbleAnchor {
    var frame: CGRect = .zero
}

/// Renders a single chat message row with avatar, sender name, bubble content,
/// reply context, reactions, and emoji picker. This is the full "chrome" wrapper
/// around ``MessageBubbleContent``.
///
/// For contexts that only need the bubble content without interactive chrome
/// (e.g. pinned messages, search results), use ``MessageBubbleContent`` directly.
struct MessageView: View {
    /// The timeline message to render.
    let message: TimelineMessage

    /// Whether this message is the last in a consecutive group from the same sender.
    /// Controls avatar visibility.
    var isLastInGroup: Bool = true

    /// Whether to display the sender's name above the bubble (for the first message in a group).
    var showSenderName: Bool = false

    /// Whether the replied-to message is immediately above this one in the
    /// timeline, allowing the reply preview bubble to be omitted.
    var replyIsAdjacentAbove: Bool = false
    var readerPreview: [String] = []
    var highlightsBubble = false

    /// Reports the bubble's global frame as it changes, so the enclosing row
    /// can anchor the reaction picker to the precise bubble (not the whole
    /// row, which would include the avatar gutter).
    var onBubbleFrameChange: ((CGRect) -> Void)? = nil

    /// Whether the reply-to message is adjacent above *and* on the same side
    /// (both incoming or both outgoing). Only in this case can we skip the
    /// preview bubble, since the user can see the original directly above.
    private var replyIsAdjacentSameSide: Bool {
        guard replyIsAdjacentAbove, let reply = message.replyDetail else { return false }
        let replyIsOutgoing = actions.currentUserID != nil
            && reply.senderID == actions.currentUserID
        return message.isOutgoing == replyIsOutgoing
    }

    @AppStorage(MessageBubbleStyle.key) private var bubbleStyle = MessageBubbleStyle.standard
    @Environment(\.timelineActions) private var actions
    @Environment(\.swipeOffset) private var swipeOffset
    @Environment(\.swipeIsLocked) private var swipeIsLocked
    @State private var bubbleAnchor = BubbleAnchor()
    #if os(iOS)
    @Environment(\.timelineMenuIsTheTables) private var tableMenu
    #endif

    private var layout: AppearanceLayout { .shared }

    var body: some View {
        bubbleContent
            // Above the name and the quote too, which belong to the bubble.
            #if os(macOS)
            .padding(.top, layout[.messageGap] - TimelineMetrics.messageSpacing)
            #else
            .padding(.top, layout[.messageGap])
            #endif
            .offset(x: swipeOffset)
            .frame(maxWidth: .infinity, alignment: message.isOutgoing ? .trailing : .leading)
            // One element per message for VoiceOver: who, what, when. Content
            // with controls of its own — a poll, a thread, a failed send — stays
            // a container so those controls remain reachable.
            .accessibilityElement(children: hasInteractiveContent ? .contain : .combine)
            .accessibilityLabel(accessibilityDescription)
            .accessibilityActions {
                if !message.isOutgoing && !actions.isOneToOne {
                    Button("Show Sender Profile") { actions.avatarDoubleTap(message) }
                }
            }
    }

    private var bridgeHasActions: Bool {
        guard message.kind != .redacted else { return false }
        switch message.bridgeStatus {
        case .failedRetriable: return true
        case .failedPermanent, .failedResent: return true
        default: return false
        }
    }

    private var hasInteractiveContent: Bool {
        message.kind == .audio || !readerPreview.isEmpty || message.poll != nil || message.location != nil || message.threadSummary != nil
            || bridgeHasActions || message.sendState != nil || !message.reactions.isEmpty
    }

    private var accessibilityDescription: String {
        var parts: [String] = [message.isOutgoing ? "You" : message.displayName]
        switch message.kind {
        case .image: parts.append("Image. \(message.body)")
        case .video: parts.append("Video. \(message.body)")
        case .audio: parts.append(message.mediaInfo?.isVoiceMessage == true ? "Voice message" : "Audio. \(message.body)")
        case .file: parts.append("File. \(message.body)")
        case .sticker: parts.append("Sticker. \(message.body)")
        case .poll: parts.append("Poll. \(message.body)")
        case .location: parts.append("Location. \(message.body)")
        default: parts.append(message.body)
        }
        if case .notSentYet = message.sendState { parts.append("Sending") }
        if message.isLive { parts.append("Not yet confirmed") }
        if case .sendingFailed(let reason) = message.sendState { parts.append("Not sent. " + reason) }
        if message.kind != .redacted {
            switch message.bridgeStatus {
            case .delivered: parts.append("Delivered to \(message.bridgeNetwork ?? "bridge")")
            case .pending: parts.append("Sent to server; awaiting bridge delivery")
            default: break
            }
        }
        if message.isEdited { parts.append("Edited") }
        if let reply = message.replyDetail, !reply.body.isEmpty {
            parts.append("In reply to \(reply.senderDisplayName ?? reply.senderID)")
        }
        if !message.reactions.isEmpty {
            let total = message.reactions.reduce(0) { $0 + $1.count }
            parts.append(total == 1 ? "1 reaction" : "\(total) reactions")
        }
        parts.append(message.timestamp.formatted(date: .omitted, time: .shortened))
        return parts.joined(separator: ". ")
    }

    // MARK: - Bubble Content

    /// The avatar, sender name, and message bubble — everything that slides
    /// right during a swipe-to-reply gesture.
    private var bubbleContent: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
            HStack(alignment: .bottom, spacing: layout[.pictureGap]) {
                if !message.isOutgoing, !actions.isOneToOne, layout[.picture] > 0 {
                    if isLastInGroup {
                        AvatarView(
                            name: message.displayName,
                            mxcURL: message.senderAvatarURL,
                            size: layout[.picture],
                            colorID: message.senderID
                        )
                        // Up to the screen's edge and the bubble, and tall
                        // enough for a finger, whatever the picture's size.
                        .contentShape(SenderPictureTarget(gap: layout[.pictureGap]))
                        .onTapGesture {
                            #if os(iOS)
                            // The touch that stops the list opens nothing.
                            guard !ScrollStop.justStopped else { return }
                            #endif
                            actions.avatarDoubleTap(message)
                        }
                    } else {
                        Spacer()
                            .frame(width: layout[.picture])
                    }
                }

                BubbleWidth(share: layout[.width]) { VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 1) {
                    if showSenderName && !message.isOutgoing && !actions.isOneToOne {
                        Text(MatrixName.short(message.displayName))
                            .scaledChromeFont(.caption1, weight: .medium)
                            .foregroundStyle(.secondary)
                            .padding(.leading, BubbleStyle.horizontalPadding)
                            .padding(.bottom, UIArea.message.gap(4))
                    }

                    if !replyIsAdjacentSameSide, let reply = message.replyDetail {
                        ReplyPreviewBubble(reply: reply)
                            .padding(.horizontal, UIArea.message.gap(4))
                            .padding(.vertical, UIArea.message.gap(4))
                    }

                    #if os(iOS)
                    if !message.reactions.isEmpty {
                        reactionBadges
                            .padding(.bottom, -6)
                            .zIndex(1)
                    }
                    #endif
                    messageBubble
                        .overlay(alignment: .bottomTrailing) {
                            if message.isLive {
                                Image(systemName: "clock")
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .accessibilityLabel("Not yet confirmed")
                                    .offset(x: 18, y: -2)
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            if message.isOutgoing, case .notSentYet = message.sendState {
                                Image(systemName: "clock")
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .accessibilityLabel("Waiting to send")
                                    .offset(x: -18, y: -2)
                                    .allowsHitTesting(false)
                            }
                        }

                    #if os(macOS)
                    if !message.reactions.isEmpty {
                        // Over the bubble's lower edge, which ties them to it.
                        reactionBadges
                            .padding(.horizontal, UIArea.message.gap(10))
                            .padding(.top, -6)
                            .zIndex(1)
                    }
                    #endif

                    bridgeDeliveryLabel

                    if let summary = message.threadSummary, !actions.inThread {
                        ThreadSummaryButton(summary: summary, isOutgoing: message.isOutgoing) {
                            actions.openThread(message.eventID)
                        }
                    }
                } }
            }
            if !readerPreview.isEmpty {
                SeenByLabel(userIds: readerPreview, profiles: actions.readerProfiles) {
                    actions.showReaders(message)
                }
                .padding(.leading, !message.isOutgoing && !actions.isOneToOne ? layout.pictureInset : 0)
            }
        }
    }

    @ViewBuilder
    private var bridgeDeliveryLabel: some View {
        if message.isOutgoing, message.kind != .redacted, let status = message.bridgeStatus {
            let network = message.bridgeNetwork ?? "bridge"
            VStack(alignment: .trailing, spacing: UIArea.message.gap(3)) {
                switch status {
                case .pending:
                    if message.sendState == nil || message.sendState == .sent {
                        Text("Sent to server")
                            .accessibilityLabel("Sent to server; awaiting bridge delivery")
                    }
                case .delivered:
                    Text("Delivered to \(network)")
                        .accessibilityLabel("Delivered to \(network)")
                case .failedRetriable(let reason):
                    Text("Not delivered to \(network): \(reason)").lineLimit(3)
                    HStack {
                        if message.kind == .text {
                            Button("Try Again") { actions.retrySend(message.id) }
                                .accessibilityLabel("Try sending this text again to \(network)")
                            Button("Copy") { actions.contextAction(.copy(message.body)) }
                        }
                        Button("Delete") { actions.contextAction(.delete(message)) }
                            .accessibilityLabel("Delete undelivered message")
                    }
                case .failedResent(let reason):
                    Text("Not delivered to \(network): \(reason). Sent again").lineLimit(3)
                    Button("Delete") { actions.contextAction(.delete(message)) }
                case .failedPermanent(let reason):
                    Text("Not delivered to \(network): \(reason)").lineLimit(3)
                    HStack {
                        Button("Delete") { actions.contextAction(.delete(message)) }
                            .accessibilityLabel("Delete undelivered message")
                        Button("Copy") { actions.contextAction(.copy(message.body)) }
                            .accessibilityLabel("Copy undelivered message")
                    }
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private var reactionBadges: some View {
        MessageReactionBadges(
            reactions: message.reactions,
            onToggle: { key in actions.toggleReaction(message.eventID, key) }
        )
    }

    // MARK: - Message Bubble

    /// The main message bubble with reaction badges, swipe action, and
    /// geometry tracking.
    private var messageBubble: some View {
        MessageBubbleContent(
            message: message,
            onPresentReactionPicker: {
                presentReactionPickerForBubble()
            }
        )
        .environment(\.bubbleEndsRun, isLastInGroup)
        .messageHighlight(highlightsBubble)
        .overlay(alignment: .leading) {
            if swipeOffset > 0 {
                swipeActionBar
                    .opacity(min(swipeOffset / 60, 1.0))
                    .offset(x: -swipeOffset)
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            #if os(iOS)
            // The table resolves its menu anchor on demand. Publishing every
            // cell's global rect during a drag invalidates the entire row.
            if tableMenu { return .zero }
            #endif
            return proxy.frame(in: .global)
        } action: { newFrame in
            bubbleAnchor.frame = newFrame
            // Keep an open reaction picker anchored to this bubble across
            // layout changes (the timeline ignores this unless this message's
            // picker is currently open).
            actions.updateReactionPickerFrame(message.eventID, newFrame)
            // Report the precise bubble frame up so the row can present the
            // context-menu picker against the bubble, not the whole row.
            onBubbleFrameChange?(newFrame)
        }
        .onLongPressOnMac {
            presentReactionPickerForBubble()
        }
    }

    // MARK: - Reaction Picker

    /// Presents the reaction picker overlay for this message's bubble.
    private func presentReactionPickerForBubble() {
        actions.presentReactionPicker(message.eventID, bubbleAnchor.frame, message.isOutgoing)
    }

    // MARK: - Swipe Action Bar

    /// Reply button revealed behind the bubble during a swipe-to-reply gesture.
    /// Placed as an overlay on `MessageBubbleContent` so the arrow aligns with
    /// the bubble's actual leading edge regardless of message width.
    private var swipeActionBar: some View {
        let longSwipeProgress = max(0, min((swipeOffset - 100) / 20, 1.0))
        let replyScale = 1.0 + longSwipeProgress * 0.8

        return Button("Reply", systemImage: "arrowshape.turn.up.left.fill") {
            actions.reply(message)
        }
        .labelStyle(.iconOnly)
        .scaleEffect(replyScale)
        .font(.title3)
        .foregroundStyle(longSwipeProgress > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        .buttonStyle(.plain)
        .allowsHitTesting(swipeIsLocked)
    }

}

// MARK: - Previews

#Preview("Conversation") {
    VStack(spacing: 2) {
        MessageView(
            message: TimelineMessage(
                id: "1",
                senderID: "@alice:matrix.org",
                senderDisplayName: "Alice",
                body: "Hey, check out **this link**: https://matrix.org",
                timestamp: .now.addingTimeInterval(-120),
                isOutgoing: false
            ),
            showSenderName: true
        )
        MessageView(
            message: TimelineMessage(
                id: "1b",
                senderID: "@alice:matrix.org",
                senderDisplayName: "Alice",
                body: "It supports *italic*, **bold**, and `code`!",
                timestamp: .now.addingTimeInterval(-110),
                isOutgoing: false,
                reactions: [
                    .init(
                        key: "\u{2764}\u{FE0F}", count: 1,
                        senderIDs: ["@me:matrix.org"],
                        highlightedByCurrentUser: true
                    ),
                    .init(
                        key: "🤖", count: 1,
                        senderIDs: ["@bob:matrix.org"],
                        highlightedByCurrentUser: false
                    ),
                    .init(
                        key: "🦞", count: 1,
                        senderIDs: ["@bob:matrix.org"],
                        highlightedByCurrentUser: false
                    ),
                    .init(
                        key: "🤡", count: 1,
                        senderIDs: ["@bob:matrix.org"],
                        highlightedByCurrentUser: false
                    )
                ]
            )
        )
        MessageView(
            message: TimelineMessage(
                id: "1c",
                senderID: "@alice:matrix.org",
                senderDisplayName: "Alice",
                body: "",
                formattedBody: "<blockquote>Per your email:\n<blockquote>When is the schedule release date?</blockquote>\n</blockquote>\nTuesday",
                timestamp: .now.addingTimeInterval(-100),
                isOutgoing: false,
                reactions: [],
            ),
        )
        MessageView(
            message: TimelineMessage(
                id: "2",
                senderID: "@me:matrix.org",
                body: "Nice \u{2014} I'll take a look.",
                timestamp: .now.addingTimeInterval(-60),
                isOutgoing: true,
                reactions: [
                    .init(
                        key: "\u{1F44D}", count: 2,
                        senderIDs: ["@alice:matrix.org", "@bob:matrix.org"],
                        highlightedByCurrentUser: false
                    ),
                    .init(
                        key: "\u{2764}\u{FE0F}", count: 1,
                        senderIDs: ["@alice:matrix.org"],
                        highlightedByCurrentUser: false
                    ),
                    .init(
                        key: "\u{1F389}", count: 1,
                        senderIDs: ["@me:matrix.org"],
                        highlightedByCurrentUser: true
                    )
                ],
                replyDetail: .init(
                    eventID: "1",
                    senderID: "@alice:matrix.org",
                    senderDisplayName: "Alice",
                    body: "Hey, check out **this link**: https://matrix.org"
                )
            )
        )
        MessageView(
            message: TimelineMessage(
                id: "3",
                senderID: "@bob:matrix.org",
                senderDisplayName: "Bob",
                body: "Hey @me:matrix.org, can you review the PR when you get a chance?",
                timestamp: .now.addingTimeInterval(-30),
                isOutgoing: false,
                isHighlighted: true,
                replyDetail: .init(
                    eventID: "2",
                    senderID: "@me:matrix.org",
                    senderDisplayName: "Me",
                    body: "Nice \u{2014} I'll take a look."
                )
            ),
            showSenderName: true
        )
        MessageView(
            message: TimelineMessage(
                id: "4",
                senderID: "@me:matrix.org",
                body: "Sure. It's up on [GitHub](https://github.com).",
                timestamp: .now.addingTimeInterval(-20),
                isOutgoing: true,
                reactions: [],
                replyDetail: nil
            )
        )
        MessageView(
            message: TimelineMessage(
                id: "5",
                senderID: "@alice:matrix.org",
                body: "> Sure. It's up on GitHub.\nWhich project?",
                formattedBody: "<blockquote>Sure. It's up on GitHub.</blockquote>\nWhich project?",
                timestamp: .now.addingTimeInterval(-10),
                isOutgoing: false,
                reactions: [],
                replyDetail: nil
            )
        )
    }
    .environment(\.timelineActions, TimelineActions(currentUserID: "@me:matrix.org"))
    .padding()
    .frame(width: 500)
}

#Preview("Image Message") {
    VStack(spacing: 6) {
        MessageView(
            message: TimelineMessage(
                id: "img1", senderID: "@alice:matrix.org", senderDisplayName: "Alice",
                body: "Image", timestamp: .now, isOutgoing: false, kind: .image,
                mediaInfo: .init(
                    mxcURL: "mxc://matrix.org/example",
                    filename: "photo.jpg",
                    mimetype: "image/jpeg",
                    width: 800, height: 600
                )
            ),
            showSenderName: true
        )
        MessageView(
            message: TimelineMessage(
                id: "img2", senderID: "@me:matrix.org",
                body: "Check this out", timestamp: .now, isOutgoing: true, kind: .image,
                mediaInfo: .init(
                    mxcURL: "mxc://matrix.org/example2",
                    filename: "screenshot.png",
                    mimetype: "image/png",
                    width: 400, height: 700,
                    caption: "Check this out"
                )
            )
        )
    }
    .padding()
    .frame(width: 500)
}

#Preview("Emoji-Only Messages") {
    VStack(spacing: 2) {
        MessageView(
            message: TimelineMessage(
                id: "e1", senderID: "@alice:matrix.org", senderDisplayName: "Alice",
                body: "\u{1F44B}", timestamp: .now.addingTimeInterval(-60), isOutgoing: false
            ),
            showSenderName: true
        )
        MessageView(
            message: TimelineMessage(
                id: "e2", senderID: "@me:matrix.org",
                body: "\u{2764}\u{FE0F}\u{1F525}\u{1F389}", timestamp: .now.addingTimeInterval(-30), isOutgoing: true
            )
        )
        MessageView(
            message: TimelineMessage(
                id: "e3", senderID: "@bob:matrix.org", senderDisplayName: "Bob",
                body: "\u{1F602}\u{1F602}\u{1F602}\u{1F602}\u{1F602}", timestamp: .now, isOutgoing: false
            ),
            showSenderName: true
        )
        MessageView(
            message: TimelineMessage(
                id: "e4", senderID: "@alice:matrix.org", senderDisplayName: "Alice",
                body: "Hello \u{1F44B}", timestamp: .now, isOutgoing: false
            ),
            showSenderName: true
        )
    }
    .padding()
    .frame(width: 500)
}

#Preview("Special Types") {
    VStack(spacing: 6) {
        MessageView(
            message: TimelineMessage(
                id: "d1", senderID: "@mod:matrix.org", senderDisplayName: "Moderator",
                body: "This message was deleted", timestamp: .now, isOutgoing: false, kind: .redacted
            ),
            showSenderName: true
        )
        MessageView(
            message: TimelineMessage(
                id: "e1", senderID: "@bob:matrix.org", senderDisplayName: "Bob",
                body: "Waiting for encryption key", timestamp: .now, isOutgoing: false, kind: .encrypted
            ),
            showSenderName: true
        )
        MessageView(
            message: TimelineMessage(
                id: "v1", senderID: "@alice:matrix.org", senderDisplayName: "Alice",
                body: "vacation.mp4", timestamp: .now, isOutgoing: false, kind: .video,
                mediaInfo: .init(
                    mxcURL: "mxc://matrix.org/video1",
                    filename: "vacation.mp4",
                    mimetype: "video/mp4",
                    width: 1920, height: 1080,
                    duration: 127
                )
            ),
            showSenderName: true
        )
        MessageView(
            message: TimelineMessage(
                id: "a1", senderID: "@bob:matrix.org", senderDisplayName: "Bob",
                body: "voice-note.ogg", timestamp: .now, isOutgoing: false, kind: .audio,
                mediaInfo: .init(
                    mxcURL: "mxc://matrix.org/audio1",
                    filename: "voice-note.ogg",
                    mimetype: "audio/ogg",
                    size: 245_000,
                    duration: 42
                )
            ),
            showSenderName: true
        )
        MessageView(
            message: TimelineMessage(
                id: "a2", senderID: "@me:matrix.org",
                body: "podcast-clip.mp3", timestamp: .now, isOutgoing: true, kind: .audio,
                mediaInfo: .init(
                    mxcURL: "mxc://matrix.org/audio2",
                    filename: "podcast-clip.mp3",
                    mimetype: "audio/mpeg",
                    size: 3_200_000,
                    duration: 185
                )
            )
        )
        MessageView(
            message: TimelineMessage(
                id: "f1", senderID: "@me:matrix.org",
                body: "File", timestamp: .now, isOutgoing: true, kind: .file
            )
        )
        MessageView(
            message: TimelineMessage(
                id: "em1", senderID: "@alice:matrix.org", senderDisplayName: "Alice",
                body: "waves hello", timestamp: .now, isOutgoing: false, kind: .emote
            ),
            showSenderName: true
        )
    }
    .padding()
    .frame(width: 500)
}
