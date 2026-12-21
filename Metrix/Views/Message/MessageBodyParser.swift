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

// MARK: - Parse Caches (MessageBubbleContent)

extension MessageBubbleContent {
    static let htmlCache = MessageParseCache<NSAttributedString?>(limit: 16 * 1024 * 1024)
    static let markdownCache = MessageParseCache<NSAttributedString>(limit: 8 * 1024 * 1024)
    static let emoteHtmlCache = MessageParseCache<NSAttributedString?>(limit: 1024 * 1024)

    /// Drops every message parse cache.
    ///
    /// Call when a global change must force every row to re-render from
    /// scratch — a text-zoom step, where the cached attributed strings were
    /// built at the old font size. A window resize does *not* need this: the
    /// text container's stale-width problem is handled separately, by
    /// ``MessageTextView``'s size-cache generation counter. Because the
    /// caches key by content, the returned attributed string is a *new*
    /// instance, which makes ``MessageTextView``'s `updateNSView` re-resolve
    /// and re-sync its container to the current width instead of
    /// early-returning on an unchanged instance.
    @MainActor
    static func invalidateParseCaches() {
        htmlCache.removeAll()
        markdownCache.removeAll()
        emoteHtmlCache.removeAll()
        ReplyPreviewBubble.replyTextCache.removeAll()
    }
}

// MARK: - Parse Caches (ReplyPreviewBubble)

extension ReplyPreviewBubble {
    static let replyTextCache = MessageParseCache<String>(limit: 4 * 1024 * 1024)

    static func boundedPreview(_ text: String) -> String {
        let bounded = MatrixMessageLimits.boundedInput(text)
        return String(bounded.prefix(1_000).split(separator: "\n", maxSplits: 3,
                                                omittingEmptySubsequences: false).prefix(3).joined(separator: "\n"))
    }

    static func previewKey(_ reply: TimelineMessage.ReplyDetail) -> String {
        (reply.formattedBody == nil ? "md:" : "html:")
            + boundedPreview(reply.formattedBody ?? reply.body) + "\0" + boundedPreview(reply.body)
    }

    static func replyPreviewText(_ reply: TimelineMessage.ReplyDetail) -> String {
        let plain = boundedPreview(reply.body)
        let input = boundedPreview(reply.formattedBody ?? reply.body)
        let key = previewKey(reply)
        return replyTextCache.value(forKey: key) {
            if reply.formattedBody != nil {
                return boundedPreview(NSAttributedString(matrixHTML: input)?.string ?? plain)
            }
            guard input.utf8.count <= MatrixMessageLimits.maximumInputBytes,
                  MatrixMessageLimits.markdownMarkers(in: input) <= MatrixMessageLimits.maximumMarkdownMarkers,
                  let parsed = try? AttributedString(markdown: input,
                      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return plain }
            return boundedPreview(String(parsed.characters))
        }
    }
}

/// Box optional results too, so failed HTML parses remain cache hits.
final class MessageParseCache<Value>: @unchecked Sendable {
    private final class Entry {
        let value: Value
        init(_ value: Value) { self.value = value }
    }
    private let cache = NSCache<NSString, Entry>()

    init(limit: Int) { cache.totalCostLimit = limit }

    func peek(_ key: String) -> Value? { cache.object(forKey: key as NSString)?.value }

    func value(forKey key: String, compute: () -> Value) -> Value {
        if let entry = cache.object(forKey: key as NSString) { return entry.value }
        let value = compute()
        let cost: Int
        if let attributed = value as? NSAttributedString {
            // Include a conservative allowance for attributes per UTF-16 unit.
            cost = key.utf16.count * 2 + attributed.length * 66 + 128
        } else if let text = value as? String {
            cost = (key.utf16.count + text.utf16.count) * 2 + 128
        } else {
            cost = key.utf16.count * 2 + 128
        }
        cache.setObject(Entry(value), forKey: key as NSString, cost: cost)
        return value
    }

    func removeAll() { cache.removeAllObjects() }
}
