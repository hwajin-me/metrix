import Foundation
import RelayInterface

/// Replaces the names, IDs and addresses it recognizes in an activity log that
/// leaves the app. The same person or room keeps the same stand-in, so the log
/// still reads. A name in the middle of a text that nothing says is one stays:
/// what logs a new kind of name puts it in the metadata too, under one of ``kinds``.
nonisolated struct ActivityLogRedactor {
    /// What the values of these metadata keys are. They are looked for in every text.
    private static let kinds = [
        "roomId": "room", "roomName": "room", "userId": "user", "expected": "user", "actual": "user",
        "displayName": "user", "deviceId": "device", "deviceName": "device", "homeserver": "server", "fileName": "file",
    ]

    /// As the JSON file, with everything in it if `rooms` is `nil`. Off the
    /// main actor: a full log takes seconds.
    @concurrent static func export(_ events: [ActivityEvent], rooms: [String: String]?) async -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(rooms.map { redact(events, rooms: $0) } ?? events)
    }

    /// `rooms` has the names by room ID, a direct chat's being a person's.
    static func redact(_ events: [ActivityEvent], rooms: [String: String]) -> [ActivityEvent] {
        var redactor = Self()
        for (id, name) in rooms.sorted(by: { $0.key < $1.key }) { redactor.know(name, as: "room", sameAs: id) }
        for event in events {
            for (key, value) in event.metadata.sorted(by: { $0.key < $1.key }) {
                guard let kind = kinds[key] else { continue }
                redactor.know(value, as: kind, sameAs: key == "roomName" ? event.roomId : nil)
            }
        }
        return events.map { redactor.redact($0) }
    }

    // MARK: - Known names

    private var standIns: [String: String] = [:]
    private var counts: [String: Int] = [:]
    /// By their first word, the longest first: a name can be part of another.
    private var names: [String: [[Character]]] = [:]
    /// Those that cannot be part of an ID, looked for before the patterns: a
    /// file's name looks like a host.
    private var firstNames: [String: [[Character]]] = [:]
    /// Texts already done: most of a log says the same few things.
    private var done: [String: String] = [:]

    private mutating func know(_ name: String, as kind: String, sameAs id: String?) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, standIns[name] == nil else { return }
        standIns[name] = id.map { standIn(for: $0, kind: kind) } ?? standIn(for: name, kind: kind)
        let letters = Array(name)
        let key = String(Self.word(letters, at: 0))
        names[key, default: []].append(letters)
        names[key]!.sort { $0.count > $1.count }
        if kind == "file" || name.contains(where: \.isWhitespace) {
            firstNames[key, default: []].append(letters)
            firstNames[key]!.sort { $0.count > $1.count }
        }
    }

    private static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    /// The word that starts at `index`, or the one character there.
    private static func word(_ text: [Character], at index: Int) -> ArraySlice<Character> {
        var end = index + 1
        if isWord(text[index]) { while end < text.count, isWord(text[end]) { end += 1 } }
        return text[index..<end]
    }

    private mutating func standIn(for value: String, kind: String) -> String {
        if let known = standIns[value] { return known }
        counts[kind, default: 0] += 1
        let new = "\(kind)-\(counts[kind]!)"
        standIns[value] = new
        return new
    }

    // MARK: - Texts

    private mutating func redact(_ event: ActivityEvent) -> ActivityEvent {
        ActivityEvent(
            id: event.id, timestamp: event.timestamp, category: event.category, severity: event.severity,
            source: event.source, summary: redact(event.summary), detail: event.detail.map { redact($0) },
            roomId: event.roomId.map { standIn(for: $0, kind: "room") },
            metadata: Dictionary(uniqueKeysWithValues: event.metadata.map { key, value in
                (key, Self.kinds[key].map { standIn(for: value.trimmingCharacters(in: .whitespacesAndNewlines), kind: $0) } ?? redact(value))
            }))
    }

    private struct Pattern {
        let regex: NSRegularExpression
        /// What goes in the place of a match, from its groups. `nil` leaves it.
        let replace: @Sendable (inout ActivityLogRedactor, [String]) -> String?

        init(_ pattern: String, _ replace: @escaping @Sendable (inout ActivityLogRedactor, [String]) -> String?) {
            regex = try! NSRegularExpression(pattern: pattern)
            self.replace = replace
        }
    }

    private static func kind(ofID id: String) -> String {
        switch id.first { case "@": "user"; case "$": "event"; default: "room" }
    }

    /// In this order: what an earlier one replaced, a later one leaves alone.
    private static let patterns: [Pattern] = [
        // The Mac's user is often called what the person is.
        Pattern(#"/Users/[^/\s]+[^\s"'<>)\]”]*"#) { _, _ in "~" },
        // Any address, mxc:// too. What follows the host can name anything.
        Pattern(#"([A-Za-z][A-Za-z0-9+.\-]*)://([^\s/"'<>)\]”?#]*)[^\s"'<>)\]”]*"#) { redactor, match in
            match[1] + "://" + (match[2].isEmpty ? "…" : redactor.mark(match[2], "server"))
        },
        Pattern(#"matrix:(?:r|u|roomid|e)/[^\s"'<>)\]”]+"#) { _, _ in "matrix:…" },
        // An ID in part of an address: !, @, # and $ percent-encoded.
        Pattern(#"%(?:21|40|23|24)[^\s"'<>/?&,)\]]+"#) { redactor, match in
            let id = match[0].removingPercentEncoding ?? match[0]
            return redactor.mark(id, kind(ofID: id))
        },
        // A person as calls name them: with a device after the server.
        Pattern(#"(@[^\s:"',()\[\]<>]*:[A-Za-z0-9.\-]+(?::[0-9]{2,5}(?![A-Za-z0-9]))?)(?::([A-Za-z0-9_+/=\-]+)|_([A-Za-z0-9+/=\-]+)(?=_m\.call))?"#) { redactor, match in
            let device = match[2].isEmpty ? match[3] : match[2]
            return redactor.mark(match[1], "user") + (device.isEmpty ? "" : ":" + redactor.mark(device, "device"))
        },
        // Rooms, aliases and events, with a server or, as newer ones, without.
        Pattern(#"[!#$][^\s:"',()\[\]<>]+:[A-Za-z0-9.\-]+(?::[0-9]{2,5})?|[!$][A-Za-z0-9_\-]{20,}"#) { redactor, match in
            redactor.mark(match[0], kind(ofID: match[0]))
        },
        Pattern(#"\b(participantIds?: \[)([^\]]*)\]"#) { _, match in match[1] + "…]" },
        Pattern(#"\b((?i:from device |device(?: ?id)?: |member(?:\.id)?: |membershipID: |widgetId: |identity: |participantIds?: ))([A-Za-z0-9+/=_\-]{4,})"#) { redactor, match in
            match[1] + redactor.mark(match[2], "device")
        },
        // How most servers write a device: ten or so capitals and digits.
        Pattern(#"(?<![A-Za-z0-9_])(?=[A-Z0-9]*[A-Z])[A-Z0-9]{8,}(?![A-Za-z0-9_])"#) { redactor, match in
            redactor.mark(match[0], "device")
        },
        // macOS quotes the name of a file it cannot open.
        Pattern(#"“([^”]+)”"#) { redactor, match in "“" + redactor.mark(match[1], "file") + "”" },
        Pattern(#"(?<![0-9A-Za-z.])[0-9]{1,3}(?:\.[0-9]{1,3}){3}(?::[0-9]+)?(?![0-9A-Za-z.])"#) { redactor, match in
            redactor.mark(match[0], "address")
        },
        // IPv6, in full or shortened; three parts are a time of day.
        Pattern(#"(?<![\w:])(?:(?:[0-9A-Fa-f]{1,4}:){4,7}[0-9A-Fa-f]{1,4}|(?:[0-9A-Fa-f]{1,4}:)*[0-9A-Fa-f]{0,4}::[0-9A-Fa-f:]*[0-9A-Fa-f]{1,4})(?:%\w+)?(?![\w:])"#) { redactor, match in
            redactor.mark(match[0], "address")
        },
        // A host by itself, but not an event type or a class.
        Pattern(#"(?<![\w.@/\-])(?:[A-Za-z0-9\-]+\.)+[a-z]{2,24}(?::[0-9]+)?(?![\w\-]|\.[A-Za-z0-9])"#) { redactor, match in
            let first = match[0].prefix { $0 != "." }
            let isIdentifier = ["m", "org", "io", "com", "us", "net", "im"].contains(first)
                || (first.first?.isUppercase == true && first.contains(where: \.isLowercase))
            return isIdentifier ? nil : redactor.mark(match[0], "server")
        },
    ]

    /// Marks a stand-in, so that nothing after it looks into it.
    private static let open: Character = "\u{E000}", close: Character = "\u{E001}"

    private mutating func mark(_ value: String, _ kind: String) -> String {
        "\(Self.open)\(standIn(for: value, kind: kind))\(Self.close)"
    }

    private mutating func redact(_ text: String) -> String {
        if let known = done[text] { return known }
        var result = text.replacing("\u{E000}", with: "").replacing("\u{E001}", with: "")
        result = replace(firstNames, in: result)
        for pattern in Self.patterns {
            let whole = result as NSString
            let matches = pattern.regex.matches(in: result, range: NSRange(location: 0, length: whole.length))
            guard !matches.isEmpty else { continue }
            var changed = "", end = 0
            for match in matches {
                let groups = (0..<match.numberOfRanges).map { index in
                    let range = match.range(at: index)
                    return range.location == NSNotFound ? "" : whole.substring(with: range)
                }
                changed += whole.substring(with: NSRange(location: end, length: match.range.location - end))
                changed += pattern.replace(&self, groups) ?? groups[0]
                end = match.range.upperBound
            }
            result = changed + whole.substring(from: end)
        }
        result = replace(names, in: result).replacing("\u{E000}", with: "").replacing("\u{E001}", with: "")
        done[text] = result
        return result
    }

    /// Whole words only: a room called "a" is not every a.
    private func replace(_ names: [String: [[Character]]], in text: String) -> String {
        if names.isEmpty { return text }
        let text = Array(text)
        var result = "", index = 0
        while index < text.count {
            if text[index] == Self.open {
                let end = text[index...].firstIndex(of: Self.close) ?? text.endIndex - 1
                result += String(text[index...end])
                index = end + 1
                continue
            }
            let word = Self.word(text, at: index)
            let found = names[String(word)]?.first { name in
                let end = index + name.count
                return end <= text.count && text[index..<end].elementsEqual(name)
                    && (end == text.count || !Self.isWord(name.last!) || !Self.isWord(text[end]))
            }
            if let found {
                result += "\(Self.open)\(standIns[String(found)] ?? "…")\(Self.close)"
                index += found.count
            } else {
                result += String(word)
                index = word.endIndex
            }
        }
        return result
    }
}
