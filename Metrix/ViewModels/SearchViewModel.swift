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
import RelayInterface

/// Concrete implementation of ``SearchViewModelProtocol`` for the sidebar search.
///
/// Provides client-side room filtering and holds server-side message search
/// results. The view model is owned by ``MainView`` and passed to
/// ``SearchResultsList``.
@Observable
final class SearchViewModel: SearchViewModelProtocol {
    enum Scope: String, CaseIterable {
        case all = "All", rooms = "Rooms", messages = "Messages", media = "Media"
        var includesMessages: Bool { self == .all || self == .messages }
    }

    var scope = Scope.all {
        didSet {
            guard oldValue.includesMessages != scope.includesMessages else { return }
            invalidateMessages()
        }
    }
    var messageQuery: String? { isActive && scope.includesMessages ? searchText : nil }

    private func invalidateMessages() {
        revision &+= 1
        failure = nil
        messageResults = []
        hasMoreMessages = false
        isSearchingMessages = messageQuery != nil
    }

    enum Failure: Equatable {
        case unavailable, expired, nextPage, partial
    }
    private(set) var failure: Failure?
    @ObservationIgnored private(set) var revision: UInt = 0
    var searchText = "" {
        didSet {
            guard oldValue != searchText else { return }
            // SwiftUI's onChange runs later. Never expose a page from the
            // previous query to a tap in the intervening render.
            if !isActive { scope = .all }
            invalidateMessages()
        }
    }

    func publish(_ results: [MessageSearchResult], hasMore: Bool, for request: UInt) {
        guard request == revision else { return }
        messageResults = results
        hasMoreMessages = hasMore
    }

    func runSearch(service: (any MessageSearchServiceProtocol)?, revision request: UInt,
                   more: Bool = false, reporter: ErrorReporter? = nil) async {
        guard request == revision, !Task.isCancelled, messageQuery != nil else { return }
        isSearchingMessages = true
        if !more { failure = nil }
        defer {
            if request == revision, !Task.isCancelled { isSearchingMessages = false }
        }
        guard let service else { failure = .unavailable; return }
        do {
            if more {
                try await service.loadMore()
            } else {
                try await service.search(term: searchText.trimmingCharacters(in: .whitespacesAndNewlines), filter: nil)
            }
            guard request == revision, !Task.isCancelled else { return }
            publish(service.results, hasMore: service.hasMore, for: request)
            if failure == .nextPage { failure = nil }
        } catch is CancellationError {
            return
        } catch {
            guard request == revision, !Task.isCancelled else { return }
            if !more { publish(service.results, hasMore: service.hasMore, for: request) }
            if let relay = error as? RelayError, case .sessionExpired = relay {
                if more { hasMoreMessages = false }
                reporter?.noteExpiredSession()
                failure = .expired
            } else if more {
                failure = .nextPage
            } else {
                failure = messageResults.isEmpty ? .unavailable : .partial
            }
        }
    }

    var isActive: Bool { scope == .media || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var messageResults: [MessageSearchResult] = []

    var hasMoreMessages = false

    // An expired indexed search can still have pages of already loaded matches.
    var canLoadMore: Bool { hasMoreMessages && failure != .nextPage }

    var isSearchingMessages = false

    var previousSelectedRoomId: String?

    func filteredRooms(from rooms: [RoomSummary], spaceId: String?) -> [RoomSummary] {
        guard isActive else { return [] }
        let eligible = RoomSearchQuery.eligible(rooms, space: spaceId)
        var matcher = RoomSearchMatcher()
        let query = RoomSearchQuery(text: searchText, rooms: eligible.map(RoomSearchQuery.Entry.init))
        return matcher.search(query).map { eligible[$0] }
    }

    func dismiss() {
        scope = .all
        failure = nil
        searchText = ""
        messageResults = []
        hasMoreMessages = false
        isSearchingMessages = false
    }
}

/// Only immutable values cross from observable room models to the search worker.
nonisolated struct RoomSearchQuery: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let id: String
        let name: String
        let alias: String?
        let user: String?
        let topic: String?

        #if DEBUG && targetEnvironment(simulator)
        init(id: String, name: String, alias: String?, topic: String?) {
            self.id = id
            self.name = name
            self.alias = alias
            self.topic = topic
            user = nil
        }
        #endif

        @MainActor init(_ room: RoomSummary) {
            id = room.id
            name = room.name
            alias = room.canonicalAlias
            user = room.directUserId
            topic = room.topic
        }
    }

    let text: String
    let rooms: [Entry]

    @MainActor static func resolve(_ ids: [String], in rooms: [RoomSummary]) -> [RoomSummary] {
        guard !ids.isEmpty else { return [] }
        let byID = Dictionary(rooms.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    @MainActor static func eligible(_ rooms: [RoomSummary], space: String?) -> [RoomSummary] {
        rooms.filter { includes($0, space: space) }
    }

    @MainActor private static func includes(_ room: RoomSummary, space: String?) -> Bool {
        guard room.membership == .joined, !room.isSpace else { return false }
        guard let space else { return true }
        if CombinedSpaces.isCombined(space) { return CombinedSpaces.shared.includes(room, in: space) }
        return room.parentSpaceIds.contains(space)
    }

    // Message-only search skips the room index. Resolve just the result page
    // against the live membership snapshot, even when there is no room query.
    @MainActor static func messageRoomNames(_ ids: Set<String>, in rooms: [RoomSummary], space: String?) -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        var names = [String: String]()
        for room in rooms where ids.contains(room.id) && includes(room, space: space) {
            if names[room.id] == nil { names[room.id] = room.name }
            if names.count == ids.count { break }
        }
        return names
    }
}

actor RoomSearchIndex {
    private var matcher = RoomSearchMatcher()

    func search(_ query: RoomSearchQuery) -> [Int] { matcher.search(query) }

    func clear() { matcher = RoomSearchMatcher() }

    func rebuild(_ query: RoomSearchQuery) -> [Int] {
        guard !Task.isCancelled else { return [] }
        if matcher.canRefresh(query.rooms) { return matcher.refresh(query) }
        var fresh = RoomSearchMatcher()
        let result = fresh.search(query)
        guard !Task.isCancelled else { return [] }
        matcher = fresh
        return result
    }

    var statistics: (count: Int, generated: Int, cachedQueries: Int) {
        (matcher.count, matcher.generated, matcher.cachedQueries)
    }
}

private nonisolated struct RoomSearchMatcher {
    private struct Field {
        let text: String
        let compact: String
        let initials: String

        init(_ folded: String) {
            text = folded
            // Only materialize a compact copy when there are spaces.
            if folded.unicodeScalars.contains(where: { $0.properties.isWhitespace }) {
                compact = String(folded.unicodeScalars.filter { !$0.properties.isWhitespace })
            } else {
                compact = folded
            }
            initials = EastAsianSearch.consonantRuns(compact)
        }

        func matches(_ term: Term) -> Bool {
            if let key = term.initials { return initials.contains(key) }
            if compact.contains(term.text) { return true }
            return term.mixed?.match(text) != nil
        }
    }

    private struct Term {
        let text: String
        let initials: String?
        let mixed: EastAsianSearch?

        init(_ value: String) {
            text = value
            initials = EastAsianSearch.onlyInitials(value) ? EastAsianSearch.consonantRuns(value) : nil
            mixed = initials == nil && EastAsianSearch.usesInitials(value) ? EastAsianSearch(value) : nil
        }
    }

    // Necessary conditions only. A collision adds a comparison, never a hit.
    // Build digit pairs on compacted fields so "12" also finds "1 2".
    private static func signature(_ value: String) -> UInt64 {
        var mask: UInt64 = 0
        var previousDigit: UInt8?
        for byte in value.utf8 {
            if byte >= 48 && byte <= 57 {
                let digit = byte - 48
                mask |= 1 << (26 + digit)
                if let previousDigit {
                    mask |= 1 << (36 + (previousDigit * 10 + digit) % 28)
                }
                previousDigit = digit
            } else {
                previousDigit = nil
                if byte >= 97 && byte <= 122 { mask |= 1 << (byte - 97) }
            }
        }
        return mask
    }

    // A single alias or user ID is common. Avoid a separate heap allocation
    // for a one-element array and two identical copies of a plain string.
    private enum Secondary {
        case none
        case plain(String)
        case fields([Field])

        func matches(_ key: Term) -> Bool {
            switch self {
            case .none: return false
            case .plain(let text):
                if key.initials != nil { return false }
                return text.contains(key.text) || key.mixed?.match(text) != nil
            case .fields(let fields): return fields.contains { $0.matches(key) }
            }
        }
    }

    private struct Document {
        let name: Field
        let secondary: Secondary
        let mask: UInt64
    }

    // The query already owns the source array. Share it, and keep the folded
    // fields in display order so typing doesn't hash every ID on each key.
    private var entries: [RoomSearchQuery.Entry] = []
    private var documents: [Document] = []
    private var recent: [(phrase: String, offsets: [Int])] = []
    private(set) var generated = 0
    var count: Int { documents.count }
    var cachedQueries: Int { recent.count }

    private func fold(_ text: String) -> String {
        // ASCII and already-composed Hangul have no kana, width or accent
        // conversions. Leave decomposed Jamo to the canonical normalizer.
        var needsLowercase = false
        var simple = true
        for scalar in text.unicodeScalars {
            if scalar.isASCII {
                if (65...90).contains(scalar.value) { needsLowercase = true }
            } else if !(0xAC00...0xD7A3).contains(scalar.value) {
                simple = false
                break
            }
        }
        if simple { return needsLowercase ? text.lowercased() : text }
        let folded = EastAsianSearch.folded(text)
        // Removing combining marks from kana would also discard dakuten.
        guard !folded.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) }) else { return folded }
        return folded.folding(options: .diacriticInsensitive, locale: nil)
    }

    private func document(_ entry: RoomSearchQuery.Entry) -> Document {
        let name = Field(fold(entry.name))
        var mask = Self.signature(name.compact)
        let secondary: Secondary
        switch (entry.alias, entry.user, entry.topic) {
        case (nil, nil, nil):
            secondary = .none
        case (let value?, nil, nil), (nil, let value?, nil), (nil, nil, let value?):
            if value.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) {
                let plain = value.lowercased()
                mask |= Self.signature(plain)
                secondary = .plain(plain)
            } else {
                let field = Field(fold(value))
                mask |= Self.signature(field.compact)
                secondary = .fields([field])
            }
        default:
            var fields: [Field] = []
            fields.reserveCapacity(3)
            for case let value? in [entry.alias, entry.user, entry.topic] {
                let field = Field(fold(value))
                mask |= Self.signature(field.compact)
                fields.append(field)
            }
            secondary = .fields(fields)
        }
        return Document(name: name, secondary: secondary, mask: mask)
    }

    func canRefresh(_ incoming: [RoomSearchQuery.Entry]) -> Bool {
        !entries.isEmpty && entries == incoming
    }

    /// Identical inputs produce identical fields, so replacing them one by
    /// one is safe even on cancellation. The actor serializes access. Changed
    /// inputs use the transactional replacement path in RoomSearchIndex.
    mutating func refresh(_ query: RoomSearchQuery) -> [Int] {
        for i in entries.indices {
            if i.isMultiple(of: 32), Task.isCancelled { return [] }
            let replacement = document(entries[i])
            documents[i] = replacement
        }
        generated = entries.count
        recent.removeAll()
        return search(query)
    }

    private mutating func synchronize(_ incoming: [RoomSearchQuery.Entry]) -> Bool {
        // Shared snapshots are unchanged. For other arrays compare the prefix only once.
        if entries.count == incoming.count, entries.withUnsafeBufferPointer({ previous in
            incoming.withUnsafeBufferPointer { previous.baseAddress == $0.baseAddress }
        }) { return true }
        // A changed field keeps its position. A room moving or disappearing
        // only needs a remap from the first displaced position onward.
        var edits: [(Int, Document)] = []
        var changed = 0
        let common = min(entries.count, incoming.count)
        var prefix = 0
        while prefix < common {
            if prefix.isMultiple(of: 32), Task.isCancelled { return false }
            if entries[prefix] != incoming[prefix] {
                guard entries[prefix].id == incoming[prefix].id else { break }
                edits.append((prefix, document(incoming[prefix])))
                changed += 1
            }
            prefix += 1
        }
        // An isolated deletion shifts the suffix but does not change its
        // fields. Avoid a temporary ID dictionary and a second suffix array.
        let removed = entries.count - incoming.count
        if removed == 0, prefix == common, edits.isEmpty {
            entries = incoming
            return true
        }
        if removed > 0, incoming.count > documents.capacity / 4,
           entries[(prefix + removed)...].elementsEqual(incoming[prefix...]) {
            guard !Task.isCancelled else { return false }
            documents.removeSubrange(prefix..<(prefix + removed))
            for (offset, replacement) in edits { documents[offset] = replacement }
            generated += changed
            entries = incoming
            recent.removeAll(keepingCapacity: true)
            return true
        }
        var suffix: [Document] = []
        suffix.reserveCapacity(incoming.count - prefix)
        if prefix < incoming.count {
            var old: [String: Int] = [:]
            if prefix < entries.count {
                old.reserveCapacity(entries.count - prefix)
                for i in prefix..<entries.count { old[entries[i].id] = i }
            }
            for i in prefix..<incoming.count {
                if i.isMultiple(of: 32), Task.isCancelled { return false }
                let entry = incoming[i]
                if let position = old[entry.id], entries[position] == entry {
                    suffix.append(documents[position])
                } else {
                    suffix.append(document(entry))
                    changed += 1
                }
            }
        }
        guard !Task.isCancelled else { return false }
        if prefix == 0 {
            documents = suffix
        } else {
            if documents.capacity > max(128, incoming.count * 4) {
                // A global search can narrow to a tiny Space. Release the
                // former buffer instead of retaining its full capacity.
                documents = Array(documents.prefix(prefix))
            } else if prefix < documents.count {
                documents.removeLast(documents.count - prefix)
            }
            documents.append(contentsOf: suffix)
            for (offset, replacement) in edits { documents[offset] = replacement }
        }
        generated += changed
        entries = incoming
        recent.removeAll(keepingCapacity: true)
        return true
    }

    mutating func search(_ query: RoomSearchQuery) -> [Int] {
        guard !Task.isCancelled else { return [] }
        let terms = fold(query.text).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty, !query.rooms.isEmpty else {
            self = RoomSearchMatcher()
            return []
        }
        guard synchronize(query.rooms) else { return [] }
        let phrase = terms.joined(separator: " ")
        if let cached = recent.first(where: { $0.phrase == phrase }) { return cached.offsets }
        let keys = terms.map(Term.init)
        let required: UInt64 = keys.contains(where: { $0.mixed != nil }) ? 0 : Self.signature(phrase)
        var ranks = Array(repeating: [Int](), count: 5)
        let initial = keys.count == 1 ? keys[0].initials : nil
        let completed = documents.withUnsafeBufferPointer { buffer in
            var position = 0
            while position < buffer.count {
                if position.isMultiple(of: 128), Task.isCancelled { return false }
                let offset = position
                position += 1
                guard buffer[offset].mask & required == required else { continue }
                let doc = buffer[offset]
                if let initial, !doc.name.initials.contains(initial) {
                    if doc.secondary.matches(keys[0]) { ranks[4].append(offset) }
                    continue
                }
                if doc.name.text == phrase { ranks[0].append(offset) }
                else if doc.name.text.hasPrefix(phrase) { ranks[1].append(offset) }
                else if doc.name.text.contains(phrase) { ranks[2].append(offset) }
                else if keys.count == 1 {
                    if initial != nil || doc.name.matches(keys[0]) { ranks[3].append(offset) }
                    else if doc.secondary.matches(keys[0]) { ranks[4].append(offset) }
                } else if keys.allSatisfy({ key in
                    doc.name.matches(key) || doc.secondary.matches(key)
                }) { ranks[4].append(offset) }
            }
            return true
        }
        guard completed else { return [] }
        let offsets = ranks.flatMap { $0 }
        // Backspacing and composing text often revisit recent prefixes.
        if offsets.count <= 16_384, phrase.utf8.count <= 1024 {
            if recent.count == 4 { recent.removeFirst() }
            recent.append((phrase, offsets))
        }
        return offsets
    }
}
