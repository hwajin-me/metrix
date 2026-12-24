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
import os
import RelayInterface

private let logger = Logger(subsystem: "us.myong.metrix", category: "MessageSearch")

/// Full-text message search over the SDK's local store of decrypted events.
///
/// This previously called `POST /_matrix/client/v3/search` directly. That
/// endpoint cannot work for an encrypted room: the homeserver holds only
/// ciphertext, so there is no plaintext body to index, and every search came
/// back empty. It is the same reason Element X ships no message search and
/// Element Web needs Seshat, a separate local index.
///
/// The Rust SDK now searches its own store, which holds events *after*
/// decryption — so encrypted rooms are searchable, and no second index has to
/// be built or kept in sync.
///
/// The trade is coverage: only what this Mac has synced can be found. Messages
/// older than the local history are invisible here, where a server-side search
/// would have seen them — but only in unencrypted rooms, where it saw anything
/// at all.
@Observable
final class MessageSearchService: MessageSearchServiceProtocol {
    private(set) var results: [MessageSearchResult] = []
    private(set) var isSearching = false
    private(set) var hasMore = false

    /// Always `nil`.
    ///
    /// The iterator reports no total — it cannot know one without walking the
    /// whole store — and a guess would be worse than admitting that.
    private(set) var totalCount: Int?

    private let client: ClientProxyProtocol
    private var iterator: GlobalSearchIterator?
    @ObservationIgnored private var activeSearch: Task<Void, Error>?
    @ObservationIgnored private var generation: UInt64 = 0

    /// Results per batch. Enough to fill the sidebar without walking the store
    /// further than the user is likely to scroll.
    nonisolated private static let batchSize: UInt32 = 30

    private let loadedMessages: @MainActor (Set<String>?) -> [String: [TimelineMessage]]
    private var seenEventIDs = Set<String>()
    struct Scope: Sendable {
        let rooms: Set<String>?
        let senders: Set<String>?

        nonisolated init(_ filter: MessageSearchFilter?) {
            rooms = filter?.roomIds.map(Set.init)
            senders = filter?.senderIds.map(Set.init)
        }

        nonisolated var empty: Bool { rooms?.isEmpty == true || senders?.isEmpty == true }

        nonisolated func includes(room: String, sender: String) -> Bool {
            (rooms?.contains(room) ?? true) && (senders?.contains(sender) ?? true)
        }
    }
    private var scope = Scope(nil)
    private var cursor: LoadedSearchCursor?
    private var indexedBuffer: [MessageSearchResult] = []
    private var localBuffer: [MessageSearchResult] = []

    init(client: ClientProxyProtocol, loadedMessages: @escaping @MainActor (Set<String>?) -> [String: [TimelineMessage]] = { _ in [:] }) {
        self.loadedMessages = loadedMessages
        self.client = client
    }

    // MARK: - MessageSearchServiceProtocol

    func search(term: String, filter: MessageSearchFilter?) async throws {
        cancel()

        let query = Self.normalized(term)
        guard !query.isEmpty else { return }

        let request = generation
        isSearching = true
        defer {
            if request == generation {
                isSearching = false
                activeSearch = nil
            }
        }
        let work = Task {
            try Task.checkCancellation()
            try await runSearch(query, filter: filter, request: request)
        }
        activeSearch = work
        try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private func runSearch(_ query: String, filter: MessageSearchFilter?, request: UInt64) async throws {
        let selection = Scope(filter)
        guard !selection.empty else { return }
        scope = selection
        // Avoid snapshotting every open timeline for queries with no local matcher.
        async let local = Self.localMatches(query, snapshot: { [loadedMessages] in loadedMessages(selection.rooms) }, filter: filter)
        if EastAsianSearch.usesInitials(query) {
            let (continuation, matches) = await local
            guard request == generation, !Task.isCancelled else { return }
            cursor = continuation
            queue([], supplemental: matches)
            try await continueIfEmpty(request, previousCount: 0)
            return
        }

        let batch: [GlobalSearchResult]?
        do {
            batch = try await withPresentableFailure {
                let iterator = try await client.searchMessages(
                    query: query,
                    filter: Self.roomFilter(from: filter),
                    batchSize: Self.batchSize
                )
                // An older SDK call may return after the next search already started.
                guard request == generation, !Task.isCancelled else { throw CancellationError() }
                self.iterator = iterator
                return try await iterator.nextEvents()
            }
        } catch {
            guard request == generation, !Task.isCancelled, !(error is CancellationError) else {
                throw CancellationError()
            }
            let (continuation, fallback) = await local
            guard request == generation, !Task.isCancelled else { throw CancellationError() }
            iterator = nil
            cursor = continuation
            queue([], supplemental: fallback)
            try await continueIfEmpty(request, previousCount: 0)
            guard request == generation else { throw CancellationError() }
            // The caller can display the matches and explain their limited coverage.
            throw error
        }
        let (continuation, supplemental) = await local
        guard request == generation, !Task.isCancelled else { return }
        if batch == nil { iterator = nil }
        let indexed = (batch ?? []).compactMap(Self.searchResult(from:))
        cursor = continuation
        queue(indexed, supplemental: supplemental)
        try await continueIfEmpty(request, previousCount: 0)

        // Counts only. The search term is what the user is looking for in their
        // own messages, and the unified log is readable by anyone with access to
        // the machine — putting it there would leak exactly what the app exists
        // to protect.
        let raw: Int = batch?.count ?? -1
        let mapped: Int = results.count
        logger.debug("Search returned rawBatch=\(raw) mapped=\(mapped)")
    }

    @concurrent private static func localMatches(_ query: String, snapshot: @MainActor @Sendable () -> [String: [TimelineMessage]],
                                                  filter: MessageSearchFilter?) async -> (LoadedSearchCursor?, [MessageSearchResult]) {
        guard !Task.isCancelled, let matcher = EastAsianSearch(query) else { return (nil, []) }
        let rooms = await snapshot()
        guard !Task.isCancelled, !rooms.isEmpty else { return (nil, []) }
        let cursor = LoadedSearchCursor(matcher, rooms: rooms, filter: filter)
        let first = await cursor.next(limit: Int(Self.batchSize))
        return (first.more ? cursor : nil, first.hits)
    }

    private func queue(_ candidates: [MessageSearchResult], supplemental: [MessageSearchResult]) {
        indexedBuffer += candidates.filter { item in
            scope.includes(room: item.roomId, sender: item.sender)
        }
        localBuffer += supplemental
        // Only merge the lookahead pages. Late SDK pages can arrive out of order.
        var pending = (indexedBuffer + localBuffer).sorted(by: Self.newer)[...]
        let page = Self.nextPage(pending: &pending, seen: &seenEventIDs, limit: Int(Self.batchSize))
        indexedBuffer.removeAll { seenEventIDs.contains($0.eventId) }
        localBuffer.removeAll { seenEventIDs.contains($0.eventId) }
        if let last = results.last, let first = page.first, Self.newer(first, last) {
            results = Self.merge(results, page)
        } else {
            results.append(contentsOf: page)
        }
        hasMore = !indexedBuffer.isEmpty || !localBuffer.isEmpty || iterator != nil || cursor != nil
    }

    nonisolated private static func newer(_ a: MessageSearchResult, _ b: MessageSearchResult) -> Bool {
        a.timestamp == b.timestamp ? a.eventId < b.eventId : a.timestamp > b.timestamp
    }

    nonisolated static func merge(_ previous: [MessageSearchResult], _ page: [MessageSearchResult]) -> [MessageSearchResult] {
        var joined = [MessageSearchResult]()
        joined.reserveCapacity(previous.count + page.count)
        var a = previous[...], b = page[...]
        while let left = a.first, let right = b.first {
            joined.append(newer(right, left) ? b.removeFirst() : a.removeFirst())
        }
        joined.append(contentsOf: a)
        joined.append(contentsOf: b)
        return joined
    }

    static func nextPage(pending: inout ArraySlice<MessageSearchResult>, seen: inout Set<String>,
                         limit: Int) -> [MessageSearchResult] {
        var page: [MessageSearchResult] = []
        while let item = pending.first {
            if seen.contains(item.eventId) { pending.removeFirst(); continue }
            guard page.count < limit else { break }
            seen.insert(item.eventId)
            page.append(pending.removeFirst())
        }
        if pending.isEmpty { pending = [] }
        return page
    }

    public func loadMore() async throws {
        guard !Task.isCancelled, hasMore, !isSearching else { return }
        let request = generation
        isSearching = true
        defer { if request == generation { isSearching = false } }

        var indexed: [MessageSearchResult] = []
        if let iterator, indexedBuffer.count < Int(Self.batchSize) {
            let batch = try await withPresentableFailure { try await iterator.nextEvents() }
            guard request == generation else { return }
            if batch == nil { self.iterator = nil }
            indexed = (batch ?? []).compactMap(Self.searchResult(from:))
        }
        var local: [MessageSearchResult] = []
        if let cursor, localBuffer.count < Int(Self.batchSize) {
            let page = await cursor.next(limit: Int(Self.batchSize) - localBuffer.count)
            guard request == generation else { return }
            local = page.hits
            if !page.more { self.cursor = nil }
        }
        let previousCount = results.count
        queue(indexed, supplemental: local)
        try await continueIfEmpty(request, previousCount: previousCount)
    }

    // The SDK can return a whole page outside a room/sender filter.
    // Bound automatic lookahead and keep the iterator for manual paging.
    private func continueIfEmpty(_ request: UInt64, previousCount: Int) async throws {
        var extraPages = 0
        while request == generation, results.count == previousCount, !Task.isCancelled {
            guard cursor != nil || (iterator != nil && extraPages < 8) else { return }
            try await Task.sleep(for: .milliseconds(2))
            guard request == generation else { return }
            if let cursor {
                let page = await cursor.next(limit: Int(Self.batchSize))
                guard request == generation, !Task.isCancelled else { return }
                if !page.more { self.cursor = nil }
                queue([], supplemental: page.hits)
            } else if let iterator {
                extraPages += 1
                let batch = try await withPresentableFailure { try await iterator.nextEvents() }
                guard request == generation, !Task.isCancelled else { return }
                if batch == nil { self.iterator = nil }
                queue((batch ?? []).compactMap(Self.searchResult(from:)), supplemental: [])
            }
        }
    }

    private func withPresentableFailure<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch {
            throw Self.presentable(error)
        }
    }

    /// Turns an SDK search failure into something worth putting on screen.
    ///
    /// What the SDK throws is a Rust debug dump. The one behind this method
    /// reached the user as a full filesystem path plus the words "invalid MAC
    /// of the store key" — which explains nothing to the person searching, and
    /// explains where the index lives to anyone reading over their shoulder.
    private static func presentable(_ error: Error) -> Error {
        // Cancellation is not a failure: every keystroke supersedes the last
        // request, and the caller distinguishes the two by type.
        if error is CancellationError { return error }

        let description = String(describing: error)
        if ErrorReporter.rejectedRefresh(description) { return RelayError.sessionExpired }
        guard description.contains("IndexError") || description.contains("store key") else {
            logger.error("Search failed: \(description, privacy: .private)")
            return RelayError.searchFailed("Message search could not be completed.")
        }

        // The client holds the index open, so it cannot be replaced now.
        // Dropping the stamp makes the next launch rebuild it, which is what
        // the sentence below promises.
        guard AuthenticationService.invalidateSearchIndexStamp() else {
            return RelayError.searchFailed("The message index could not be opened or scheduled for repair. Try rebuilding it in Settings.")
        }
        logger.error("Search index unreadable; scheduled for rebuild on next launch")
        return RelayError.searchFailed(
            "The message index could not be opened. Metrix will rebuild it the next time it starts, "
            + "and search will work again after that."
        )
    }

    func cancel() {
        activeSearch?.cancel()
        activeSearch = nil
        generation &+= 1
        seenEventIDs.removeAll()
        scope = Scope(nil)
        cursor = nil
        indexedBuffer = []
        localBuffer = []
        isSearching = false
        results = []
        hasMore = false
        totalCount = nil
        // Dropping the iterator releases the SDK-side cursor.
        iterator = nil
    }

    // MARK: - Mapping

    /// Cleans up a query before it reaches the index.
    ///
    /// Signal normalises both sides — it strips punctuation and control
    /// characters from the indexed text and from the query, then wraps each
    /// token for prefix matching. We cannot follow it all the way: the SDK
    /// builds the index internally and documents neither its tokenizer nor its
    /// query syntax, so anything applied here is applied to one side only.
    ///
    /// What is left is the subset that cannot hurt:
    ///
    /// - **Canonical Unicode (NFC).** macOS dead keys produce decomposed
    ///   accents — `é` as `e` plus a combining mark — while text arriving over
    ///   the wire is composed. Without this, searching for `café` typed with a
    ///   dead key would never match the `café` in a message.
    /// - **Whitespace.** Trimmed at the ends and collapsed in the middle;
    ///   repeated spaces in a query are never intentional.
    ///
    /// Deliberately not done: stripping punctuation, which would break exact
    /// matches if the index keeps it, and appending `*` for prefix matching,
    /// which the SDK may take literally rather than as an operator. Both need
    /// the SDK to say what it does before they are safe.
    private static func normalized(_ term: String) -> String {
        term
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .precomposedStringWithCanonicalMapping
    }

    private static func roomFilter(from filter: MessageSearchFilter?) -> SearchRoomFilter {
        // The SDK filters by room category, not by explicit room IDs, so a
        // filter naming specific rooms cannot be expressed. Searching every
        // joined room and letting the caller narrow the results stays closer to
        // the intent than refusing the search.
        .rooms
    }

    private static func searchResult(from result: GlobalSearchResult) -> MessageSearchResult? {
        let event = result.result
        guard let body = body(from: event.content) else { return nil }

        var displayName: String?
        var avatarURL: String?
        if case .ready(let name, _, let avatar) = event.senderProfile {
            displayName = name
            avatarURL = avatar
        }

        return MessageSearchResult(
            eventId: event.eventId,
            roomId: result.roomId,
            roomName: nil,
            sender: event.sender,
            senderDisplayName: displayName,
            senderAvatarURL: avatarURL,
            body: body,
            // The SDK reports milliseconds since the epoch.
            timestamp: Date(timeIntervalSince1970: Double(event.timestamp) / 1000),
            rank: nil,
            highlights: []
        )
    }

    /// The displayable text of a matching event, or `nil` for events with none.
    ///
    /// Media captions count: a photo sent with a caption should be findable by
    /// that caption, which is what someone looking for it would expect.
    private static func body(from content: TimelineItemContent) -> String? {
        guard case .msgLike(let msgLike) = content,
              case .message(let message) = msgLike.kind
        else { return nil }

        switch message.msgType {
        case .text(let content):
            return content.body
        case .emote(let content):
            return content.body
        case .notice(let content):
            return content.body
        case .image(let content):
            return content.caption
        case .video(let content):
            return content.caption
        case .audio(let content):
            return content.caption
        case .file(let content):
            return content.caption
        default:
            return nil
        }
    }
}

/// Immutable room snapshots, with a max heap containing only the next
/// message from each timeline. A page never materializes older matches.
actor LoadedSearchCursor {
    struct Page: Sendable {
        let hits: [MessageSearchResult]
        let more: Bool
        let examined: Int
    }

    private struct Stream {
        let room: String
        let messages: [TimelineMessage]
        let order: [Int]?
        var position: Int
        var index: Int { order?[position] ?? position }
        var date: Date
    }

    private let matcher: EastAsianSearch
    private let senders: Set<String>?
    private var heap: [Stream] = []

    init(_ matcher: EastAsianSearch, rooms: [String: [TimelineMessage]], filter: MessageSearchFilter?) {
        self.matcher = matcher
        senders = filter?.senderIds.map(Set.init)
        let allowed = filter?.roomIds.map(Set.init)
        for (room, messages) in rooms where !messages.isEmpty && (allowed?.contains(room) ?? true) {
            if Task.isCancelled { return }
            // A backfilled or clock-skewed event can be out of timeline order.
            // Keep only offsets for these exceptional rooms.
            var order: [Int]?
            for i in 1..<messages.count {
                if i.isMultiple(of: 1024), Task.isCancelled { return }
                if messages[i].timestamp < messages[i - 1].timestamp {
                    do {
                        order = try messages.indices.sorted {
                            try Task.checkCancellation()
                            return messages[$0].timestamp < messages[$1].timestamp
                        }
                    } catch { return }
                    break
                }
            }
            heap.append(Stream(room: room, messages: messages, order: order, position: messages.count - 1,
                               date: messages[order?.last ?? (messages.count - 1)].timestamp))
        }
    }

    private var prepared = false
    private func newer(_ a: Int, _ b: Int) -> Bool {
        let lhs = heap[a].date, rhs = heap[b].date
        return lhs == rhs ? heap[a].room < heap[b].room : lhs > rhs
    }

    private func sift(_ root: Int) {
        var i = root
        while i * 2 + 1 < heap.count {
            var child = i * 2 + 1
            if child + 1 < heap.count, newer(child + 1, child) { child += 1 }
            if !newer(child, i) { break }
            heap.swapAt(child, i)
            i = child
        }
    }

    func next(limit: Int, budget: Int = 8192) async -> Page {
        if !prepared {
            for i in (0..<(heap.count / 2)).reversed() {
                if i.isMultiple(of: 256), Task.isCancelled { return Page(hits: [], more: false, examined: 0) }
                sift(i)
            }
            prepared = true
        }
        var hits: [MessageSearchResult] = []
        var ids = Set<String>()
        var examined = 0
        while !heap.isEmpty && hits.count < limit && examined < budget {
            if examined.isMultiple(of: 64), Task.isCancelled { break }
            // Drain an uninterrupted run without rebalancing after every miss.
            let rival = heap.count < 2 ? nil : heap[heap.count > 2 && newer(2, 1) ? 2 : 1].date
            var stream = heap[0]
            repeat {
                let i = stream.index
                if senders?.contains(stream.messages[i].senderID) ?? true,
                   let highlight = matcher.match(stream.messages[i].body) {
                    let message = stream.messages[i]
                    if message.eventID.hasPrefix("$"), ids.insert(message.eventID).inserted {
                        hits.append(MessageSearchResult(eventId: message.eventID, roomId: stream.room,
                            sender: message.senderID, senderDisplayName: message.senderDisplayName,
                            senderAvatarURL: message.senderAvatarURL, body: message.body,
                            timestamp: message.timestamp, highlights: [highlight]))
                    }
                }
                examined += 1
                stream.position -= 1
                if stream.position < 0 { break }
                stream.date = stream.messages[stream.index].timestamp
                if let rival, rival >= stream.date { break }
                if examined.isMultiple(of: 64), Task.isCancelled { break }
            } while hits.count < limit && examined < budget
            if stream.position < 0 {
                heap.swapAt(0, heap.count - 1)
                heap.removeLast()
            } else {
                heap[0] = stream
            }
            sift(0)
        }
        return Page(hits: hits, more: !heap.isEmpty, examined: examined)
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Exercise the same loaded-event matcher used by the app without a login.
public nonisolated enum MessageScaleProbe {
    public static func matchBatch(start: Int, count: Int, firstPage: Bool = false) async -> Bool {
        guard let matcher = EastAsianSearch(firstPage ? "ㅅㅇ" : "ㅈㅎ검증") else { return false }
        let bodies = ["서울 회의", "東京 ガイド", "Daily sync", "부산 출장", "資料です", "Release notes"]
        var rooms: [String: [TimelineMessage]] = [:]
        for i in start..<(start + count) {
            let id = "$event-\(i)"
            let text = i == start ? "정확검증" : bodies[i % bodies.count]
            let message = TimelineMessage(id: id, eventID: id, senderID: "@fixture",
                                          body: "\(text) \(i)", timestamp: Date(timeIntervalSince1970: Double(i)),
                                          isOutgoing: false)
            rooms["!r\(i / 10)", default: []].append(message)
        }
        let cursor = LoadedSearchCursor(matcher, rooms: rooms, filter: nil)
        let page = await cursor.next(limit: 30)
        if firstPage {
            let newest = (start + count - 1) / 6 * 6
            let expected = (0..<30).map { "$event-\(newest - 6 * $0)" }
            guard page.more, page.examined <= 180, page.hits.map(\.eventId) == expected else { return false }
            return true
        }
        guard page.hits.isEmpty, page.more else { return false }
        let tail = await cursor.next(limit: 30)
        return !tail.more && tail.hits.count == 1 && tail.hits.first?.eventId == "$event-\(start)"
    }
}
#endif
