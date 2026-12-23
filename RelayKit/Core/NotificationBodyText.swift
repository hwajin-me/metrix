import Foundation


/// Text for banners when an event supplies only formatted HTML.
enum NotificationBodyText {
    nonisolated static func plain(_ body: String, formatted: String?) -> String {
        guard body.isEmpty, let formatted else { return body }
        var text = formatted
            .replacingOccurrences(of: "(?is)<mx-reply\\b[^>]*>.*?</mx-reply\\s*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)<br\\b[^>]*>|</(?:p|div|li|blockquote|h[1-6])\\s*>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        // Decode in one pass so escaped markup stays literal text.
        let pattern = "&(#(?:[xX][0-9a-fA-F]+|[0-9]+)|[a-zA-Z]+);"
        let regex = try! NSRegularExpression(pattern: pattern)
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let named = ["lt": "<", "gt": ">", "quot": "\"", "apos": "'", "amp": "&", "nbsp": " ",
                     "ndash": "–", "mdash": "—", "hellip": "…", "bull": "•", "copy": "©", "reg": "®"]
        for match in matches.reversed() {
            guard let range = Range(match.range, in: text),
                  let keyRange = Range(match.range(at: 1), in: text) else { continue }
            let key = String(text[keyRange])
            var decoded = named[key]
            if key.hasPrefix("#") {
                let hex = key.lowercased().hasPrefix("#x")
                if let value = UInt32(key.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
                   let scalar = UnicodeScalar(value) { decoded = String(scalar) }
            }
            if let decoded { text.replaceSubrange(range, with: decoded) }
        }
        return text.replacingOccurrences(of: "[\\t ]*\\n[\\t ]*", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
