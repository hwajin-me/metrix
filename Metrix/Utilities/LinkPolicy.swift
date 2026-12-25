// Copyright 2026 Denis Florent Media Group SRL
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

/// Which links in message text Metrix makes clickable, and will open.
///
/// Message text is written by other people, and a clicked link is handed to
/// `NSWorkspace`, which opens anything macOS has a handler for. `NSDataDetector`
/// alone recognises `file:`, `smb:`, `afp:`, `vnc:`, `ssh:`, `shortcuts:` and
/// `applescript:` URLs in plain text, and inline Markdown turns
/// `[the photos](smb://…)` into a link whose destination is hidden behind its
/// text. Launching an app, mounting a hostile share or opening Script Editor
/// with a prepared script would each be one click away.
///
/// So the policy is applied to the finished text, whatever produced the link —
/// HTML, Markdown or detection — and again at click time, for any path that
/// adds a link later.
enum LinkPolicy {
    /// Web, mail and torrent links, and `matrix:` and `metrix:` URIs, which Metrix resolves
    /// itself and never passes to `NSWorkspace`. Not `ftp`: Finder answers it
    /// by mounting the server, the same hostile-share risk as `smb` or `afp`.
    static let allowedSchemes: Set<String> = ["https", "http", "mailto", "magnet", "matrix", "metrix"]

    static func isOpenable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "tel" {
            let number = url.absoluteString.dropFirst(4)
            let digits = number.first == "+" ? number.dropFirst() : number
            return (7...15).contains(digits.count) && digits.allSatisfy { $0.isASCII && $0.isNumber }
        }
        return allowedSchemes.contains(scheme)
    }

    static func copyValue(_ url: URL) -> String {
        switch url.scheme?.lowercased() {
        case "tel", "mailto":
            let payload = url.absoluteString.dropFirst((url.scheme?.count ?? 0) + 1)
            let address = String(payload.prefix { $0 != "?" && $0 != "#" })
            return address.removingPercentEncoding ?? address
        default: return url.absoluteString
        }
    }

    /// Whether a link may be handed to another app. `matrix:` is openable in
    /// Metrix but has no meaning outside it.
    static func opensOutside(_ url: URL) -> Bool {
        isOpenable(url) && !MatrixURI.schemes.contains(url.scheme?.lowercased() ?? "")
    }

    /// The link attribute's value as a URL, whichever form it was stored in.
    /// Whether opening `url` needs a yes first: a torrent link, which starts
    /// another app's download, or a link whose text names another site than
    /// the one it opens — `<a href="https://evil.example">https://bank.example</a>`.
    static func needsConfirmation(_ url: URL, shownText: String) -> Bool {
        if url.scheme?.lowercased() == "mailto", shownText == copyValue(url) { return false }
        if url.scheme?.lowercased() == "magnet" { return true }
        guard let shownHost = host(namedIn: shownText) else { return false }
        return shownHost != normalizedHost(url.host)
    }

    /// The site a link's text names, if the text is an address.
    static func host(namedIn text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" "), trimmed.contains(".") else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let components = URLComponents(string: candidate), let host = components.host, host.contains(".") else { return nil }
        return normalizedHost(host)
    }

    private static func normalizedHost(_ host: String?) -> String? {
        guard var host = host?.lowercased() else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if host.hasSuffix(".") { host.removeLast() }
        return host
    }

    static func url(from linkValue: Any) -> URL? {
        switch linkValue {
        case let url as URL: url
        case let string as String: URL(string: string)
        default: nil
        }
    }

    /// Strips every link the policy does not allow, leaving its text in place.
    static func removeDisallowedLinks(in text: inout AttributedString) {
        for run in text.runs {
            if let url = run.link, !isOpenable(url) {
                text[run.range].link = nil
            }
        }
    }

    /// Strips every link the policy does not allow, leaving its text in place.
    static func removeDisallowedLinks(in text: NSMutableAttributedString) {
        var disallowed: [NSRange] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let value else { return }
            if let url = url(from: value), isOpenable(url) { return }
            disallowed.append(range)
        }
        for range in disallowed {
            text.removeAttribute(.link, range: range)
        }
    }
}
