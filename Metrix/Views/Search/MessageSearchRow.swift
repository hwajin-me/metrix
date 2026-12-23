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

/// A message that matches: the conversation it is in, when it was sent, and
/// who said what, with the words searched for standing out.
struct MessageSearchRow: View {
    let result: MessageSearchResult
    var query = ""
    var roomTitle: String? = nil
    let onSelect: () -> Void

    private var sender: String { result.senderDisplayName ?? MatrixName.short(result.sender) }

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: UIArea.search.gap(10)) {
                AvatarView(
                    name: sender,
                    mxcURL: result.senderAvatarURL,
                    size: UIArea.search.size(32),
                    colorID: result.sender
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(roomTitle ?? result.roomName ?? sender)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(result.timestamp, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                    Text("\(sender): \(Text(highlightedBody))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.vertical, UIArea.search.gap(3))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var highlightedBody: AttributedString {
        let terms = result.highlights.isEmpty ? [query] : result.highlights
        return terms.prefix(8).reduce(AttributedString(result.body)) { SearchHighlight.mark($1, in: $0) }
    }
}

/// Makes the words searched for stand out in what was found.
enum SearchHighlight {
    static func mark(_ query: String, in text: String) -> AttributedString {
        mark(query, in: AttributedString(text))
    }

    static func mark(_ query: String, in text: AttributedString) -> AttributedString {
        var text = text
        for term in query.split(whereSeparator: \.isWhitespace).prefix(8) {
            var rest = text.startIndex..<text.endIndex
            while let range = text[rest].range(of: String(term), options: [.caseInsensitive, .diacriticInsensitive]) {
                text[range].foregroundColor = .primary
                text[range].inlinePresentationIntent = .stronglyEmphasized
                rest = range.upperBound..<text.endIndex
            }
        }
        return text
    }
}

// MARK: - Previews

#Preview("With Display Name") {
    Form {
        MessageSearchRow(
            result: MessageSearchResult(
                eventId: "$evt1",
                roomId: "!room:matrix.org",
                sender: "@alice:matrix.org",
                senderDisplayName: "Alice",
                body: "Has anyone tried the new concurrency features in Swift 6? The structured concurrency model is really impressive.",
                timestamp: Date(timeIntervalSinceNow: -3600),
                highlights: ["concurrency", "Swift"]
            ),
            onSelect: {}
        )
    }
    .formStyle(.grouped)
    .frame(width: 500, height: 120)
}

#Preview("Without Display Name") {
    Form {
        MessageSearchRow(
            result: MessageSearchResult(
                eventId: "$evt2",
                roomId: "!room:matrix.org",
                sender: "@bob:matrix.org",
                body: "The borrow checker can be tricky at first, but it prevents so many bugs at compile time.",
                timestamp: Date(timeIntervalSinceNow: -86400),
                highlights: ["borrow checker"]
            ),
            onSelect: {}
        )
    }
    .formStyle(.grouped)
    .frame(width: 500, height: 120)
}

#Preview("No Highlights") {
    Form {
        MessageSearchRow(
            result: MessageSearchResult(
                eventId: "$evt3",
                roomId: "!room:matrix.org",
                sender: "@carol:matrix.org",
                senderDisplayName: "Carol",
                body: "Just pushed a fix for the memory leak in the timeline view.",
                timestamp: Date(timeIntervalSinceNow: -172800)
            ),
            onSelect: {}
        )
    }
    .formStyle(.grouped)
    .frame(width: 500, height: 120)
}
