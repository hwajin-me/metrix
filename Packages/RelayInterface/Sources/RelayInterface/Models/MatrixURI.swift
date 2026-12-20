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

/// A parsed Matrix URI representing a room, user, or event reference.
///
/// Supports both the standard `matrix:` URI scheme
/// ([MSC2312](https://github.com/matrix-org/matrix-spec-proposals/blob/main/proposals/2312-matrix-uri.md),
/// Matrix spec v1.2+) and legacy `https://matrix.to` navigation links.
///
/// ## `matrix:` URI Examples
///
/// ```
/// matrix:r/somewhere:example.org             → #somewhere:example.org
/// matrix:roomid/somewhere:example.org        → !somewhere:example.org
/// matrix:u/alice:example.org                 → @alice:example.org
/// matrix:roomid/room:server/e/event          → event permalink
/// ```
///
/// Metrix's own `metrix:` scheme takes the same paths, also after `//`, for
/// links meant for this app rather than whichever Matrix client is installed:
///
/// ```
/// metrix://r/somewhere:example.org
/// metrix://roomid/room:server/e/event?via=example.org
/// ```
///
/// ## `matrix.to` URL Examples
///
/// ```
/// https://matrix.to/#/#somewhere:example.org
/// https://matrix.to/#/!room:example.org
/// https://matrix.to/#/@alice:example.org
/// https://matrix.to/#/!room:example.org/$event:example.org
/// ```
public enum MatrixURI: Equatable, Sendable {
    /// A room referenced by its alias (e.g. `#somewhere:example.org`).
    case room(alias: String, via: [String])

    /// A room referenced by its ID (e.g. `!abc123:example.org`).
    case roomId(id: String, via: [String])

    /// A user referenced by their Matrix ID (e.g. `@alice:example.org`).
    case user(id: String)

    /// An event permalink within a room, given by its ID or an alias.
    case event(roomId: String, eventId: String, via: [String])

    /// The primary Matrix identifier with its sigil (e.g. `"#room:server"`, `"!id:server"`, `"@user:server"`).
    public var identifier: String {
        switch self {
        case .room(let alias, _): alias
        case .roomId(let id, _): id
        case .user(let id): id
        case .event(let roomId, _, _): roomId
        }
    }

    /// Whether this URI references a user (`@user:server`).
    public var isUser: Bool {
        if case .user = self { return true }
        return false
    }

    /// Whether this URI references a room (by alias or ID).
    public var isRoom: Bool {
        switch self {
        case .room, .roomId: return true
        default: return false
        }
    }

    /// The schemes that open Metrix: the one all Matrix clients share, and its own.
    public static let schemes: Set<String> = ["matrix", "metrix"]

    /// The servers named as able to help join the room.
    public var via: [String] {
        switch self {
        case .room(_, let via), .roomId(_, let via), .event(_, _, let via): via
        case .user: []
        }
    }

    /// Attempts to parse a URL as a `matrix:` URI or `https://matrix.to` link.
    ///
    /// - Parameter url: The URL to parse.
    /// - Returns: A ``MatrixURI`` value, or `nil` if the URL is not a recognized Matrix link.
    public init?(url: URL) {
        let scheme = url.scheme?.lowercased() ?? ""
        if Self.schemes.contains(scheme) {
            self.init(matrixSchemeURL: url)
        } else if scheme == "https", ["matrix.to", "www.matrix.to"].contains(url.host?.lowercased() ?? "") {
            self.init(matrixToURL: url)
        } else {
            return nil
        }
    }

    // MARK: - matrix: URI Parsing

    /// Parses a `matrix:` scheme URI.
    ///
    /// The path format is `{type}/{id}[/{type}/{id}]`, where type is one of:
    /// - `r` — room alias (sigil `#`)
    /// - `roomid` — room ID (sigil `!`)
    /// - `u` — user (sigil `@`)
    /// - `e` — event (sigil `$`), nested under a room
    private init?(matrixSchemeURL url: URL) {
        // The URI is opaque, so its path is what follows the scheme.
        let abs = url.absoluteString
        guard let colon = abs.firstIndex(of: ":") else { return nil }
        let raw = String(abs[abs.index(after: colon)...].prefix { $0 != "#" })

        // Split off query string.
        let pathPart: String
        let queryPart: String?
        if let queryStart = raw.firstIndex(of: "?") {
            pathPart = String(raw[raw.startIndex..<queryStart])
            queryPart = String(raw[raw.index(after: queryStart)...])
        } else {
            pathPart = raw
            queryPart = nil
        }

        let via = Self.parseVia(query: queryPart)
        let segments = pathPart.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        guard segments.count >= 2 else { return nil }

        let entityType = segments[0]
        let entityId = Self.decode(segments[1])

        // Only a room ID may lack a server name (room version 12).
        guard !entityId.isEmpty, entityType == "roomid" || entityId.contains(":") else { return nil }

        // An event under its room: .../e/event. "event", like "room" and
        // "user" below, is the older spelling.
        var eventId: String?
        if segments.count >= 4, ["e", "event"].contains(segments[2]) {
            // The event may come with its sigil already, percent-encoded.
            let decoded = Self.decode(segments[3])
            eventId = decoded.hasPrefix("$") ? decoded : "$" + decoded
            guard decoded.count > (decoded.hasPrefix("$") ? 1 : 0) else { return nil }
        }

        switch entityType {
        case "r", "room":
            let alias = "#\(entityId)"
            self = eventId.map { .event(roomId: alias, eventId: $0, via: via) } ?? .room(alias: alias, via: via)

        case "roomid":
            let id = "!\(entityId)"
            self = eventId.map { .event(roomId: id, eventId: $0, via: via) } ?? .roomId(id: id, via: via)

        case "u", "user":
            self = .user(id: "@\(entityId)")

        default:
            return nil
        }
    }

    // MARK: - matrix.to URL Parsing

    /// Parses a `https://matrix.to/#/...` URL.
    ///
    /// The fragment contains the identifier (with sigil) and optional event ID suffix.
    /// Query parameters (`?via=server`) may be on the URL or within the fragment.
    private init?(matrixToURL url: URL) {
        guard let fragment = url.fragment, fragment.hasPrefix("/") else { return nil }

        var raw = String(fragment.dropFirst())

        // Extract query parameters from the fragment or the URL itself.
        let queryPart: String?
        if let queryStart = raw.firstIndex(of: "?") {
            queryPart = String(raw[raw.index(after: queryStart)...])
            raw = String(raw[raw.startIndex..<queryStart])
        } else {
            queryPart = url.query
        }

        let via = Self.parseVia(query: queryPart)

        // Strip event permalink suffix (/$eventId).
        var eventIdRaw: String?
        if let eventStart = raw.range(of: "/(\\$|%24)", options: .regularExpression) {
            eventIdRaw = String(raw[raw.index(after: eventStart.lowerBound)...])
            raw = String(raw[raw.startIndex..<eventStart.lowerBound])
        }

        let identifier = Self.decode(raw)
        // More than a sigil, and a server name except for a room ID, as in a
        // matrix: link: "#" or "@" alone names nobody.
        guard identifier.count > 1, identifier.hasPrefix("!") || identifier.contains(":") else { return nil }

        if identifier.hasPrefix("@") {
            self = .user(id: identifier)
        } else if identifier.hasPrefix("!") || identifier.hasPrefix("#") {
            if let eventId = eventIdRaw.map(Self.decode) {
                self = .event(roomId: identifier, eventId: eventId, via: via)
            } else if identifier.hasPrefix("!") {
                self = .roomId(id: identifier, via: via)
            } else {
                self = .room(alias: identifier, via: via)
            }
        } else {
            return nil
        }
    }

    // MARK: - Helpers

    /// Extracts `via` parameter values from a query string.
    private static func parseVia(query: String?) -> [String] {
        guard let query else { return [] }
        return query
            .split(separator: "&")
            .compactMap { param -> String? in
                let parts = param.split(separator: "=", maxSplits: 1)
                guard parts.count == 2, parts[0] == "via" else { return nil }
                return String(parts[1]).removingPercentEncoding ?? String(parts[1])
            }
    }

    /// Percent-decodes a string.
    private static func decode(_ value: String) -> String {
        value.removingPercentEncoding ?? value
    }
}
