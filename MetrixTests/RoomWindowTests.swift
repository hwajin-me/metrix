#if os(macOS)
import AppKit
import RelayInterface
import SwiftUI
import Testing
@testable import Metrix

@MainActor
struct RoomWindowTests {
    @Test func windowsReuseOneSessionPerRoomAndRejectAnotherAccount() throws {
        let registry = RoomWindows()
        let service = PreviewMatrixService()
        let drafts = ComposeDraftStore()
        func make(_ room: String) -> RoomWindowSession {
            RoomWindowSession(owner: "@preview:matrix.org", roomID: room, service: service,
                              model: PreviewTimelineViewModel(messages: []), drafts: drafts)
        }
        service.rooms = [RoomSummary(id: "one", name: "A"), RoomSummary(id: "two", name: "B")]
        let first = make("one")
        let id = try #require(registry.register(first, in: service))
        #expect(registry.register(make("one"), in: service) == id)
        #expect(registry.register(make("two"), in: service) != id)
        #expect(registry.sessions.count == 2)
        let secondID = try #require(registry.existing("two", in: service)?.id)
        registry.focus(id, active: true)
        registry.focus(secondID, active: true)
        registry.focus(id, active: false)
        #expect(registry.focusedRoom(in: service) == "two")
        let a = RoomSummary(id: "one", name: "A")
        let b = RoomSummary(id: "two", name: "B")
        #expect(first.summary(in: [a, b])?.name == "A")
        #expect(first.summary(in: [b, a])?.name == "A")
        #expect(first.summary(in: [b]) == nil)
        #expect(registry.existing("one", in: service)?.model === first.model)
        #expect(registry.existing("one", in: PreviewMatrixService()) == nil)
        for membership in [RoomMembership.left, .banned, .invited] {
            service.rooms[1].membership = membership
            #expect(registry.focusedRoom(in: service) == nil)
            #expect(registry.existing("two", in: service) == nil)
            #expect(registry.register(make("two"), in: service) == nil)
        }
        service.rooms[1].membership = .joined
        service.rooms[1].isSpace = true
        #expect(registry.focusedRoom(in: service) == nil)
        service.rooms[1].isSpace = false
        #expect(registry.focusedRoom(in: service) == "two")
        service.authState = .loggedIn(userId: "@other:example.org")
        #expect(registry.existing("one", in: service) == nil)
        #expect(registry.register(first, in: service) == nil)
        registry.close(id)
        registry.close(id)
        #expect(registry.sessions.count == 1)
        service.authState = .loggedOut
        #expect(registry.existing("two", in: service) == nil)
    }
}

/// Set TEST_RUNNER_METRIX_WINDOW_LOAD=1 on xcodebuild for the full run.
/// Exercise bounded history batches separately from the rows actually drawn.
/// The four offscreen windows stay mounted throughout the run.
@MainActor
struct RoomWindowLoadTests {
    private final class ImageService: PreviewMatrixService {
        var requests = Set<String>()
        var jpeg = Data()

        override func mediaThumbnail(mxcURL: String, mediaSourceJSON: String?,
                                     width: UInt64, height: UInt64) async -> Data? {
            requests.insert(mxcURL)
            return jpeg
        }
    }

    #if DEBUG
    @Test func olderPagesWithFileBrowsers() async throws {
        let service = ImageService()
        let rooms = (0..<4).map { RoomSummary(id: "!files\($0):example.org", name: "Files \($0)") }
        service.rooms = rooms
        let models = rooms.map { _ in PreviewTimelineViewModel(messages: [], hasReachedStart: true) }
        let drafts = ComposeDraftStore()
        var windows: [NSWindow] = []
        var ids: [UUID] = []
        defer {
            for window in windows { window.contentView = nil; window.close() }
            for id in ids { RoomWindows.shared.close(id) }
        }
        var displayed = [[String]](repeating: [], count: rooms.count)
        func mount<V: View>(_ view: V) {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.environment(\.matrixService, service))
            windows.append(window)
        }
        for i in rooms.indices {
            let session = RoomWindowSession(owner: "@preview:matrix.org", roomID: rooms[i].id,
                                            service: service, model: models[i], drafts: drafts)
            let id = try #require(RoomWindows.shared.register(session, in: service))
            ids.append(id)
            mount(RoomWindow(id: id))
            mount(MediaGallery.filesPreview(roomId: rooms[i].id, model: models[i]) { files in
                displayed[i] = files.map(\.id)
            })
        }
        for page in 0..<10 {
            for i in rooms.indices {
                let batch = (0..<100).map { offset -> TimelineMessage in
                    let n = (9 - page) * 100 + offset
                    let key = "room-\(i)-\(n)"
                    let file = n.isMultiple(of: 2)
                    return TimelineMessage(id: key, senderID: "@a:example.org", body: key,
                        timestamp: Date(timeIntervalSince1970: Double(n)), isOutgoing: false,
                        kind: file ? .file : .text, mediaInfo: file ? .init(mxcURL: "mxc://example.org/" + key,
                            filename: key + ".pdf", mimetype: "application/pdf", size: 2048) : nil)
                }
                models[i].messages.insert(contentsOf: batch, at: 0)
                models[i].messagesVersion &+= 1
            }
            try await Task.sleep(for: .milliseconds(50))
            for window in windows { window.contentView?.layoutSubtreeIfNeeded() }
        }
        for i in rooms.indices {
            let table = try #require(windows[i * 2].contentView.flatMap { Self.table(in: $0) })
            #expect(table.numberOfRows == 1000)
            #expect(displayed[i] == stride(from: 998, through: 0, by: -2).map { "room-\(i)-\($0)" })
        }
    }
    #endif

    @Test func concurrentHistoryAndThumbnailLoad() async throws {
        let full = ProcessInfo.processInfo.environment["METRIX_WINDOW_LOAD"] == "1"
        let pages = full ? 500 : 2
        let pageSize = full ? 1000 : 64
        let service = ImageService()
        service.jpeg = try await Self.fixture(0)
        let suite = "RoomWindowTests-" + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let drafts = ComposeDraftStore()
        let registry = RoomWindows.shared
        let rooms = (0..<4).map { RoomSummary(id: "!load\($0):example.org", name: "Test \($0)") }
        service.rooms = rooms
        let models = rooms.map { _ in PreviewTimelineViewModel(messages: []) }
        let caches = rooms.map { _ in TimelineRowCache() }
        var windows: [NSWindow] = []
        var ids: [UUID] = []
        defer {
            for window in windows { window.contentView = nil; window.close() }
            for id in ids { registry.close(id) }
        }
        for i in rooms.indices {
            let session = RoomWindowSession(owner: "@preview:matrix.org", roomID: rooms[i].id,
                                            service: service, model: models[i], drafts: drafts)
            let id = try #require(registry.register(session, in: service))
            ids.append(id)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: RoomWindow(id: id).environment(\.matrixService, service).defaultAppStorage(settings))
            window.contentView?.layoutSubtreeIfNeeded()
            windows.append(window)
        }
        let start = ProcessInfo.processInfo.systemUptime
        var total = 0, photos = 0, resizing = 0
        var samples: [Double] = []
        for page in 0..<pages {
            for i in rooms.indices {
                let tick = ProcessInfo.processInfo.systemUptime
                try autoreleasepool {
                    let messages = (0..<pageSize).map { offset in
                        let n = page * pageSize + offset
                        return TimelineMessage(id: "$\(i)-\(n)", senderID: "@a:example.org",
                                               body: "History entry \(n) in conversation \(i)",
                                               timestamp: Date(timeIntervalSince1970: Double(n)), isOutgoing: false)
                    }
                    let key = TimelineRowCache.Key(version: UInt(page), reachedStart: false, membership: true, state: true)
                    let result = caches[i].snapshot(key, messages: messages)
                    guard result.rows.count == pageSize, result.rows.last?.id == messages.last?.id else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    total += result.rows.count
                    if page % 25 == 0 || page == pages - 1 {
                        models[i].messages = Array(messages.suffix(60))
                        models[i].messagesVersion &+= 1
                        windows[i].setContentSize(.init(width: page.isMultiple(of: 2) ? 460 : 640, height: 560))
                        windows[i].contentView?.layoutSubtreeIfNeeded()
                        resizing += 1
                    }
                }
                samples.append((ProcessInfo.processInfo.systemUptime - tick) * 1000)
                for _ in 0..<(page.isMultiple(of: 2) ? 2 : 1) {
                    let jpeg = try await Self.fixture(photos)
                    let image = try #require(await ImageDecoding.decodedThumbnail(from: jpeg, maxPixelSize: 128))
                    guard image.size.width == 128 else { throw CocoaError(.fileReadCorruptFile) }
                    photos += 1
                }
                await Task.yield()
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        for window in windows {
            window.contentView?.layoutSubtreeIfNeeded()
            let table = try #require(window.contentView.flatMap { Self.table(in: $0) })
            #expect(table.numberOfRows == 60)
        }
        #expect(total == 4 * pages * pageSize)
        #expect(photos == 6 * pages)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let p95 = samples.sorted()[samples.count * 95 / 100]
        let report = "windows=4 messages=\(total) jpeg=\(photos) resizes=\(resizing) seconds=\(elapsed) batchP95ms=\(p95) processPeakMiB=\(usage.ru_maxrss / 1048576)"
        Attachment.record(Data(report.utf8), named: "window-load.txt")
        print(report)

        // A second, independent check exercises real image rows. Each has its
        // own media URL. Only the visible subset should ask for thumbnails.
        guard full else { return }
        let began = ProcessInfo.processInfo.systemUptime
        for i in rooms.indices {
            models[i].messages = (0..<750).map { n in
                let key = "photo-\(i)-\(n)"
                return TimelineMessage(id: "$" + key, senderID: "@a:example.org", body: key,
                                       timestamp: Date(timeIntervalSince1970: Double(n)), isOutgoing: false,
                                       kind: .image, mediaInfo: .init(mxcURL: "mxc://example.org/" + key,
                                       filename: key + ".jpg", mimetype: "image/jpeg", width: 640, height: 480,
                                       size: 1024))
            }
            models[i].messagesVersion &+= 1
        }
        try await Task.sleep(for: .milliseconds(250))
        for window in windows {
            window.contentView?.layoutSubtreeIfNeeded()
            let table = try #require(window.contentView.flatMap { Self.table(in: $0) })
            #expect(table.numberOfRows == 750)
            table.scrollRowToVisible(375)
            table.layoutSubtreeIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(250))
        let requested = service.requests.count
        #expect(requested > 0 && requested < 300)
        getrusage(RUSAGE_SELF, &usage)
        let duration = ProcessInfo.processInfo.systemUptime - began
        print("photoRows=3000 uniqueThumbnailRequests=\(requested) seconds=\(duration) processPeakMiB=\(usage.ru_maxrss / 1048576)")
    }

    private static func table(in view: NSView) -> BottomAnchoredTableView? {
        if let table = view as? BottomAnchoredTableView { return table }
        for child in view.subviews {
            if let table = table(in: child) { return table }
        }
        return nil
    }

    @concurrent private static func fixture(_ index: Int) async throws -> Data {
        try autoreleasepool {
            guard let context = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 640,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else {
                throw CocoaError(.fileWriteUnknown)
            }
            context.setFillColor(gray: CGFloat(index % 200) / 255, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: index % 600, y: index / 600 * 40, width: 40, height: 40))
            guard let image = context.makeImage(),
                  let bytes = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return bytes
        }
    }
}
#endif
