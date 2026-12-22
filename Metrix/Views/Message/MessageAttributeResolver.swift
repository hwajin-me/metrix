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

struct MentionNames: Equatable {
    let revision = UUID()
    var byID: [String: String] = [:]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision
    }
}

extension EnvironmentValues {
    @Entry var mentionNames = MentionNames()
}

// MARK: - Attribute Resolution

extension MessageTextView {
    static func accessibilityText(_ source: NSAttributedString) -> String {
        let text = NSMutableAttributedString(attributedString: source)
        var mentions: [(NSRange, String)] = []
        source.enumerateAttribute(.mentionUserID, in: NSRange(location: 0, length: source.length)) { value, range, _ in
            if let userID = value as? String { mentions.append((range, "Mention, " + ((source.attribute(.mentionDisplayName, at: range.location, effectiveRange: nil) as? String) ?? userID).trimmingCharacters(in: CharacterSet(charactersIn: "@")))) }
        }
        source.enumerateAttribute(.matrixMathAccessibility, in: NSRange(location: 0, length: source.length)) { value, range, _ in
            if let label = value as? String {
                mentions.removeAll { NSIntersectionRange($0.0, range).length > 0 }
                mentions.append((range, label))
            }
        }
        for (range, userID) in mentions.sorted(by: { $0.0.location > $1.0.location }) {
            text.replaceCharacters(in: range, with: userID)
        }
        return text.string
    }

    /// Applies foreground and link color overrides to a parsed `NSAttributedString`,
    /// respecting any existing custom colors (e.g. `data-mx-color`). Works for both
    /// HTML-parsed and markdown-parsed attributed strings.
    ///
    /// Matrix mention links (`matrix.to` user and room links) are replaced with
    /// inline ``PillTextAttachment`` images rendered from ``MentionPillView``.
    /// The `.link` attribute is preserved on the attachment character so that
    /// click-to-navigate still works via ``MessageTextContent``.
    ///
    /// When `highlightedUserId` is set, the mention pill matching that user is
    /// rendered with the `.highlightedMention` style (red pill). When
    /// `highlightKeywords` is non-empty, matching text is replaced with
    /// non-clickable red keyword pills.
    ///
    /// - Parameter pillStyle: The visual style for mention pills. Use
    ///   `.messageDefault` for incoming grey bubbles, `.messageWhiteText` for
    ///   outgoing blue or colored bubbles.
    static func applyColorOverrides(
        _ source: NSAttributedString,
        foreground: NSColor,
        linkColor: NSColor,
        pillStyle: MentionPillStyle = .messageDefault,
        highlightedUserId: String? = nil,
        highlightKeywords: [String] = [],
        mentionNames: [String: String] = [:]
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: source)
        let fullRange = NSRange(location: 0, length: result.length)
        let keys = NSAttributedString.Key.self
        let baseFont = MessageTextScale.baseFont

        // Muted color for blockquote text content.
        let mutedForeground = foreground.withAlphaComponent(0.75)
        // Subtle color for the "|" bar character.
        let barColor = foreground.withAlphaComponent(0.25)

        // Collect mention link ranges for pill replacement (done after the
        // attribute pass to avoid mutating during enumeration).
        var mentionRanges: [(range: NSRange, url: URL, uri: MatrixURI, displayName: String)] = []

        result.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            let hasLink = attrs[keys.link] != nil
            let isSpoiler = attrs[keys.matrixSpoiler] as? Bool == true
            let isBlockquoteBar = attrs[keys.blockquoteBar] as? Bool == true
            let isInBlockquote = attrs[keys.blockquoteDepth] != nil

            if isSpoiler {
                // Keep hidden text ahead of link and pill styling.
            } else if isBlockquoteBar {
                result.addAttribute(keys.foregroundColor, value: barColor, range: range)
            } else if hasLink {
                result.addAttribute(keys.foregroundColor, value: linkColor, range: range)
                result.addAttribute(
                    keys.underlineStyle,
                    value: NSUnderlineStyle.single.rawValue,
                    range: range
                )

                // Record matrix.to user and room links for pill replacement.
                if let url = attrs[keys.link] as? URL,
                   let uri = MatrixURI(url: url) {
                    // Use current membership rather than sender-written anchor text.
                    let displayName = uri.isUser
                        ? (mentionNames[uri.identifier]
                            ?? String(uri.identifier.split(separator: ":", maxSplits: 1)[0]))
                        : "#" + (mentionNames[uri.identifier]?.trimmingCharacters(in: CharacterSet(charactersIn: "#")) ?? String(uri.identifier.dropFirst()))
                    let label: String
                    if case .event = uri { label = "Message in " + displayName } else { label = displayName }
                    mentionRanges.append((range, url, uri, label))
                }
            } else if isInBlockquote, attrs[keys.foregroundColor] == nil {
                result.addAttribute(keys.foregroundColor, value: mutedForeground, range: range)
            } else if attrs[keys.foregroundColor] == nil {
                result.addAttribute(keys.foregroundColor, value: foreground, range: range)
            }

            // Ensure every range has a font.
            if attrs[keys.font] == nil {
                result.addAttribute(keys.font, value: baseFont, range: range)
            }
        }

        // Replace mention link ranges with PillTextAttachment images.
        // Process in reverse order so earlier ranges stay valid.
        // Beyond this many, mentions stay plain links: each pill is a view of
        // its own, and a message is not allowed to cost seconds to draw.
        let maximumPills = 50
        var acceptedEnd = 0
        let acceptedMentions = mentionRanges.sorted {
            $0.range.location != $1.range.location
                ? $0.range.location < $1.range.location : $0.range.length > $1.range.length
        }.filter { mention in
            guard mention.range.location >= acceptedEnd, mention.range.length > 0,
                  mention.range.length <= source.length,
                  mention.range.location <= source.length - mention.range.length else { return false }
            acceptedEnd = NSMaxRange(mention.range)
            return true
        }
        for mention in acceptedMentions.prefix(maximumPills).reversed() {
            guard mention.range.location >= 0, mention.range.length <= result.length,
                  mention.range.location <= result.length - mention.range.length else { continue }
            let isHighlightedUser = highlightedUserId != nil
                && mention.uri.isUser
                && mention.uri.identifier == highlightedUserId
            let pill = PillTextAttachment(
                userId: mention.uri.identifier,
                displayName: mention.displayName,
                font: baseFont,
                style: isHighlightedUser ? .highlightedMention : pillStyle,
                showAtPrefix: mention.uri.isUser
            )
            #if os(macOS)
            pill.image?.accessibilityDescription = "Mention, " + mention.displayName
            #endif
            let attachmentString = NSMutableAttributedString(attachment: pill)
            // Preserve the .link attribute so click-to-navigate still works.
            attachmentString.addAttributes([
                .link: mention.url,
                .mentionUserID: mention.uri.identifier,
                .mentionDisplayName: mention.displayName,
            ], range: NSRange(location: 0, length: attachmentString.length))
            result.replaceCharacters(in: mention.range, with: attachmentString)
        }

        // Replace keyword matches with highlighted pill attachments.
        // Collected first, then replaced in reverse order so ranges stay valid.
        let keywords = highlightKeywords + ["@room"]
        if !keywords.isEmpty {
            var keywordRanges: [(range: NSRange, text: String)] = []
            let plainText = result.string
            for keyword in Set(keywords).sorted() where !keyword.isEmpty {
                var searchRange = plainText.startIndex..<plainText.endIndex
                while let matchRange = plainText.range(
                    of: keyword, options: [.caseInsensitive, .diacriticInsensitive],
                    range: searchRange
                ) {
                    let nsRange = NSRange(matchRange, in: plainText)
                    let matchedText = String(plainText[matchRange])
                    var containsProtectedContent = false
                    result.enumerateAttributes(in: nsRange) { attributes, _, stop in
                        if attributes[.link] != nil || attributes[.attachment] != nil || attributes[.matrixMathSource] != nil {
                            containsProtectedContent = true
                            stop.pointee = true
                        }
                    }
                    var containsSpoiler = false
                    result.enumerateAttribute(keys.matrixSpoiler, in: nsRange) { value, _, stop in
                        if value as? Bool == true {
                            containsSpoiler = true
                            stop.pointee = true
                        }
                    }
                    let before = matchRange.lowerBound == plainText.startIndex ? nil : plainText[plainText.index(before: matchRange.lowerBound)]
                    let after = matchRange.upperBound == plainText.endIndex ? nil : plainText[matchRange.upperBound]
                    let roomBoundary = keyword != "@room" || ((before == nil || before!.isWhitespace) && (after == nil || (!after!.isLetter && !after!.isNumber && after != ":")))
                    if !containsSpoiler && !containsProtectedContent && roomBoundary { keywordRanges.append((nsRange, matchedText)) }
                    searchRange = matchRange.upperBound..<plainText.endIndex
                }
            }
            // Keywords may overlap ("matrix" and "matrix.org"): the earliest,
            // then longest, match wins, and any other that touches it is
            // dropped. A pill is one character, so replacing two overlapping
            // ranges would reach past the end of the text.
            var accepted: [(range: NSRange, text: String)] = []
            for match in keywordRanges.sorted(by: {
                $0.range.location != $1.range.location
                    ? $0.range.location < $1.range.location : $0.range.length > $1.range.length
            }) where match.range.length > 0 {
                if let last = accepted.last, NSMaxRange(last.range) > match.range.location { continue }
                accepted.append(match)
            }
            for match in accepted.reversed() where NSMaxRange(match.range) <= result.length {
                let pill = PillTextAttachment(
                    keyword: match.text, font: baseFont, style: .highlightedMention
                )
                let attachmentString = NSMutableAttributedString(attachment: pill)
                attachmentString.addAttributes([.mentionUserID: match.text, .mentionDisplayName: match.text], range: NSRange(location: 0, length: attachmentString.length))
                result.replaceCharacters(in: match.range, with: attachmentString)
            }
        }

        return result
    }
}
