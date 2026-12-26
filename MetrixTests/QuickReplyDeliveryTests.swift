import Foundation
import MatrixRustSDK
import RelayInterface
import Testing
@testable import RelayKit

struct QuickReplyDeliveryTests {
    @Test func missingOrInvalidThreadNeverBecomesARoomSend() {
        typealias Target = MatrixService.QuickReplyTarget
        #expect(Target(isInThread: false, threadRoot: nil) == .room)
        #expect(Target(isInThread: true, threadRoot: "$root:x") == .thread("$root:x"))
        #expect(Target(isInThread: false, threadRoot: "$root:x") == .unavailable)
        for root: String? in [nil, "", "$", "root", "$a b", "$a\n", "$a\u{0}", "$" + String(repeating: "a", count: 255)] {
            #expect(Target(isInThread: true, threadRoot: root) == .unavailable)
        }
    }

    /// Inspect the actual SDK request on loopback. A successful send alone
    /// cannot distinguish a thread reply from an accidental room post.
    @MainActor @Test(.timeLimit(.minutes(1)))
    func threadReplyCarriesTheRootOnTheWire() async throws {
        let server = try FakeHomeserver()
        defer { server.stop() }
        let deadline = ContinuousClock.now + .seconds(10)
        while server.address == nil && server.failure == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let address = try #require(server.address)
        let sdk = try await ClientBuilder().homeserverUrl(url: address).inMemoryStore()
            .threadsEnabled(enabled: true, threadSubscriptions: false)
            .slidingSyncVersionBuilder(versionBuilder: .native).build()
        try await sdk.login(username: "tester", password: "test", initialDeviceName: nil, deviceId: "TESTDEVICE")
        let service = MatrixService()
        service.auth.sessionDelegate = KeychainSessionDelegate(write: { _ in true }, read: { .notFound }, order: SessionSaveOrder())
        let proxy = try ClientProxy(client: sdk)
        try await proxy.startObserving()
        service.client = proxy
        defer { service.client = nil }
        let sync = try await sdk.syncService().finish()
        await sync.start()
        do {
            let room = FakeHomeserver.room, owner = FakeHomeserver.user
            while service.room(id: room) == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(service.room(id: room) != nil)
            let invalid = await service.sendTextNow(roomId: room, text: "unroutable", expectedOwner: owner,
                                                    target: .unavailable)
            #expect(invalid == .failed("Quick reply unavailable"))
            #expect(server.sends.isEmpty)
            let first = await service.sendTextNow(roomId: room, text: "root", expectedOwner: owner)
            try #require(first == .sent)
            let root = try #require(server.storedIDs.first)
            let reply = await service.sendTextNow(roomId: room, text: "reply", expectedOwner: owner, target: .thread(root))
            try #require(reply == .sent)
            try #require(server.sends.count == 2)
            let json = try JSONSerialization.jsonObject(with: server.sends[1].body) as? [String: Any]
            let relation = try #require(json?["m.relates_to"] as? [String: Any])
            #expect(relation["rel_type"] as? String == "m.thread")
            #expect(relation["event_id"] as? String == root)
        } catch {
            await sync.stop()
            throw error
        }
        await sync.stop()
    }

    @Test func ownerMustStillMatch() {
        #expect(MatrixService.replyOwnerMatches(expected: "account-a", current: "account-a"))
        #expect(!MatrixService.replyOwnerMatches(expected: "account-a", current: "account-b"))
        #expect(!MatrixService.replyOwnerMatches(expected: "account-a", current: nil))
        #expect(!MatrixService.replyOwnerMatches(expected: "", current: ""))
        #expect(MatrixService.replyOwnerMatches(expected: nil, current: "account-a"))
    }
}
