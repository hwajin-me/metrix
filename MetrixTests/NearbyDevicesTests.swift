// SPDX-License-Identifier: Apache-2.0

import Foundation
import Network
import Testing
@testable import Metrix

@MainActor
struct NearbyDevicesTests {
    final class Store: NearbySecretStore {
        var secret: Data?
        var refuses = false
        func read() -> Data? { secret }
        func write(_ secret: Data) -> Bool {
            guard !refuses, self.secret == nil else { return false }
            self.secret = secret
            return true
        }
    }

    @Test func framesRoundTripAcrossPartialReads() throws {
        let first = NearbyMessage(kind: .hello, userId: "@ann:example.org", homeserver: "https://example.org")
        let second = NearbyMessage(kind: .activity, roomId: "!room:example.org", body: "Hi", time: 1_000)
        let wire = try NearbyFrame.encode(first) + NearbyFrame.encode(second)
        var buffer = Data()
        var got: [NearbyMessage] = []
        for byte in wire {
            buffer.append(byte)
            got += try NearbyFrame.decode(&buffer)
        }
        #expect(got == [first, second])
        #expect(buffer.isEmpty)
    }

    @Test func oversizedFrameIsRefused() {
        var buffer = Data([0x7f, 0xff, 0xff, 0xff, 0x00])
        #expect(throws: NearbyFrame.Failure.self) { try NearbyFrame.decode(&buffer) }
    }

    @Test func secretIsMadeOnceAndShared() throws {
        let store = Store()
        #expect(NearbyKeys.load(store: store, creating: false) == nil)
        let made = try #require(NearbyKeys.load(store: store, creating: true))
        let again = try #require(NearbyKeys.load(store: store, creating: true))
        #expect(made == again)
        #expect(made.psk != made.secret)
    }

    @Test func secretThatArrivedMeanwhileWins() throws {
        let store = Store()
        store.refuses = true
        store.secret = nil
        #expect(NearbyKeys.load(store: store, creating: true) == nil)
    }

    @Test func advertisementsProveTheSecretAndDiffer() {
        let one = NearbyKeys(secret: Data(repeating: 1, count: 32))
        let two = NearbyKeys(secret: Data(repeating: 2, count: 32))
        let first = one.advertisement()
        let second = one.advertisement()
        #expect(first != second)
        #expect(one.accepts(first))
        #expect(one.accepts(second))
        #expect(!two.accepts(first))
        var forged = first
        forged["n"] = second["n"]
        #expect(!one.accepts(forged))
        #expect(!one.accepts([:]))
    }

    @Test func offeredAccountIsChecked() {
        #expect(NearbyDevices.account(in: NearbyMessage(kind: .hello, userId: "@ann:example.org", homeserver: "https://example.org")) != nil)
        #expect(NearbyDevices.account(in: NearbyMessage(kind: .hello, userId: "@ann:example.org", homeserver: "http://example.org")) == nil)
        #expect(NearbyDevices.account(in: NearbyMessage(kind: .hello, userId: "ann", homeserver: "https://example.org")) == nil)
    }

    /// Two links over loopback: they talk with the same secret.
    @Test func sameSecretConnects() async throws {
        let keys = NearbyKeys(secret: Data(repeating: 7, count: 32))
        let got = try await exchange(server: keys, client: keys)
        #expect(got?.userId == "@ann:example.org")
    }

    /// With another secret the TLS handshake fails and nothing arrives.
    @Test func otherSecretIsShutOut() async throws {
        let got = try await exchange(
            server: NearbyKeys(secret: Data(repeating: 7, count: 32)),
            client: NearbyKeys(secret: Data(repeating: 8, count: 32)))
        #expect(got == nil)
    }

    @MainActor final class Received {
        var message: NearbyMessage?
        var links: [NearbyLink] = []
    }

    private func exchange(server: NearbyKeys, client: NearbyKeys) async throws -> NearbyMessage? {
        let parameters = server.parameters()
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let box = Received()
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated {
                let link = NearbyLink(connection: connection)
                link.canReceive = { true }
                link.onMessage = { _, message in box.message = message }
                box.links.append(link)
                link.start()
            }
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        var port: NWEndpoint.Port?
        for _ in 0..<100 where port == nil {
            port = listener.port
            if port == nil || port == .any { port = nil; try await Task.sleep(for: .milliseconds(50)) }
        }
        let open = try #require(port)
        let link = NearbyLink(connection: NWConnection(host: "127.0.0.1", port: open, using: client.parameters()))
        link.onReady = { link in link.send(NearbyMessage(kind: .hello, userId: "@ann:example.org")) }
        link.start()
        defer { link.close(); box.links.forEach { $0.close() } }
        for _ in 0..<60 where box.message == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        return box.message
    }

    @Test func startsAgainMoreSlowlyAfterEachFailure() {
        #expect(NearbyDevices.startDelay(failures: 1) == .seconds(2))
        #expect(NearbyDevices.startDelay(failures: 3) == .seconds(8))
        #expect(NearbyDevices.startDelay(failures: 50) == .seconds(60))
    }
}
