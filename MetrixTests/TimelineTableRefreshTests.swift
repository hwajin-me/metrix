// SPDX-License-Identifier: Apache-2.0

import AppKit
import RelayInterface
import Observation
import SwiftUI
import Testing
@testable import Metrix

/// What the conversation's table draws and measures again when rows change.
@MainActor
struct TimelineTableRefreshTests {
    private final class Table {
        let controller = TimelineTableViewController()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [], backing: .buffered, defer: true)
        var unreadID: String?
        var previews = false

        init() {
            window.isReleasedWhenClosed = false
            controller.isLive = true
            controller.callbacks.makeRowView = { [unowned self] row, _, _, _ in
                TimelineRowView(row: row, isNewlyAppended: false, isHighlighted: false, isUnreadDivider: row.id == unreadID,
                                showURLPreviews: previews, onAppear: { _ in }, injectedActions: nil)
            }
            window.contentView = controller.view
            controller.view.frame = .init(x: 0, y: 0, width: 600, height: 400)
            controller.view.layoutSubtreeIfNeeded()
        }

        var view: NSTableView { Self.table(in: controller.view)! }

        func show(_ rows: [MessageRow]) {
            controller.updateRows(rows)
            controller.updatePresentation(.init(unreadID: unreadID, previews: previews))
            controller.view.layoutSubtreeIfNeeded()
        }

        func drawn(_ row: Int) -> MessageRow? {
            (view.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSHostingView<TimelineRowView>)?.rootView.row
        }

        private static func table(in view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap { table(in: $0) }.first
        }
    }

    private let long = Array(repeating: "A much longer message than before.", count: 40).joined(separator: " ")

    private func row(_ id: String, _ body: String = "Hello", last: Bool = true) -> MessageRow {
        var info = MessageGroupInfo()
        info.isLastInGroup = last
        return MessageRow(message: .init(id: id, senderID: "@ann:example.org", body: body, timestamp: .init(timeIntervalSince1970: 1), isOutgoing: false),
                          info: info, isPaginationTrigger: false)
    }

    @Test func anEditThatArrivesWithANewMessageIsDrawn() {
        let table = Table()
        table.show([row("$a"), row("$b")])
        let before = table.view.rect(ofRow: 0).height
        table.show([row("$a"), row("$b", long, last: false), row("$c")])
        #expect(table.drawn(1)?.message.body == long)
        #expect(table.drawn(1)?.info.isLastInGroup == false)
        #expect(table.view.rect(ofRow: 1).height > before + 40)
    }

    @Test func anEditOutOfSightIsMeasuredAgain() {
        let table = Table()
        var rows = (0..<60).map { row("$\($0)") }
        table.show(rows)
        let before = table.view.rect(ofRow: 59).height
        rows[0] = row("$0", long)
        table.show(rows)
        #expect(table.view.rect(ofRow: 59).height > before + 40)
    }

    @Test func aNewMessageLeavesTheOthersAlone() {
        let table = Table()
        table.show((0..<30).map { row("$\($0)") })
        let host = table.view.view(atColumn: 0, row: 1, makeIfNecessary: true)
        table.show((0..<31).map { row("$\($0)") })
        #expect(table.view.view(atColumn: 0, row: 2, makeIfNecessary: true) === host)
        #expect(table.drawn(0)?.id == "$30")
    }

    @Test func whoReadsFurtherUpIsNotMoved() async throws {
        let table = Table()
        table.show((0..<60).map { row("$\($0)") })
        // The first rows scroll to the newest one turn later.
        try await Task.sleep(for: .milliseconds(100))
        let clip = try #require(table.view.enclosingScrollView?.contentView)
        clip.scroll(to: .init(x: 0, y: 600))
        table.view.enclosingScrollView?.reflectScrolledClipView(clip)
        let index = table.view.rows(in: table.view.visibleRect).location
        let before = table.view.rect(ofRow: index).minY - clip.bounds.minY
        table.show((0..<62).map { row("$\($0)", $0 < 60 ? "Hello" : long) })
        try await Task.sleep(for: .milliseconds(100))
        #expect(abs(table.view.rect(ofRow: index + 2).minY - clip.bounds.minY - before) < 1)
    }

    @Test func theUnreadMarkerComesAndGoes() {
        let table = Table()
        let rows = [row("$a"), row("$b")]
        table.show(rows)
        let before = table.view.rect(ofRow: 0).height
        table.unreadID = "$b"
        table.show(rows)
        #expect(table.view.rect(ofRow: 0).height > before)
        table.unreadID = nil
        table.show(rows)
        #expect(table.view.rect(ofRow: 0).height == before)
    }

    @Test func onlyWhatMayChangeTheHeightCounts() {
        let plain = row("$a")
        var message = plain.message
        message.senderAvatarURL = "mxc://example.org/a"
        message.readByUserIds = ["@bob:example.org"]
        let other = MessageRow(message: message, info: plain.info, isPaginationTrigger: false)
        #expect(other != plain)
        #expect(!other.mayDifferInHeight(from: plain))
        #expect(row("$a", "Hello again").mayDifferInHeight(from: plain))
        #expect(row("$a", last: false).mayDifferInHeight(from: plain))
        var read = plain.info
        read.readerPreview = ["@bob:example.org"]
        #expect(MessageRow(message: plain.message, info: read, isPaginationTrigger: false).mayDifferInHeight(from: plain))
    }

    @Test func theOthersWithAPersonFollowTheirFirst() {
        let rooms = ["a", "b", "c"].map { RoomSummary(id: $0, name: $0) }
        func ids(_ expanded: Set<String>, _ selection: String? = nil) -> [String] {
            RoomListSections.rows([rooms[0], rooms[1]], folded: ["a": [rooms[2]]], expanded: expanded, selection: selection)
                .map { ($0.isChild ? "-" : "") + $0.id }
        }
        #expect(ids([]) == ["a", "b"])
        #expect(ids(["a"]) == ["a", "-c", "b"])
        #expect(ids([], "c") == ["a", "-c", "b"])
    }

    @Test func rowsGlideOnlyWhileTheListIsCalm() {
        let pace = ReorderPace()
        let start = ContinuousClock.now
        #expect(pace.animates(["a", "b"], at: start))
        #expect(!pace.animates(["b", "a"], at: start + .milliseconds(100)))
        // Drawn again without a move: the same answer.
        #expect(!pace.animates(["b", "a"], at: start + .seconds(5)))
        #expect(pace.animates(["a", "b"], at: start + .seconds(5)))
        #expect(!pace.animates((0..<301).map(String.init), at: start + .seconds(9)))
    }

    @Test func aLongListIsOrderedAFewTimesASecond() async throws {
        let rooms = (0..<3).map { RoomSummary(id: "\($0)", name: "\($0)") }
        let feed = RoomFeed<Int, [String]>()
        var made = 0
        feed.follow(1) {
            made += 1
            return rooms.sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }.map(\.id)
        }
        #expect(feed.value(for: 1) == ["0", "1", "2"])
        #expect(feed.value(for: 2) == nil)
        let start = ContinuousClock.now
        for tick in 1...10 {
            rooms[tick % 3].lastMessageTimestamp = .init(timeIntervalSince1970: Double(tick))
            try await Task.sleep(for: .milliseconds(10))
        }
        // Once at first, then at most once a quarter of a second.
        let quarters = Int((ContinuousClock.now - start) / RoomFeedPace.interval)
        #expect(made <= 2 + quarters && made < 10)
        try await Task.sleep(for: .milliseconds(400))
        #expect(feed.value(for: 1) == ["1", "0", "2"])
        feed.stop()
        #expect(feed.value(for: 1) == nil)
    }

    @Test func aHeldListKeepsItsOrderUntilLetGo() async throws {
        let rooms = (0..<3).map { RoomSummary(id: "\($0)", name: "\($0)") }
        let feed = RoomFeed<Int, [String]>()
        feed.interval = .milliseconds(20)
        feed.follow(1) {
            rooms.sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }.map(\.id)
        }
        feed.hold(true)
        rooms[2].lastMessageTimestamp = .init(timeIntervalSince1970: 10)
        try await Task.sleep(for: .milliseconds(120))
        #expect(feed.value(for: 1) == ["0", "1", "2"])
        feed.hold(false)
        try await Task.sleep(for: .milliseconds(60))
        #expect(feed.value(for: 1) == ["2", "0", "1"])
        // A new query while held still gets its first value at once.
        feed.hold(true)
        feed.follow(2) { rooms.map(\.id) }
        #expect(feed.value(for: 2) == ["0", "1", "2"])
        feed.hold(false)
        feed.follow(1) {
            rooms.sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }.map(\.id)
        }
        // Still following after the hold.
        rooms[1].lastMessageTimestamp = .init(timeIntervalSince1970: 20)
        try await Task.sleep(for: .milliseconds(120))
        #expect(feed.value(for: 1) == ["1", "2", "0"])
        feed.stop()
    }

    @Test func aVeryLongListIsOrderedLessOften() {
        #expect(RoomFeedPace.interval(rooms: 100) == RoomFeedPace.interval)
        #expect(RoomFeedPace.interval(rooms: 1_500) == .milliseconds(750))
        #expect(RoomFeedPace.interval(rooms: 50_000) == .seconds(1))
    }

    @Test func aLongListMakesItsFirstRowsAndTheOpenOne() {
        let rows = (0..<500).map { RoomListSections.Row(room: RoomSummary(id: "\($0)", name: "\($0)"), isChild: false) }
        #expect(RoomListSections.window(Array(rows.prefix(150)), limit: 200, selection: nil).count == 150)
        #expect(RoomListSections.window(rows, limit: 200, selection: nil).count == 200)
        #expect(RoomListSections.window(rows, limit: 200, selection: "349").count == 350)
        #expect(RoomListSections.window(rows, limit: 400, selection: "10").count == 400)
    }

    /// Counts the changes to what `read` reads.
    final class FeedWatcher {
        private(set) var told = 0
        private let read: () -> Void

        init(_ read: @escaping () -> Void) {
            self.read = read
            watch()
        }

        private func watch() {
            withObservationTracking(read) { [weak self] in
                Task { @MainActor in
                    self?.told += 1
                    self?.watch()
                }
            }
        }
    }

    @Test func aFeedTellsOnlyOfANewOrder() async throws {
        let rooms = (0..<2).map { RoomSummary(id: "\($0)", name: "\($0)") }
        let feed = RoomFeed<Int, [RoomSummary]>(isSame: { $0.map(\.id) == $1.map(\.id) })
        feed.follow(1) { rooms.sorted { $0.notificationCount > $1.notificationCount || ($0.notificationCount == $1.notificationCount && $0.id < $1.id) } }
        let watcher = FeedWatcher { _ = feed.value(for: 1) }
        rooms[0].name = "renamed"
        rooms[0].notificationCount = 0
        try await Task.sleep(for: .milliseconds(400))
        #expect(watcher.told == 0)
        rooms[1].notificationCount = 3
        // Waited for, not timed: a busy machine runs the feed late.
        let deadline = ContinuousClock.now + .seconds(10)
        while watcher.told == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(watcher.told == 1)
        #expect(feed.value(for: 1)?.map(\.id) == ["1", "0"])
    }

    @Test func feedCachesReadsAndPublishesAChangedQueryWithTheSameOrder() async throws {
        let feed = RoomFeed<Int, [String]>(isSame: ==)
        var computations = 0
        feed.follow(1) { computations += 1; return ["room"] }
        for _ in 0..<20 { #expect(feed.value(for: 1) == ["room"]) }
        #expect(computations == 1)
        let watcher = FeedWatcher { _ = feed.value(for: 2) }
        #expect(feed.value(for: 2) == nil)
        feed.follow(2) { computations += 1; return ["room"] }
        let deadline = ContinuousClock.now + .seconds(10)
        while watcher.told == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(watcher.told == 1)
        #expect(feed.value(for: 2) == ["room"])
        #expect(computations == 2)
        feed.stop()
    }

    @Test func homeFindsTheNewestAndWhatWaits() {
        var rooms = (0..<20).map { RoomSummary(id: "\($0)", name: "\($0)", lastMessageTimestamp: .init(timeIntervalSince1970: Double(($0 * 7) % 20))) }
        rooms.append(RoomSummary(id: "mention", name: "m", lastMessageTimestamp: .now, notificationCount: 1, highlightCount: 1))
        rooms.append(RoomSummary(id: "new", name: "n", lastMessageTimestamp: .now, notificationCount: 2))
        rooms.append(RoomSummary(id: "hidden", name: "h", lastMessageTimestamp: .now, notificationCount: 2))
        let digest = HomeDigest(rooms, hidden: ["hidden"])
        #expect(digest.recent.map { Int($0.lastMessageTimestamp!.timeIntervalSince1970) } == Array((12...19).reversed()))
        #expect(digest.mentions.map(\.id) == ["mention"])
        #expect(digest.unread.map(\.id) == ["new"])
        #expect(digest.unreadRooms == 2)
        #expect(digest.unreadCount == 3)
        #expect(digest.joinedCount == 22)
    }
}
