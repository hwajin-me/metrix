import Foundation
import MatrixRustSDK

/// Text and media selection shared by sync and the notification extension.
enum NotificationBodyText {
    nonisolated static func caption(_ body: String?, formatted: String?, fallback: String) -> String {
        let value = plain(body ?? "", formatted: formatted)
        return value.contains(where: { !$0.isWhitespace }) ? value : fallback
    }

    /// Some bridges send movies as m.file rather than m.video.
    nonisolated static func isVideo(_ file: FileMessageContent) -> Bool {
        let mime = file.info?.mimetype?.lowercased().split(separator: ";").first ?? ""
        if mime.hasPrefix("video/") { return true }
        guard mime.isEmpty || mime == "application/octet-stream" else { return false }
        return ["mp4", "mov", "m4v", "webm", "mkv", "3gp"].contains((file.filename as NSString).pathExtension.lowercased())
    }

    /// Only called for reaction events admitted by Matrix push rules.
    /// Do not surface arbitrary keys (including custom emoji media URLs).
    nonisolated static func reaction(_ relation: [String: Any]?, target: String) -> String {
        guard relation?["rel_type"] as? String == "m.annotation",
              relation?["event_id"] as? String == target,
              let key = relation?["key"] as? String, key.utf8.count <= 128,
              !key.isEmpty, !key.contains(where: { $0.isWhitespace }),
              !key.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0.properties.isBidiControl }) else {
            return "Reacted to a message"
        }
        let emoji = key.count == 1 && (key.unicodeScalars.contains { $0.properties.isEmoji && $0.value > 127 }
            || key.unicodeScalars.contains("\u{20E3}"))
        let shortcode = key.wholeMatch(of: /^:[A-Za-z0-9_+-]{1,48}:$/) != nil
        return emoji || shortcode ? "Reacted \(key)" : "Reacted to a message"
    }

    /// Stickers may have a dedicated poster. Never interpret their body as a URL.
    nonisolated static func stickerSource(_ content: [String: Any]?) -> MediaSource? {
        let info = content?["info"] as? [String: Any]
        guard let url = info?["thumbnail_url"] as? String ?? content?["url"] as? String,
              url.hasPrefix("mxc://"), url.utf8.count <= 2048,
              let parts = URLComponents(string: url), parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.count > 1 else { return nil }
        return try? MediaSource.fromUrl(url: url)
    }

    /// Matrix custom emoji are inline images with a textual alternative.
    /// Read the label only; a banner never fetches URLs from formatted HTML.
    nonisolated private static func emojiLabels(in html: String) -> String {
        guard html.localizedCaseInsensitiveContains("data-mx-emoticon") else { return html }
        let tags = try! NSRegularExpression(pattern: #"(?i)<img\b[^>]*\sdata-mx-emoticon(?=[\s=/>])[^>]*>"#)
        let alt = try! NSRegularExpression(pattern: #"(?i)\salt\s*=\s*(["'])([^"'<>]{1,128})\1"#)
        var result = html
        for match in tags.matches(in: html, range: NSRange(html.startIndex..., in: html)).reversed() {
            guard let label = alt.firstMatch(in: html, range: match.range),
                  let value = Range(label.range(at: 2), in: html), let tag = Range(match.range, in: result) else { continue }
            result.replaceSubrange(tag, with: html[value])
        }
        return result
    }

    nonisolated static func plain(_ body: String, formatted: String?) -> String {
        guard !body.contains(where: { !$0.isWhitespace }), let formatted else { return body }
        var text = emojiLabels(in: formatted)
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
