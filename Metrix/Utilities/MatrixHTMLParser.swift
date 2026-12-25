// swiftlint:disable file_length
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

// MARK: - Matrix Attributed String Keys

extension NSAttributedString.Key {
    /// Marker attribute for spoiler text (`<span data-mx-spoiler>`).
    /// Value: `Bool`. When `true`, ``MessageTextView`` can implement
    /// tap-to-reveal behavior.
    static let matrixSpoiler = NSAttributedString.Key("matrixSpoiler")

    /// Blockquote nesting depth. Value: `Int` (1 for outermost, 2 for nested, etc.).
    /// Used by ``MessageTextView/applyColorOverrides(_:foreground:linkColor:)``
    /// to mute text color inside blockquotes.
    static let blockquoteDepth = NSAttributedString.Key("matrixBlockquoteDepth")

    /// Marks the bar character(s) at the start of a blockquote. Value: `Bool`.
    /// Used by ``MessageTextView/applyColorOverrides(_:foreground:linkColor:)``
    /// to apply a subtle foreground color to the vertical bar.
    static let blockquoteBar = NSAttributedString.Key("matrixBlockquoteBar")
}

// MARK: - Limits

/// Bounds on the work one received message can cause on the main thread.
///
/// Messages are parsed while their bubble is laid out, and their content is
/// chosen by whoever sent them. Measured at the 64 KiB a homeserver allows per
/// event, before these limits: 2,600 nested list items took 1.9 s to parse in
/// a Debug build, nested quotes 1.2 s, a body of emphasis markers 0.45 s — each
/// freezing the whole app, once per message.
enum MatrixMessageLimits {
    static let maximumInputBytes = 64 * 1024

    static func boundedInput(_ text: String) -> String {
        guard text.utf8.prefix(maximumInputBytes + 1).count > maximumInputBytes else { return text }
        let bytes = Array(text.utf8.prefix(maximumInputBytes))
        var end = bytes.count
        while end > 0 {
            if let prefix = String(bytes: bytes[..<end], encoding: .utf8) { return prefix + "…" }
            end -= 1
        }
        return "…"
    }

    /// Container tags whose closing re-styles everything since their opening,
    /// which makes deep nesting quadratic.
    private static let containers: Set<String> = [
        "blockquote", "ul", "ol", "li", "p", "div", "pre", "table",
        "h1", "h2", "h3", "h4", "h5", "h6",
    ]

    /// Far beyond any real message — quotes of quotes, lists within lists —
    /// and low enough that the quadratic cost stays negligible. Deeper HTML is
    /// shown as its plain `body` instead.
    static let maximumContainerNesting = 20

    /// Inline Markdown parsing is super-linear on long runs of these markers.
    /// Past this many the body is shown without Markdown styling; links are
    /// still detected.
    static let maximumMarkdownMarkers = 2_000

    /// The deepest nesting of container tags, in one linear pass that does not
    /// build anything. Unbalanced closing tags cannot push it below zero.
    static func containerNesting(of html: String) -> Int {
        let bytes = Array(html.utf8)
        // Counted by name: a closing tag closes only its own kind.
        var open: [String: Int] = [:]
        var depth = 0
        var deepest = 0
        var index = 0
        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "<") else {
                index += 1
                continue
            }
            var cursor = index + 1
            let closing = cursor < bytes.count && bytes[cursor] == UInt8(ascii: "/")
            if closing { cursor += 1 }
            let nameStart = cursor
            while cursor < bytes.count, isNameByte(bytes[cursor]) { cursor += 1 }
            if cursor > nameStart {
                let name = String(decoding: bytes[nameStart..<cursor], as: UTF8.self).lowercased()
                if containers.contains(name) {
                    if closing {
                        if let count = open[name], count > 0 {
                            open[name] = count - 1
                            depth -= 1
                        }
                    } else {
                        open[name, default: 0] += 1
                        depth += 1
                        deepest = max(deepest, depth)
                    }
                }
            }
            index = max(cursor, index + 1)
        }
        return deepest
    }

    /// Each line, code span and formula is parsed on its own. Past this many
    /// lines the body is styled as one; past this many of the others they are
    /// left as typed.
    static let maximumMarkdownPieces = 1_000

    static func count(_ character: Character, in body: String) -> Int {
        guard let byte = character.asciiValue else { return 0 }
        return body.utf8.reduce(0) { $1 == byte ? $0 + 1 : $0 }
    }

    static func markdownMarkers(in body: String) -> Int {
        body.utf8.reduce(0) { count, byte in
            switch byte {
            case UInt8(ascii: "*"), UInt8(ascii: "_"), UInt8(ascii: "`"), UInt8(ascii: "~"): count + 1
            default: count
            }
        }
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
    }
}

// MARK: - NSAttributedString + Matrix HTML

private let messageLinkDetector = try? NSDataDetector(types:
    NSTextCheckingResult.CheckingType.link.rawValue | NSTextCheckingResult.CheckingType.phoneNumber.rawValue)

private extension NSTextCheckingResult {
    var messageURL: URL? {
        if let url { return url }
        guard let phoneNumber else { return nil }
        let digits = phoneNumber.filter { $0.isASCII && $0.isNumber }
        guard (7...15).contains(digits.count) else { return nil }
        return URL(string: "tel:" + (phoneNumber.hasPrefix("+") ? "+" : "") + digits)
    }
}

extension NSAttributedString {

    /// Creates an attributed string by parsing a Matrix `org.matrix.custom.html`
    /// formatted message body.
    ///
    /// Supports the subset of HTML tags recommended by the
    /// [Matrix Client-Server API specification](https://spec.matrix.org/latest/client-server-api/#mroommessage-msgtypes):
    ///
    /// **Inline:** `b`, `strong`, `i`, `em`, `u`, `s`, `del`, `code`, `a`, `span`,
    ///             `sub`, `sup`, `br`, `font` (deprecated)
    ///
    /// **Block:** `p`, `div`, `blockquote`, `pre`, `h1`-`h6`, `hr`, `ul`, `ol`, `li`
    ///
    /// Tags outside this set are stripped (their text content is preserved).
    /// The `<mx-reply>` block is removed per the spec.
    ///
    /// - Parameter matrixHTML: The raw HTML string from a `formatted_body` field.
    convenience init?(matrixHTML html: String) {
        // Refused before parsing: see ``MatrixMessageLimits``. `nil` makes the
        // caller fall back to the plain `body`.
        guard html.utf8.prefix(MatrixMessageLimits.maximumInputBytes + 1).count <= MatrixMessageLimits.maximumInputBytes,
              MatrixMessageLimits.containerNesting(of: html) <= MatrixMessageLimits.maximumContainerNesting else {
            return nil
        }
        let parser = MatrixHTMLParser(html)
        guard let result = parser.parse() else { return nil }
        self.init(attributedString: result)
    }

    /// Creates an attributed string by parsing a Matrix message plain-text
    /// `body` field as inline Markdown, resolving `InlinePresentationIntent`
    /// attributes into concrete AppKit fonts/decorations, and linking bare
    /// URLs and Matrix identifiers.
    ///
    /// - Parameter matrixMarkdown: The raw body string (not HTML).
    convenience init(matrixMarkdown body: String) {
        guard body.utf8.prefix(MatrixMessageLimits.maximumInputBytes + 1).count <= MatrixMessageLimits.maximumInputBytes else {
            self.init(string: MatrixMessageLimits.boundedInput(body))
            return
        }
        let resolved = Self.resolveMarkdown(body)
        self.init(attributedString: resolved)
    }

    /// Parses inline Markdown, detects bare URLs and Matrix identifiers,
    /// and resolves all `InlinePresentationIntent` attributes into AppKit
    /// font traits and decorations, producing an `NSAttributedString` ready
    /// for rendering.
    private static func resolveMarkdown(_ raw: String, depth: Int = 0, parseBlocks: Bool = true) -> NSAttributedString {
        guard depth < 20 else { return NSAttributedString(string: raw) }
        // Preserve line structure while applying block Markdown styles locally.
        if parseBlocks, MatrixMessageLimits.count("\n", in: raw) <= MatrixMessageLimits.maximumMarkdownPieces, raw.range(of: #"(?m)^ {0,3}`{3,}"#, options: .regularExpression) == nil, !MathText.matches(in: raw).contains(where: { $0.range(at: 1).location != NSNotFound }), raw.contains("\n") || raw.hasPrefix("#") || raw.hasPrefix("> ") || raw.hasPrefix("- ") || raw.hasPrefix("* ") || raw.hasPrefix("+ ") || raw.range(of: #"^[ \t]*(?:[-*+] |\d+\. )"#, options: .regularExpression) != nil {
            let output = NSMutableAttributedString(string: "")
            for (number, line) in raw.components(separatedBy: "\n").enumerated() {
                if number > 0 { output.append(NSAttributedString(string: "\n")) }
                let text = NSMutableAttributedString(string: line)
                let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
                let indent = line.count - trimmed.count
                var content = String(trimmed)
                var heading = 0
                while heading < 6 && content.hasPrefix("#") { heading += 1; content.removeFirst() }
                let paragraph = NSMutableParagraphStyle()
                var prefix = ""
                if heading > 0 && content.hasPrefix(" ") {
                    content.removeFirst()
                } else {
                    heading = 0; content = String(trimmed)
                    if content.hasPrefix("> ") { prefix = "│ "; content = String(content.dropFirst(2)); paragraph.headIndent = 12 }
                    else if content.hasPrefix("- ") || content.hasPrefix("* ") || content.hasPrefix("+ ") {
                        prefix = "• "; content = String(content.dropFirst(2)); paragraph.headIndent = CGFloat(indent * 6 + 18)
                    } else if let range = content.range(of: #"^\d+\. "#, options: .regularExpression) {
                        prefix = String(content[range]); content.removeSubrange(range); paragraph.headIndent = CGFloat(indent * 6 + 24)
                    }
                    if content.hasPrefix("[ ] ") { prefix = "☐ "; content = String(content.dropFirst(4)) }
                    else if content.hasPrefix("[x] ") || content.hasPrefix("[X] ") { prefix = "☑ "; content = String(content.dropFirst(4)) }
                }
                if heading > 0 || !prefix.isEmpty {
                    text.setAttributedString(NSAttributedString(string: prefix))
                    text.append(resolveMarkdown(content, depth: depth + 1))
                    let range = NSRange(location: 0, length: text.length)
                    paragraph.firstLineHeadIndent = CGFloat(indent * 6)
                    text.addAttribute(.paragraphStyle, value: paragraph, range: range)
                    if heading > 0 {
                        text.enumerateAttributes(in: range) { attributes, run, _ in
                            guard attributes[.matrixMathSource] == nil else { return }
                            if let font = attributes[.font] as? NSFont, font.fontName.lowercased().contains("mono") { return }
                            let size = MessageTextScale.baseFontSize * (1.7 - Double(heading) * 0.1)
                            let font = (attributes[.font] as? NSFont) ?? NSFont.systemFont(ofSize: MessageTextScale.baseFontSize)
                            text.addAttribute(.font, value: font.adding(font.fontDescriptor.symbolicTraits.union(.bold), size: size), range: run)
                        }
                    }
                    if prefix == "│ " { text.addAttribute(.foregroundColor, value: PlatformColor.label.withAlphaComponent(0.65), range: range) }
                } else {
                    // Single unmarked lines take the inline parser below.
                    text.setAttributedString(resolveMarkdown(line, depth: depth + 1, parseBlocks: false))
                }
                output.append(text)
            }
            return output
        }
        guard MatrixMessageLimits.count("`", in: raw) <= MatrixMessageLimits.maximumMarkdownPieces * 2 else {
            return resolveMarkdownLine(raw, depth: depth)
        }
        // Tokenize complete delimiter runs once; siblings never consume nesting depth.
        let runs = try! NSRegularExpression(pattern: "`+")
        let input = raw as NSString
        let delimiters = runs.matches(in: raw, range: NSRange(location: 0, length: input.length))
        var nextSame = [Int: Int]()
        var last = [Int: Int]()
        for i in delimiters.indices.reversed() {
            let length = delimiters[i].range.length
            nextSame[i] = last[length]
            last[length] = i
        }
        var pieces: [(NSRange, String)] = []
        var i = 0
        while i < delimiters.count {
            let run = delimiters[i].range
            var backslashes = 0
            var preceding = run.location
            while preceding > 0 && input.character(at: preceding - 1) == 92 {
                backslashes += 1
                preceding -= 1
            }
            if backslashes % 2 == 1 { i += 1; continue }
            let lineStart = input.lineRange(for: NSRange(location: run.location, length: 0)).location
            let prefix = input.substring(with: NSRange(location: lineStart, length: run.location - lineStart))
            let openingLineEnd = NSMaxRange(input.lineRange(for: run))
            let info = input.substring(with: NSRange(location: NSMaxRange(run), length: openingLineEnd - NSMaxRange(run)))
            let isFence = !info.contains("`") && run.length >= 3 && prefix.count <= 3 && prefix.allSatisfy { $0 == " " }
            if isFence {
                let openingLine = input.lineRange(for: run)
                var j = i + 1
                var closing: Int?
                while j < delimiters.count {
                    let candidate = delimiters[j].range
                    let line = input.lineRange(for: candidate)
                    let before = input.substring(with: NSRange(location: line.location, length: candidate.location - line.location))
                    let after = input.substring(with: NSRange(location: NSMaxRange(candidate), length: NSMaxRange(line) - NSMaxRange(candidate)))
                    if candidate.length >= run.length && before.count <= 3 && before.allSatisfy({ $0 == " " }) && after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        closing = j; break
                    }
                    j += 1
                }
                let end = closing.map { NSMaxRange(delimiters[$0].range) } ?? input.length
                let contentEnd = closing.map { input.lineRange(for: delimiters[$0].range).location } ?? input.length
                var literal = input.substring(with: NSRange(location: NSMaxRange(openingLine), length: max(0, contentEnd - NSMaxRange(openingLine))))
                if literal.hasSuffix("\n") { literal.removeLast() }
                pieces.append((NSRange(location: lineStart, length: end - lineStart), literal))
                i = closing.map { $0 + 1 } ?? delimiters.count
            } else if let closing = nextSame[i] {
                let end = delimiters[closing].range
                var literal = input.substring(with: NSRange(location: NSMaxRange(run), length: end.location - NSMaxRange(run))).replacingOccurrences(of: "\n", with: " ")
                if literal.hasPrefix(" "), literal.hasSuffix(" "), !literal.allSatisfy({ $0 == " " }) {
                    literal.removeFirst(); literal.removeLast()
                }
                pieces.append((NSRange(location: run.location, length: NSMaxRange(end) - run.location), literal))
                i = closing + 1
            } else { i += 1 }
        }
        if !pieces.isEmpty {
            let output = NSMutableAttributedString(string: "")
            var cursor = 0
            for (range, literal) in pieces {
                output.append(resolveMarkdown(input.substring(with: NSRange(location: cursor, length: range.location - cursor)), depth: depth))
                output.append(NSAttributedString(string: literal, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: MessageTextScale.baseFontSize, weight: .regular),
                    .backgroundColor: NSColor.gray.withAlphaComponent(0.12)
                ]))
                cursor = NSMaxRange(range)
            }
            output.append(resolveMarkdown(input.substring(from: cursor), depth: depth))
            return output
        }
        return resolveMarkdownLine(raw, depth: depth)
    }

    private static func resolveMarkdownLine(_ raw: String, depth: Int = 0) -> NSAttributedString {
        // 1. Parse inline Markdown into an AttributedString.
        let math = MatrixMessageLimits.count("$", in: raw) <= MatrixMessageLimits.maximumMarkdownPieces * 2
            ? MathText.matches(in: raw) : []
        if !math.isEmpty {
            let output = NSMutableAttributedString(string: "")
            let input = raw as NSString
            var cursor = 0
            for match in math {
                output.append(resolveMarkdown(input.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), depth: depth + 1))
                let display = match.range(at: 1).location != NSNotFound
                let sourceRange = match.range(at: display ? 1 : 2)
                output.append(MathText.render(display ? input.substring(with: sourceRange).trimmingCharacters(in: .newlines) : input.substring(with: sourceRange), display: display))
                cursor = NSMaxRange(match.range)
            }
            output.append(resolveMarkdown(input.substring(from: cursor), depth: depth + 1))
            return output
        }
        var source: AttributedString
        if MatrixMessageLimits.markdownMarkers(in: raw) <= MatrixMessageLimits.maximumMarkdownMarkers,
           let md = try? AttributedString(
               markdown: raw,
               options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
           ) {
            source = md
        } else {
            source = AttributedString(raw)
        }

        // 2. Detect bare URLs with NSDataDetector.
        let plainString = String(source.characters)
        if let detector = messageLinkDetector {
            let matches = detector.matches(
                in: plainString,
                range: NSRange(plainString.startIndex..., in: plainString)
            )
            for match in matches {
                guard let urlRange = Range(match.range, in: plainString),
                      let attrRange = Range(urlRange, in: source)
                else { continue }
                if !source[attrRange].runs.contains(where: { $0.link != nil }) {
                    source[attrRange].link = match.messageURL
                }
            }
        }

        // 3. Link bare Matrix identifiers (@user:server, #room:server, etc.).
        MatrixIdentifierLinker.linkify(&source)

        // 4. Only then apply the link policy, so it covers every source above:
        //    Markdown's `[text](url)`, whose destination hides behind its text,
        //    as much as detected URLs.
        LinkPolicy.removeDisallowedLinks(in: &source)

        // 5. Bridge to NSAttributedString and resolve InlinePresentationIntent
        //    into concrete AppKit fonts and decorations.
        let baseFont = MessageTextScale.baseFont
        let result = NSMutableAttributedString(attributedString: NSAttributedString(source))
        let fullRange = NSRange(location: 0, length: result.length)

        // Ensure every range has a font.
        result.enumerateAttribute(.font, in: fullRange, options: []) { value, range, _ in
            if value == nil {
                result.addAttribute(.font, value: baseFont, range: range)
            }
        }

        // Resolve InlinePresentationIntent → font traits + decorations.
        result.enumerateAttribute(
            .inlinePresentationIntent, in: fullRange, options: []
        ) { value, range, _ in
            guard let raw = (value as? NSNumber)?.uintValue else { return }
            let intent = InlinePresentationIntent(rawValue: raw)

            if intent.contains(.code) {
                let mono = NSFont.monospacedSystemFont(
                    ofSize: baseFont.pointSize, weight: .regular
                )
                result.addAttribute(.font, value: mono, range: range)
                result.addAttribute(
                    .backgroundColor,
                    value: NSColor.gray.withAlphaComponent(0.12),
                    range: range
                )
            } else {
                var traits: NSFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
                if intent.contains(.emphasized) { traits.insert(.italic) }
                if !traits.isEmpty {
                    let font = baseFont.adding(traits)
                    result.addAttribute(.font, value: font, range: range)
                }
            }

            if intent.contains(.strikethrough) {
                result.addAttribute(
                    .strikethroughStyle,
                    value: NSUnderlineStyle.single.rawValue,
                    range: range
                )
            }
        }

        MessageLinkDisplay.shortenURLs(in: result)
        return result
    }
}

// MARK: - MatrixHTMLParser

/// Internal parser that converts Matrix HTML into `NSAttributedString`.
///
/// Uses a lightweight scanner to tokenize HTML into tags and text segments,
/// then maps the limited Matrix tag set directly to AppKit attributes. No
/// external dependencies — just Swift string processing and AppKit types.
private struct MatrixHTMLParser {
    /// Lists and quotes nested deeper than this are indented no further, so a
    /// message cannot push its text out of sight.
    static let deepestIndent = 8
 // swiftlint:disable:this type_body_length

    private let html: String

    init(_ html: String) {
        self.html = html
    }

    // MARK: - Allowed Tags

    /// Tags we actively render. Everything else is stripped (text preserved).
    private static let allowedTags: Set<String> = [
        "b", "strong", "i", "em", "u", "s", "del", "strike", "code", "a", "span",
        "sub", "sup", "br", "font", "details", "summary", "input",
        "p", "div", "blockquote", "pre", "h1", "h2", "h3", "h4", "h5", "h6",
        "hr", "ul", "ol", "li",
        "table", "thead", "tbody", "tr", "th", "td", "caption"
    ]

    /// Tags that introduce block-level breaks.
    private static let blockTags: Set<String> = [
        "p", "div", "blockquote", "pre", "h1", "h2", "h3", "h4", "h5", "h6",
        "hr", "ul", "ol", "li",
        "table", "caption", "tr"
    ]

    /// Void (self-closing) tags that have no closing counterpart.
    private static let voidTags: Set<String> = ["br", "hr", "input", "img", "area", "base", "col", "embed", "link", "meta", "param", "source", "track", "wbr"]

    /// Tags whose content (including text children) should be suppressed entirely.
    private static let opaqueContentTags: Set<String> = [
        "script", "style", "title", "head"
    ]

    // MARK: - Render State

    /// Per-element formatting state, pushed/popped as tags open/close.
    private struct Style {
        var bold = false
        var italic = false
        var isCode = false
        var isPreformatted = false
        var underline = false
        var strikethrough = false
        var baselineShift: Int = 0
        var foregroundColor: NSColor?
        var backgroundColor: NSColor?
        var linkURL: URL?
        var isSpoiler = false
    }

    // MARK: - Token Types

    /// A simple HTML token produced by the scanner.
    private enum Token {
        case text(String)
        case openTag(name: String, attributes: [String: String])
        case closeTag(name: String)
    }

    // MARK: - Parse Entry Point

    func parse() -> NSAttributedString? {
        // Strip <mx-reply>...</mx-reply> blocks per spec.
        let cleaned = removeMxReply(html)

        let tokens = tokenize(cleaned)
        var openTags = [String: [Int]]()
        var matchingClose = [Int: Int]()
        /// Closing tags nothing opened.
        var strayCloses = Set<Int>()
        for (index, token) in tokens.enumerated() {
            switch token {
            case .openTag(let name, _):
                openTags[name, default: []].append(index)
            case .closeTag(let name):
                if let opening = openTags[name]?.popLast() {
                    matchingClose[opening] = index
                } else {
                    strayCloses.insert(index)
                }
            default: break
            }
        }
        let result = NSMutableAttributedString()
        var styleStack: [Style] = [Style()]
        var blockquoteDepth = 0
        var listStack: [(ordered: Bool, counter: Int)] = []
        var suppressNextBlockBreak = false
        /// Nesting depth inside tags whose content should be suppressed (e.g. `<script>`).
        var opaqueDepth = 0
        var mathTags: [String] = []
        /// Whether the first `<td>`/`<th>` in the current `<tr>` has been emitted.
        var tableCells: [Bool] = [true]

        // Deferred block-element post-processing (headings, blockquotes, pre, list items).
        struct DeferredBlock {
            let tag: String
            let startIndex: Int
            var attributes: [String: String] = [:]
        }
        var deferredStack: [DeferredBlock] = []

        for (tokenIndex, token) in tokens.enumerated() {
            switch token {
            case .text(let text):
                // Suppress text inside opaque-content tags like <script>.
                guard opaqueDepth == 0, mathTags.isEmpty else { continue }

                let current = styleStack.last!
                let processed: String
                if current.isPreformatted {
                    processed = text
                } else {
                    // Collapse whitespace in non-preformatted context.
                    let collapsed = collapseWhitespace(text)
                    // Suppress whitespace-only text between block elements.
                    if collapsed.unicodeScalars.allSatisfy(\.properties.isWhitespace)
                        && result.length > 0 {
                        let lastChar = result.attributedSubstring(
                            from: NSRange(location: result.length - 1, length: 1)
                        ).string
                        if lastChar == "\n" { continue }
                    }
                    processed = collapsed
                }
                guard !processed.isEmpty else { continue }
                let attrs = buildAttributes(from: current)
                result.append(NSAttributedString(string: processed, attributes: attrs))

            case .openTag(let name, let attributes):
                let tag = name.lowercased()

                // Track nesting into opaque-content tags.
                if Self.opaqueContentTags.contains(tag) {
                    opaqueDepth += 1
                    continue
                }
                guard opaqueDepth == 0 else { continue }

                if !mathTags.isEmpty {
                    if !Self.voidTags.contains(tag) { mathTags.append(tag) }
                    continue
                }
                if (tag == "span" || tag == "div"), let latex = attributes["data-mx-maths"] {
                    if tag == "div" { ensureBlockBreak(in: result) }
                    result.append(MathText.render(latex, display: tag == "div"))
                    if tag == "div" { ensureBlockBreak(in: result) }
                    if matchingClose[tokenIndex] != nil { mathTags = [tag] }
                    continue
                }
                guard Self.allowedTags.contains(tag) else { continue }

                // Pre-element block break.
                if Self.blockTags.contains(tag) {
                    if suppressNextBlockBreak {
                        suppressNextBlockBreak = false
                    } else {
                        ensureBlockBreak(in: result)
                    }
                }

                // Push a copy of the current style.
                var style = styleStack.last!

                switch tag {
                case "input":
                    if attributes["type"]?.lowercased() == "checkbox" {
                        result.append(NSAttributedString(string: attributes["checked"] == nil ? "☐ " : "☑ ", attributes: buildAttributes(from: style)))
                    }
                case "details", "summary":
                    ensureNewline(in: result)
                case "b", "strong":
                    style.bold = true
                case "i", "em":
                    style.italic = true
                case "u":
                    style.underline = true
                case "s", "del", "strike":
                    style.strikethrough = true
                case "code":
                    style.isCode = true
                case "sub":
                    style.baselineShift -= 1
                case "sup":
                    style.baselineShift += 1
                case "br":
                    let attrs = buildAttributes(from: style)
                    result.append(NSAttributedString(string: "\n", attributes: attrs))
                case "a":
                    if let href = attributes["href"], !href.isEmpty,
                       let url = URL(string: href),
                       LinkPolicy.isOpenable(url) {
                        style.linkURL = url
                    }
                case "span":
                    if let colorHex = attributes["data-mx-color"], !colorHex.isEmpty {
                        style.foregroundColor = NSColor(matrixHex: colorHex)
                    }
                    if let bgHex = attributes["data-mx-bg-color"], !bgHex.isEmpty {
                        style.backgroundColor = NSColor(matrixHex: bgHex)
                    }
                    if attributes.keys.contains("data-mx-spoiler") {
                        style.isSpoiler = true
                    }
                case "font":
                    if let colorHex = attributes["data-mx-color"], !colorHex.isEmpty {
                        style.foregroundColor = NSColor(matrixHex: colorHex)
                    } else if let colorHex = attributes["color"], !colorHex.isEmpty {
                        style.foregroundColor = NSColor(matrixHex: colorHex)
                    }
                    if let bgHex = attributes["data-mx-bg-color"], !bgHex.isEmpty {
                        style.backgroundColor = NSColor(matrixHex: bgHex)
                    }

                case "p", "div":
                    deferredStack.append(DeferredBlock(tag: tag, startIndex: result.length))

                case "blockquote":
                    blockquoteDepth += 1
                    let baseFont = MessageTextScale.baseFont
                    let barString = "\u{2502} "
                    let barWidth = (barString as NSString)
                        .size(withAttributes: [.font: baseFont]).width
                    let paraStyle = NSMutableParagraphStyle()
                    paraStyle.firstLineHeadIndent = 0
                    paraStyle.headIndent = barWidth
                    paraStyle.tailIndent = -barWidth
                    let barAttrs: [NSAttributedString.Key: Any] = [
                        .font: baseFont,
                        .blockquoteBar: true,
                        .paragraphStyle: paraStyle
                    ]
                    result.append(NSAttributedString(string: barString, attributes: barAttrs))
                    suppressNextBlockBreak = true
                    deferredStack.append(DeferredBlock(
                        tag: tag, startIndex: result.length
                    ))

                case "pre":
                    style.isPreformatted = true
                    style.isCode = true
                    deferredStack.append(DeferredBlock(tag: tag, startIndex: result.length))

                case "h1", "h2", "h3", "h4", "h5", "h6":
                    style.bold = true
                    deferredStack.append(DeferredBlock(tag: tag, startIndex: result.length))

                case "hr":
                    let separator = NSAttributedString(
                        string: "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}",
                        attributes: [
                            .font: MessageTextScale.baseFont,
                            .foregroundColor: PlatformColor.separator
                        ]
                    )
                    result.append(separator)

                case "ul":
                    listStack.append((ordered: false, counter: 0))
                case "ol":
                    // Clamped: an unbounded start overflows the counter below,
                    // and a list that starts past ten thousand is not a list.
                    let startValue = attributes["start"].flatMap(Int.init).map { min(max($0, 0), 10_000) } ?? 1
                    listStack.append((ordered: true, counter: startValue - 1))

                case "li":
                    if !listStack.isEmpty {
                        let depth = listStack.count
                        let lastIndex = listStack.count - 1
                        let marker: String
                        if listStack[lastIndex].ordered {
                            listStack[lastIndex].counter += 1
                            marker = "\(listStack[lastIndex].counter). "
                        } else {
                            let bullets = ["\u{2022}", "\u{25E6}", "\u{2023}"]
                            marker = "\(bullets[min(depth - 1, bullets.count - 1)]) "
                        }
                        ensureNewline(in: result)
                        let baseFont = MessageTextScale.baseFont
                        let markerWidth = (marker as NSString)
                            .size(withAttributes: [.font: baseFont]).width
                        let basePad: CGFloat = 6.0
                        let leadingPad: CGFloat = basePad + CGFloat(min(depth, Self.deepestIndent) - 1) * 12.0
                        let contentIndent = leadingPad + markerWidth
                        let paraStyle = NSMutableParagraphStyle()
                        paraStyle.firstLineHeadIndent = leadingPad
                        paraStyle.headIndent = contentIndent
                        let markerAttrs: [NSAttributedString.Key: Any] = [
                            .font: baseFont,
                            .paragraphStyle: paraStyle
                        ]
                        result.append(NSAttributedString(string: marker, attributes: markerAttrs))
                        deferredStack.append(DeferredBlock(tag: tag, startIndex: result.length))
                    }

                // MARK: Table elements (tab-delimited fallback rendering)
                case "table", "thead", "tbody":
                    style.isCode = true
                    if tag == "table" {
                        tableCells.append(true)
                    }
                case "tr":
                    tableCells[tableCells.count - 1] = true
                case "caption":
                    style.bold = true
                case "th":
                    style.bold = true
                    if !tableCells[tableCells.count - 1] {
                        let attrs = buildAttributes(from: styleStack.last!)
                        result.append(NSAttributedString(string: "\t", attributes: attrs))
                    }
                    tableCells[tableCells.count - 1] = false
                case "td":
                    if !tableCells[tableCells.count - 1] {
                        let attrs = buildAttributes(from: styleStack.last!)
                        result.append(NSAttributedString(string: "\t", attributes: attrs))
                    }
                    tableCells[tableCells.count - 1] = false

                default:
                    break
                }

                // Push style for non-void tags.
                if !Self.voidTags.contains(tag) {
                    styleStack.append(style)
                }

            case .closeTag(let name):
                let tag = name.lowercased()
                if !mathTags.isEmpty {
                    if let index = mathTags.lastIndex(of: tag) { mathTags.removeSubrange(index...) }
                    continue
                }

                // Track leaving opaque-content tags.
                if Self.opaqueContentTags.contains(tag) {
                    opaqueDepth = max(0, opaqueDepth - 1)
                    continue
                }
                guard opaqueDepth == 0 else { continue }

                guard Self.allowedTags.contains(tag), !Self.voidTags.contains(tag) else {
                    continue
                }
                // It ends nothing: taking a style off for it would end
                // another's, and show what a spoiler hides.
                guard !strayCloses.contains(tokenIndex) else {
                    if Self.blockTags.contains(tag) { ensureBlockBreak(in: result) }
                    continue
                }

                switch tag {
                case "p", "div":
                    if let deferred = deferredStack.last, deferred.tag == tag {
                        deferredStack.removeLast()
                        let contentRange = NSRange(
                            location: deferred.startIndex,
                            length: result.length - deferred.startIndex
                        )
                        // Apply paragraph spacing only to top-level paragraphs.
                        // Inside blockquotes, the blockquote's own style handles spacing.
                        if contentRange.length > 0 && blockquoteDepth == 0 {
                            let style = NSMutableParagraphStyle()
                            style.paragraphSpacingBefore = 6
                            result.addAttribute(
                                .paragraphStyle, value: style, range: contentRange
                            )
                        }
                    }
                    ensureBlockBreak(in: result)

                case "blockquote":
                    if let deferred = deferredStack.last, deferred.tag == "blockquote" {
                        deferredStack.removeLast()
                        let contentRange = NSRange(
                            location: deferred.startIndex,
                            length: result.length - deferred.startIndex
                        )
                        if contentRange.length > 0 {
                            // Apply depth only where a nested blockquote hasn't
                            // already set a higher value.
                            result.enumerateAttribute(
                                .blockquoteDepth, in: contentRange, options: []
                            ) { value, range, _ in
                                let existing = value as? Int ?? 0
                                if blockquoteDepth > existing {
                                    result.addAttribute(
                                        .blockquoteDepth,
                                        value: blockquoteDepth,
                                        range: range
                                    )
                                }
                            }
                            // Apply paragraph style for blockquote wrapping.
                            let baseFont = MessageTextScale.baseFont
                            let barWidth = ("\u{2502} " as NSString)
                                .size(withAttributes: [.font: baseFont]).width
                            let style = NSMutableParagraphStyle()
                            style.firstLineHeadIndent = 0
                            style.headIndent = barWidth
                            style.tailIndent = -barWidth
                            style.paragraphSpacingBefore = 6
                            result.addAttribute(
                                .paragraphStyle, value: style, range: contentRange
                            )
                        }
                    }
                    blockquoteDepth -= 1
                    ensureBlockBreak(in: result)

                case "pre":
                    if let deferred = deferredStack.last, deferred.tag == "pre" {
                        deferredStack.removeLast()
                        let range = NSRange(
                            location: deferred.startIndex,
                            length: result.length - deferred.startIndex
                        )
                        if range.length > 0 {
                            result.addAttribute(
                                .backgroundColor,
                                value: NSColor.gray.withAlphaComponent(0.12),
                                range: range
                            )
                            let style = NSMutableParagraphStyle()
                            style.paragraphSpacingBefore = 6
                            style.paragraphSpacing = 6
                            result.addAttribute(.paragraphStyle, value: style, range: range)
                        }
                    }
                    ensureBlockBreak(in: result)

                case "h1", "h2", "h3", "h4", "h5", "h6":
                    if let deferred = deferredStack.last, deferred.tag == tag {
                        deferredStack.removeLast()
                        let range = NSRange(
                            location: deferred.startIndex,
                            length: result.length - deferred.startIndex
                        )
                        if range.length > 0 {
                            let level = max(1, Int(String(tag.last ?? "6")) ?? 6)
                            let scales: [CGFloat] = [1.5, 1.35, 1.2, 1.1, 1.05, 1.0]
                            let scale = scales[min(level - 1, scales.count - 1)]
                            let headingSize = MessageTextScale.baseFontSize * scale
                            let headingFont = NSFont.boldSystemFont(ofSize: headingSize)
                            result.addAttribute(.font, value: headingFont, range: range)
                            let style = NSMutableParagraphStyle()
                            style.paragraphSpacingBefore = 6
                            style.paragraphSpacing = 2
                            result.addAttribute(.paragraphStyle, value: style, range: range)
                        }
                    }
                    ensureBlockBreak(in: result)

                case "ul", "ol":
                    if !listStack.isEmpty {
                        listStack.removeLast()
                    }
                    ensureBlockBreak(in: result)

                case "li":
                    if let deferred = deferredStack.last, deferred.tag == "li" {
                        deferredStack.removeLast()
                        let contentRange = NSRange(
                            location: deferred.startIndex,
                            length: result.length - deferred.startIndex
                        )
                        if contentRange.length > 0 {
                            // Re-derive the paragraph style for this list depth.
                            let depth = listStack.count
                            if depth > 0 {
                                let baseFont = MessageTextScale.baseFont
                                // Use a placeholder marker to measure width consistently.
                                let sampleMarker = listStack[depth - 1].ordered ? "0. " : "\u{2022} "
                                let markerWidth = (sampleMarker as NSString)
                                    .size(withAttributes: [.font: baseFont]).width
                                let basePad: CGFloat = 6.0
                                let leadingPad = basePad + CGFloat(min(depth, Self.deepestIndent) - 1) * 12.0
                                let contentIndent = leadingPad + markerWidth
                                let style = NSMutableParagraphStyle()
                                style.firstLineHeadIndent = leadingPad
                                style.headIndent = contentIndent
                                result.addAttribute(
                                    .paragraphStyle, value: style, range: contentRange
                                )
                            }
                        }
                    }

                case "summary":
                    ensureNewline(in: result)
                case "table":
                    if tableCells.count > 1 { tableCells.removeLast() }
                    ensureBlockBreak(in: result)
                case "caption", "tr":
                    ensureBlockBreak(in: result)
                case "thead", "tbody", "th", "td":
                    break

                default:
                    break
                }

                // Pop style.
                if styleStack.count > 1 {
                    styleStack.removeLast()
                }
            }
        }

        // Trim trailing newlines.
        while result.length > 0 {
            let last = result.attributedSubstring(
                from: NSRange(location: result.length - 1, length: 1)
            ).string
            if last == "\n" {
                result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1))
            } else {
                break
            }
        }

        if result.length == 0 { return nil }

        // Detect bare URLs that are not wrapped in <a> tags.
        // This covers cases where the sending client includes a URL as plain
        // text in the `formatted_body` HTML (e.g. alongside mention links).
        // Since the text view disables automatic link detection, we must
        // handle this ourselves, mirroring the NSDataDetector pass in
        // resolveMarkdown().
        linkBareURLs(in: result)
        LinkPolicy.removeDisallowedLinks(in: result)
        MessageLinkDisplay.shortenURLs(in: result)

        return result
    }

    // MARK: - Attribute Builder

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func buildAttributes(from style: Style) -> [NSAttributedString.Key: Any] {
        let baseSize = MessageTextScale.baseFontSize
        var attrs: [NSAttributedString.Key: Any] = [:]

        // Font
        let font: NSFont
        if style.isCode || style.isPreformatted {
            let weight: NSFont.Weight = style.bold ? .bold : .regular
            font = NSFont.monospacedSystemFont(ofSize: baseSize, weight: weight)
        } else {
            var traits: NSFontDescriptor.SymbolicTraits = []
            if style.bold { traits.insert(.bold) }
            if style.italic { traits.insert(.italic) }
            if traits.isEmpty {
                font = NSFont.systemFont(ofSize: baseSize)
            } else {
                font = NSFont.systemFont(ofSize: baseSize).adding(traits)
            }
        }

        // Apply size scaling for sub/sup.
        if style.baselineShift != 0 {
            let scaledSize = baseSize * 0.75
            let scaledFont: NSFont
            if style.isCode {
                scaledFont = NSFont.monospacedSystemFont(
                    ofSize: scaledSize, weight: style.bold ? .bold : .regular
                )
            } else {
                var traits: NSFontDescriptor.SymbolicTraits = []
                if style.bold { traits.insert(.bold) }
                if style.italic { traits.insert(.italic) }
                scaledFont = NSFont.systemFont(ofSize: scaledSize).adding(traits)
            }
            attrs[.font] = scaledFont
            let offset = style.baselineShift > 0
                ? baseSize * 0.35
                : -(baseSize * 0.15)
            attrs[.baselineOffset] = offset
        } else {
            attrs[.font] = font
        }

        // Decorations
        if style.underline {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if style.strikethrough {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }

        // Colors
        if let fg = style.foregroundColor {
            attrs[.foregroundColor] = fg
        }
        if style.isCode && !style.isPreformatted {
            attrs[.backgroundColor] = NSColor.gray.withAlphaComponent(0.12)
        }
        if let bg = style.backgroundColor {
            attrs[.backgroundColor] = bg
        }

        // Spoiler
        if style.isSpoiler {
            attrs[.foregroundColor] = PlatformColor.label.withAlphaComponent(0.0)
            attrs[.backgroundColor] = PlatformColor.label.withAlphaComponent(0.8)
            attrs[.matrixSpoiler] = true
        }

        // Link
        if let url = style.linkURL {
            attrs[.link] = url
        }

        return attrs
    }

    // MARK: - HTML Tokenizer

    /// Tokenizes HTML into a sequence of text, open-tag, and close-tag tokens.
    /// Handles entity decoding, attribute parsing, and self-closing tags.
    ///
    /// Scans using the string's `unicodeScalars` view so that combining marks
    /// (e.g. U+0E4B) following `<` or `>` are not merged into a single
    /// grapheme cluster with the delimiter, which would cause `Character`-level
    /// comparisons like `firstIndex(of: ">")` to fail.
    private func tokenize(_ html: String) -> [Token] {
        var tokens: [Token] = []
        let scalars = html.unicodeScalars
        var index = scalars.startIndex

        while index < scalars.endIndex {
            if scalars[index] == "<" {
                // Try to parse a tag.
                let afterLT = scalars.index(after: index)
                if scalars[afterLT...].starts(with: "!--".unicodeScalars) {
                    index = Self.endOfComment(in: scalars, from: afterLT) ?? scalars.endIndex
                    continue
                }
                var cursor = afterLT
                var quote: Unicode.Scalar?
                while cursor < scalars.endIndex {
                    let scalar = scalars[cursor]
                    if let activeQuote = quote {
                        if scalar == activeQuote { quote = nil }
                    } else if scalar == "\"" || scalar == "'" {
                        quote = scalar
                    } else if scalar == ">" {
                        break
                    }
                    cursor = scalars.index(after: cursor)
                }
                if cursor < scalars.endIndex {
                    let tagEnd = cursor
                    let tagContent = String(scalars[afterLT..<tagEnd])
                    let tagString = tagContent.trimmingCharacters(in: .whitespaces)

                    if tagString.hasPrefix("!--") {
                        // HTML comment — skip entirely.
                        // Found on the scalar view itself: copying the rest of
                        // the message for every comment made a flood of them
                        // quadratic.
                        index = Self.endOfComment(in: scalars, from: afterLT) ?? scalars.endIndex
                        continue
                    } else if tagString.hasPrefix("!") || tagString.hasPrefix("?") {
                        // Doctype or processing instruction — skip.
                        index = scalars.index(after: tagEnd)
                        continue
                    } else if tagString.hasPrefix("/") {
                        // Close tag.
                        let name = String(tagString.dropFirst())
                            .trimmingCharacters(in: .whitespaces)
                            .lowercased()
                            .split(separator: " ").first
                            .map(String.init) ?? ""
                        if !name.isEmpty {
                            tokens.append(.closeTag(name: name))
                        }
                    } else {
                        // Open tag (possibly self-closing).
                        let (name, attributes) = parseTagContent(tagString)
                        let lowerName = name.lowercased()
                        tokens.append(.openTag(name: lowerName, attributes: attributes))
                        // If self-closing or a void element, auto-close.
                        if tagString.hasSuffix("/"), !Self.voidTags.contains(lowerName) {
                            tokens.append(.closeTag(name: lowerName))
                        }
                    }
                    index = scalars.index(after: tagEnd)
                } else {
                    // No `>` anywhere ahead, so no tag can follow either: the
                    // rest is text. Taking one character and rescanning would
                    // cost the remainder again for every `<` in it.
                    tokens.append(.text(decodeHTMLEntities(String(scalars[index...]))))
                    index = scalars.endIndex
                }
            } else {
                // Accumulate text until the next tag.
                var textEnd = index
                while textEnd < scalars.endIndex && scalars[textEnd] != "<" {
                    textEnd = scalars.index(after: textEnd)
                }
                let rawText = String(scalars[index..<textEnd])
                let decoded = decodeHTMLEntities(rawText)
                tokens.append(.text(decoded))
                index = textEnd
            }
        }

        return tokens
    }

    /// The index just past the `-->` closing a comment whose `<!--` starts at
    /// `start` (pointing at the `!`), or `nil` when it never closes.
    private static func endOfComment(
        in scalars: String.UnicodeScalarView, from start: String.UnicodeScalarView.Index
    ) -> String.UnicodeScalarView.Index? {
        var index = scalars.index(start, offsetBy: 3, limitedBy: scalars.endIndex) ?? scalars.endIndex
        var dashes = 0
        while index < scalars.endIndex {
            let scalar = scalars[index]
            index = scalars.index(after: index)
            if scalar == "-" {
                dashes += 1
            } else if scalar == ">" && dashes >= 2 {
                return index
            } else {
                dashes = 0
            }
        }
        return nil
    }

    /// Parses the content inside `< ... >` into a tag name and attribute dictionary.
    private func parseTagContent(_ content: String) -> (name: String, attributes: [String: String]) {
        // Remove trailing / for self-closing tags.
        var cleaned = content
        if cleaned.hasSuffix("/") {
            cleaned = String(cleaned.dropLast()).trimmingCharacters(in: .whitespaces)
        }

        // Split into parts: first is the tag name, rest are attributes.
        var index = cleaned.startIndex
        // Find end of tag name.
        while index < cleaned.endIndex && !cleaned[index].isWhitespace {
            index = cleaned.index(after: index)
        }
        let name = String(cleaned[cleaned.startIndex..<index])

        // Parse attributes.
        var attributes: [String: String] = [:]
        while index < cleaned.endIndex {
            while index < cleaned.endIndex && cleaned[index].isWhitespace {
                index = cleaned.index(after: index)
            }
            let nameStart = index
            while index < cleaned.endIndex && !cleaned[index].isWhitespace && cleaned[index] != "=" {
                index = cleaned.index(after: index)
            }
            let attrName = String(cleaned[nameStart..<index]).lowercased()
            while index < cleaned.endIndex && cleaned[index].isWhitespace {
                index = cleaned.index(after: index)
            }
            var value = ""
            if index < cleaned.endIndex && cleaned[index] == "=" {
                index = cleaned.index(after: index)
                while index < cleaned.endIndex && cleaned[index].isWhitespace {
                    index = cleaned.index(after: index)
                }
                if index < cleaned.endIndex && (cleaned[index] == "\"" || cleaned[index] == "'") {
                    let quote = cleaned[index]
                    index = cleaned.index(after: index)
                    let valueStart = index
                    while index < cleaned.endIndex && cleaned[index] != quote {
                        index = cleaned.index(after: index)
                    }
                    value = String(cleaned[valueStart..<index])
                    if index < cleaned.endIndex { index = cleaned.index(after: index) }
                } else {
                    let valueStart = index
                    while index < cleaned.endIndex && !cleaned[index].isWhitespace {
                        index = cleaned.index(after: index)
                    }
                    value = String(cleaned[valueStart..<index])
                }
            }
            if !attrName.isEmpty { attributes[attrName] = decodeHTMLEntities(value) }
        }

        return (name, attributes)
    }

    // MARK: - Preprocessing

    /// Removes `<mx-reply>...</mx-reply>` blocks from the HTML string.
    private func removeMxReply(_ html: String) -> String {
        guard let openRange = html.range(
            of: "<mx-reply>", options: .caseInsensitive
        ) else { return html }

        if let closeRange = html.range(
            of: "</mx-reply>", options: .caseInsensitive,
            range: openRange.upperBound..<html.endIndex
        ) {
            var result = html
            result.removeSubrange(openRange.lowerBound..<closeRange.upperBound)
            return result
        }
        // Unclosed mx-reply — remove from open tag to end.
        var result = html
        result.removeSubrange(openRange.lowerBound..<html.endIndex)
        return result
    }

    // MARK: - HTML Entity Decoding

    /// Decodes common HTML entities and numeric character references.
    private func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }

        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}"]
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "&" else {
                result.append(text[index])
                index = text.index(after: index)
                continue
            }
            let start = text.index(after: index)
            var end = start
            while end < text.endIndex && text[end] != ";" && text[end] != "&" && !text[end].isWhitespace {
                end = text.index(after: end)
            }
            if end < text.endIndex && text[end] == ";" {
                let entity = String(text[start..<end])
                var decoded = named[entity]
                if entity.hasPrefix("#") {
                    let digits = entity.dropFirst()
                    let isHex = digits.hasPrefix("x") || digits.hasPrefix("X")
                    if let value = UInt32(isHex ? String(digits.dropFirst()) : String(digits), radix: isHex ? 16 : 10),
                       let scalar = Unicode.Scalar(value) {
                        decoded = String(scalar)
                    }
                }
                if let decoded {
                    result.append(decoded)
                    index = text.index(after: end)
                    continue
                }
                result.append(contentsOf: text[index...end])
                index = text.index(after: end)
            } else {
                result.append(contentsOf: text[index..<end])
                index = end
            }
        }
        return result
    }

    // MARK: - Whitespace Helpers

    /// Collapses runs of whitespace into single spaces (HTML whitespace normalization).
    ///
    /// Operates on unicode scalars rather than grapheme clusters so that
    /// combining marks (e.g. U+0E4B Thai Mai Chattawa) following a space
    /// are preserved. Swift groups a space + combining mark into a single
    /// `Character` whose `.isWhitespace` returns `true`, which would
    /// silently discard the combining mark.
    private func collapseWhitespace(_ text: String) -> String {
        var result = ""
        var lastWasSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar == "\n" {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        return result
    }

    /// Ensures the result ends with a newline before a new block element.
    private func ensureBlockBreak(in result: NSMutableAttributedString) {
        guard result.length > 0 else { return }
        let lastChar = result.attributedSubstring(
            from: NSRange(location: result.length - 1, length: 1)
        ).string
        if lastChar != "\n" {
            result.append(NSAttributedString(string: "\n"))
        }
    }

    /// Ensures the result ends with a newline (single).
    private func ensureNewline(in result: NSMutableAttributedString) {
        guard result.length > 0 else { return }
        let lastChar = result.attributedSubstring(
            from: NSRange(location: result.length - 1, length: 1)
        ).string
        if lastChar != "\n" {
            result.append(NSAttributedString(string: "\n"))
        }
    }

    /// Detects bare URLs in the attributed string that are not already
    /// covered by an `<a>` tag and adds a `.link` attribute for them.
    ///
    /// This is needed because `isAutomaticLinkDetectionEnabled` is disabled
    /// on the text view, so any URL not wrapped in an `<a>` tag would be
    /// rendered as unclickable plain text.
    private func linkBareURLs(in result: NSMutableAttributedString) {
        let plainString = result.string
        guard let detector = messageLinkDetector else { return }

        let matches = detector.matches(
            in: plainString,
            range: NSRange(location: 0, length: result.length)
        )

        for match in matches {
            // Skip ranges that already have a .link attribute (from <a> tags).
            let existingLink = result.attribute(.link, at: match.range.location, effectiveRange: nil)
            if existingLink != nil { continue }

            if let url = match.messageURL {
                result.addAttribute(.link, value: url, range: match.range)
            }
        }
    }
}

// MARK: - NSColor Hex Initializer

extension NSColor {
    /// Creates a color from a Matrix hex color string (e.g. `"#ff0000"` or `"ff0000"`).
    convenience init?(matrixHex hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespaces)
        if cleaned.hasPrefix("#") {
            cleaned = String(cleaned.dropFirst())
        }
        guard cleaned.count == 6,
              let value = UInt64(cleaned, radix: 16)
        else { return nil }

        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}

// Display changes are cached with the parsed body; destinations stay intact.
enum MessageLinkDisplay {
    static func shortenURLs(in text: NSMutableAttributedString) {
        var replacements: [(NSRange, String)] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let url = value as? URL, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.lowercased() != "matrix.to" else { return }
            let label = text.attributedSubstring(from: range).string
            guard label.count > 64, label == url.absoluteString else { return }
            replacements.append((range, String(label.prefix(40)) + "…" + String(label.suffix(20))))
        }
        for (range, label) in replacements.reversed() {
            let attributes = text.attributes(at: range.location, effectiveRange: nil)
            text.replaceCharacters(in: range, with: NSAttributedString(string: label, attributes: attributes))
        }
    }
}
