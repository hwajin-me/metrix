import Foundation
import MatrixRustSDK
import RelayInterface
import Testing
@testable import RelayKit

/// Two real accounts on a disposable homeserver that has `[global.livekit]`.
/// `TEST_RUNNER_METRIX_HOMESERVER=http://127.0.0.1:8008` and
/// `TEST_RUNNER_METRIX_LIVEKIT=ws://127.0.0.1:7880`. Each test registers new
/// accounts with the token in `TEST_RUNNER_METRIX_REGISTRATION_TOKEN`: only an
/// account's first device can sign itself without being verified.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["METRIX_HOMESERVER"] != nil))
struct LiveChatEndToEndTests {
    private final class Person {
        let client: Client
        let sync: SyncService
        let user: String
        let device: String
        let credentials: LiveKitCredentialService
        var bridge: ChatKeyBridge?
        var stretch = UUID()
        var chat: RealtimeChat?
        var got: [(String, LiveMessage, Data)] = []

        init(_ name: String, device: String, crossSigned: Bool = true) async throws {
            let environment = ProcessInfo.processInfo.environment
            let home = try #require(environment["METRIX_HOMESERVER"])
            let password = UUID().uuidString
            try await Self.register(name, password: password, home: home)
            client = try await ClientBuilder().homeserverUrl(url: home).inMemoryStore()
                .slidingSyncVersionBuilder(versionBuilder: .native)
                .autoEnableCrossSigning(autoEnableCrossSigning: crossSigned)
                .roomKeyRecipientStrategy(strategy: .identityBasedStrategy).build()
            try await client.login(username: name, password: password,
                                   initialDeviceName: "test", deviceId: device)
            await client.encryption().waitForE2eeInitializationTasks()
            let session = try client.session()
            user = session.userId
            self.device = session.deviceId
            credentials = LiveKitCredentialService(homeserver: home, accessToken: session.accessToken, userID: user,
                                                   deviceID: session.deviceId, serverName: "localhost", activityLog: nil)
            sync = try await client.syncService().finish()
            await sync.start()
        }

        private static func register(_ name: String, password: String, home: String) async throws {
            let code = try #require(ProcessInfo.processInfo.environment["METRIX_REGISTRATION_TOKEN"])
            var body: [String: Any] = ["username": name, "password": password, "inhibit_login": true]
            for _ in 0..<2 {
                var request = URLRequest(url: try #require(URL(string: home + "/_matrix/client/v3/register")))
                request.httpMethod = "POST"
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                let (data, response) = try await URLSession.shared.data(for: request)
                if (response as? HTTPURLResponse)?.statusCode == 200 { return }
                let answer = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                body["auth"] = ["type": "m.login.registration_token", "token": code,
                                "session": answer?["session"] as? String ?? ""]
            }
            Issue.record("could not register \(name)")
        }

        func open(_ room: MatrixRustSDK.Room) throws {
            let url = try #require(ProcessInfo.processInfo.environment["METRIX_LIVEKIT"])
            let bridge = try ChatKeyBridge(room: room, trust: { [weak self] in self?.stretch }, member: { [client] user in
                guard let member = try? await room.member(userId: user) else { return nil }
                let identity = try? await client.encryption().userIdentity(userId: user, fallbackToServer: true)
                return .init(isPresent: member.membership == .join, identity: identity?.masterKey())
            }, areTrusted: { [client, credentials] in
                await credentials.areTrusted($0, encryption: client.encryption())
            })
            bridge.keyring.changed = { [weak self] in self?.chat?.keysChanged($0) }
            bridge.start()
            self.bridge = bridge
            let credentials = credentials
            let access = RealtimeChat.Access(
                isEncrypted: {
                    let state = room.encryptionState()
                    if state == .unknown { print("LIVE e2e encryption unknown") }
                    return state == .encrypted ? true : state == .notEncrypted ? false : nil
                },
                isMember: {
                    do {
                        let member = try await room.member(userId: $0)
                        if member.membership != .join { print("LIVE e2e member is", member.membership) }
                        return member.membership == .join
                    } catch { print("LIVE e2e member unknown:", error); return nil }
                },
                identitiesHold: { true }, keyring: { [weak bridge] in bridge?.keyring })
            chat = RealtimeChat(roomID: room.id(), sender: user, device: device, access: access, credentials: { member in
                (url, try await Self.token(credentials, room: room.id(), member: member, url: url))
            }, receive: { _ in }, receiveMessage: { [weak self] in self?.got.append(($0, $1, $2)) })
        }

        /// The app refuses plain HTTP; this asks the same endpoint directly.
        private static func token(_ service: LiveKitCredentialService, room: String, member: String, url: String) async throws -> String {
            let base = try #require(URL(string: service.homeserver))
            var last = ""
            for path in ["v1/rtc/livekit/get_token", "unstable/io.element.msc4195/rtc/livekit/get_token"] {
                var request = URLRequest(url: base.appendingPathComponent("_matrix/client/" + path))
                request.httpMethod = "POST"
                request.setValue("Bearer " + service.accessToken, forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(["url": url, "room_id": room, "member_id": member,
                                                             "slot_id": ChatPacket.slot])
                let (data, response) = try await URLSession.shared.data(for: request)
                if let jwt = (try? JSONDecoder().decode([String: String].self, from: data))?["jwt"] { return jwt }
                last = "\((response as? HTTPURLResponse)?.statusCode ?? 0) " + String(decoding: data.prefix(200), as: UTF8.self)
            }
            print("LIVE token refused:", last)
            throw LiveKitCredentialError.serverError
        }

        private static func ends(_ task: Task<Void, Never>?) async -> Bool {
            guard let task else { return false }
            var ended = false
            Task { await task.value; ended = true }
            for _ in 0..<200 where !ended { try? await Task.sleep(for: .milliseconds(50)) }
            return ended
        }

        /// `peer` still runs, and sends the message that makes our driver notice.
        func close(peer: Person? = nil) async {
            chat?.stop()
            let tasks = bridge?.stop() ?? []
            #expect(tasks.count == 2)
            #expect(await Self.ends(tasks.last))
            if let peer {
                peer.stretch = UUID()
                _ = await peer.bridge?.keyring.current()
                _ = await peer.bridge?.keyring.share(with: user, device: device)
                #expect(await Self.ends(tasks.first))
            }
            await sync.stop()
        }
    }

    private func wait(_ seconds: Double, until done: () async -> Bool) async throws -> Bool {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while await !done() {
            if ContinuousClock.now > end { return false }
            try await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// Two real timelines. What one does reaches the other live and then as an
    /// event, and nothing live stays once live chat stops.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func timelines(encrypted: Bool) async throws {
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let a = try await Person("c" + suffix, device: "A" + suffix), b = try await Person("d" + suffix, device: "B" + suffix)
        let id = try await a.client.createRoom(request: CreateRoomParameters(
            name: "live", isEncrypted: encrypted, visibility: .private, preset: .privateChat, invite: [b.user]))
        try #require(await wait(10) { (try? await b.client.joinRoomById(roomId: id)) != nil })
        var models: [TimelineViewModel] = []
        for person in [a, b] {
            try #require(await wait(10) {
                guard let room = try? person.client.getRoom(roomId: id), room.joinedMembersCount() == 2,
                      let state = try? await room.latestEncryptionState() else { return false }
                return (state == .encrypted) == encrypted
            })
            let room = try #require(try person.client.getRoom(roomId: id))
            let model = TimelineViewModel(room: room, currentUserId: person.user, errorReporter: ErrorReporter(),
                                          encryption: person.client.encryption())
            await model.loadTimeline()
            models.append(model)
        }
        let mine = models[0], theirs = models[1]
        var sent: [LiveMessage] = []
        mine.publishLive = { [weak theirs] message, data in
            sent.append(message)
            theirs?.receiveLiveMessage(message, picture: data ?? Data(), from: a.user)
        }
        func text(_ model: TimelineViewModel) -> TimelineMessage? {
            model.messages.last { $0.senderID == a.user && $0.eventID.hasPrefix("$") && [.text, .redacted].contains($0.kind) }
        }
        #expect(await mine.send(text: "**one**"))
        try #require(await wait(10) { text(mine)?.body.contains("one") == true && text(theirs)?.body.contains("one") == true })
        #expect(sent.map(\.kind) == [.text] && sent[0].formattedBody?.contains("<strong>") == true)
        #expect(!theirs.messages.contains { $0.isLive })
        let event = try #require(text(theirs)).eventID, original = try #require(text(theirs))

        // Nothing stands behind these.
        for change in [LiveMessage(kind: .edit, body: "fake", target: event), LiveMessage(kind: .redaction, target: event)] {
            theirs.receiveLiveMessage(change, picture: Data(), from: a.user)
            try #require(await wait(2) { text(theirs)?.body != original.body })
            theirs.clearLiveHints()
            #expect(text(theirs)?.body == original.body && text(theirs)?.kind == .text)
        }

        #expect(await mine.edit(messageId: event, newText: "two"))
        try #require(await wait(10) { sent.count == 2 && text(theirs)?.body == "two" })
        await mine.toggleReaction(messageId: event, key: "👍")
        try #require(await wait(10) { text(mine)?.reactions.first?.highlightedByCurrentUser == true && text(theirs)?.reactions.first?.count == 1 })
        await mine.toggleReaction(messageId: event, key: "👍")
        try #require(await wait(10) { text(theirs)?.reactions.isEmpty == true })
        #expect(sent.dropFirst().map(\.kind) == [.edit, .reaction, .reaction])
        #expect(sent.suffix(2).map { $0.isRemoved == true } == [false, true])
        await mine.redact(messageId: event)
        #expect(sent.last?.kind == .redaction)
        try #require(await wait(10) { text(mine)?.kind == .redacted && text(theirs)?.kind == .redacted })
        // From Matrix, not only live.
        try #require(await wait(10) { theirs.clearLiveHints(); return text(theirs)?.kind == .redacted })

        // A closed thread is let go, even with something live in it.
        let room = try #require(try b.client.getRoom(roomId: id))
        var thread: TimelineViewModel? = TimelineViewModel(room: room, currentUserId: b.user, errorReporter: ErrorReporter(),
                                                           encryption: b.client.encryption())
        await thread?.loadThreadTimeline(rootEventId: event)
        thread?.receiveLiveMessage(LiveMessage(body: "in thread", thread: event), picture: Data(), from: a.user)
        thread?.receiveLiveMessage(LiveMessage(body: "elsewhere", thread: "$other"), picture: Data(), from: a.user)
        thread?.receiveLiveMessage(LiveMessage(kind: .receipt, target: "$other"), picture: Data(), from: a.user)
        try #require(await wait(2) { thread?.messages.contains { $0.isLive } == true })
        #expect(thread?.messages.filter(\.isLive).map(\.body) == ["in thread"])
        weak var closed = thread
        thread = nil
        #expect(try await wait(8) { closed == nil })
        await a.sync.stop()
        await b.sync.stop()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [(false, true), (true, true), (true, false)])
    func delivery(encrypted: Bool, crossSigned: Bool) async throws {
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let a = try await Person("a" + suffix, device: "A" + suffix)
        // A device its owner never signed: no key may reach it.
        let b = try await Person("b" + suffix, device: "B" + suffix, crossSigned: crossSigned)
        let id = try await a.client.createRoom(request: CreateRoomParameters(
            name: "live", isEncrypted: encrypted, visibility: .private, preset: .privateChat, invite: [b.user]))
        try #require(await wait(10) { (try? await b.client.joinRoomById(roomId: id)) != nil })
        var rooms: [MatrixRustSDK.Room] = []
        for person in [a, b] {
            try #require(await wait(10) {
                guard let room = try? person.client.getRoom(roomId: id),
                      let state = try? await room.latestEncryptionState() else { return false }
                return (state == .encrypted) == encrypted
            })
            rooms.append(try #require(try person.client.getRoom(roomId: id)))
        }
        try a.open(rooms[0])
        try b.open(rooms[1])
        let connected = try await wait(crossSigned ? 20 : 12) { a.chat?.readyPeers == 1 && b.chat?.readyPeers == 1 }
        #expect(connected == crossSigned)

        a.chat?.publish(LiveMessage(body: "from a"))
        let picture = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        b.chat?.publish(LiveMessage(kind: .image, body: "", media: .init(name: "p.png", mimetype: "image/png", width: 1, height: 1)),
                        picture: picture)
        if crossSigned {
            let start = ContinuousClock.now
            #expect(try await wait(20) { b.got.count == 1 && a.got.count == 1 })
            print("LIVE e2e arrived after \(ContinuousClock.now - start) a=\(a.got.count) b=\(b.got.count)")
            #expect(b.got.first?.0 == a.user && b.got.first?.1.body == "from a")
            #expect(a.got.first?.0 == b.user && a.got.first?.2 == picture)
        } else {
            try await Task.sleep(for: .seconds(2))
            #expect(a.got.isEmpty && b.got.isEmpty)
        }
        // Exchanging keys adds nothing to the room.
        for room in rooms {
            #expect(try await room.roomInfo().numUnreadMessages == 0)
        }
        print("LIVE e2e encrypted=\(encrypted) crossSigned=\(crossSigned) connected=\(connected)")
        await a.close(peer: encrypted && crossSigned ? b : nil)
        await b.close()
    }
}
