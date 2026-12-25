// SPDX-License-Identifier: Apache-2.0

import AppKit
import RelayInterface
import Observation
import SwiftUI
import Testing
@testable import Metrix

/// What the conversation's table draws and measures again when rows change.
// These tests resize real AppKit windows and share the application event loop.
@Suite(.serialized)
@MainActor
struct TimelineTableRefreshTests {
    @Test func slowScrollPassesThroughWithoutDisablingReply() {
        var axis = BottomAnchoredTableView.GestureAxis.undecided
        let deltas: [CGFloat] = [0.25, 0.5, 1, 2, 3, -3, -2, -1, -0.5, -0.25]
        let forwarded = deltas.filter { !axis.consumesSwipe(dx: 0, dy: $0, locked: false) }
        #expect(forwarded == deltas)
        let startsReply = axis.consumesSwipe(dx: 5, dy: 1, locked: false)
        #expect(startsReply)
        let continuesReply = axis.consumesSwipe(dx: 0, dy: 8, locked: false)
        #expect(continuesReply)
    }

    @Test func verticalLockAndLeftSwipeRespectActionBar() {
        var axis = BottomAnchoredTableView.GestureAxis.undecided
        let vertical = axis.consumesSwipe(dx: 1, dy: 3, locked: false)
        #expect(!vertical)
        let drift = axis.consumesSwipe(dx: 6, dy: 0, locked: false)
        #expect(!drift)
        axis = .undecided
        let unlockedLeft = axis.consumesSwipe(dx: -5, dy: 0, locked: false)
        #expect(!unlockedLeft)
        axis = .undecided
        let lockedLeft = axis.consumesSwipe(dx: -5, dy: 0, locked: true)
        #expect(lockedLeft)
    }

    @Test func sidebarResizeOnlyPublishesBreakpointChanges() {
        for threshold: CGFloat in [100, 140] {
            let bands = (60...600).map { RoomRowWidth(width: CGFloat($0), threshold: threshold) }
            #expect(zip(bands, bands.dropFirst()).filter { $0 != $1 }.count == 2)
            #expect(RoomRowWidth(width: 0, threshold: threshold) == .regular)
            for rail in [false, true] {
                for (offset, band) in bands.enumerated() {
                    let width = CGFloat(60 + offset) - (rail ? 0 : SpaceRail.width)
                    #expect(band.isCompact(hasSpaceRail: rail) == (width < threshold))
                }
            }
        }
    }

    @Test func photoMeasurementOnlyMatchesPlainRowsAtTheSameSize() throws {
        typealias Layout = TimelineTableViewController.PhotoLayout
        var info = MessageGroupInfo()
        info.isLastInGroup = false
        func photo(_ id: String, height: UInt64 = 480) -> MessageRow {
            let message = TimelineMessage(id: id, senderID: "@a:example.org", body: id, timestamp: .now,
                                          isOutgoing: false, kind: .image,
                                          mediaInfo: .init(mxcURL: "mxc://example.org/" + id, filename: "x.jpg",
                                                           mimetype: "image/jpeg", width: 640, height: height, size: 1024))
            return MessageRow(message: message, info: info, isPaginationTrigger: false)
        }
        let base = try #require(Layout(photo("a"), width: 400, unread: false))
        #expect(Layout(photo("b"), width: 400, unread: false) == base)
        #expect(Layout(photo("b", height: 900), width: 400, unread: false) != base)
        #expect(Layout(photo("b"), width: 300, unread: false) != base)
        #expect(Layout(photo("b"), width: 400, unread: true) == nil)
        info.showDateHeader = true
        #expect(Layout(photo("b"), width: 400, unread: false) == nil)
        info.showDateHeader = false
        info.readerPreview = ["@reader:example.org"]
        #expect(Layout(photo("b"), width: 400, unread: false) == nil)
    }

    @Test func pinnedThumbnailRequestsReuseSizesWithoutUndersampling() {
        let sizes = (32...112).map { CGFloat($0) }
        let requests = sizes.map { PinnedStyle.thumbnailSize(for: $0) }
        #expect(Set(requests).count == 11)
        #expect(zip(sizes, requests).allSatisfy { size, request in request >= size && request < size + 8 })
    }

    @Test func railExpandsEveryParentAndPreservesOrder() {
        let spaces = [RoomSummary(id: "b", name: "B"), RoomSummary(id: "a", name: "A"),
                      RoomSummary(id: "z", name: "Z", parentSpaceIds: ["a"]),
                      RoomSummary(id: "c", name: "C", parentSpaceIds: ["a", "b"])]
        let rail = SpaceRailHierarchy(spaces: spaces, selected: "c")
        #expect(rail.roots.map(\.id) == ["b", "a"])
        #expect(rail.expanded["a"]?.map(\.id) == ["z", "c"])
        #expect(rail.expanded["b"]?.map(\.id) == ["c"])
        #expect(SpaceRailHierarchy(spaces: spaces, selected: nil).expanded.isEmpty)
    }

    private final class Table {
        let controller = TimelineTableViewController()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [], backing: .buffered, defer: true)
        var unreadID: String?
        var previews = false
        var rowBuilds = 0

        init() {
            window.isReleasedWhenClosed = false
            controller.isLive = true
            controller.callbacks.makeRowView = { [unowned self] row, _, _, _ in
                rowBuilds += 1
                return TimelineRowView(row: row, isNewlyAppended: false, isHighlighted: false, isUnreadDivider: row.id == unreadID,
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

    /// Opening a room at a message: the first rows' own scroll to the bottom,
    /// still queued, must not undo it.
    @Test func openingAtAMessageStaysThere() async throws {
        let table = Table()
        #expect(!table.controller.scrollToRow(id: "$0", animated: false))
        table.show((0..<40).map { row("$\($0)", long) })
        #expect(table.controller.scrollToRow(id: "$0", animated: false))
        #expect(!table.controller.scrollToRow(id: "$missing", animated: false))
        try await Task.sleep(for: .milliseconds(200))
        let index = try #require((0..<40).first { table.drawn($0)?.id == "$0" })
        func isShown() -> Bool { table.view.visibleRect.intersects(table.view.rect(ofRow: index)) }
        // Rows are still being measured on a busy machine: time to settle,
        // and then it must stay.
        for _ in 0..<100 where !isShown() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(isShown(), "\(table.view.visibleRect) \(table.view.rect(ofRow: index))")
        try await Task.sleep(for: .milliseconds(200))
        #expect(isShown())
    }

    /// A row of which only a sliver shows is no anchor: when it gets shorter,
    /// the message that fills the view would slide out of it.
    @Test func theMessageThatFillsTheViewStaysWhenItsNeighboursShrink() async throws {
        let table = Table()
        table.window.setContentSize(.init(width: 340, height: 400))
        table.controller.view.layoutSubtreeIfNeeded()
        table.show((0..<40).map { row("$\($0)", $0 == 20 ? "short" : long) })
        try await Task.sleep(for: .milliseconds(200))
        let index = try #require((0..<40).first { table.drawn($0)?.id == "$20" })
        #expect(table.controller.scrollToRow(id: "$20", animated: false))
        // Only the top edge of the row below shows, and all of this one.
        let clip = try #require(table.view.enclosingScrollView?.contentView)
        clip.scroll(to: .init(x: 0, y: table.view.rect(ofRow: index).minY - 10))
        table.controller.view.layoutSubtreeIfNeeded()
        table.window.setContentSize(.init(width: 900, height: 400))
        table.controller.view.layoutSubtreeIfNeeded()
        let view = try #require(table.view as? BottomAnchoredTableView)
        view.onLiveResizeEnd?()
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(30)) }
        #expect(table.view.visibleRect.intersects(table.view.rect(ofRow: index)),
                "\(table.view.visibleRect) \(table.view.rect(ofRow: index))")
    }

    /// A little above the bottom, with the newest message getting shorter:
    /// no empty space opens below it.
    @Test func neverScrolledPastTheNewestMessage() async throws {
        let table = Table()
        table.window.setContentSize(.init(width: 340, height: 600))
        table.controller.view.layoutSubtreeIfNeeded()
        // Of the newest, less than half the view: the one above it shows most.
        let newest = String(repeating: "word ", count: 60)
        table.show((0..<40).map { row("$\($0)", $0 == 39 ? newest : String(repeating: long, count: 4)) })
        try await Task.sleep(for: .milliseconds(200))
        #expect(table.drawn(0)?.id == "$39")
        let clip = try #require(table.view.enclosingScrollView?.contentView)
        clip.scroll(to: .init(x: 0, y: 60))
        table.controller.view.layoutSubtreeIfNeeded()
        let before = table.view.rect(ofRow: 0).height
        try #require(before - 60 < 270, "\(before)")
        table.window.setContentSize(.init(width: 1600, height: 600))
        table.controller.view.layoutSubtreeIfNeeded()
        try #require(table.view as? BottomAnchoredTableView).onLiveResizeEnd?()
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(30)) }
        let after = table.view.rect(ofRow: 0).height
        try #require(before - after > 65, "\(before) \(after)")
        let lowest = clip.constrainBoundsRect(.init(x: 0, y: -10_000, width: clip.bounds.width, height: clip.bounds.height)).minY
        #expect(clip.bounds.minY >= lowest - 0.5, "\(clip.bounds) \(lowest)")
    }

    @Test func aMessageThatFillsTheViewStaysWhenItShrinks() async throws {
        let table = Table()
        table.window.setContentSize(.init(width: 340, height: 400))
        table.controller.view.layoutSubtreeIfNeeded()
        table.show((0..<40).map { row("$\($0)", String(repeating: long, count: 4)) })
        try await Task.sleep(for: .milliseconds(200))
        let index = try #require((0..<40).first { table.drawn($0)?.id == "$20" })
        let tall = table.view.rect(ofRow: index).height
        #expect(table.controller.scrollToRow(id: "$20", animated: false))
        table.window.setContentSize(.init(width: 1600, height: 400))
        table.controller.view.layoutSubtreeIfNeeded()
        try #require(table.view as? BottomAnchoredTableView).onLiveResizeEnd?()
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(30)) }
        let rect = table.view.rect(ofRow: index)
        #expect(rect.height < tall * 0.75)
        #expect(table.view.visibleRect.intersection(rect).height >= min(rect.height, 400) - 1,
                "\(table.view.visibleRect) \(rect)")
    }

    @Test func resizeReusesHostsAndSkipsHeightOnlyInvalidation() async throws {
        let table = Table()
        table.show([row("$a", long)])
        try await Task.sleep(for: .milliseconds(100))
        let view = try #require(table.view as? BottomAnchoredTableView)
        let original = try #require(view.view(atColumn: 0, row: 0, makeIfNecessary: true))
        // Settle the first layout separately from the height-only drag.
        table.controller.view.layoutSubtreeIfNeeded()
        view.onLiveResizeEnd?()
        let height = view.rect(ofRow: 0).height
        let count = table.rowBuilds
        table.window.setContentSize(.init(width: 600, height: 450))
        table.controller.view.layoutSubtreeIfNeeded()
        view.onLiveResizeEnd?()
        #expect(table.rowBuilds == count)
        table.window.setContentSize(.init(width: 340, height: 450))
        table.controller.view.layoutSubtreeIfNeeded()
        view.onLiveResizeEnd?()
        #expect(view.tableColumns[0].width < 400)
        #expect(view.rect(ofRow: 0).height > height)
        #expect(view.view(atColumn: 0, row: 0, makeIfNecessary: true) === original)
    }

    @Test func oldRowsRewrapWhenScrolledBackAfterResize() async throws {
        let table = Table()
        let rows = (0..<100).map { row("$\($0)", String(long.prefix(230))) }
        table.show(rows)
        let view = try #require(table.view as? BottomAnchoredTableView)
        try await Task.sleep(for: .milliseconds(100))
        view.scrollRowToVisible(80)
        table.controller.view.layoutSubtreeIfNeeded()
        let wide = view.rect(ofRow: 80).height
        view.scrollRowToVisible(0)
        table.controller.view.layoutSubtreeIfNeeded()
        #expect(!NSLocationInRange(80, view.rows(in: view.visibleRect)))
        table.window.setContentSize(.init(width: 340, height: 400))
        table.controller.view.layoutSubtreeIfNeeded()
        view.onLiveResizeEnd?()
        let clip = try #require(view.enclosingScrollView?.contentView)
        clip.scroll(to: .init(x: 0, y: view.rect(ofRow: 80).minY - 48))
        table.controller.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let actual = view.rect(ofRow: 80).height
        let measured = table.controller.tableView(view, heightOfRow: 80)
        #expect(measured > wide)
        print("WRAP wide=\(wide) actual=\(actual) measured=\(measured) viewport=\(view.rows(in: view.visibleRect))")
        #expect(NSLocationInRange(80, view.rows(in: view.visibleRect)))
        // Row rectangles include the spacing between cells.
        #expect(abs(actual - view.intercellSpacing.height - measured) <= 1)
    }

    @Test func jumpsRespectBothEdgesOfTheDocument() async throws {
        let table = Table()
        table.show((0..<50).map { row("$\($0)") })
        try await Task.sleep(for: .milliseconds(100))
        let clip = try #require(table.view.enclosingScrollView?.contentView)
        for animated in [true, false] {
            for id in ["$0", "$49"] {
                table.controller.scrollToRow(id: id, animated: animated)
                let actual = clip.bounds
                #expect(abs(actual.minY - clip.constrainBoundsRect(actual).minY) <= 1)
            }
        }
    }

    @Test func singleLineReuseDoesNotHideEditsOrWraps() async throws {
        let table = Table()
        let plain = row("$a", "Short message")
        table.show([plain])
        try await Task.sleep(for: .milliseconds(100))
        let height = table.view.rect(ofRow: 0).height
        let builds = table.rowBuilds
        table.window.setContentSize(.init(width: 510, height: 400))
        table.controller.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(table.view.rect(ofRow: 0).height == height)
        #expect(table.rowBuilds == builds)
        table.show([row("$a", long)])
        #expect(table.view.rect(ofRow: 0).height > height)
        table.show([plain])
        #expect(table.view.rect(ofRow: 0).height == height)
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

    @Test func rewrappingReusesStorageWithoutChangingTextHeight() {
        let text = NSAttributedString(matrixMarkdown: String(repeating: "Hello, **Swift** 한글 줄바꿈 🙂 ", count: 10))
        let widths = (0..<100).map { CGFloat(180 + ($0 * 31) % 260) }
        func sweep(reset: Bool) -> [CGFloat] {
            let coordinator = MessageTextView.Coordinator()
            _ = coordinator.measureStackReady
            return widths.enumerated().map { index, width in
                if reset || index == 0 {
                    coordinator.measureContentStorage.textStorage?.setAttributedString(text)
                    coordinator.measureContainer.size = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                               height: CGFloat.greatestFiniteMagnitude)
                    let manager = coordinator.measureLayoutManager
                    manager.ensureLayout(for: manager.documentRange)
                }
                return coordinator.wrappedSize(width: width).height
            }
        }
        let start = CACurrentMediaTime()
        let baseline = sweep(reset: true)
        let split = CACurrentMediaTime()
        let reused = sweep(reset: false)
        let end = CACurrentMediaTime()
        #expect(baseline == reused)
        #expect(Set(reused).count > 1)
        print("REWRAP 100 resetMs=\((split - start) * 1000) reuseMs=\((end - split) * 1000)")
    }

    @Test func outgoingGroupChangeKeepsThePreviousHost() throws {
        let table = Table()
        func outgoing(_ id: String, last: Bool) -> MessageRow {
            let item = row(id, last: last)
            var message = item.message
            message.isOutgoing = true
            return MessageRow(message: message, info: item.info, isPaginationTrigger: false)
        }
        table.show([outgoing("$a", last: true)])
        let original = try #require(table.view.view(atColumn: 0, row: 0, makeIfNecessary: true))
        table.show([outgoing("$a", last: false), outgoing("$b", last: true)])
        #expect(table.drawn(1)?.info.isLastInGroup == false)
        #expect(table.view.view(atColumn: 0, row: 1, makeIfNecessary: true) === original)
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
        var outgoing = plain.message
        outgoing.isOutgoing = true
        let end = MessageRow(message: outgoing, info: plain.info, isPaginationTrigger: false)
        var middle = end
        middle.info.isLastInGroup = false
        #expect(!middle.mayDifferInHeight(from: end))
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
