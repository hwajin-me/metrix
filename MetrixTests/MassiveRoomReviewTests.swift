#if os(macOS)
import AppKit
import AVKit
import RelayInterface
import RelayKit
import SwiftUI
import Testing
@testable import Metrix

/// Opt-in integration fixture. METRIX_REVIEW_DIR must contain a silent
/// motion.mp4 and poster.jpg. No account, contacts, or real media is needed.
@MainActor
struct MassiveRoomReviewTests {
    private final class Fixture: PreviewMatrixService {
        var poster = Data()
        var requests = 0
        var requested: [String] = []
        override func mediaThumbnail(mxcURL: String, mediaSourceJSON: String?,
                                     width: UInt64, height: UInt64) async -> Data? {
            requests += 1
            requested.append(mxcURL)
            return poster
        }
    }

    @Observable final class Selection {
        var space: String?
        var room: String?
    }

    private func mount<V: View>(_ root: V, width: CGFloat, height: CGFloat, settings: UserDefaults) -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: root.defaultAppStorage(settings))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(.init(width: width, height: height))
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func capture(_ window: NSWindow, _ url: URL) throws {
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
        try bytes.write(to: url, options: .atomic)
    }

    private func table(_ view: NSView?) -> BottomAnchoredTableView? {
        if let found = view as? BottomAnchoredTableView { return found }
        for subview in view?.subviews ?? [] {
            if let found = table(subview) { return found }
        }
        return nil
    }

    @Test func roomWindowMatchesFoldedAndDistantSelections() {
        let rooms = (0..<600).map { RoomSummary(id: "r\($0)", name: "Room \($0)") }
        for folded in [[:], ["r9": [RoomSummary(id: "child", name: "Other")]]] {
            for selection in [nil, "r1", "r580", "child", "missing"] {
                let all = RoomListSections.rows(rooms, folded: folded, expanded: [], selection: selection)
                let (visible, total) = RoomListSections.visibleRows(rooms, folded: folded, expanded: [],
                                                                  selection: selection, limit: 200)
                #expect(total == all.count)
                #expect(visible.map(\.id) == RoomListSections.window(all, limit: 200, selection: selection).map(\.id))
            }
        }
    }

    @Test func roomWindowSplitsExpandedGroupsAtPageBoundary() {
        let parents = (0..<500).map { RoomSummary(id: "p\($0)", name: "Parent") }
        let children = (0..<5).map { RoomSummary(id: "c\($0)", name: "Child") }
        let folded = ["p198": children]
        for selection in [nil, "c3", "p410", "missing"] {
            let all = RoomListSections.rows(parents, folded: folded, expanded: ["p198"], selection: selection)
            let expected = RoomListSections.window(all, limit: 200, selection: selection)
            let (actual, total) = RoomListSections.visibleRows(parents, folded: folded, expanded: ["p198"],
                                                              selection: selection, limit: 200)
            #expect(total == all.count)
            #expect(actual.map(\.id) == expected.map(\.id))
            #expect(actual.map(\.isChild) == expected.map(\.isChild))
        }
    }

    @Test func selectingChildRevealsFirstJoinedParent() {
        let child = RoomSummary(id: "sub", name: "Child", parentSpaceIds: ["a", "b"])
        let spaces = [child, RoomSummary(id: "b", name: "B"), RoomSummary(id: "a", name: "A")]
        #expect(SpaceRailHierarchy(spaces: spaces, selected: "sub").selectionRoot == "b")
        #expect(SpaceRailHierarchy(spaces: spaces, selected: "a").selectionRoot == "a")
        #expect(SpaceRailHierarchy(spaces: spaces, selected: "missing").selectionRoot == nil)
    }

    @Test func railIndexTracksParentsOrderingAndAccount() {
        let index = SpaceRailIndex()
        let service = Fixture()
        let a = RoomSummary(id: "a", name: "A")
        let b = RoomSummary(id: "b", name: "B")
        let child = RoomSummary(id: "child", name: "C", parentSpaceIds: ["a", "b"])
        service.spaces = [a, b, child]
        func current() -> SpaceRailHierarchy { index.hierarchy(service: service, selected: child.id) }
        #expect(current().selectionRoot == "a")
        service.spaces = [b, child, a]
        #expect(current().selectionRoot == "b")
        child.parentSpaceIds = ["a"]
        #expect(current().selectionRoot == "a")
        #expect(current().expanded["b"] == nil)
        child.parentSpaceIds = []
        #expect(current().roots.map(\.id) == ["b", "child", "a"])
        let other = Fixture()
        other.spaces = []
        #expect(index.hierarchy(service: other, selected: "a").roots.isEmpty)
    }

    @Test func spaceFilterTracksReparentingAndMembership() {
        let room = RoomSummary(id: "room", name: "Room", parentSpaceIds: ["one", "two"])
        let hidden = RoomSummary(id: "hidden", name: "Hidden", parentSpaceIds: ["one"])
        let space = RoomSummary(id: "nested", name: "Space", isSpace: true, parentSpaceIds: ["one"])
        func ids(_ selected: String?, within: Set<String>? = nil) -> [String] {
            RoomListSections([hidden, room, space], hidden: ["hidden"], showsHidden: false,
                             space: selected, within: within, unreadOnly: false, type: .all,
                             archived: false, order: .name, direction: .ascending).regular.map(\.id)
        }
        #expect(ids("one") == ["room"])
        #expect(ids(nil, within: ["one", "two"]) == ["room"])
        room.parentSpaceIds = ["two"]
        #expect(ids("one").isEmpty)
        #expect(ids("two") == ["room"])
        room.membership = .left
        #expect(ids(nil, within: ["two"]).isEmpty)
        room.membership = .banned
        #expect(ids(nil).isEmpty)
    }

    @Test func indexTracksInvitesParentsOrderAndAccountChanges() async throws {
        let index = RoomSpaceIndex()
        let service = Fixture()
        let first = RoomSummary(id: "a", name: "A", parentSpaceIds: ["p", "q"])
        let second = RoomSummary(id: "b", name: "B", membership: .invited)
        service.rooms = [first, second]
        func ids(_ parent: String) -> [String] { index.rooms(in: parent, service: service).map(\.id) }
        #expect(ids("p") == ["b", "a"])
        #expect(ids("q") == ["b", "a"])
        second.membership = .joined
        second.parentSpaceIds = ["q"]
        #expect(ids("q") == ["a", "b"])
        first.parentSpaceIds = ["q"]
        #expect(ids("p").isEmpty)
        service.rooms = [second, first]
        #expect(ids("q") == ["b", "a"])
        let other = Fixture()
        other.rooms = []
        #expect(index.rooms(in: "q", service: other).isEmpty)
        #expect(ids("q") == ["b", "a"])
        let feed = RoomFeed<String, [String]>()
        feed.interval = .zero
        feed.follow("q") { ids("q") }
        first.parentSpaceIds = []
        for _ in 0..<50 where feed.value != ["b"] { try await Task.sleep(for: .milliseconds(10)) }
        #expect(feed.value == ["b"])
        feed.stop()
    }

    @Test func failedSendStaysInItsOwnWindow() async throws {
        let drafts = ComposeDraftStore()
        defer { drafts.removeAll() }
        let model = PreviewTimelineViewModel(messages: [])
        model.acceptsSends = false
        let first = drafts.draft(for: "a")
        let second = drafts.draft(for: "b")
        first.text = "Retry this"
        second.text = "Keep this"
        first.send(using: model, matrixService: Fixture(), roomId: "a", keepsRoomDraft: false)
        for _ in 0..<100 where first.text.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(first.text == "Retry this")
        #expect(second.text == "Keep this")
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["METRIX_REVIEW_DIR"] != nil))
    func visibleChatResizeAndScroll() async throws {
        let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["METRIX_REVIEW_DIR"]))
        let account = Fixture()
        let room = RoomSummary(id: "!resize:example.org", name: "Layout review")
        account.rooms = [room]
        let suite = "Resize-" + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let messages = (0..<500).map { n in
            let mine = n.isMultiple(of: 3)
            let body = "\(n) · " + String(repeating: "넓이 변경 후에도 줄바꿈을 확인합니다. ", count: 1 + n % 5)
            return TimelineMessage(id: "$resize\(n)", senderID: mine ? "@preview:matrix.org" : "@ada:example.org",
                                   senderDisplayName: mine ? "You" : "Ada", body: body,
                                   timestamp: start.addingTimeInterval(Double(n)), isOutgoing: mine)
        }
        let model = PreviewTimelineViewModel(messages: messages, hasReachedStart: true)
        let session = RoomWindowSession(owner: "@preview:matrix.org", roomID: room.id, service: account,
                                        model: model, drafts: ComposeDraftStore())
        let registry = RoomWindows.shared
        let id = try #require(registry.register(session, in: account))
        let window = mount(RoomWindow(id: id).environment(\.matrixService, account), width: 680, height: 540, settings: settings)
        defer { window.contentView = nil; window.close(); registry.close(id) }
        window.title = "Synthetic resize review"
        window.setFrameTopLeftPoint(.init(x: 20, y: (NSScreen.main?.visibleFrame.maxY ?? 850) - 30))
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(450))
        let view = try #require(table(window.contentView))
        let controller = try #require(view.delegate as? TimelineTableViewController)
        let clip = try #require(view.enclosingScrollView?.contentView)
        #expect(view.numberOfRows == messages.count)
        let movie = try Data(contentsOf: dir.appending(path: "motion.mp4"))
        let source = InMemoryAsset(data: movie, mimeType: "video/mp4", filename: "motion.mp4")
        let title = "Video " + UUID().uuidString
        try #require(MediaViewer.show(.video(source), title: title))
        let viewer = try #require(NSApp.windows.first { $0.title == title })
        defer { viewer.close() }
        viewer.setFrameTopLeftPoint(.init(x: 730, y: window.frame.maxY))
        let player = try #require((viewer.contentView as? AVPlayerView)?.player)
        for _ in 0..<80 where player.currentTime().seconds <= 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        let probe = PlaybackFrameProbe(item: try #require(player.currentItem))
        probe.startSampling { window.displayLink(target: $0, selector: $1) }
        defer { probe.stop() }
        view.scrollRowToVisible(200)
        try await Task.sleep(for: .milliseconds(250))
        for phase in ["width", "height", "scroll", "combined"] {
            if player.currentTime().seconds > 7 {
                await player.seek(to: .zero)
                player.play()
            }
            let first = view.rows(in: view.visibleRect).lowerBound
            let before = player.currentTime().seconds
            var work = [Double]()
            _ = probe.report("reset")
            for step in 1...36 {
                let tick = CACurrentMediaTime()
                let fraction = CGFloat(step) / 36
                if phase == "width" || phase == "combined" {
                    let width = phase == "width" ? 680 - 340 * fraction : 340 + 340 * fraction
                    window.setContentSize(.init(width: width, height: phase == "width" ? 540 : 640))
                } else if phase == "height" {
                    window.setContentSize(.init(width: 340, height: 540 + 100 * fraction))
                }
                if phase == "scroll" || phase == "combined" {
                    let offset: CGFloat = phase == "scroll" ? 80 : -80
                    clip.scroll(to: CGPoint(x: 0, y: clip.bounds.minY + offset))
                    view.enclosingScrollView?.reflectScrolledClipView(clip)
                }
                window.contentView?.layoutSubtreeIfNeeded()
                work.append((CACurrentMediaTime() - tick) * 1000)
                try await Task.sleep(for: .milliseconds(16))
            }
            print(probe.report("view-" + phase))
            let delta = player.currentTime().seconds - before
            try await Task.sleep(for: .milliseconds(250))
            let visible = view.rows(in: view.visibleRect)
            #expect(visible.length > 0 && visible.upperBound <= view.numberOfRows)
            #expect(delta > 0.2)
            if phase == "width" || phase == "height" {
                #expect(abs(visible.lowerBound - first) <= 1)
            } else {
                #expect(abs(visible.lowerBound - first) > 5)
            }
            var maximumError: CGFloat = 0
            for row in visible.lowerBound..<min(visible.upperBound, view.numberOfRows) {
                let actual = view.rect(ofRow: row).height - view.intercellSpacing.height
                let needed = controller.tableView(view, heightOfRow: row)
                maximumError = max(maximumError, abs(actual - needed))
            }
            print("LAYOUT \(phase) workP95=\(work.sorted()[34]) first=\(first) end=\(visible.lowerBound) rows=\(visible.length) error=\(maximumError) video=\(delta)")
            #expect(maximumError <= 1)
            try capture(window, dir.appending(path: "view-" + phase + ".png"))
        }
    }
    #endif

    @Test(.enabled(if: ProcessInfo.processInfo.environment["METRIX_REVIEW_DIR"] != nil))
    func replacingVideoReloadsOnlyTheVisiblePoster() async throws {
        let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["METRIX_REVIEW_DIR"]))
        let service = Fixture()
        service.poster = try Data(contentsOf: dir.appending(path: "poster.jpg"))
        func tile(_ asset: String, reveal: Bool) -> some View {
            let message = TimelineMessage(id: "$same", senderID: "@a:example.org", body: "motion.mp4",
                                          timestamp: .now, isOutgoing: false, kind: .video,
                                          mediaInfo: .init(mxcURL: asset, filename: "motion.mp4",
                                                           mimetype: "video/mp4", width: 640, height: 360))
            return VideoMessageView(message: message).environment(\.matrixService, service)
                .environment(\.mediaAutoReveal, reveal)
        }
        let first = "mxc://example.org/first", second = "mxc://example.org/second"
        let host = NSHostingView(rootView: tile(first, reveal: true))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 340, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.rootView = tile(second, reveal: false)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        #expect(service.requested == [first])
        host.rootView = tile(second, reveal: true)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        #expect(service.requested == [first, second])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["METRIX_REVIEW_DIR"] != nil))
    func largeSidebarWithChatAndVideo() async throws {
        let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["METRIX_REVIEW_DIR"]))
        let suite = "Review-" + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let service = Fixture()
        service.poster = try Data(contentsOf: dir.appending(path: "poster.jpg"))
        let movie = try Data(contentsOf: dir.appending(path: "motion.mp4"))
        let leaves = PendingRoomLeaves(url: dir.appending(path: "isolated-leaves.json"))
        let drafts = ComposeDraftStore()
        let registry = RoomWindows.shared
        var ids: [UUID] = []
        var windows: [NSWindow] = []
        defer {
            for window in windows { window.contentView = nil; window.close() }
            for id in ids { registry.close(id) }
            drafts.removeAll()
        }
        let names = ["Design", "Engineering", "Customer support", "Research"]
        service.spaces = (0..<2000).map { n in
            RoomSummary(id: "!space-\(n):example.org", name: "\(names[n % 4]) \(n)", isSpace: true,
                        parentSpaceIds: n < 1000 ? [] : ["!space-\(n % 1000):example.org"])
        }
        service.rooms = (0..<20000).map { n in
            RoomSummary(id: "!room-\(n):example.org", name: "\(names[n % 4]) · \(n)",
                        lastAuthor: "Ada", lastMessage: "The preview is ready.",
                        lastMessageTimestamp: Date(timeIntervalSince1970: Double(1700000000 - n)),
                        notificationCount: n % 7 == 0 ? 3 : 0,
                        parentSpaceIds: ["!space-\(n % 1000):example.org"])
        }
        let unread = SpaceUnread.snapshot(service.rooms)
        let hierarchy = SpaceRailHierarchy(spaces: service.spaces, selected: service.spaces[0].id)
        #expect(hierarchy.roots.count == 1000)
        #expect(hierarchy.expanded[service.spaces[0].id]?.count == 1)
        let selection = Selection()
        @Bindable var selected = selection
        let sidebar = HStack(spacing: 0) {
            SpaceRail(selectedSpaceId: $selected.space, unreadSnapshot: unread)
            RoomListView(selectedRoomId: $selected.room, selectedSpaceId: $selected.space, pendingLeaves: leaves)
        }
        .environment(\.matrixService, service)
        .environment(\.hasSpaceRail, true)
        .environment(AppActions())
        let start = ProcessInfo.processInfo.systemUptime
        let list = mount(sidebar, width: 360, height: 620, settings: settings)
        windows.append(list)
        let scattered = ProcessInfo.processInfo.environment["METRIX_REVIEW_SCATTERED"] == "1"
        let positions = scattered ? [0, 6_666, 13_333, 19_999] : [0, 1, 2, 3]
        let models = (0..<4).map { i in
            PreviewTimelineViewModel(messages: [
                TimelineMessage(id: "$intro-\(i)", senderID: "@ada:example.org", senderDisplayName: "Ada",
                                body: "Can you check the video and reply here?", timestamp: .now, isOutgoing: false),
                TimelineMessage(id: "$movie-\(i)", senderID: "@ada:example.org", senderDisplayName: "Ada",
                                body: "motion.mp4", timestamp: .now, isOutgoing: false, kind: .video,
                                mediaInfo: .init(mxcURL: "mxc://example.org/movie-\(i)", filename: "motion.mp4",
                                                 mimetype: "video/mp4", width: 640, height: 360, size: UInt64(movie.count)))
            ])
        }
        for i in models.indices {
            let room = service.rooms[positions[i]]
            let vm = models[i]
            vm.submit = { [weak vm] text in
                guard let vm, text.hasPrefix("Room \(i) · ") else { return false }
                vm.messages.append(TimelineMessage(id: "$sent-\(i)-\(vm.messages.count)", senderID: "@preview:matrix.org",
                                                   body: text, timestamp: .now, isOutgoing: true))
                vm.messagesVersion &+= 1
                return true
            }
            let session = RoomWindowSession(owner: "@preview:matrix.org", roomID: room.id, service: service,
                                            model: vm, drafts: drafts)
            let id = try #require(registry.register(session, in: service))
            ids.append(id)
            let root = RoomWindow(id: id).environment(\.matrixService, service)
            windows.append(mount(root, width: i == 0 ? 340 : 560, height: 620, settings: settings))
        }
        if ProcessInfo.processInfo.environment["METRIX_REVIEW_VISIBLE"] == "1",
           let screen = NSScreen.main?.visibleFrame {
            for (index, window) in windows.dropFirst().enumerated() {
                window.title = "Synthetic room \(index + 1)"
                let dx = CGFloat(index) * max(50, (screen.width - 564) / 3)
                window.setFrameTopLeftPoint(.init(x: screen.minX + dx, y: screen.maxY - CGFloat(index % 2) * 80))
                window.orderFront(nil)
            }
        }
        try await Task.sleep(for: .milliseconds(350))
        let setup = ProcessInfo.processInfo.systemUptime - start
        try capture(list, dir.appending(path: "rooms.png"))
        try capture(windows[1], dir.appending(path: "compact.png"))
        let title = "Synthetic playback " + UUID().uuidString
        let source = InMemoryAsset(data: movie, mimeType: "video/mp4", filename: "motion.mp4")
        try #require(MediaViewer.show(.video(source), title: title))
        let viewer = try #require(NSApp.windows.first { $0.title == title })
        defer { if viewer.isVisible { viewer.close() } }
        let player = try #require((viewer.contentView as? AVPlayerView)?.player)
        for _ in 0..<80 {
            if player.currentTime().seconds > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #if DEBUG
        let probe = PlaybackFrameProbe(item: try #require(player.currentItem))
        probe.startSampling { viewer.displayLink(target: $0, selector: $1) }
        defer { probe.stop() }
        try await Task.sleep(for: .milliseconds(1500))
        print(probe.report("mac-video"))
        #endif
        let before = player.currentTime().seconds
        var ticks = [Double]()
        for step in 0..<24 {
            let tick = ProcessInfo.processInfo.systemUptime
            if step % 6 == 0 {
                withAnimation(.easeInOut(duration: 0.2)) { selection.space = service.spaces[step / 6].id }
            }
            for i in models.indices {
                let model = models[i]
                let room = service.rooms[positions[i]]
                model.typingUsers = step % 4 < 2 ? [TypingUser(id: "@ada:example.org", displayName: "Ada")] : []
                let draft = drafts.draft(for: room.id)
                draft.text = "Room \(i) · message \(step)"
                draft.send(using: model, matrixService: service, roomId: room.id, keepsRoomDraft: false)
                windows[i + 1].setContentSize(.init(width: 340 + (step % 8) * 32, height: 620))
                windows[i + 1].contentView?.layoutSubtreeIfNeeded()
            }
            try await Task.sleep(for: .milliseconds(32))
            ticks.append((ProcessInfo.processInfo.systemUptime - tick) * 1000)
            if step == 1 { try capture(windows[2], dir.appending(path: "chat.png")) }
        }
        #if DEBUG
        print(probe.report("mac-mixed"))
        #endif
        try await Task.sleep(for: .milliseconds(400))
        try capture(list, dir.appending(path: "space.png"))
        try capture(windows[3], dir.appending(path: "messages.png"))
        let elapsed = player.currentTime().seconds - before
        #expect(elapsed > 0.25)
        #expect(player.currentItem?.status == .readyToPlay)
        #if DEBUG
        // A separate visible-window phase keeps the four-window sample comparable.
        let visible = windows[1]
        visible.title = "Synthetic chat"
        visible.setFrameTopLeftPoint(NSPoint(x: 30, y: (visible.screen?.visibleFrame.maxY ?? 800) - 20))
        visible.orderFront(nil)
        viewer.orderFront(nil)
        let listView = try #require(table(visible.contentView))
        try await Task.sleep(for: .milliseconds(300))
        _ = probe.report("settle")
        let startTime = player.currentTime().seconds
        for i in 0..<36 {
            // Sweep the clip view in both directions, with the video playing.
            if let clip = listView.enclosingScrollView?.contentView {
                let extent = max(0, listView.bounds.height - clip.bounds.height)
                let fraction = CGFloat(17 - abs(17 - (i % 34))) / 17
                clip.scroll(to: CGPoint(x: 0, y: extent * fraction))
                listView.enclosingScrollView?.reflectScrolledClipView(clip)
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        print(probe.report("mac-visible"), "advance=", player.currentTime().seconds - startTime)
        visible.orderOut(nil)
        #endif
        viewer.close()
        #expect(player.currentItem == nil)
        for i in models.indices {
            #expect(models[i].messages.count == 26)
            #expect(models[i].messages.dropFirst(2).map(\.body) == (0..<24).map { "Room \(i) · message \($0)" })
            #expect(models[i].messages.last?.body == "Room \(i) · message 23")
            let rendered = try #require(table(windows[i+1].contentView))
            #expect(rendered.numberOfRows == 26)
        }
        let playbackRequests = service.requests
        // Keep these phases after the original mixed sample. Each uses the
        // same windows and delay, with only one source of changes active.
        for phase in ["idle", "resize", "send", "space"] {
            var samples = [Double]()
            let prior = service.requests
            for step in 0..<8 {
                let begin = ProcessInfo.processInfo.systemUptime
                switch phase {
                case "resize":
                    for window in windows.dropFirst() {
                        window.setContentSize(.init(width: 340 + step * 32, height: 620))
                        window.contentView?.layoutSubtreeIfNeeded()
                    }
                case "send":
                    for i in models.indices {
                        let room = service.rooms[positions[i]]
                        let draft = drafts.draft(for: room.id)
                        draft.text = "Room \(i) · probe \(step)"
                        draft.send(using: models[i], matrixService: service, roomId: room.id, keepsRoomDraft: false)
                    }
                case "space":
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selection.space = service.spaces[999 - step].id
                    }
                default: break
                }
                try await Task.sleep(for: .milliseconds(32))
                samples.append((ProcessInfo.processInfo.systemUptime - begin) * 1000)
            }
            try await Task.sleep(for: .milliseconds(300))
            print("PROBE \(phase) medianMs=\((samples.sorted()[3] + samples.sorted()[4]) / 2) maxMs=\(samples.max() ?? 0) posterRequests=\(service.requests - prior)")
        }
        for i in models.indices {
            #expect(models[i].messages.suffix(8).map(\.body) == (0..<8).map { "Room \(i) · probe \($0)" })
            let rendered = try #require(table(windows[i + 1].contentView))
            #expect(rendered.numberOfRows == 34)
        }
        try capture(list, dir.appending(path: "distant.png"))
        selection.space = service.spaces[1999].id
        try await Task.sleep(for: .milliseconds(450))
        try capture(list, dir.appending(path: "empty.png"))
        list.appearance = NSAppearance(named: .aqua)
        selection.space = nil
        try await Task.sleep(for: .milliseconds(600))
        try capture(list, dir.appending(path: "home.png"))
        #expect(registry.sessions.keys.filter { ids.contains($0) }.count == 4)
        // Isolate lookup CPU after the rendering probes. Include first misses.
        let rooms = service.rooms
        let keys = [0, 6_666, 13_333, 19_999].map { rooms[$0].id }
        let lookups = keys.map { _ in TimelineRoomLookup() }
        let startLookup = CACurrentMediaTime()
        let expected = (0..<100).map { i in rooms.first { $0.id == keys[i % 4] }?.id }
        let splitLookup = CACurrentMediaTime()
        let actual = (0..<100).map { i in lookups[i % 4].summary(keys[i % 4], in: rooms)?.id }
        let endLookup = CACurrentMediaTime()
        #expect(expected == actual)
        print("LOOKUP 100 scanMs=\((splitLookup - startLookup) * 1000) cachedMs=\((endLookup - splitLookup) * 1000) scattered=\(scattered)")
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("MASSIVE rooms=20000 spaces=2000 chats=4 sends=96 setupSec=\(setup) tickP95ms=\(ticks.sorted()[22]) maxTickMs=\(ticks.max() ?? 0) videoSec=\(elapsed) posters=\(playbackRequests) peakMiB=\(usage.ru_maxrss / 1048576)")
    }
}
#endif
