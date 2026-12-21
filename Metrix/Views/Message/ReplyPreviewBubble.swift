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

/// A quotation of the replied-to message, set above the reply: a bar in the
/// sender's colour, their name, and the start of what they said, or a
/// thumbnail for a picture. Choosing it scrolls to the original.
struct ReplyPreviewBubble: View {
    /// The reply detail containing the original message's content and sender.
    let reply: TimelineMessage.ReplyDetail

    @Environment(\.timelineActions) private var actions
    @Environment(\.matrixService) private var matrixService

    @State private var thumbnailImage: NSImage?

    /// The size of the thumbnail in the reply preview.
    private static let thumbnailSize: CGFloat = 36

    var body: some View {
        Button {
            actions.tapReply(reply.eventID)
        } label: {
            HStack(spacing: 8) {
                Capsule()
                    .fill(Color(stableColorFor: reply.senderID))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(MatrixName.short(reply.displayName))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(stableColorFor: reply.senderID))
                        .lineLimit(1)
                    Text(reply.imageURL != nil && reply.body.isEmpty ? "Photo" : Self.replyPreviewText(reply))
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
            thumbnailImage = nil
            guard let mxcURL = reply.imageURL else { return }
            let size = UInt64(Self.thumbnailSize * 2)
            if let data = await matrixService.mediaThumbnail(
                mxcURL: mxcURL, mediaSourceJSON: reply.mediaSourceJSON,
                width: size, height: size
            ) {
                let image = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: CGFloat(size))
                guard !Task.isCancelled else { return }
                thumbnailImage = image
            }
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
