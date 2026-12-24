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
import AppKit
#else
import UIKit
#endif
import RelayInterface
import SwiftUI

/// Renders the inner content of a message bubble, dispatching to the appropriate
/// content variant based on the message kind. This view applies bubble styling
/// (background, shape, padding) consistently across all message types.
///
/// ``MessageBubbleContent`` is the reusable core of message rendering. It can be
/// composed into ``MessageView`` (which adds avatar, sender name, reactions, and
/// interactive chrome) or used standalone in contexts like ``PinnedMessagesView``
/// where only the bubble content is needed.
struct MessageBubbleContent: View {
    /// The timeline message to render.
    let message: TimelineMessage

    /// Called to present the emoji reaction picker from within rich text context menus.
    var onPresentReactionPicker: (() -> Void)?

    @AppStorage(MessageBubbleStyle.key) private var bubbleStyle = MessageBubbleStyle.standard
    @Environment(\.timelineActions) private var actions

    @AppStorage("chat.tracking") private var tracking = 0.0
    @AppStorage("chat.leading") private var leading = 0.0
    @State private var pendingIsStale = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: UIArea.message.gap(4)) {
            content
            if message.isOutgoing {
                if case .sendingFailed = message.sendState {
                    sendFailedLabel
                } else if case .notSentYet = message.sendState {
                    if let progress = message.uploadProgress,
                       [.image, .sticker, .video, .audio, .file].contains(message.kind) {
                        ProgressView(value: min(max(progress, 0), 1))
                            .progressViewStyle(.linear)
                            .frame(maxWidth: 180)
                            .accessibilityLabel("Uploading")
                            .transaction { if reduceMotion { $0.animation = nil } }
                    }
                    if pendingIsStale {
                        HStack(spacing: UIArea.message.gap(8)) {
                            Text("Still sending…")
                                .foregroundStyle(.secondary)
                            Button("Cancel") { actions.cancelSend(message.id) }
                                .buttonStyle(.inlineLink)
                        }
                        .font(.caption2)
                    }
                }
            }
        }
        .task(id: message.id + String(describing: message.sendState)) {
            pendingIsStale = false
            guard message.isOutgoing, case .notSentYet = message.sendState else { return }
            let delay = max(0, 10 - Date().timeIntervalSince(message.timestamp))
            do {
                try await Task.sleep(for: .seconds(delay))
                pendingIsStale = true
            } catch { }
        }
    }

    // MARK: - Content Dispatch

    @ViewBuilder
    private var content: some View {
        if message.kind == .image || message.kind == .sticker, message.mediaInfo != nil {
            imageContent
        } else if message.kind == .poll, let poll = message.poll {
            PollMessageView(message: message, poll: poll)
        } else if message.kind == .location, let location = message.location {
            LocationMessageView(message: message, location: location)
        } else if message.kind == .video, message.mediaInfo != nil {
            videoContent
        } else if message.kind == .audio, message.mediaInfo != nil {
            audioContent
        } else if message.kind == .file, message.mediaInfo != nil {
            fileContent
        } else if message.kind == .emote {
            emoteContent
        } else if message.isSpecialType {
            specialContent
        } else if isEmojiOnly {
            emojiOnlyContent
        } else {
            textContent
        }
    }

    // MARK: - Text Content

    @Environment(\.bubbleEndsRun) private var bubbleEndsRun

    private var style: BubbleStyle {
        .message(for: message, style: bubbleStyle)
    }

    @ViewBuilder
    private func messageText(_ body: NSAttributedString) -> some View {
        #if os(iOS)
        // A single plain run needs neither UITextView's selection machinery
        // nor a second TextKit layout stack. Preserve rich text and links.
        if let font = plainFont(body) {
            Text(verbatim: body.string)
                .font(Font(font))
                .tracking(tracking).lineSpacing(leading)
                .foregroundStyle(Color(uiColor: style.usesWhiteText ? .white : .label))
                .fixedSize(horizontal: false, vertical: true)
        } else {
            richText(body)
        }
        #else
        richText(body)
        #endif
    }

    #if os(iOS)
    private func plainFont(_ body: NSAttributedString) -> UIFont? {
        guard body.length > 0, message.highlightKeywords.isEmpty,
              message.highlightedMentionUserId == nil else { return nil }
        var range = NSRange()
        let attributes = body.attributes(at: 0, effectiveRange: &range)
        guard range.length == body.length, attributes.count == 1 else { return nil }
        return attributes[.font] as? UIFont
    }
    #endif

    private func richText(_ body: NSAttributedString) -> some View {
        MessageTextView(
            attributedString: ChatTypography.styled(body, tracking: tracking, leading: leading),
            isOutgoing: style.usesWhiteText,
            onUserTap: { actions.userTap($0) },
            onRoomTap: actions.roomTap,
            contextMessage: onPresentReactionPicker != nil ? message : nil,
            onMessageContextAction: { actions.contextAction($0) },
            onPresentReactionPicker: onPresentReactionPicker,
            permissions: actions.permissions,
            inThread: actions.inThread,
            highlightedUserId: message.highlightedMentionUserId,
            highlightKeywords: message.highlightKeywords
        )
    }

    private var textContent: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
            VStack(alignment: .leading, spacing: UIArea.message.gap(4)) {
                messageText(parsedBody)
            }
            .modifier(BubbleSurface(fill: style.backgroundColor, outgoing: message.isOutgoing,
                                    glass: bubbleStyle == .glass, endsRun: bubbleEndsRun,
                                    customColor: bubbleStyle.drawsBubble && !bubbleStyle.isSenderColored,
                                    drawsBubble: bubbleStyle.drawsBubble))

            if message.isEdited {
                Text("edited")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, BubbleStyle.horizontalPadding)
            }
        }
    }

    /// Queue failure copy avoids promising recovery that may be suspended.
    private var sendFailedLabel: some View {
        let display = SendStateDisplay.failure(
            kind: message.sendFailureKind, recoverable: message.isSendFailureRecoverable, reason: {
                if case .sendingFailed(let reason) = message.sendState { return reason }; return nil
            }(), isText: message.kind == .text
        )
        return VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: UIArea.message.gap(4)) {
            Label(display.label, systemImage: "exclamationmark.circle")
                .lineLimit(3)
                .foregroundStyle(.red)
            HStack(spacing: UIArea.message.gap(8)) {
                if let retry = display.retryTitle {
                    Button(retry) { actions.retrySend(message.id) }
                }
                Button("Delete", role: .destructive) { actions.cancelSend(message.id) }
                if display.canCopy {
                    Button("Copy Text") { actions.contextAction(.copy(message.body)) }
                }
            }
            .buttonStyle(.inlineLink)
        }
        .font(.caption2)
        .padding(.horizontal, BubbleStyle.horizontalPadding)
    }

    // MARK: - Image Content

    private var imageContent: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
            ImageMessageView(message: message)
                .clipShape(BubbleStyle.shape)

        }
    }

    // MARK: - Video Content

    private var videoContent: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
            VideoMessageView(message: message)
                .clipShape(BubbleStyle.shape)

        }
    }

    // MARK: - Audio Content

    private var audioContent: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
            AudioMessageView(message: message)
                .clipShape(BubbleStyle.shape)

        }
    }

    // MARK: - File Content

    private var fileContent: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
            FileMessageView(message: message)
                .clipShape(BubbleStyle.shape)

        }
    }

    // MARK: - Emoji-Only Content

    /// Whether this text message contains only emoji (up to a reasonable count
    /// for large display).
    private var isEmojiOnly: Bool {
        message.kind == .text
            && message.formattedBody == nil
            && message.body.isEmojiOnly
            && message.body.emojiCount <= 8
    }

    private var emojiOnlyContent: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
            Text(message.body)
                .font(.system(size: message.body.emojiCount <= 3 ? 72 : 48))

        }
    }

    // MARK: - Emote Content

    private var emoteContent: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
            MessageTextView(
                attributedString: ChatTypography.styled(emoteParsedBody, tracking: tracking, leading: leading),
                isOutgoing: false,
                onUserTap: { actions.userTap($0) },
                onRoomTap: actions.roomTap,
                contextMessage: onPresentReactionPicker != nil ? message : nil,
                onMessageContextAction: { actions.contextAction($0) },
                onPresentReactionPicker: onPresentReactionPicker,
                permissions: actions.permissions,
                inThread: actions.inThread,
                highlightedUserId: message.highlightedMentionUserId,
                highlightKeywords: message.highlightKeywords
            )
            .modifier(BubbleSurface(fill: BubbleStyle.emote.backgroundColor, outgoing: false, glass: bubbleStyle == .glass))

        }
    }

    // MARK: - Special Content (redacted, encrypted, file, etc.)

    private var specialContent: some View {
        let specialStyle = BubbleStyle.special(kind: message.kind)
        return VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
            Label {
                Text(message.body)
                    .font(.callout)
            } icon: {
                Image(systemName: iconForKind)
                    .font(.callout)
            }
            .foregroundStyle(specialStyle.foregroundStyle)
            .modifier(BubbleSurface(fill: specialStyle.backgroundColor, outgoing: false, glass: bubbleStyle == .glass))

        }
    }

    private var iconForKind: String {
        switch message.kind {
        case .image: "photo"
        case .video: "play.rectangle"
        case .audio: "waveform"
        case .file: "doc"
        case .location: "location"
        case .sticker: "face.smiling"
        case .poll: "chart.bar"
        case .redacted: "trash"
        case .encrypted: "lock.fill"
        case .other: "questionmark.circle"
        default: "bubble.left"
        }
    }

    // MARK: - Body Parsing (HTML -> Markdown fallback)

    /// The parsed message body as an `NSAttributedString`. Prefers `formatted_body`
    /// (HTML) when available, falling back to inline Markdown parsing of `body`.
    private var parsedBody: NSAttributedString {
        if let html = message.formattedBody {
            let cached = Self.htmlCache.value(forKey: html) {
                NSAttributedString(matrixHTML: html)
            }
            if let result = cached { return result }
        }
        return Self.markdownCache.value(forKey: message.body) {
            NSAttributedString(matrixMarkdown: message.body)
        }
    }

    /// The parsed emote body as an `NSAttributedString`. Prepends an italic
    /// display name. Prefers `formatted_body` (HTML) when available.
    private var emoteParsedBody: NSAttributedString {
        if let html = message.formattedBody {
            let cacheKey = "\(message.displayName)\0\(html)"
            let cached = Self.emoteHtmlCache.value(forKey: cacheKey) {
                guard let parsed = NSAttributedString(matrixHTML: html) else { return nil }
                let emoteResult = NSMutableAttributedString()
                let nameFont = MessageTextScale.baseFont
                let italicFont = nameFont.adding(.italic)
                emoteResult.append(NSAttributedString(
                    string: "*\(message.displayName)* ",
                    attributes: [.font: italicFont]
                ))
                emoteResult.append(parsed)
                return emoteResult
            }
            if let result = cached { return result }
        }
        // Markdown fallback with italic name prefix.
        let nameFont = MessageTextScale.baseFont
        let italicFont = nameFont.adding(.italic)
        let result = NSMutableAttributedString(
            string: "*\(message.displayName)* ",
            attributes: [.font: italicFont]
        )
        result.append(NSAttributedString(matrixMarkdown: message.body))
        return result
    }
}
// MARK: - Previews

#Preview("Text") {
    VStack(spacing: 6) {
        MessageBubbleContent(
            message: TimelineMessage(
                id: "1", senderID: "@alice:matrix.org", senderDisplayName: "Alice",
                body: "Hey, how's the project going?",
                timestamp: .now, isOutgoing: false
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "2", senderID: "@me:matrix.org",
                body: "Going well! Just pushed a fix.",
                timestamp: .now, isOutgoing: true
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "3", senderID: "@me:matrix.org",
                body: "This one was edited",
                timestamp: .now, isOutgoing: true, isEdited: true
            )
        )
    }
    .environment(\.timelineActions, TimelineActions(currentUserID: "@me:matrix.org"))
    .padding()
    .frame(width: 450)
}

#Preview("Send Failures") {
    VStack(spacing: 6) {
        MessageBubbleContent(
            message: TimelineMessage(
                id: "1", senderID: "@me:matrix.org",
                body: "This text failed to send",
                timestamp: .now, isOutgoing: true,
                sendState: .sendingFailed("Generic API error")
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "2", senderID: "@me:matrix.org",
                body: "Image", timestamp: .now, isOutgoing: true, kind: .image,
                mediaInfo: .init(
                    mxcURL: "mxc://matrix.org/example",
                    filename: "photo.jpg", mimetype: "image/jpeg",
                    width: 800, height: 600
                ),
                sendState: .sendingFailed("Media content is no longer available")
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "3", senderID: "@me:matrix.org",
                body: "vacation.mp4", timestamp: .now, isOutgoing: true, kind: .video,
                mediaInfo: .init(
                    mxcURL: "mxc://matrix.org/video1",
                    filename: "vacation.mp4", mimetype: "video/mp4",
                    width: 1920, height: 1080, duration: 127
                ),
                sendState: .sendingFailed("Unverified devices in this room")
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "4", senderID: "@me:matrix.org",
                body: "voice-note.ogg", timestamp: .now, isOutgoing: true, kind: .audio,
                mediaInfo: .init(
                    mxcURL: "mxc://matrix.org/audio1",
                    filename: "voice-note.ogg", mimetype: "audio/ogg",
                    size: 245_000, duration: 42
                ),
                sendState: .sendingFailed("Session verification required")
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "5", senderID: "@me:matrix.org",
                body: "\u{1F44B}", timestamp: .now, isOutgoing: true,
                sendState: .sendingFailed("Generic API error")
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "6", senderID: "@me:matrix.org",
                body: "dances", timestamp: .now, isOutgoing: true, kind: .emote,
                sendState: .sendingFailed("A user's verification status changed")
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "7", senderID: "@me:matrix.org",
                body: "report.pdf", timestamp: .now, isOutgoing: true, kind: .file,
                mediaInfo: .init(
                    mxcURL: "mxc://matrix.org/file2",
                    filename: "report.pdf", mimetype: "application/pdf",
                    size: 1_250_000
                ),
                sendState: .sendingFailed("Invalid file type: application/pdf")
            )
        )
    }
    .environment(\.timelineActions, TimelineActions(currentUserID: "@me:matrix.org"))
    .padding()
    .frame(width: 450)
}

#Preview("Special Types") {
    VStack(spacing: 6) {
        MessageBubbleContent(
            message: TimelineMessage(
                id: "1", senderID: "@mod:matrix.org", senderDisplayName: "Moderator",
                body: "This message was deleted",
                timestamp: .now, isOutgoing: false, kind: .redacted
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "2", senderID: "@bob:matrix.org", senderDisplayName: "Bob",
                body: "Waiting for encryption key",
                timestamp: .now, isOutgoing: false, kind: .encrypted
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "3", senderID: "@alice:matrix.org", senderDisplayName: "Alice",
                body: "report.pdf",
                timestamp: .now, isOutgoing: false, kind: .file,
                mediaInfo: .init(
                    mxcURL: "mxc://matrix.org/file1",
                    filename: "report.pdf", mimetype: "application/pdf",
                    size: 1_250_000
                )
            )
        )
    }
    .environment(\.timelineActions, TimelineActions(currentUserID: "@me:matrix.org"))
    .padding()
    .frame(width: 450)
}

#Preview("Emote") {
    VStack(spacing: 6) {
        MessageBubbleContent(
            message: TimelineMessage(
                id: "1", senderID: "@alice:matrix.org", senderDisplayName: "Alice",
                body: "waves hello",
                timestamp: .now, isOutgoing: false, kind: .emote
            )
        )
        MessageBubbleContent(
            message: TimelineMessage(
                id: "2", senderID: "@me:matrix.org", senderDisplayName: "Me",
                body: "waves back",
                timestamp: .now, isOutgoing: true, kind: .emote
            )
        )
    }
    .environment(\.timelineActions, TimelineActions(currentUserID: "@me:matrix.org"))
    .padding()
    .frame(width: 450)
}


/// Pure presentation policy shared by all message kinds.
struct SendStateDisplay: Equatable {
    let label: String
    let retryTitle: String?
    let canCopy: Bool

    static func failure(kind: TimelineMessage.SendFailureKind?, recoverable: Bool?, reason: String? = nil, isText: Bool = true) -> Self {
        switch kind {
        case .transient where recoverable == true:
            Self(label: "Not sent — try again", retryTitle: "Try Again Now", canCopy: false)
        case .forbidden:
            Self(label: "You can't send messages here", retryTitle: nil, canCopy: true)
        case .tooLarge:
            Self(label: "Too large to send", retryTitle: nil, canCopy: false)
        case .auth:
            Self(label: "Checking sign-in…", retryTitle: nil, canCopy: false)
        default:
            // Can still be tried again: the cause may be gone, as after
            // verifying someone's device.
            Self(label: recoverable == false ? reason.map { "Not sent. " + $0 } ?? "Not sent" : "Not sent",
                 retryTitle: "Try Again", canCopy: recoverable == false && isText)
        }
    }
}
