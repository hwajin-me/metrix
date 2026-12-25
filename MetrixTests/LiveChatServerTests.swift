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
        var hints: [ChatPacket] = []
        /// Whether this device is signed by its owner's identity.
        var signed = true
        var checksFail = false
        var given = 0
        /// Read receipts are on.
        var isSeen = true
        /// Moves the keyring's clock on.
        var later = Duration.zero
        var keyring: ChatKeyring?
        /// Members whose new identity has not been accepted here.
        var changed: Set<String> = [] { didSet { stretch = UUID(); chat?.identityChanged() } }
        var stretch = UUID()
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

    /// Stands in for Olm: it carries each half to one device.
    private final class Board {
        var clients: [String: Client] = [:]
        var folder: URL?
        private var read = Set<String>()

        func share(_ content: [String: String], from user: String, to other: String) {
            guard let folder, let data = try? JSONEncoder().encode(["user": user, "to": other].merging(content) { $1 }) else { return }
            try? data.write(to: folder.appendingPathComponent(UUID().uuidString), options: .atomic)
        }

        /// Delivers what the other processes posted.
        func follow() async {
            while !Task.isCancelled, let folder {
                for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !read.contains(name) {
                    guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                          let content = try? JSONDecoder().decode([String: String].self, from: data),
                          let user = content["user"], let to = content["to"] else { continue }
                    read.insert(name)
                    if clients[user] == nil { clients[to]?.keyring?.receive(from: user, content: content) }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func connect(_ client: Client, user: String, room: String, encrypted: Bool = false,
                         mode: (() -> Bool?)? = nil, board: Board = Board()) throws {
        let url = try #require(ProcessInfo.processInfo.environment["METRIX_LIVEKIT"])
        let keyring = ChatKeyring(room: room, give: { [weak client] content, to, _ in
            client?.given += 1
            board.share(content, from: user, to: to)
            board.clients[to]?.keyring?.receive(from: user, content: content)
            return true
        }, member: { [weak client] user in
            client.map { .init(isPresent: $0.members.contains(user), identity: user) }
        }, areTrusted: { [weak client] devices in
            client?.checksFail == true ? nil : devices.keys.allSatisfy { board.clients[$0]?.signed ?? true }
        }, trust: { [weak client] in client.flatMap { $0.changed.isEmpty ? $0.stretch : nil } },
        clock: { [weak client] in .now.advanced(by: client?.later ?? .zero) })
        keyring.changed = { [weak client] in client?.chat?.keysChanged($0) }
        client.keyring = keyring
        board.clients[user] = client
        let access = RealtimeChat.Access(
            isEncrypted: mode ?? { encrypted }, introduces: { client.isSeen }, isMember: { client.members.contains($0) },
            identitiesHold: { client.changed.isEmpty }, keyring: { keyring })
        client.chat = RealtimeChat(roomID: room, sender: user, device: "D" + user, access: access, credentials: { member in
            (url, try Self.token(room: room, identity: #require(ChatPacket.identity(user, member))))
        }, receive: { client.hints.append($0) }, receiveMessage: { client.got.append(($0, $1, $2, .now)) })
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
        let board = Board()
        try connect(a, user: "@a:x", room: room, encrypted: encrypted, board: board)
        try connect(b, user: "@b:x", room: room, encrypted: encrypted, board: board)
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
        b.chat?.publish(LiveMessage(kind: .image, body: "", media: .init(name: "p.jpg", mimetype: "image/jpeg", width: 9, height: 9)),
                        picture: bytes)
        try #require(await wait(25) { a.got.count == 1 }, "ready: a \(a.chat?.readyPeers ?? -1), b \(b.chat?.readyPeers ?? -1)")
        #expect(a.got[0].2 == bytes)
        print("LIVE encrypted=\(encrypted) text median=\(delays.sorted()[10]) max=\(delays.max()!) 3MB=\(a.got[0].3 - start)")

        // Someone removed from the room receives nothing more.
        a.members.remove("@b:x")
        a.chat?.publish(LiveMessage(body: "secret"))
        try await Task.sleep(for: .seconds(1))
        #expect(b.got.count == 20)
    }

    /// Someone already connected gets nothing once their identity changes, and
    /// is let back in after the change is accepted.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func typingIsForMembersOnly(encrypted: Bool) async throws {
        let a = Client(), b = Client(), room = "t" + UUID().uuidString, board = Board()
        try connect(a, user: "@a:x", room: room, encrypted: encrypted, board: board)
        try connect(b, user: "@b:x", room: room, encrypted: encrypted, board: board)
        defer { a.chat?.stop(); b.chat?.stop() }
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        a.chat?.publish(typing: true)
        #expect(try await wait { b.hints.contains { $0.typing == true } })
        // Removed from the room, and still connected to the media server.
        a.members.remove("@b:x")
        a.chat?.publish(typing: false)
        a.chat?.publish(event: "$secret")
        #expect(try await !wait(2) { b.hints.count > 1 })
    }

    private func server(_ word: String) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["METRIX_LIVEKIT_CONTROL"]))
        process.arguments = [word]
        try process.run()
        while process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        #expect(process.terminationStatus == 0)
    }

    /// Whoever signed out or was removed while the connection was gone is not
    /// back when it returns.
    @Test(.timeLimit(.minutes(3)), .enabled(if: ProcessInfo.processInfo.environment["METRIX_LIVEKIT_CONTROL"] != nil),
          arguments: [false, true])
    func nobodyReturnsWhoMayNot(encrypted: Bool) async throws {
        try await server("start")
        let a = Client(), b = Client(), c = Client(), d = Client(), room = "n" + UUID().uuidString, board = Board()
        for (client, user) in [(a, "@a:x"), (b, "@b:x"), (c, "@c:x"), (d, "@d:x")] {
            client.members = ["@a:x", "@b:x", "@c:x", "@d:x"]
            try connect(client, user: user, room: room, encrypted: encrypted, board: board)
        }
        defer { for client in [a, b, c, d] { client.chat?.stop() } }
        try #require(await wait(25) { [a, b, c, d].allSatisfy { $0.chat?.readyPeers == 3 } })
        try await server("stop")
        try await Task.sleep(for: .seconds(2))
        b.chat?.stop()
        a.members.remove("@c:x")
        try await server("start")
        // All three are really back once D has heard A and C, and both have
        // heard D: what was sent before the loss was noticed went nowhere.
        func heard(_ client: Client, _ user: String) -> Bool { client.got.contains { $0.0 == user } }
        let end = ContinuousClock.now + .seconds(100)
        while !(heard(d, "@a:x") && heard(d, "@c:x") && heard(a, "@d:x") && heard(c, "@d:x")), .now < end {
            for client in [a, c, d] { client.chat?.publish(LiveMessage(body: UUID().uuidString)) }
            a.chat?.publish(typing: true)
            try await Task.sleep(for: .seconds(1))
        }
        #expect(heard(d, "@a:x") && heard(d, "@c:x") && heard(a, "@d:x") && heard(c, "@d:x"))
        for _ in 0..<3 {
            a.chat?.publish(LiveMessage(body: "not for you"))
            a.chat?.publish(typing: true)
        }
        #expect(try await wait { d.got.filter { $0.1.body == "not for you" }.count == 3 })
        // A no longer knows C, though C is in the media server's room.
        #expect(!heard(c, "@a:x") && !c.hints.contains { $0.sender == "@a:x" } && !heard(a, "@c:x"))
        #expect(b.got.isEmpty && b.chat?.readyPeers == 0 && b.chat?.isConnected == false)
        #expect(a.chat?.readyPeers == 1 && d.chat?.readyPeers == 2)
    }

    /// The media server goes away for longer than LiveKit's own quick
    /// reconnects take, and returns having forgotten everything.
    /// `METRIX_LIVEKIT_CONTROL` is a program that takes `stop` or `start`.
    @Test(.timeLimit(.minutes(3)), .enabled(if: ProcessInfo.processInfo.environment["METRIX_LIVEKIT_CONTROL"] != nil),
          arguments: [(false, false), (false, true), (true, true)])
    func theMediaServerRestarts(encrypted: Bool, uploading: Bool) async throws {
        try await server("start")
        let a = Client(), b = Client(), room = "r" + UUID().uuidString, board = Board()
        try connect(a, user: "@a:x", room: room, encrypted: encrypted, board: board)
        try connect(b, user: "@b:x", room: room, encrypted: encrypted, board: board)
        defer { a.chat?.stop(); b.chat?.stop() }
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        a.chat?.publish(LiveMessage(body: "before"))
        #expect(try await wait { b.got.contains { $0.1.body == "before" } })
        // Much under way when it goes: LiveKit keeps what it could not send.
        if uploading { a.chat?.publish(LiveMessage(kind: .image, body: "p", media: .init(name: "p", mimetype: "image/png")), picture: Data(count: 6_000_000)) }
        try await Task.sleep(for: .milliseconds(50))
        try await server("stop")
        try await Task.sleep(for: .seconds(12))
        try await server("start")
        let clock = ContinuousClock.now
        // Whoever is not yet back drops what it is given: Matrix has it.
        var count = 0
        func arrives() -> Bool {
            b.got.contains { $0.1.body.hasPrefix("after") } && a.got.contains { $0.1.body.hasPrefix("back") }
        }
        while !arrives(), clock.duration(to: .now) < .seconds(100) {
            count += 1
            a.chat?.publish(LiveMessage(body: "after \(count)"))
            b.chat?.publish(LiveMessage(body: "back \(count)"))
            _ = try await wait(1) { arrives() }
        }
        #expect(arrives())
        print("LIVE back after \(clock.duration(to: .now)) encrypted=\(encrypted) uploading=\(uploading)")
    }

    @Test(.timeLimit(.minutes(1))) func identityChangesWhileConnected() async throws {
        let people = ["@a:x": Client(), "@b:x": Client()], room = "!" + UUID().uuidString
        let board = Board()
        let a = try #require(people["@a:x"]), b = try #require(people["@b:x"])
        defer { a.chat?.stop(); b.chat?.stop() }
        try connect(a, user: "@a:x", room: room, encrypted: true, board: board)
        try connect(b, user: "@b:x", room: room, encrypted: true, board: board)
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        a.chat?.publish(LiveMessage(body: "before"))
        try #require(await wait { b.got.count == 1 })

        a.changed = ["@b:x"]
        a.chat?.publish(LiveMessage(body: "secret"))
        b.chat?.publish(LiveMessage(body: "forged"))
        try await Task.sleep(for: .seconds(2))
        #expect(b.got.count == 1)
        #expect(a.got.isEmpty)

        a.changed = []
        try #require(await wait(20) { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        a.chat?.publish(LiveMessage(body: "after"))
        try #require(await wait { b.got.count == 2 })
        #expect(b.got[1].1.body == "after")

        // The change is accepted before anyone sends anything. A device of the
        // old identity is not signed by the new one, so it stays out.
        b.signed = false
        a.changed = ["@b:x"]
        a.changed = []
        try await Task.sleep(for: .seconds(8))
        a.chat?.publish(LiveMessage(body: "secret"))
        b.chat?.publish(LiveMessage(body: "forged"))
        try await Task.sleep(for: .seconds(1))
        #expect(a.given > 1)
        #expect(b.got.count == 2)
        #expect(a.got.isEmpty)
    }

    /// A check that could not be made is tried again without a reconnection.
    @Test(.timeLimit(.minutes(1))) func failedCheckIsRepeated() async throws {
        let people = ["@a:x": Client(), "@b:x": Client()], room = "!" + UUID().uuidString
        let board = Board()
        let a = try #require(people["@a:x"]), b = try #require(people["@b:x"])
        defer { a.chat?.stop(); b.chat?.stop() }
        a.checksFail = true
        try connect(a, user: "@a:x", room: room, encrypted: true, board: board)
        try connect(b, user: "@b:x", room: room, encrypted: true, board: board)
        try await Task.sleep(for: .seconds(4))
        #expect(a.chat?.readyPeers == 0)
        a.checksFail = false
        try #require(await wait(25) { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
    }

    /// One member's connections cannot take everyone's places.
    @Test(.timeLimit(.minutes(1))) func oneMemberCannotTakeAllPlaces() async throws {
        let a = Client(), room = "!" + UUID().uuidString
        let many = (0..<12).map { _ in Client() }
        defer { a.chat?.stop(); for client in many { client.chat?.stop() } }
        try connect(a, user: "@a:x", room: room)
        for client in many { try connect(client, user: "@b:x", room: room) }
        try #require(await wait(20) { a.chat?.readyPeers == 8 })
        try await Task.sleep(for: .seconds(3))
        #expect(a.chat?.readyPeers == 8)
    }

    /// Many devices in one encrypted room: all pair up, every message reaches
    /// everyone once, and keys are not sent over and over.
    ///
    /// LiveKit cannot run some thirty connections in one process, so a larger
    /// crowd is split: `METRIX_LIVE_PART=0/4`, with keys going through the
    /// folder `METRIX_LIVE_FOLDER`.
    @Test(.timeLimit(.minutes(2))) func manyDevices() async throws {
        let environment = ProcessInfo.processInfo.environment
        let count = Int(environment["METRIX_LIVE_DEVICES"] ?? "") ?? 8
        let part = (environment["METRIX_LIVE_PART"] ?? "0/1").split(separator: "/").compactMap { Int($0) }
        let folder = environment["METRIX_LIVE_FOLDER"].map { URL(fileURLWithPath: $0) }
        let room = "!" + (folder?.lastPathComponent ?? UUID().uuidString), board = Board()
        let everyone = (0..<count).map { "@u\($0):x" }
        let names = everyone.enumerated().filter { $0.offset % part[1] == part[0] }.map(\.element)
        let people = names.map { _ in Client() }
        defer { for person in people { person.chat?.stop() } }
        board.folder = folder
        let reader = Task { await board.follow() }
        defer { reader.cancel() }
        let start = ContinuousClock.now
        for (name, person) in zip(names, people) {
            person.members = Set(everyone)
            try connect(person, user: name, room: room, encrypted: true, board: board)
        }
        let isPaired = try await wait(60) { people.allSatisfy { $0.chat?.readyPeers == count - 1 } }
        let paired = ContinuousClock.now - start
        // Every part has to be ready before any sends.
        if folder != nil { try await Task.sleep(for: .seconds(5)) }
        let sent = ContinuousClock.now, expected = (count - 1) * 3
        for (name, person) in zip(names, people) {
            for number in 0..<3 { person.chat?.publish(LiveMessage(body: "\(name)-\(number)")) }
        }
        _ = try await wait(15) { people.allSatisfy { $0.got.count >= expected } }
        let took = ContinuousClock.now - sent
        try await Task.sleep(for: .seconds(1))
        // Whoever missed a key has asked for it by now.
        for (name, person) in zip(names, people) { person.chat?.publish(LiveMessage(body: "\(name)-last")) }
        _ = try await wait(10) { people.allSatisfy { $0.got.filter { $0.1.body.hasSuffix("last") }.count == count - 1 } }
        let last = people.reduce(0) { $0 + $1.got.filter { $0.1.body.hasSuffix("last") }.count }
        let received = people.map { $0.got.filter { !$0.1.body.hasSuffix("last") }.count }, given = people.reduce(0) { $0 + $1.given }
        print("LIVE devices=\(count) here=\(people.count) paired=\(isPaired) \(paired) given=\(given) messages=\(received.reduce(0, +))/\(expected * people.count) in \(took) after=\(last)/\((count - 1) * people.count)")
        #expect(isPaired, "ready: \(people.map { $0.chat?.readyPeers ?? -1 }.sorted())")
        // Matrix delivers what was missed; nobody may stay cut off.
        #expect(received.reduce(0, +) * 100 >= expected * people.count * 99)
        #expect(last == (count - 1) * people.count)
        #expect(given <= people.count * (count - 1) * 3)
    }

    /// Everything a room can hold goes across, sealed or not, in order.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func everyKind(encrypted: Bool) async throws {
        let a = Client(), b = Client(), room = "!" + UUID().uuidString, board = Board()
        try connect(a, user: "@a:x", room: room, encrypted: encrypted, board: board)
        try connect(b, user: "@b:x", room: room, encrypted: encrypted, board: board)
        defer { a.chat?.stop(); b.chat?.stop() }
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        let sound = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 / 3) })
        let sent: [LiveMessage] = [
            .init(body: "b", formattedBody: "<b>b</b>", replyTo: "$r", thread: "$t"), .init(kind: .emote, body: "waves"),
            .init(kind: .notice, body: "n"), .init(kind: .video, media: .init(name: "v.mp4", mimetype: "video/mp4")),
            .init(kind: .file, media: .init(name: "f", mimetype: nil)),
            .init(kind: .sticker, media: .init(name: "s", mimetype: nil, url: "mxc://x/s")), .init(kind: .location, geoURI: "geo:1,2"),
            .init(kind: .poll, body: "Q", poll: .init(answers: [.init(id: "1", text: "A")], maxSelections: 1, isDisclosed: true)),
            .init(kind: .edit, body: "new", target: "$1"), .init(kind: .reaction, target: "$1", values: ["👍"]),
            .init(kind: .redaction, target: "$1"), .init(kind: .vote, target: "$1", values: ["1"]),
            .init(kind: .endPoll, target: "$1"), .init(kind: .receipt, target: "$1"),
        ]
        for message in sent { a.chat?.publish(message) }
        a.chat?.publish(.init(kind: .audio, media: .init(name: "v.ogg", mimetype: "audio/ogg", duration: 1, isVoice: true)), picture: sound)
        try #require(await wait { b.got.count == sent.count + 1 })
        #expect(b.got.dropLast().map(\.1) == sent)
        #expect(b.got.last?.2 == sound)
    }

    /// Each arrival gets everyone a new key; earlier members keep reading.
    @Test(.timeLimit(.minutes(1))) func thirdPersonJoinsAndLeaves() async throws {
        let people = ["@a:x": Client(), "@b:x": Client(), "@c:x": Client()], room = "!" + UUID().uuidString
        for person in people.values { person.members = Set(people.keys) }
        let board = Board()
        let a = try #require(people["@a:x"]), b = try #require(people["@b:x"]), c = try #require(people["@c:x"])
        defer { for person in people.values { person.chat?.stop() } }
        try connect(a, user: "@a:x", room: room, encrypted: true, board: board)
        try connect(b, user: "@b:x", room: room, encrypted: true, board: board)
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        a.chat?.publish(LiveMessage(body: "two"))
        try #require(await wait { b.got.count == 1 })
        try connect(c, user: "@c:x", room: room, encrypted: true, board: board)
        try #require(await wait { people.values.allSatisfy { $0.chat?.readyPeers == 2 } })
        try await Task.sleep(for: .milliseconds(300))
        a.chat?.publish(LiveMessage(body: "three"))
        try #require(await wait { b.got.count == 2 && c.got.count == 1 })
        #expect(c.got[0].1.body == "three")
        c.chat?.stop()
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        try await Task.sleep(for: .milliseconds(300))
        a.chat?.publish(LiveMessage(body: "two again"))
        try #require(await wait { b.got.count == 3 })
        #expect(c.got.count == 1)
    }

    /// Peers let in before encryption was on are checked again after.
    @Test(.timeLimit(.minutes(1))) func encryptionTurnedOn() async throws {
        let a = Client(), b = Client(), room = "!" + UUID().uuidString
        var encrypted: Bool? = false
        let board = Board()
        try connect(a, user: "@a:x", room: room, mode: { encrypted }, board: board)
        try connect(b, user: "@b:x", room: room, mode: { encrypted }, board: board)
        defer { a.chat?.stop(); b.chat?.stop() }
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        encrypted = nil
        a.chat?.publish(LiveMessage(body: "unknown"))
        try await Task.sleep(for: .milliseconds(500))
        #expect(b.got.isEmpty)
        encrypted = true
        #expect(a.chat?.readyPeers == 0)
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        try await Task.sleep(for: .milliseconds(300))
        a.chat?.publish(LiveMessage(body: "sealed"))
        #expect(try await wait(5) { b.got.map(\.1.body) == ["sealed"] })
    }

    /// An unsigned device, such as one a homeserver made up, gets nothing even
    /// though it gives its own half to everyone.
    /// A device removed from its account keeps its connection and all it was
    /// given, and still gets nothing more.
    @Test(.timeLimit(.minutes(1))) func signedOutDeviceGetsNothingMore() async throws {
        let a = Client(), b = Client(), room = "!" + UUID().uuidString, board = Board()
        try connect(a, user: "@a:x", room: room, encrypted: true, board: board)
        try connect(b, user: "@b:x", room: room, encrypted: true, board: board)
        defer { a.chat?.stop(); b.chat?.stop() }
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        a.chat?.publish(LiveMessage(body: "before"))
        try #require(await wait { b.got.count == 1 })
        b.signed = false
        a.later = .seconds(100)
        for index in 0..<5 {
            a.chat?.publish(LiveMessage(body: "after \(index)"))
            try await Task.sleep(for: .seconds(1))
        }
        #expect(b.got.count == 1)
        #expect(a.chat?.readyPeers == 0)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func unseenUserTakesNoPart(encrypted: Bool) async throws {
        let a = Client(), b = Client(), room = "!" + UUID().uuidString, board = Board()
        a.isSeen = false
        try connect(a, user: "@a:x", room: room, encrypted: encrypted, board: board)
        try connect(b, user: "@b:x", room: room, encrypted: encrypted, board: board)
        defer { a.chat?.stop(); b.chat?.stop() }
        try await Task.sleep(for: .seconds(4))
        a.chat?.publish(LiveMessage(body: "hidden"))
        try await Task.sleep(for: .seconds(1))
        #expect(a.given == 0 && b.got.isEmpty)
        #expect(a.chat?.readyPeers == 0 && b.chat?.readyPeers == 0)
        a.isSeen = true
        a.chat?.publish(LiveMessage(body: "now seen"))
        try #require(await wait { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 })
        a.chat?.publish(LiveMessage(body: "seen"))
        try #require(await wait { b.got.last?.1.body == "seen" })
        // Turned off again while connected.
        let count = b.got.count
        a.isSeen = false
        a.chat?.publish(LiveMessage(body: "hidden"))
        try await Task.sleep(for: .seconds(1))
        #expect(b.got.count == count)
    }

    @Test(.timeLimit(.minutes(1))) func untrustedDeviceGetsNothing() async throws {
        let a = Client(), b = Client(), room = "!" + UUID().uuidString, board = Board()
        b.signed = false
        try connect(a, user: "@a:x", room: room, encrypted: true, board: board)
        try connect(b, user: "@b:x", room: room, encrypted: true, board: board)
        defer { a.chat?.stop(); b.chat?.stop() }
        // The other side is trusted and was given a half, so they are connected.
        try #require(await wait { b.given > 0 })
        try await Task.sleep(for: .seconds(5))
        a.chat?.publish(LiveMessage(body: "secret"))
        b.chat?.publish(LiveMessage(body: "forged"))
        try await Task.sleep(for: .seconds(1))
        #expect(a.chat?.readyPeers == 0)
        #expect(a.got.isEmpty && b.got.isEmpty)
    }
}
