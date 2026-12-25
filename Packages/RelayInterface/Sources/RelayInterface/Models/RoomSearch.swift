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

/// How well a conversation answers what was typed into a picker.
public enum RoomSearch {
    /// The matching rooms, best first. Equally good ones keep the order given.
    /// An empty term returns the rooms unchanged.
    public static func rank(_ rooms: [RoomSummary], for term: String) -> [RoomSummary] {
        let needle = fold(term.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return rooms }
        return rooms.enumerated()
            .compactMap { offset, room in
                score(needle, name: room.name, identifiers: [room.canonicalAlias, room.directUserId])
                    .map { (score: $0, offset: offset, room: room) }
            }
            .sorted { ($0.score, $0.offset) < ($1.score, $1.offset) }
            .map(\.room)
    }

    /// Lower is better; `nil` does not match. `needle` must be folded.
    static func score(_ needle: String, name: String, identifiers: [String?]) -> Int? {
        let name = fold(name)
        if name == needle { return 0 }
        if name.hasPrefix(needle) { return 1 }
        if name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(needle) }) { return 2 }
        if name.contains(needle) { return 3 }
        if identifiers.contains(where: { $0.map { fold($0).contains(needle) } ?? false }) { return 4 }
        // Letters in order with others between, as "dsgn" for "Design". One
        // letter would match nearly everything.
        guard needle.count > 1 else { return nil }
        var rest = Substring(needle)
        for character in name where character == rest.first {
            rest = rest.dropFirst()
            if rest.isEmpty { return 5 }
        }
        return nil
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }
}

public extension RoomSummary {
    /// The `matrix.to` address of a room or space, by alias where it has one.
    /// An ID says nothing of where the room is, so it takes `via` as well.
    static func matrixToURL(alias: String?, id: String, via: String? = nil) -> URL {
        matrixToURL(path: [alias ?? id], via: alias == nil ? via : nil)
    }

    /// The `matrix.to` address of one message. `via` names a server that is in
    /// the room, for readers whose own server is not.
    static func matrixToURL(roomId: String, eventId: String, via: String?) -> URL {
        matrixToURL(path: [roomId, eventId], via: via)
    }

    /// The server in a Matrix user ID, which is in every room that user is in.
    static func server(ofUser userId: String?) -> String? {
        guard let parts = userId?.split(separator: ":", maxSplits: 1), parts.count == 2 else { return nil }
        return String(parts[1])
    }

    private static func matrixToURL(path: [String], via: String?) -> URL {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~!$:@"))
        let encode = { (text: String) in text.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        let query = via.map { "?via=\(encode($0))" } ?? ""
        return URL(string: "https://matrix.to/#/\(path.map(encode).joined(separator: "/"))\(query)") ?? URL(string: "https://matrix.to/")!
    }
}
