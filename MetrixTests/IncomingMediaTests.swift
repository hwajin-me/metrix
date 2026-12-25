import Foundation
import MatrixRustSDK
import Testing
@testable import RelayKit

@MainActor
struct IncomingMediaTests {
    @Test func remoteLiveOrFreshSnapshotIncludesOtherDevices() {
        let now = Date.now
        func accepts(_ origin: EventItemOrigin, own: Bool = false, snapshot: Bool = false, age: Double = 0) -> Bool {
            IncomingMediaQueue.accepts(remote: true, own: own, origin: origin, snapshot: snapshot,
                                       timestamp: now.addingTimeInterval(-age), started: now)
        }
        #expect(accepts(.sync))
        #expect(accepts(.sync, own: true))
        #expect(!IncomingMediaQueue.accepts(remote: false, own: true, origin: .sync, snapshot: false, timestamp: now, started: now))
        #expect(!accepts(.pagination))
        #expect(!accepts(.cache))
        #expect(accepts(.cache, snapshot: true))
        #expect(!accepts(.cache, snapshot: true, age: 60))
        #expect(!accepts(.sync, snapshot: true, age: 60))
    }

    @Test func downloadsOriginalsOnceWithBoundedConcurrency() async throws {
        var urls: [String] = []
        var active = 0
        var peak = 0
        let queue = IncomingMediaQueue { source in
            active += 1
            peak = max(active, peak)
            defer { active -= 1 }
            try await Task.sleep(for: .milliseconds(15))
            urls.append(source.url())
        }
        let image = try MediaSource.fromUrl(url: "mxc://example.org/image")
        let video = try MediaSource.fromUrl(url: "mxc://example.org/video")
        let file = try MediaSource.fromUrl(url: "mxc://example.org/file")
        queue.receive(.image(content: .init(filename: "i", caption: nil, formattedCaption: nil, source: image, info: nil)))
        queue.receive(.video(content: .init(filename: "v", caption: nil, formattedCaption: nil, source: video, info: nil)))
        queue.receive(.file(content: .init(filename: "f", caption: nil, formattedCaption: nil, source: file, info: nil)))
        queue.enqueue(image)
        for _ in 0..<100 where urls.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        queue.enqueue(file)
        try await Task.sleep(for: .milliseconds(40))
        #expect(peak == 2)
        #expect(urls.sorted() == [file.url(), image.url(), video.url()])
        queue.stop()
    }

    @Test func transientErrorRetriesWithoutAnotherEvent() async throws {
        var attempts = 0
        let queue = IncomingMediaQueue { _ in
            attempts += 1
            if attempts == 1 { throw URLError(.timedOut) }
        }
        defer { queue.stop() }
        queue.enqueue(try MediaSource.fromUrl(url: "mxc://example.org/retry"))
        for _ in 0..<100 where attempts < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(attempts == 2)
    }

    @Test func reconnectRetriesExhaustedSourceOnlyOnce() async throws {
        var attempts = 0
        var failures = 0
        var recovered = 0
        var online = false
        let queue = IncomingMediaQueue { _ in
            attempts += 1
            if !online { throw URLError(.notConnectedToInternet) }
        }
        defer { queue.stop() }
        queue.canRetry = { online }
        queue.onIncomplete = { _ in failures += 1 }
        queue.onRecovered = { _ in recovered += 1 }
        let file = try MediaSource.fromUrl(url: "mxc://example.org/reconnect")
        queue.enqueue(file)
        for _ in 0..<200 where failures == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(failures == 1)
        queue.retryDeferred()
        #expect(attempts == 3)
        online = true
        queue.retryDeferred()
        queue.retryDeferred()
        for _ in 0..<50 where attempts < 4 { try await Task.sleep(for: .milliseconds(20)) }
        queue.enqueue(file)
        try await Task.sleep(for: .milliseconds(50))
        #expect(attempts == 4)
        #expect(recovered == 1)
    }

    @Test func accountChangeCancelsPendingTransfers() async throws {
        // Hold both transfer slots until sign-out, regardless of runner load.
        var gates: [CheckedContinuation<Void, Never>] = []
        var cancelled = 0
        var started = 0
        let queue = IncomingMediaQueue { _ in
            started += 1
            await withCheckedContinuation { gates.append($0) }
            if Task.isCancelled { cancelled += 1 }
            try Task.checkCancellation()
        }
        for index in 0..<5 {
            queue.enqueue(try MediaSource.fromUrl(url: "mxc://example.org/\(index)"))
        }
        for _ in 0..<100 where gates.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        queue.stop()
        for gate in gates { gate.resume() }
        for _ in 0..<100 where cancelled < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(started == 2)
        #expect(cancelled == 2)
    }
}
