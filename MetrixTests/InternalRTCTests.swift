import Foundation
import Network
import Testing
@testable import Metrix

@MainActor
struct InternalRTCTests {
    final class Media: InternalRTCMedia {
        var send: (@MainActor (Data) -> Void)?
        var received: [Data] = []
        var stopped = false
        func start(send: @escaping @MainActor (Data) -> Void, interrupted: @escaping @MainActor () -> Void) throws {
            self.send = send
        }
        func play(_ bytes: Data) { received.append(bytes) }
        func stop() { stopped = true }
    }

    @Test func pairingRequiresOneCompleteKey() {
        let code = Data(repeating: 1, count: 16).base64EncodedString()
        #expect(InternalRTC.pairingKey(code) != nil)
        for bad in ["", "12345", code + " ", String(code.dropLast()), Data(count: 17).base64EncodedString()] {
            #expect(InternalRTC.pairingKey(bad) == nil)
        }
    }

    @Test func rejectedRequestsDoNotReserveMicrophone() async {
        let manager = CallManager()
        let rtc = manager.internalRTC
        await rtc.begin(joining: "bad", manager: manager)
        #expect(!manager.isBusy)
        _ = manager.begin(roomId: "matrix")
        await rtc.begin(joining: nil, manager: manager)
        #expect(!rtc.isBusy)
        #expect(manager.callRoomId == "matrix")
        await manager.endCall()
    }

    #if DEBUG
    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition())
    }

    @Test func fullDuplexAfterAnswerAndMute() async throws {
        let first = Media(), second = Media()
        let host = InternalRTC { first }
        let client = InternalRTC { second }
        let keys = NearbyKeys(secret: try #require(InternalRTC.pairingKey(Data(count: 16).base64EncodedString())))
        let parameters = keys.parameters()
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { host.startLoopback(connection, hosting: true) }
        }
        listener.start(queue: .main)
        defer { listener.cancel(); host.stop(); client.stop() }
        try await waitFor { listener.port != nil && listener.port != .any }
        let port = try #require(listener.port)
        client.startLoopback(NWConnection(host: "127.0.0.1", port: port, using: keys.parameters()), hosting: false)
        try await waitFor { host.awaitingAnswer && second.send != nil }
        #expect(!client.connected)
        #expect(first.send == nil)
        let frame = Data(repeating: 7, count: InternalRTC.frameBytes)
        second.send?(frame)
        host.activate()
        try await waitFor { host.connected && client.connected }
        #expect(first.received.isEmpty)
        first.send?(frame)
        second.send?(frame)
        try await waitFor { first.received == [frame] && second.received == [frame] }
        client.setMuted(true)
        second.send?(frame)
        try await waitFor { first.received.count == 2 }
        #expect(first.received.last == Data(count: frame.count))
        var stops = 0
        host.onStop = { stops += 1 }
        host.stop()
        host.stop()
        host.activate()
        first.send?(frame)
        #expect(stops == 1)
        try await waitFor { !client.isBusy }
        #expect(first.stopped && second.stopped)
        #expect(!client.muted && !host.connected)
    }
    #endif
}
