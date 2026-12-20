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

/// A single result from a server-side message search.
///
/// Each result represents a matching event returned by the Matrix
/// `POST /_matrix/client/v3/search` endpoint. Encrypted rooms are
/// excluded from server-side search by the homeserver.
public struct MessageSearchResult: Identifiable, Sendable, Hashable {
    public var id: String { eventId }

    /// The Matrix event ID of the matching message.
    public let eventId: String

    /// The room in which the event was sent.
    public let roomId: String

    /// The display name of the room, if known.
    public let roomName: String?

    /// The fully-qualified Matrix user ID of the sender.
    public let sender: String

    /// The display name of the sender at the time of the event, if available.
    public let senderDisplayName: String?

    /// The `mxc://` avatar URL of the sender, if available from the event context.
    public let senderAvatarURL: String?

    /// The textual body of the matching message.
    public let body: String

    /// The timestamp when the event was sent.
    public let timestamp: Date

    /// The relevance score assigned by the homeserver (higher is more relevant).
    public let rank: Double?

    /// Words the homeserver recommends highlighting in the result.
    ///
    /// These may differ from the original search term due to stemming.
    public let highlights: [String]

    public nonisolated init(
        eventId: String,
        roomId: String,
        roomName: String? = nil,
        sender: String,
        senderDisplayName: String? = nil,
        senderAvatarURL: String? = nil,
        body: String,
        timestamp: Date,
        rank: Double? = nil,
        highlights: [String] = []
    ) {
        self.eventId = eventId
        self.roomId = roomId
        self.roomName = roomName
        self.sender = sender
        self.senderDisplayName = senderDisplayName
        self.senderAvatarURL = senderAvatarURL
        self.body = body
        self.timestamp = timestamp
        self.rank = rank
        self.highlights = highlights
    }
}

/// A standalone initial matches the corresponding block of 588 Hangul syllables.
/// Escape every literal before compiling, including punctuation in mixed queries.
public nonisolated struct EastAsianSearch: Sendable {
    private static let letters = Array("ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ".unicodeScalars)
    private let expression: NSRegularExpression
    private let requiredSyllable: Unicode.Scalar?

    private static func index(_ s: Unicode.Scalar) -> Int? {
        if (0x1100...0x1112).contains(s.value) { return Int(s.value - 0x1100) }
        return (0x3131...0x314E).contains(s.value) ? letters.firstIndex(of: s) : nil
    }

    public static func usesInitials(_ text: String) -> Bool {
        text.precomposedStringWithCanonicalMapping.unicodeScalars.contains { index($0) != nil }
    }

    public static func initialKey(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars where !scalar.properties.isWhitespace {
            if (0xAC00...0xD7A3).contains(scalar.value) {
                result.unicodeScalars.append(letters[Int(scalar.value - 0xAC00) / 588])
            } else if let i = index(scalar) {
                result.unicodeScalars.append(letters[i])
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// A key used only for pure consonant queries. Each Korean initial uses
    /// one ASCII byte. Separate runs so "서-A-울" cannot match "ㅅㅇ".
    public static func consonantRuns(_ text: String) -> String {
        var result = ""
        var boundary = false
        for scalar in text.unicodeScalars {
            let code: Int
            if (0xAC00...0xD7A3).contains(scalar.value) {
                code = Int(scalar.value - 0xAC00) / 588
            } else if let i = index(scalar) {
                code = i
            } else {
                if !scalar.properties.isWhitespace && !result.isEmpty { boundary = true }
                continue
            }
            if boundary {
                result.append(".")
                boundary = false
            }
            result.unicodeScalars.append(Unicode.Scalar(UInt8(65 + code)))
        }
        return result
    }

    public static func onlyInitials(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { index($0) != nil }
    }

    /// Width-fold first so a half-width kana and its voiced mark compose.
    private static func composed(_ value: String) -> String {
        let result = value.precomposedStringWithCanonicalMapping
        // Foundation can leave a precomposed LV syllable followed by a
        // separate trailing consonant. Regex matching requires the same
        // scalar sequence on both sides even for canonically equal text.
        guard result.unicodeScalars.contains(where: { (0x11A8...0x11C2).contains($0.value) }) else { return result }
        return result.decomposedStringWithCanonicalMapping.precomposedStringWithCanonicalMapping
    }

    public static func folded(_ text: String) -> String {
        let normalized = composed(text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil))
        guard normalized.unicodeScalars.contains(where: { (0x30A1...0x30F6).contains($0.value) }) else { return normalized }
        var result = ""
        for scalar in normalized.unicodeScalars {
            if (0x30A1...0x30F6).contains(scalar.value), let hira = Unicode.Scalar(scalar.value - 0x60) {
                result.unicodeScalars.append(hira)
            } else { result.unicodeScalars.append(scalar) }
        }
        return result
    }

    public init?(_ term: String) {
        let normalized = Self.folded(term)
        guard normalized.utf8.count <= 1024, normalized.unicodeScalars.contains(where: {
            Self.index($0) != nil || (0xAC00...0xD7A3).contains($0.value)
                || (0x3041...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value)
        }) else { return nil }
        let pattern = normalized.unicodeScalars.filter { !$0.properties.isWhitespace }.map { scalar -> String in
            if (0x3041...0x3096).contains(scalar.value), let kata = Unicode.Scalar(scalar.value + 0x60) {
                return "[\(scalar)\(kata)]"
            }
            guard let i = Self.index(scalar) else { return NSRegularExpression.escapedPattern(for: String(scalar)) }
            let start = 0xAC00 + i * 588
            return "[\(Self.letters[i])\(Unicode.Scalar(0x1100 + i)!)\(Unicode.Scalar(start)!)-\(Unicode.Scalar(start + 587)!)]"
        }.joined(separator: #"\s*+"#)
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        expression = regex
        requiredSyllable = normalized.unicodeScalars.first { (0xAC00...0xD7A3).contains($0.value) }
    }

    public func match(_ text: String) -> String? {
        // A literal Korean syllable must occur in any match. Let decomposed
        // Jamo and width variants through to the full normalizer as well.
        if let requiredSyllable {
            // Every literal contains this UTF-8 continuation byte. E1 and EF
            // admit Jamo and halfwidth forms. A hit still needs the regex.
            let tail = Int32(0x80 | (requiredSyllable.value & 63))
            if text.utf8.withContiguousStorageIfAvailable({ bytes in
                guard let start = bytes.baseAddress else { return false }
                return memchr(start, tail, bytes.count) != nil
                    || memchr(start, 0xE1, bytes.count) != nil
                    || memchr(start, 0xEF, bytes.count) != nil
            }) == false { return nil }
        } else {
            guard text.utf8.contains(where: { $0 >= 0x80 }) else { return nil }
        }
        let body = Self.composed(text.folding(options: .widthInsensitive, locale: nil))
        guard let result = expression.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
              let range = Range(result.range, in: body) else { return nil }
        return String(body[range])
    }
}
