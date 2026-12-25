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

import Foundation
import Observation
import RelayInterface
import Testing

@testable import Metrix
@testable import RelayKit

/// Pins the fixes from the September 2026 code audit that can be exercised
/// without a homeserver.
@MainActor
struct AuditFixesTests {
    @Test @MainActor
    func mediaSourceIdentity() {
        var item = TimelineMessage(id: "$a", senderID: "a", body: "a", timestamp: .now, isOutgoing: false)
        item.kind = .image
        item.mediaInfo = .init(mxcURL: "mxc://host/a", filename: "a")
        let original = OCRSource(item, reveal: true)
        #expect(original != nil)
        #expect(OCRSource(item, reveal: false) == nil)
        item.mediaInfo?.mxcURL = "mxc://host/b"
        #expect(OCRSource(item, reveal: true) != original)
        #expect(MediaService.mediaKey("u", "a") != MediaService.mediaKey("u", "b"))
        #expect(MediaService.mediaKey("u", nil) != MediaService.mediaKey("u", "a"))
    }

    @Test @MainActor
    func sharedMediaDownload() async {
        let pool = MediaDownloads()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        var iterator = started.makeAsyncIterator()
        let first = Task {
            await pool.fetch("same") {
                signal.yield(())
                for await _ in gate { break }
                return Task.isCancelled ? nil : Data([7])
            }
        }
        _ = await iterator.next()
        // This main-actor task runs once the second subscription suspends.
        Task { @MainActor in
            first.cancel()
            _ = await first.value
            release.yield(())
        }
        let shared = await pool.fetch("same") { Data([9]) }
        #expect(shared == Data([7]))
        #expect(await first.value == nil)
    }

    @Test @MainActor
    func mediaDownloadCancellation() async {
        let pool = MediaDownloads()
        let (started, signal) = AsyncStream<Void>.makeStream()
        var iterator = started.makeAsyncIterator()
        let first = Task {
            await pool.fetch("a") {
                signal.yield(())
                try? await Task.sleep(for: .seconds(20))
                return Data([1])
            }
        }
        _ = await iterator.next()
        first.cancel()
        #expect(await first.value == nil)
        #expect(await pool.fetch("a") { Data([2]) } == Data([2]))
        let next = Task {
            await pool.fetch("a") {
                signal.yield(())
                try? await Task.sleep(for: .seconds(20))
                return Data([3])
            }
        }
        _ = await iterator.next()
        pool.cancelAll()
        #expect(await next.value == nil)
        #expect(await pool.fetch("a") { Data([4]) } == Data([4]))
    }

    @Test @MainActor
    func unreadAcrossPages() {
        func item(_ id: String, _ kind: TimelineMessage.Kind = .text, own: Bool = false) -> TimelineMessage {
            TimelineMessage(id: id, senderID: "author", body: "x", timestamp: .now, isOutgoing: own, kind: kind)
        }
        var boundary = UnreadBoundary(count: 3)
        let initial = [item("b"), item("join", .membership), item("mine", own: true), item("c")]
        #expect(boundary.resolve(in: initial) == nil)
        let page = [item("old"), item("a"), item("state", .stateEvent)] + initial + [item("later")]
        #expect(boundary.resolve(in: page) == "a")
        #expect(boundary.resolve(in: page) == nil)
        boundary = UnreadBoundary(count: 1)
        #expect(boundary.resolve(in: page) == "later")
        boundary = UnreadBoundary(count: 0)
        #expect(boundary.resolve(in: page) == nil)
    }

    @Test @MainActor
    func timelineRowReuse() {
        let cache = TimelineRowCache()
        var reads = 0
        func source() -> [TimelineMessage] {
            reads += 1
            return [TimelineMessage(id: "1", senderID: "a", body: "joined", timestamp: .now,
                                    isOutgoing: false, kind: .membership)]
        }
        func render(_ version: UInt, _ membership: Bool, _ start: Bool) -> TimelineRowCache.Snapshot {
            cache.snapshot(.init(version: version, reachedStart: start, membership: membership, state: true),
                           messages: source())
        }
        #expect(render(0, false, false).rows.isEmpty)
        #expect(render(0, false, false).membershipCount == 1)
        #expect(reads == 1)
        #expect(render(0, true, false).rows.count == 1)
        _ = render(1, true, false)
        _ = render(1, true, true)
        #expect(reads == 4)
    }

    @Test @MainActor
    func messageReaders() {
        func item(_ id: String, _ readers: [String], thread: String? = nil) -> TimelineMessage {
            TimelineMessage(id: id, senderID: "author", body: "Test", timestamp: .now,
                            isOutgoing: false, threadRootEventID: thread, readByUserIds: readers)
        }
        let target = item("$1", ["author", "a", "b"])
        let reply = item("$2", ["thread"], thread: "$1")
        let last = item("$3", ["c", "d", "e", "f", "g", "a"])
        let pending = item("local", [])
        let messages = [item("$0", ["earlier"]), target, reply, pending, last]
        let previews = MessageReaders.previews(in: messages)
        #expect(previews[1] == ["c", "d", "e", "f"])
        #expect(previews[2] == ["thread"])
        #expect(previews[3].isEmpty)
        #expect(MessageReaders.all(for: target, in: messages) == ["c", "d", "e", "f", "g", "a", "b"])
        #expect(MessageReaders.all(for: target, in: [last]).isEmpty)
        #expect(MessageReaders.previews(in: [target])[0] == ["a", "b"])
        let before = MessageRowBuilder.buildRows(for: [target], hasReachedStart: true)
        let after = MessageRowBuilder.buildRows(for: [target], hasReachedStart: true, receiptSource: messages)
        #expect(before.first != after.first)
        #expect(after.first?.info.readerPreview == ["c", "d", "e", "f"])
        for index in messages.indices {
            #expect(previews[index] == Array(MessageReaders.all(for: messages[index], in: messages).prefix(4)))
        }
    }


    @Test @MainActor
    func timelineGroupingBoundaries() {
        func item(_ n: Int, kind: TimelineMessage.Kind = .text, readers: [String] = []) -> TimelineMessage {
            TimelineMessage(id: "$m\(n)", senderID: "alice", body: "x",
                            timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)),
                            isOutgoing: false, kind: kind, readByUserIds: readers)
        }
        let visible = [item(0), item(1), item(3601)]
        let hidden = item(3602, kind: .membership, readers: ["bob", "alice", "bob"])
        let rows = MessageRowBuilder.buildRows(for: visible, hasReachedStart: false, receiptSource: visible + [hidden])
        var edited = rows[0]
        edited.info.isFirst.toggle()
        let input = rows + [edited]
        let chronological = TimelineRowOrder(input)
        let newest = TimelineRowOrder(input, newestFirst: true)
        #expect(chronological.ids == rows.map(\.id))
        #expect(newest.ids == Array(chronological.ids.reversed()))
        #expect(chronological[edited.id] == edited)
        #expect(newest[edited.id] == edited)
        #expect(newest.index(for: edited.id) == 2)
        #expect(newest["missing"] == nil)
        let arrival = MessageRowBuilder.buildRows(for: [item(4000)], hasReachedStart: false)
        let replacement = TimelineRowOrder([rows[0], rows[2]] + arrival)
        let expanded = rows + arrival
        #expect(TimelineRowOrder(expanded).growthOffset(from: chronological) == 0)
        #expect(TimelineRowOrder(expanded, newestFirst: true).growthOffset(from: newest) == 1)
        #expect(TimelineRowOrder(arrival + rows).growthOffset(from: chronological) == 1)
        #expect(TimelineRowOrder([rows[1], rows[0], rows[2]] + arrival).growthOffset(from: chronological) == nil)
        #expect(replacement.growthOffset(from: chronological) == nil)
        #expect(chronological.survivingAnchor(near: 1, in: replacement) == 2)
        #expect(chronological.survivingAnchor(near: 2, in: replacement) == 2)
        let reversed = TimelineRowOrder([rows[0]] + arrival, newestFirst: true)
        #expect(newest.survivingAnchor(near: 0, in: reversed) == 2)
        #expect(newest.survivingAnchor(near: 1, in: TimelineRowOrder(arrival)) == nil)
        #expect(newest.source.withUnsafeBufferPointer { a in
            input.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
        })
        #expect(rows.map { $0.info.readerPreview } == [[], ["bob"], ["bob"]])
        #expect(rows.map { $0.info.isLastInGroup } == [false, true, true])
        #expect(rows.map { $0.info.showDateHeader } == [true, false, true])
        let events = (0..<5).map { item($0, kind: .membership) }
        let collapsed = MessageRowBuilder.buildRows(for: events, hasReachedStart: true)
        #expect(collapsed.count == 1)
        #expect(collapsed.first?.id == "$m0")
        #expect(collapsed.first?.newestEventID == "$m4")
    }

    // MARK: - Drafts do not outlive the session

    @Test("A sign-out discards every draft")
    func draftsAreDiscarded() {
        let store = ComposeDraftStore()
        let before = store.draft(for: "!room:example.org")
        #expect(store.draft(for: "!room:example.org") === before, "a draft must persist across room switches")

        store.removeAll()

        // Room IDs are global in Matrix: a draft kept here would reappear for
        // the next account to open the same room.
        #expect(store.draft(for: "!room:example.org") !== before)
    }

    @Test("Rejected refresh is one session warning, not a pin or download failure")
    func sessionWarning() {
        let reporter = ErrorReporter()
        let reason = "failed to refresh token: invalid_grant: M_FORBIDDEN: Invalid refresh token"
        reporter.report(.unreadUpdateFailed(reason))
        reporter.report(.mediaPreviewFailed(filename: "sample.png", reason: "unavailable"))
        guard case .sessionExpired = reporter.currentError else {
            Issue.record("Expected session warning")
            return
        }
        reporter.currentError = nil
        reporter.report(.messageLoadFailed(reason))
        #expect(reporter.currentError == nil)
        reporter.resetSessionWarning()
        reporter.report(.pinFailed("M_FORBIDDEN: insufficient permissions"))
        #expect(!reporter.needsSignIn)
        #expect(reporter.currentError?.errorDescription == "Could Not Update Pin")
        reporter.report(.unreadUpdateFailed("Offline"))
        #expect(reporter.currentError?.errorDescription == "Could Not Update Read Status")
    }

    @Test("Members can load before room details and survive a later details refresh")
    func membersBeforeDetails() async throws {
        let service = PreviewMatrixService()
        let room = try #require(service.rooms.first)
        let inspector = TimelineInspectorViewModel(roomId: room.id)
        await inspector.loadAllMembers(service: service)
        #expect(!inspector.allMembers.isEmpty)
        #expect(!inspector.isLoadingMembers)
        #expect(!inspector.memberLoadFailed)
        let ids = inspector.allMembers.map(\.userId)
        await inspector.load(service: service)
        #expect(inspector.allMembers.map(\.userId) == ids)
    }

    @Test("A saved room setting shows at once, before it returns in a sync")
    func savedSettingsShowAtOnce() async throws {
        let service = PreviewMatrixService()
        let room = try #require(service.rooms.first)
        let inspector = TimelineInspectorViewModel(roomId: room.id)
        await inspector.load(service: service)
        _ = try #require(inspector.details)

        // The preview service keeps nothing, as a room does until it syncs.
        try await inspector.updateJoinRule("knock")
        try await inspector.setRoomName("Renamed")
        #expect(inspector.details?.joinRule == "knock")
        #expect(inspector.details?.isPublic == false)
        #expect(inspector.details?.name == "Renamed")

        // Being listed is the directory's to say, not the join rule's.
        try await inspector.updateJoinRule("public")
        await inspector.loadDirectoryVisibility()
        #expect(inspector.isInDirectory == false)
        try await inspector.updateRoomVisibility(isPublic: true)
        #expect(inspector.isInDirectory == true)
    }

    @Test("Initial room previews update immediately without promoting each hydrated row")
    func stableRoomOrder() {
        let rooms = (0..<1000).map { RelayInterface.RoomSummary(id: String($0), name: "Room") }
        for room in rooms { room.publishListOrder() }
        for index in rooms.indices.reversed() {
            let room = rooms[index]
            room.lastMessageTimestamp = Date(timeIntervalSince1970: Double(index))
            room.notificationMode = .mute
            #expect(room.listOrder.timestamp == nil)
            #expect(!room.listOrder.muted)
        }
        for room in rooms { room.publishListOrder() }
        #expect(rooms.allSatisfy { $0.listOrder.timestamp == $0.lastMessageTimestamp && $0.listOrder.muted })
        let newest = Date(timeIntervalSince1970: 2000)
        rooms[0].lastMessageTimestamp = newest
        rooms[0].publishListOrder()
        #expect(rooms[0].listOrder.timestamp == newest)
        let sample = ["Zulu", "Bravo", "Delta", "Charlie", "Alpha"].map {
            RelayInterface.RoomSummary(id: $0, name: $0)
        }
        sample[0].lastMessageTimestamp = newest
        sample[1].lastMessageTimestamp = .distantPast
        sample[2].lastMessageTimestamp = newest
        sample[4].notificationMode = .mute
        for room in sample { room.publishListOrder() }
        let recent = RoomListOrdering.ordered(sample, by: .lastMessage, direction: .descending)
        let oldest = RoomListOrdering.ordered(sample, by: .lastMessage, direction: .ascending)
        let names = RoomListOrdering.ordered(sample, by: .name, direction: .ascending)
        #expect(recent.map(\.id) == ["Zulu", "Delta", "Bravo", "Charlie", "Alpha"])
        #expect(oldest.map(\.id) == ["Bravo", "Zulu", "Delta", "Charlie", "Alpha"])
        #expect(names.map(\.id) == ["Bravo", "Charlie", "Delta", "Zulu", "Alpha"])
    }

    @Test("A burst wakes the mapper once and preserves every positional operation")
    func orderedDiffBatches() async {
        let buffer = OrderedUpdateBuffer<Int>()
        var iterator = buffer.wakeups.makeAsyncIterator()
        buffer.append([0])
        _ = await iterator.next()
        #expect(buffer.take() == [[0]])
        for value in 1...5000 { buffer.append([value, -value]) }
        _ = await iterator.next()
        let received = buffer.take()
        #expect(received.count == 5000)
        #expect(received.enumerated().allSatisfy { offset, pair in pair == [offset + 1, -(offset + 1)] })
        #expect(buffer.take().isEmpty)
        buffer.append([])
        _ = await iterator.next()
        #expect(buffer.take() == [[]])
    }

    // MARK: - Search pagination state

    @Test @MainActor
    func roomSectionsAndNavigation() {
        let lead = RoomSummary(id: "lead", name: "A")
        let child = RoomSummary(id: "child", name: "B")
        let pin = RoomSummary(id: "pin", name: "C", isFavourite: true)
        let low = RoomSummary(id: "low", name: "D")
        low.isLowPriority = true
        let rooms = [low, pin, lead, child, RoomSummary(id: "gone", name: "E", membership: .left),
                     RoomSummary(id: "invite", name: "F", membership: .invited),
                     RoomSummary(id: "space", name: "G", isSpace: true)]
        func sections(_ hidden: Bool) -> RoomListSections {
            RoomListSections(rooms, hidden: ["child"], showsHidden: hidden, space: nil, unreadOnly: false,
                             type: .all, archived: false, order: .lastMessage, direction: .descending)
        }
        let visible = sections(false)
        #expect(visible.invites.map(\.id) == ["invite"])
        #expect(visible.pinned.map(\.id) == ["pin"])
        #expect(visible.regular.map(\.id) == ["lead", "low"])
        #expect(sections(true).regular.map(\.id) == ["child"])
        #expect(sections(true).invites.isEmpty)
        func order(_ expanded: Set<String>, _ selected: String?) -> [String] {
            RoomListSections.navigationOrder(pinned: [pin], shown: [lead, low], folded: ["lead": [child]],
                                             expanded: expanded, selection: selected).map(\.id)
        }
        #expect(order([], nil) == ["pin", "lead", "low"])
        let all = ["pin", "lead", "child", "low"]
        #expect(order(["lead"], nil) == all)
        #expect(order([], "child") == all)
        child.isMarkedUnread = true
        #expect(order([], nil) == all)
    }

    @MainActor @Observable final class SearchStub: MessageSearchServiceProtocol {
        var results: [MessageSearchResult] = []
        var hasMore = false
        var totalCount: Int? { nil }
        var isSearching = false
        var error: RelayError?
        func search(term: String, filter: MessageSearchFilter?) async throws {
            if let error { throw error }
        }
        func loadMore() async throws { if let error { throw error } }
        func cancel() {}
    }

    @Test @MainActor
    func searchPageOverlap() {
        var pending = (0..<1000).map { i in
            MessageSearchResult(eventId: String(i), roomId: "r", sender: "u", body: "가", timestamp: .now)
        }[...]
        var seen: Set<String> = ["0", "3", "32"]
        let first = MessageSearchService.nextPage(pending: &pending, seen: &seen, limit: 30)
        #expect(first.count == 30 && first.first?.eventId == "1" && first.last?.eventId == "31")
        #expect(pending.first?.eventId == "33" && seen.count == 33)
        let after = MessageSearchService.nextPage(pending: &pending, seen: &seen, limit: 1000)
        #expect(after.count == 967 && seen.count == 1000 && pending.isEmpty)
    }

    @Test @MainActor
    func inlineSearchRecovery() async {
        let model = SearchViewModel()
        let service = SearchStub()
        model.searchText = "가"
        let request = model.revision
        service.error = .searchFailed("unavailable")
        await model.runSearch(service: service, revision: request)
        #expect(model.failure == .unavailable && !model.isSearchingMessages)
        service.results = [MessageSearchResult(eventId: "$1", roomId: "r", sender: "u", body: "가", timestamp: .now)]
        await model.runSearch(service: service, revision: request)
        #expect(model.failure == .partial && model.messageResults.count == 1)
        service.error = nil
        service.hasMore = true
        await model.runSearch(service: service, revision: request)
        #expect(model.failure == nil && model.hasMoreMessages)
        service.error = .searchFailed("next")
        await model.runSearch(service: service, revision: request, more: true)
        #expect(model.failure == .nextPage && model.messageResults.count == 1)
        service.error = .sessionExpired
        let reporter = ErrorReporter()
        await model.runSearch(service: service, revision: request, reporter: reporter)
        #expect(model.failure == .expired && !model.isSearchingMessages)
        #expect(reporter.needsSignIn && reporter.currentError == nil)
        #expect(model.canLoadMore)
        service.error = nil
        service.results.append(MessageSearchResult(eventId: "$2", roomId: "r", sender: "u", body: "가", timestamp: .now))
        service.hasMore = false
        await model.runSearch(service: service, revision: request, more: true, reporter: reporter)
        #expect(model.failure == .expired && model.messageResults.count == 2 && !model.canLoadMore)
        model.dismiss()
        #expect(model.failure == nil && model.messageResults.isEmpty)
    }

    @Test @MainActor
    func rejectStaleSearchPages() {
        let model = SearchViewModel()
        let result = MessageSearchResult(eventId: "$1", roomId: "r", sender: "u", body: "a", timestamp: .now)
        model.searchText = "a"
        let old = model.revision
        model.publish([result], hasMore: true, for: old)
        #expect(model.messageResults.count == 1)
        model.searchText = "b"
        #expect(model.messageResults.isEmpty && !model.hasMoreMessages)
        model.searchText = "a"
        model.publish([result], hasMore: true, for: old)
        #expect(model.messageResults.isEmpty && !model.hasMoreMessages)
        model.searchText = "  \n"
        #expect(!model.isActive && !model.isSearchingMessages)
        model.searchText = "ㅅㅇ"
        let rooms = [RoomSummary(id: "r", name: "team", topic: "서울", parentSpaceIds: ["s"]),
                     RoomSummary(id: "left", name: "서울", membership: .left),
                     RoomSummary(id: "space", name: "서울", isSpace: true)]
        #expect(model.filteredRooms(from: rooms, spaceId: nil).map(\.id) == ["r"])
        #expect(model.filteredRooms(from: rooms, spaceId: "other").isEmpty)
        let ids: Set<String> = ["r", "left", "space", "unknown"]
        #expect(RoomSearchQuery.messageRoomNames(ids, in: rooms, space: "s") == ["r": "team"])
        #expect(RoomSearchQuery.messageRoomNames(ids, in: rooms, space: "other").isEmpty)
    }

    @Test("Dismissing search forgets that more results were pending")
    func dismissClearsPagination() {
        let model = SearchViewModel()
        model.searchText = "cahiers"
        model.hasMoreMessages = true

        model.dismiss()

        // Left set, the next search would offer "Load More Results" before its
        // first batch had even arrived.
        #expect(model.hasMoreMessages == false)
    }

    @Test @MainActor
    func searchIdentityDuringSync() {
        let a = RoomSummary(id: "a", name: "A")
        let b = RoomSummary(id: "b", name: "B")
        let replacement = RoomSummary(id: "a", name: "A2")
        let ids = [a.id, b.id]
        let updated = RoomSearchQuery.resolve(ids, in: [b, replacement])
        #expect(updated.map(\.id) == ids)
        #expect(updated.first === replacement)
        #expect(RoomSearchQuery.resolve(ids, in: [b]).map(\.id) == ["b"])
    }

    @Test("Room search ranks names, supports initials and updates cached fields")
    func roomSearchIndex() async {
        let index = RoomSearchIndex()
        let team = RelayInterface.RoomSummary(
            id: "!a:example.org", name: "개발 팀", topic: "Café", canonicalAlias: "#mobile:example.org"
        )
        let rooms = [
            team,
            RelayInterface.RoomSummary(id: "!b:example.org", name: "팀 개발"),
            RelayInterface.RoomSummary(id: "!c:example.org", name: "개발"),
        ]
        func offsets(_ text: String) async -> [Int] {
            let query = RoomSearchQuery(text: text, rooms: rooms.map(RoomSearchQuery.Entry.init))
            return await index.search(query)
        }

        #expect(await offsets("개발") == [2, 0, 1])
        #expect(await offsets("ㄱㅂㅌ") == [0])
        #expect(await offsets("mobile  CAFE") == [0])
        #expect(await offsets("   ").isEmpty)
        team.name = "서울"
        #expect(await offsets("ㄱㅂㅌ").isEmpty)
        #expect(await offsets("ㅅㅇ") == [0])
        #expect(await offsets("ㅇ") == [0])
        #expect(await offsets("ᄋ") == [0])
        #expect(await offsets("서ㅇ") == [0])
        #expect(EastAsianSearch("ㅅ.")?.match("서울") == nil)
        let message = RelayInterface.TimelineMessage(id: "local", eventID: "$event", senderID: "@test",
            body: "오늘 서울 회의", timestamp: Date(), isOutgoing: false)
        guard let matcher = EastAsianSearch("ㅅㅇ") else { Issue.record("Missing initial matcher"); return }
        let cursor = LoadedSearchCursor(matcher, rooms: ["room": [message, message]], filter: nil)
        let found = await cursor.next(limit: 30).hits
        #expect(found.map(\.eventId) == ["$event"])
        #expect(found.first?.highlights == ["서울"])
        #expect(found.first?.roomId == "room")
        func event(_ second: Int) -> RelayInterface.TimelineMessage {
            RelayInterface.TimelineMessage(id: "m\(second)", eventID: "$m\(second)", senderID: "@test",
                body: "서울", timestamp: Date(timeIntervalSince1970: Double(second)), isOutgoing: false)
        }
        let roomsByID = ["one": [1, 5, 3].map(event), "two": [2, 4, 6].map(event), "ignored": [event(7)]]
        let pages = LoadedSearchCursor(matcher, rooms: roomsByID, filter: .init(roomIds: ["one", "two"]))
        let firstPage = await pages.next(limit: 2)
        #expect(firstPage.examined == 2 && firstPage.more)
        #expect(firstPage.hits.map(\.eventId) == ["$m6", "$m5"])
        let middle = await pages.next(limit: 30, budget: 1)
        #expect(middle.more && middle.hits.map(\.eventId) == ["$m4"])
        let last = await pages.next(limit: 30)
        #expect(!last.more && last.hits.map(\.eventId) == ["$m3", "$m2", "$m1"])
        let merged = MessageSearchService.merge(last.hits, firstPage.hits)
        #expect(merged.map(\.eventId) == ["$m6", "$m5", "$m3", "$m2", "$m1"])
        let skipped = LoadedSearchCursor(matcher, rooms: roomsByID, filter: .init(senderIds: ["@excluded"]))
        let empty = await skipped.next(limit: 30, budget: 2)
        #expect(empty.hits.isEmpty && empty.more && empty.examined == 2)
        team.name = "ガイド 東京"
        #expect(await offsets("がいど") == [0])
        #expect(await offsets("ｶﾞｲﾄﾞ") == [0])
        #expect(await offsets("かいと").isEmpty)
        #expect(EastAsianSearch("개발팀")?.match("개발 팀") == "개발 팀")
        #expect(EastAsianSearch("がいど")?.match("ｶﾞｲﾄﾞ") != nil)
        #expect(EastAsianSearch("カナ")?.match("かな") == "かな")
    }

    // MARK: - Decrypted media never lingers on disk

    @Test("The plaintext media cache from earlier builds is removed")
    func legacyPlaintextCacheIsPurged() throws {
        #if DEBUG
        let legacyName = "Relay/media-cache-debug"
        #else
        let legacyName = "Relay/media-cache"
        #endif
        let legacy = URL.cachesDirectory.appending(path: legacyName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("\u{89}PNG".utf8).write(to: legacy.appending(path: "decrypted-image"))

        _ = MediaService()

        // That directory held message media, decrypted, in the clear. It goes
        // the first time the service starts, not when someone next signs out.
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }
}

extension AuditFixesTests {
    @Test @MainActor
    func bridgeReaderFiltering() {
        let bot = "@imessagebot:local.test"
        let custom = "@bridge:local.test"
        let people = ["@bridge:other.test", "@kakao_123:local.test", "@alex:local.test", "@botanist:local.test"]
        let readers = [bot, "@kakaotalkbot:local.test", "@kakaobot:local.test", custom] + people
        let target = TimelineMessage(id: "$target", senderID: "@me:local.test", body: "Hello", timestamp: .now,
                                     isOutgoing: true, readByUserIds: readers)
        let filter = ReaderFilter(custom: custom)
        #expect(MessageReaders.previews(in: [target], filter: filter) == [people])
        #expect(MessageReaders.all(for: target, in: [target], filter: filter) == people)
        #expect(MessageReaders.all(for: target, in: [target], filter: .init(hideBridges: false)) == readers)
        let botOnly = TimelineMessage(id: "$status", senderID: "@me:local.test", body: "Test", timestamp: .now,
                                      isOutgoing: true, readByUserIds: [bot])
        #expect(MessageReaders.all(for: botOnly, in: [botOnly]).isEmpty)
        let cache = TimelineRowCache()
        var key = TimelineRowCache.Key(version: 42, reachedStart: true, membership: true, state: true)
        #expect(cache.snapshot(key, messages: [botOnly]).rows.first?.info.readerPreview == [])
        key.readerFilter = .init(hideBridges: false)
        #expect(cache.snapshot(key, messages: [botOnly]).rows.first?.info.readerPreview == [bot])
    }
}

extension AuditFixesTests {
    @Test func editingSignals() {
        let draft = ComposeViewModel()
        draft.text = "Saved on another device"
        #expect(!draft.isUserTyping)
        draft.userEditedText(draft.text)
        #expect(!draft.isUserTyping)
        draft.userEditedText("Edited")
        #expect(draft.isUserTyping)
        draft.stopTyping()
        #expect(!draft.isUserTyping && draft.text == "Edited")
        draft.userEditedText("Edited again")
        draft.text = ""
        #expect(!draft.isUserTyping)
        draft.userEditedText("   ")
        #expect(!draft.isUserTyping)
    }

    @Test func scopedRequests() {
        let search = SearchViewModel()
        search.searchText = "hello"
        let old = search.revision
        search.scope = .media
        #expect(search.messageQuery == nil && !search.isSearchingMessages)
        search.publish([], hasMore: true, for: old)
        #expect(!search.hasMoreMessages)
        search.searchText = ""
        #expect(search.isActive && search.scope == .media && search.messageQuery == nil)
        search.searchText = "image"
        search.scope = .rooms
        #expect(search.messageQuery == nil)
        search.scope = .messages
        #expect(search.messageQuery == "image" && search.isSearchingMessages)
        let revision = search.revision
        search.scope = .all
        #expect(search.revision == revision)
        search.scope = .rooms
        search.dismiss()
        #expect(search.scope == .all && search.messageQuery == nil)
    }

    @Test func searchableMediaSnapshot() throws {
        var item = TimelineMessage(id: "$image", senderID: "a", body: "서울 지도", timestamp: .now, isOutgoing: false)
        item.kind = .image
        item.mediaInfo = .init(mxcURL: "mxc://host/a", filename: "Map.png")
        let ocr = [try #require(OCRSource(item, reveal: true)): "カフェ PLATFORM"]
        let timeline = (0..<10_000).map { TimelineMessage(id: "$\($0)", senderID: "a", body: "text", timestamp: .now, isOutgoing: false) }
        let index = MediaSearchSnapshot(timeline + [item], reveal: true)
        #expect(index.attachments.count == 1 && index.images.count == 1)
        #expect(index.filtered("ㅅㅇ かふぇ", reveal: true, recognized: ocr).count == 1)
        #expect(index.filtered("platform", reveal: false, recognized: ocr).isEmpty)
        #expect(index.filtered("map", reveal: false, recognized: [:]).count == 1)
        #expect(MediaSearchSnapshot([item], reveal: false).images.isEmpty)
    }
}

extension AuditFixesTests {
    /// Measure both paths on the same data. Timings are diagnostics, not a CI threshold.
    @Test func mediaRefreshCost() throws {
        let messages = (0..<10_000).map { i -> TimelineMessage in
            var item = TimelineMessage(id: "$\(i)", senderID: "a", body: "Message \(i)",
                                       timestamp: .now, isOutgoing: false)
            if i.isMultiple(of: 100) {
                item.kind = .image
                item.mediaInfo = .init(mxcURL: "mxc://example.org/\(i)", filename: "photo-\(i).png")
            }
            return item
        }
        let snapshot = MediaSearchSnapshot(messages, reveal: true)
        #expect(snapshot.attachments.count == 100)
        var checksum = 0
        let clock = ContinuousClock()
        func median(_ cached: Bool) -> Duration {
            let values = (0..<21).map { _ in
                clock.measure {
                    let index = cached ? snapshot : MediaSearchSnapshot(messages, reveal: true)
                    checksum += index.filtered("photo", reveal: true, recognized: [:]).count
                }
            }
            return values.sorted()[values.count / 2]
        }
        let rebuild = median(false)
        let cached = median(true)
        #expect(checksum == 4200)
        print("MediaRefreshCost rebuild=\(rebuild) reused=\(cached)")
    }
}

extension AuditFixesTests {
    @Test func timelineStorageProfile() {
        let input = (0..<10_000).map { index in
            MessageRow(message: TimelineMessage(id: "$bench-\(index)", senderID: "demo", body: "메시지 \(index)",
                                                timestamp: .distantPast, isOutgoing: false),
                       info: MessageGroupInfo(), isPaginationTrigger: false)
        }
        let start = ContinuousClock.now
        var legacy = [String: MessageRow](minimumCapacity: input.count)
        var oldIDs: [String] = []
        oldIDs.reserveCapacity(input.count)
        for row in input where legacy.updateValue(row, forKey: row.id) == nil {
            oldIDs.append(row.id)
        }
        let built = ContinuousClock.now
        let order = TimelineRowOrder(input)
        let end = ContinuousClock.now
        #expect(order.ids == oldIDs)
        #expect(legacy[input[5000].id] == order[input[5000].id])
        let stride = MemoryLayout<MessageRow>.stride
        print("TimelineStorage rows=\(input.count) stride=\(stride) old=\(built - start) indexed=\(end - built)")
    }
}

extension AuditFixesTests {
    /// Run in isolation. Process CPU/footprint include the macOS test host.
    @Test func roomIndexProfile() async {
        func physicalBytes() -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return status == KERN_SUCCESS ? info.phys_footprint : 0
        }
        let index = RoomSearchIndex()
        var entries = (0..<10_000).map { i in
            RoomSearchQuery.Entry(RelayInterface.RoomSummary(id: "!room\(i):example.org",
                name: "서울 개발 팀 \(i)", topic: "東京 ガイド Project \(i)", canonicalAlias: "#room\(i):example.org"))
        }
        var lastMemory = physicalBytes()
        func measure(_ stage: String, _ terms: [String]) async -> Int {
            var total = 0
            let start = ContinuousClock.now
            let cpu = clock()
            for (step, term) in terms.enumerated() {
                let query = RoomSearchQuery(text: term, rooms: entries)
                if stage == "rebuild" { total += await index.rebuild(query).count }
                else { total += await index.search(query).count }
                if stage == "paced" {
                    try? await Task.sleep(until: start.advanced(by: .milliseconds((step + 1) * 100)), clock: .continuous)
                }
            }
            let seconds = Double(clock() - cpu) / Double(CLOCKS_PER_SEC)
            let elapsed = start.duration(to: .now).components
            let wall = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            let memory = physicalBytes()
            print("RoomProfile \(stage) cpuMs=\(seconds * 1000) cpuPct=\(100 * seconds / wall) wallMs=\(wall * 1000) bytes=\(memory) delta=\(Int64(memory) - Int64(lastMemory)) hits=\(total)")
            lastMemory = memory
            return total
        }
        #expect(await measure("create", ["ㅅㅇ"]) == 10000)
        #expect(await measure("repeat", Array(repeating: "ㅅㅇ", count: 12)) == 120000)
        #expect(await measure("typing", ["개", "개발", "개발 팀", "が", "がい", "がいど"]) == 60000)
        #expect(await measure("paced", Array(repeating: ["개", "개발", "개발 팀", "개발 팀"], count: 5).flatMap { $0 }) == 200000)
        entries[555] = RoomSearchQuery.Entry(RelayInterface.RoomSummary(id: entries[555].id, name: "Unique"))
        #expect(await measure("partial", ["Unique"]) == 1)
        entries.remove(at: 555)
        #expect(await measure("remove", ["Unique"]) == 0)
        #expect(await index.statistics.generated == 10_001)
        #expect(await measure("rebuild", ["서울"]) == 9_999)
        #expect(await index.statistics.generated == 9_999)
        entries.removeAll()
        #expect(await measure("clear", ["서울"]) == 0)
    }
}

extension AuditFixesTests {
    @Test func incrementalRoomLifecycle() async {
        let index = RoomSearchIndex()
        func room(_ id: String, _ name: String) -> RoomSearchQuery.Entry {
            .init(RelayInterface.RoomSummary(id: id, name: name))
        }
        let a = room("a", "서울 Café")
        let b = room("b", "ガイド 東京")
        let c = room("c", "Berlin")
        var list = [a, b, c]
        func query(_ term: String) -> RoomSearchQuery { .init(text: term, rooms: list) }
        #expect(await index.search(query("ㅅㅇ cafe")) == [0])
        #expect(await index.search(query("ｶﾞｲﾄﾞ")) == [1])
        #expect(await index.statistics.generated == 3)
        list = [b, c, a]
        #expect(await index.search(query("がいど")) == [0])
        #expect(await index.statistics.generated == 3)
        list[0] = room("b", "京都")
        #expect(await index.search(query("がいど")).isEmpty)
        #expect(await index.statistics.generated == 4)
        list.remove(at: 1)
        #expect(await index.search(query("ㅅㅇ")) == [1])
        #expect(await index.statistics.count == 2)
        #expect(await index.statistics.generated == 4)
        list.append(c)
        #expect(await index.search(query("berlin")) == [2])
        #expect(await index.statistics.generated == 5)
        let before = await index.search(query("京都"))
        #expect(await index.rebuild(query("京都")) == before)
        #expect(await index.statistics.generated == 3)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await index.rebuild(RoomSearchQuery(text: "a", rooms: [a]))
        }
        #expect(await cancelled.value.isEmpty)
        #expect(await index.statistics.count == 3)
        #expect(await index.rebuild(.init(text: "서울", rooms: [a])) == [0])
        #expect(await index.statistics.count == 1)
        #expect(await index.statistics.generated == 1)
        await index.clear()
        #expect(await index.statistics.count == 0)
        #expect(await index.statistics.cachedQueries == 0)
        #expect(await index.search(query("서울")) == [1])
        #expect(await index.statistics.generated == 3)
        #expect(await index.search(query(" ")).isEmpty)
        #expect(await index.statistics.count == 0)
    }
}

extension AuditFixesTests {
    @Test func numericAndMixedRoomSearch() async {
        let index = RoomSearchIndex()
        let rooms = [
            RoomSummary(id: "one", name: "서울 １ ２", canonicalAlias: "#team12"),
            RoomSummary(id: "two", name: "가이드", topic: "開発 34", canonicalAlias: "#team34"),
            RoomSummary(id: "three", name: "東京", topic: "설계 1 2", canonicalAlias: "#team56"),
            RoomSummary(id: "four", name: "샘플 992"),
        ].map(RoomSearchQuery.Entry.init)
        func hits(_ text: String, _ entries: [RoomSearchQuery.Entry]) async -> [Int] {
            await index.search(.init(text: text, rooms: entries))
        }
        #expect(await hits("12", rooms) == [0, 2])
        #expect(await hits("ㅅㄱ 12", rooms) == [2])
        #expect(await hits("#team34 開発", rooms) == [1])
        #expect(await hits("#team12", rooms) == [0])
        #expect(await hits("992", rooms) == [3])
        #expect(await hits("93", rooms).isEmpty)
        #expect(await hits("992", Array(rooms.dropFirst())) == [2])
        #expect(await index.statistics.generated == 4)
        let separated = ["서-A-울", "서 울", "서1울", "서울"].enumerated().map {
            RoomSearchQuery.Entry(RoomSummary(id: String($0.offset), name: $0.element))
        }
        #expect(await hits("ㅅㅇ", separated) == [1, 3])
        #expect(EastAsianSearch("각")?.match("각") == "각")
        #expect(EastAsianSearch("각")?.match("각") == "각")
        #expect(EastAsianSearch("ㅈㅎ검증")?.match("정확검증") == "정확검증")
        #expect(EastAsianSearch("ㅈㅎ검증")?.match("정확확인") == nil)
    }
}

struct TimeHeaderSpacingTests {
    @Test func separatesByGapAndDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let base = Date(timeIntervalSince1970: 1_800_000_000)  // 08:00 UTC
        let soon = base.addingTimeInterval(20 * 60)
        let later = base.addingTimeInterval(90 * 60)
        #expect(TimeHeaderSpacing.fifteenMinutes.separates(base, soon, calendar: calendar))
        #expect(!TimeHeaderSpacing.hour.separates(base, soon, calendar: calendar))
        #expect(TimeHeaderSpacing.hour.separates(base, later, calendar: calendar))
        #expect(!TimeHeaderSpacing.threeHours.separates(base, later, calendar: calendar))
        #expect(!TimeHeaderSpacing.day.separates(base, later, calendar: calendar))
        #expect(TimeHeaderSpacing.day.separates(base, base.addingTimeInterval(20 * 3600), calendar: calendar))
    }

    @Test func mediaShownEverywhereByDefault() {
        #expect(MediaPreviewMode.standard.reveals(isPrivate: false))
        #expect(!MediaPreviewMode.nowhere.reveals(isPrivate: true))
        #expect(MediaPreviewMode.privateOnly.reveals(isPrivate: true))
        #expect(!MediaPreviewMode.privateOnly.reveals(isPrivate: false))
    }
}
