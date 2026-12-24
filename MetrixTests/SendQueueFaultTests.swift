import Foundation
import MatrixRustSDK
import RelayInterface
import Testing
@testable import RelayKit

nonisolated private final class FaultUpdates: SendQueueRoomUpdateListener, TimelineListener, @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [Bool] = []
    private var originals: [String] = []
    var recoverability: [Bool] { lock.withLock { errors } }
    var json: [String] { lock.withLock { originals } }
    func onUpdate(roomId: String, update: RoomSendQueueUpdate) {
        if case .sendError(_, _, let recoverable) = update { lock.withLock { errors.append(recoverable) } }
    }
    func onUpdate(diff: [TimelineDiff]) {
        for change in diff {
            let values: [TimelineItem]
            switch change {
            case .append(let items), .reset(let items): values = items
            case .pushFront(let item), .pushBack(let item), .insert(_, let item), .set(_, let item): values = [item]
            default: values = []
            }
            for item in values {
                if let json = item.asEvent()?.lazyProvider.debugInfo().originalJson { lock.withLock { originals.append(json) } }
            }
        }
    }
}

@Suite(.serialized)
struct SendQueueFaultTests {
    private struct Deadline: Error, CustomStringConvertible { let description: String }
    private func wait(_ message: String, until condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try !condition() {
            guard ContinuousClock.now < deadline else { throw Deadline(description: "Timed out after 20 s: \(message)") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    private func run(_ outcomes: [FakeHomeserver.Outcome], messages: [String] = ["hello"], forbidden: Bool = false, bridge: Bool = false) async throws {
        let server: FakeHomeserver
        do { server = try FakeHomeserver(outcomes) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && [1, 13].contains(error.code) {
            print("SKIP SendQueueFaultTests: loopback listener denied by test host sandbox: \(error)")
            return
        }
        defer { server.stop() }
        try await wait("loopback listener ready") { server.address != nil || server.failure != nil }
        if let failure = server.failure {
            if failure.contains("Operation not permitted") || failure.contains("Permission denied") {
                print("SKIP SendQueueFaultTests: network server entitlement unavailable: \(failure)")
                return
            }
            throw Deadline(description: "Listener failed: \(failure)")
        }
        let address = try #require(server.address)
        let client = try await ClientBuilder().homeserverUrl(url: address).inMemoryStore()
            .slidingSyncVersionBuilder(versionBuilder: .native)
            .requestConfig(config: RequestConfig(retryLimit: 2, timeout: 2000, maxConcurrentRequests: nil, maxRetryTime: 3000)).build()
        try await client.login(username: "tester", password: "test", initialDeviceName: nil, deviceId: "TESTDEVICE")
        let updates = FaultUpdates()
        let queueSubscription = try await client.subscribeToSendQueueUpdates(listener: updates)
        defer { queueSubscription.cancel() }
        let sync = try await client.syncService().finish()
        await sync.start()
        do {
            try await wait("joined room from real SDK sync") { try client.getRoom(roomId: FakeHomeserver.room) != nil }
            let room = try #require(try client.getRoom(roomId: FakeHomeserver.room))
            let timeline = try await room.timeline()
            let timelineSubscription = await timeline.addListener(listener: updates)
            defer { timelineSubscription.cancel() }
            for message in messages { _ = try await timeline.send(msg: messageEventContentFromMarkdown(md: message)) }
            if forbidden {
                try await wait("403 produces unrecoverable sendError") { updates.recoverability.contains(false) }
                #expect(server.storedIDs.isEmpty)
            } else {
                var handledErrors = 0
                try await wait("all messages delivered, re-enabling recoverable queue errors") {
                    let errors = updates.recoverability
                    if errors.count > handledErrors {
                        handledErrors = errors.count
                        if errors.last == true { room.enableSendQueue(enable: true) }
                    }
                    return server.storedIDs.count == messages.count
                }
                try await wait("remote echo observed in real timeline") {
                    updates.json.contains { $0.contains(server.storedIDs.last!) }
                }
                #expect(server.storedBodies == messages)
                #expect(Set(server.storedIDs).count == messages.count)
                if outcomes.contains(where: { if case .acceptThenDrop = $0 { return true }; return false }) {
                    #expect(server.sends.count >= 2)
                    #expect(Set(server.sends.map(\.txn)).count == 1)
                }
                if bridge {
                    let target = try #require(server.storedIDs.first)
                    server.bridgeNotice(replyTo: target)
                    try await wait("bridge failure notice parsed from SDK originalJson") {
                        updates.json.contains {
                            guard let update = BridgeDeliveryStatus.parse($0, trustedSenders: [FakeHomeserver.bot]) else { return false }
                            return update.target == target && update.status == .failedPermanent("not logged in")
                        }
                    }
                }
            }
            await sync.stop()
        } catch {
            await sync.stop()
            throw error
        }
    }
    @Test(.timeLimit(.minutes(1))) func unreadFlagRoundTrip() async throws {
        let server = try FakeHomeserver()
        defer { server.stop() }
        try await wait("server ready") { server.address != nil || server.failure != nil }
        let address = try #require(server.address)
        let client = try await ClientBuilder().homeserverUrl(url: address).inMemoryStore()
            .slidingSyncVersionBuilder(versionBuilder: .native).build()
        try await client.login(username: "tester", password: "test", initialDeviceName: nil, deviceId: "TESTDEVICE")
        let sync = try await client.syncService().finish()
        await sync.start()
        do {
            try await wait("SDK joined room") { try client.getRoom(roomId: FakeHomeserver.room) != nil }
            let room = try #require(try client.getRoom(roomId: FakeHomeserver.room))
            let start = ContinuousClock.now
            try await room.setUnreadFlag(newValue: true)
            // The SDK alone needs a sync echo before accepting the opposite flag.
            for _ in 0..<80 {
                if try await room.roomInfo().isMarkedUnread { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(try await room.roomInfo().isMarkedUnread)
            try await room.setUnreadFlag(newValue: false)
            let requests = server.unreadRequests
            print("SDK UNREAD \(requests) elapsed=\(ContinuousClock.now - start)")
            #expect(requests.map { $0.1 } == [true, false])
            #expect(requests.allSatisfy { ["m.marked_unread", "com.famedly.marked_unread"].contains($0.0) })
            await sync.stop()
        } catch {
            await sync.stop()
            throw error
        }
    }
    @Test(.timeLimit(.minutes(1))) func server500Retries() async throws {
        try await run([.status(500, "M_UNKNOWN", nil), .status(500, "M_UNKNOWN", nil), .accept])
    }
    @Test(.timeLimit(.minutes(1))) func rateLimit() async throws {
        try await run([.status(429, "M_LIMIT_EXCEEDED", 100), .accept])
    }
    @Test(.timeLimit(.minutes(1))) func forbidden() async throws {
        try await run([.status(403, "M_FORBIDDEN", nil)], forbidden: true)
    }
    @Test(.timeLimit(.minutes(1))) func htmlGatewayFailure() async throws {
        try await run([.html(502), .html(502), .html(502), .accept])
    }
    @Test(.timeLimit(.minutes(1))) func ambiguousAcceptance() async throws {
        try await run([.acceptThenDrop, .accept])
    }
    @Test(.timeLimit(.minutes(1))) func connectionFailure() async throws {
        try await run([.drop, .drop, .drop, .accept])
    }
    @Test(.timeLimit(.minutes(1))) func preservesOrder() async throws {
        try await run([.status(500, "M_UNKNOWN", nil), .status(500, "M_UNKNOWN", nil), .status(500, "M_UNKNOWN", nil), .accept], messages: ["first", "second", "third"])
    }
    @Test(.timeLimit(.minutes(1))) func bridgeFailureNotice() async throws {
        try await run([], bridge: true)
    }
}
