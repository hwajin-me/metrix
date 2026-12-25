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
import RelayKit
import SwiftUI

/// A quotation of the replied-to message, set above the reply: a bar in the
/// sender's colour, their name, and the start of what they said, or a
/// thumbnail for a picture. Choosing it scrolls to the original.
struct ReplyPreviewBubble: View {
    /// The reply detail containing the original message's content and sender.
    let reply: TimelineMessage.ReplyDetail

    @Environment(\.timelineActions) private var actions
    @Environment(\.matrixService) private var matrixService

    @State private var thumbnailImage: NSImage?
    @State private var loadedReply: TimelineMessage.ReplyDetail?
    private struct ThumbnailRequest: Equatable {
        let reply: TimelineMessage.ReplyDetail
        let mayDownload: Bool
    }

    /// The size of the thumbnail in the reply preview.
    private static let thumbnailSize: CGFloat = 36

    @State private var viewport = MediaViewport()
    @State private var previewText: String?
    @State private var previewKey: String?

    var body: some View {
        Button {
            actions.tapReply(reply.eventID)
        } label: {
            HStack(spacing: UIArea.message.gap(8)) {
                Capsule()
                    .fill(Color(stableColorFor: reply.senderID))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(MatrixName.short(reply.displayName))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(stableColorFor: reply.senderID))
                        .lineLimit(1)
                    Text(reply.imageURL != nil && reply.body.isEmpty ? "Photo" : (Self.replyTextCache.peek(Self.previewKey(reply)) ?? (previewKey == Self.previewKey(reply) ? previewText : nil) ?? Self.boundedPreview(reply.body)))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                if reply.imageURL != nil { thumbnail }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 2)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Show the original message")
        .task(id: reply) {
            previewText = nil
            previewKey = Self.previewKey(reply)
            // HTML uses platform fonts; keep that bounded parse on the main actor.
            if reply.formattedBody != nil {
                previewText = Self.replyPreviewText(reply)
            } else {
                let key = Self.previewKey(reply)
                if let cached = Self.replyTextCache.peek(key) {
                    previewText = cached
                    return
                }
                let input = Self.boundedPreview(reply.body)
                let allowsMarkdown = input.utf8.count <= MatrixMessageLimits.maximumInputBytes
                    && MatrixMessageLimits.markdownMarkers(in: input) <= MatrixMessageLimits.maximumMarkdownMarkers
                let parsed = await Task.detached(priority: .utility) {
                    guard allowsMarkdown,
                          let text = try? AttributedString(markdown: input,
                              options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return input }
                    return String(text.characters)
                }.value
                guard !Task.isCancelled else { return }
                previewText = Self.replyTextCache.value(forKey: key) { Self.boundedPreview(parsed) }
            }
        }
        .background { MediaProbe(viewport: viewport).allowsHitTesting(false) }
        .task(id: ThumbnailRequest(reply: reply, mayDownload: SystemConditions.shared.now.mayDownloadMedia)) {
            if loadedReply != reply { (thumbnailImage, loadedReply) = (nil, reply) }
            guard thumbnailImage == nil, reply.imageURL != nil, await viewport.waitForVisibility() else { return }
            let size = UInt64(Self.thumbnailSize * 2)
            if let data = await Self.thumbnail(of: reply, side: size, using: matrixService) {
                let image = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: CGFloat(size))
                guard !Task.isCancelled else { return }
                thumbnailImage = image
            }
        }
    }

    /// Nobody taps on it: in Low Data Mode only one that is here already shows.
    static func thumbnail(of reply: TimelineMessage.ReplyDetail, side: UInt64, using service: any MatrixServiceProtocol,
                          conditions: SystemConditions = .shared) async -> Data? {
        guard let url = reply.imageURL else { return nil }
        return await conditions.load {
            await service.mediaThumbnail(mxcURL: url, mediaSourceJSON: reply.mediaSourceJSON, width: side, height: side)
        }
    }

    private var thumbnail: some View {
        Group {
            if let thumbnailImage {
                Image(nsImage: thumbnailImage).resizable().scaledToFill()
            } else {
                Rectangle().fill(.fill.tertiary)
                    .overlay { Image(systemName: "photo").foregroundStyle(.tertiary) }
            }
        }
        .frame(width: Self.thumbnailSize, height: Self.thumbnailSize)
        .clipShape(.rect(cornerRadius: Radius.small, style: .continuous))
    }
}
