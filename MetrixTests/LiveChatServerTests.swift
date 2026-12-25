import CryptoKit
import Foundation
import Testing
@testable import RelayKit

/// Two clients through a real LiveKit server. Start one with
/// `livekit-server --dev` and run with
/// `TEST_RUNNER_METRIX_LIVEKIT=ws://127.0.0.1:7880`.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["METRIX_LIVEKIT"] != nil))
struct LiveChatServerTests {
    private final class Client {
        var chat: RealtimeChat?
        var got: [(String, LiveMessage, Data, ContinuousClock.Instant)] = []
        var members: Set<String> = ["@a:x", "@b:x"]
        var trusts = true
    }

    /// `livekit-server --dev` always uses the key `devkey` with this secret.
    private static func token(room: String, identity: String) throws -> String {
        func part(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let now = Int(Date.now.timeIntervalSince1970)
        let claims: [String: Any] = ["iss": "devkey", "sub": identity, "nbf": now - 10, "exp": now + 600,
                                     "video": ["room": room, "roomJoin": true, "canPublishData": true]]
        let body = try part(Data(#"{"alg":"HS256","typ":"JWT"}"#.utf8)) + "."
            + part(JSONSerialization.data(withJSONObject: claims))
        let code = HMAC<SHA256>.authenticationCode(for: Data(body.utf8), using: SymmetricKey(data: Data((ProcessInfo.processInfo.environment["METRIX_LIVEKIT_SECRET"] ?? "secret").utf8)))
        return body + "." + part(Data(code))
    }

    /// `route` stands in for Olm: it delivers a key with its true sender.
    private func connect(_ client: Client, user: String, room: String, encrypted: Bool,
                         route: @escaping (_ from: String, _ to: String, [String: Any]) -> Void) throws {
        let url = try #require(ProcessInfo.processInfo.environment["METRIX_LIVEKIT"])
        let access = RealtimeChat.Access(
            isEncrypted: { encrypted }, isMember: { client.members.contains($0) }, isTrusted: { _, _ in client.trusts },
            sendKey: { content, to, _ in route(user, to, content) })
        client.chat = RealtimeChat(roomID: room, sender: user, device: "D" + user, access: access, credentials: { member in
            (url, try Self.token(room: room, identity: #require(ChatPacket.identity(user, member))))
        }, receive: { _ in }, receiveMessage: { client.got.append(($0, $1, $2, .now)) })
    }

    private func wait(_ seconds: Double = 15, until done: () -> Bool) async throws -> Bool {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !done() {
            if ContinuousClock.now > end { return false }
            try await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func messagesAndPictures(encrypted: Bool) async throws {
        let a = Client(), b = Client(), room = "!" + UUID().uuidString
        let route: (String, String, [String: Any]) -> Void = { from, to, content in
            (to == "@a:x" ? a : b).chat?.receiveKey(from: from, content: content)
        }
        try connect(a, user: "@a:x", room: room, encrypted: encrypted, route: route)
        try connect(b, user: "@b:x", room: room, encrypted: encrypted, route: route)
        defer { a.chat?.stop(); b.chat?.stop() }
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })

        var delays: [Duration] = []
        for index in 0..<20 {
            let start = ContinuousClock.now
            a.chat?.publish(LiveMessage(body: "message \(index)"))
            try #require(await wait { b.got.count == index + 1 })
            delays.append(b.got[index].3 - start)
        }
        #expect(b.got.map(\.1.body) == (0..<20).map { "message \($0)" })
        #expect(b.got.allSatisfy { $0.0 == "@a:x" })

        let bytes = Data((0..<3_000_000).map { _ in UInt8.random(in: 0...255) })
        let start = ContinuousClock.now
        b.chat?.publish(LiveMessage(body: "", picture: .init(name: "p.jpg", mimetype: "image/jpeg", width: 9, height: 9)),
                        picture: bytes)
        try #require(await wait(25) { a.got.count == 1 })
        #expect(a.got[0].2 == bytes)
        print("LIVE encrypted=\(encrypted) text median=\(delays.sorted()[10]) max=\(delays.max()!) 3MB=\(a.got[0].3 - start)")

        // Someone removed from the room receives nothing more.
        a.members.remove("@b:x")
        a.chat?.publish(LiveMessage(body: "secret"))
        try await Task.sleep(for: .seconds(1))
        #expect(b.got.count == 20)
    }

    @Test(.timeLimit(.minutes(1))) func untrustedDeviceGetsNothing() async throws {
        let a = Client(), b = Client(), room = "!" + UUID().uuidString
        a.trusts = false
        var keysFromA = 0, keysFromB = 0
        let route: (String, String, [String: Any]) -> Void = { from, to, content in
            if from == "@a:x" { keysFromA += 1 } else { keysFromB += 1 }
            (to == "@a:x" ? a : b).chat?.receiveKey(from: from, content: content)
        }
        try connect(a, user: "@a:x", room: room, encrypted: true, route: route)
        try connect(b, user: "@b:x", room: room, encrypted: true, route: route)
        defer { a.chat?.stop(); b.chat?.stop() }
        // The other side is trusted and keeps asking, so they are connected.
        try #require(await wait { keysFromB > 0 })
        try await Task.sleep(for: .seconds(3))
        a.chat?.publish(LiveMessage(body: "secret"))
        b.chat?.publish(LiveMessage(body: "forged"))
        try await Task.sleep(for: .seconds(1))
        #expect(keysFromA == 0)
        #expect(a.got.isEmpty && b.got.isEmpty)
    }
}
