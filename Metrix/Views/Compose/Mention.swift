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

import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A resolved user mention tracked in the compose bar.
///
/// Each ``Mention`` pairs a Matrix user ID with its display name.
/// Mentions are displayed inline in the text view as ``PillTextAttachment``
/// capsules. At send time the view model converts each occurrence to a
/// Matrix.to markdown link via ``ComposeViewModel/markdownWithMentions()``.
struct Mention: Identifiable, Equatable, Codable {
    var id: Int { offset }
    var offset: Int = 0
    let userId: String
    let displayName: String

    /// UTF-16 offsets come from the actual attachment runs, not substring searches.
    @MainActor static func extract(_ storage: NSAttributedString) -> (text: String, mentions: [Mention]) {
        var text = ""
        var mentions: [Mention] = []
        let string = storage.string as NSString
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let pill = value as? PillTextAttachment {
                mentions.append(Mention(offset: text.utf16.count, userId: pill.userId, displayName: pill.displayName))
                text += pill.userId
            } else {
                text += string.substring(with: range)
            }
        }
        return (text, mentions)
    }

    static func valid(_ mentions: [Mention], in text: String) -> [Mention] {
        guard !mentions.isEmpty else { return [] }
        let raw = text as NSString
        var end = 0
        return mentions.filter { item in
            let length = item.userId.utf16.count
            guard item.offset >= end, item.offset <= raw.length - length, item.userId.hasPrefix("@"),
                  item.userId.contains(":"), !item.userId.contains(where: { $0.isWhitespace }),
                  raw.substring(with: NSRange(location: item.offset, length: length)) == item.userId else { return false }
            end = item.offset + length
            return true
        }
    }

    @MainActor static func attributed(_ text: String, mentions: [Mention],
                                      attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let value = NSMutableAttributedString(string: text, attributes: attributes)
        #if os(macOS)
        guard let font = attributes[.font] as? NSFont else { return value }
        #else
        guard let font = attributes[.font] as? UIFont else { return value }
        #endif
        for item in valid(mentions, in: text).reversed() {
            let pill = NSMutableAttributedString(attachment: PillTextAttachment(userId: item.userId, displayName: item.displayName, font: font))
            pill.addAttributes(attributes, range: NSRange(location: 0, length: pill.length))
            pill.addAttributes([.mentionUserID: item.userId, .mentionDisplayName: item.displayName],
                               range: NSRange(location: 0, length: pill.length))
            value.replaceCharacters(in: NSRange(location: item.offset, length: item.userId.utf16.count), with: pill)
        }
        return value
    }

    func shifted(by delta: Int) -> Self {
        Self(offset: offset + delta, userId: userId, displayName: displayName)
    }

    // Preserve the plain draft for other clients. Only our own matching HTML
    // representation supplies pill positions after a process restart.
    static func draftHTML(text: String, mentions: [Mention]) -> String? {
        let current = valid(mentions, in: text)
        guard !current.isEmpty, let data = try? JSONEncoder().encode(current) else { return nil }
        return "<p data-metrix-mentions=\""+data.base64EncodedString()+"\">"+escaped(text)+"</p>"
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func restored(text: String, html: String?) -> [Mention] {
        let prefix = "<p data-metrix-mentions=\""
        guard let html, html.hasPrefix(prefix), let end = html.firstIndex(of: ">"),
              html[end...] == ">" + escaped(text) + "</p>",
              let data = Data(base64Encoded: String(html[..<end].dropFirst(prefix.count).dropLast())),
              let decoded = try? JSONDecoder().decode([Mention].self, from: data) else { return [] }
        return valid(decoded, in: text)
    }
}
