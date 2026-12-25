import CryptoKit
import Foundation
import LiveKit

/// Tuwunel MSC4195 uses a distinct SFU room per (room_id, slot_id).
/// Never reuse call credentials or send a Matrix access token to the SFU.
nonisolated struct ChatPacket: Codable, Sendable {
    static let topic = "us.myong.metrix.chat.v1"
    static let slot = topic + "#ROOM"
    let sender: String
    let member: String
    let event: String?
    let typing: Bool?

    func matches(_ identity: String) -> Bool {
        guard sender.hasPrefix("@"), sender.contains(":"), !member.isEmpty,
              (event != nil) != (typing != nil) else { return false }
        if let event {
            guard event.hasPrefix("$"), event.utf8.count <= 255,
                  event.count > 1, !event.contains(where: { $0.isWhitespace || $0.isNewline }) else { return false }
        }
        return Self.identity(sender, member) == identity
    }

    /// MSC4195 canonical JSON array, SHA-256, standard unpadded base64.
    static func identity(_ sender: String, _ member: String) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode([sender, member]) else { return nil }
        return String(Data(SHA256.hash(data: data)).base64EncodedString().dropLast())
    }
}

extension LiveKitCredentialService {
    static func chatTransport(_ data: Data) throws -> String {
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        var legacy: String?
        for key in ["transports", "rtc_transports"] {
            for entry in object?[key] as? [[String: Any]] ?? [] {
                guard let kind = entry["type"] as? String, ["m.livekit", "livekit"].contains(kind),
                      let url = entry["url"] as? String, url.hasPrefix("wss://"),
                      isAcceptableMediaURL(url) else { continue }
                if kind == "m.livekit" { return url }
                if entry["livekit_service_url"] == nil, legacy == nil { legacy = url }
            }
        }
        if let legacy { return legacy }
        throw LiveKitCredentialError.sfuURLNotFound
    }

    func chatCredentials(roomID: String, member: String) async throws -> (String, String) {
        guard let base = URL(string: homeserver), base.scheme == "https" else {
            throw LiveKitCredentialError.invalidURL
        }
        func request(_ paths: [String], body: [String: String]? = nil) async throws -> Data {
            for path in paths {
                var req = URLRequest(url: base.appendingPathComponent("_matrix/client/" + path))
                req.timeoutInterval = 10
                req.setValue("Bearer " + accessToken, forHTTPHeaderField: "Authorization")
                if let body {
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try JSONEncoder().encode(body)
                }
                let (data, response) = try await URLSession.withoutRedirects.boundedData(for: req, maximumBytes: 65536)
                let status = (response as? HTTPURLResponse)?.statusCode
                if status == 200 { return data }
                if status != 404 && status != 405 { throw LiveKitCredentialError.serverError }
            }
            throw LiveKitCredentialError.sfuURLNotFound
        }
        let discovery = try await request(["v1/rtc/transports", "unstable/org.matrix.msc4143/rtc/transports"])
        let url = try Self.chatTransport(discovery)
        let data = try await request(["v1/rtc/livekit/get_token", "unstable/io.element.msc4195/rtc/livekit/get_token"],
                                     body: ["url": url, "room_id": roomID, "member_id": member, "slot_id": ChatPacket.slot])
        guard let jwt = try JSONDecoder().decode([String: String].self, from: data)["jwt"], !jwt.isEmpty else {
            throw LiveKitCredentialError.serverError
        }
        return (url, jwt)
    }
}

/// The live side of one open conversation: a LiveKit data channel, separate
/// from any call.
///
/// `ChatPacket` carries typing and event IDs. `LiveFrame` carries messages and
/// pictures. In an encrypted room these are sealed with this device's own key,
/// which goes by Olm only to devices of joined members that pass
/// ``Access/isTrusted``. A key is accepted only when it echoes a nonce sent to
/// that same device, so another device cannot supply one in its place.
/// The SFU sees who is connected, sizes and times, never the contents.
@MainActor
final class RealtimeChat: NSObject, RoomDelegate {
    struct Access {
        let isEncrypted: () -> Bool
        /// Whether the user is joined to the Matrix room.
        let isMember: (String) async -> Bool
        /// Whether the device is signed by its owner's identity.
        let isTrusted: (_ user: String, _ device: String) async -> Bool
        /// Sends an Olm-encrypted message to one device.
        let sendKey: (_ content: [String: Any], _ user: String, _ device: String) async -> Void
    }

    private struct Peer {
        let sender: String
        let member: String
        let device: String
        /// False for one admitted before the room was encrypted. It gets no
        /// key, and nothing from it is shown, until it connects again.
        let isVerified: Bool
        /// Sent to the device; its key must come back with it.
        let challenge = UUID().uuidString
        /// Received from the device; our key goes back with it.
        var answer: String?
        var opener = LiveOpener()
    }

    /// Above this many participants, messages go through Matrix alone.
    static let maximumPeers = 50

    private let socket = LiveKit.Room()
    private let member = UUID().uuidString
    private let sender: String
    private let device: String
    private let roomID: String
    private let access: Access
    private var connection: Task<Void, Never>?
    private var receive: ((ChatPacket) -> Void)?
    private var receiveMessage: ((String, LiveMessage, Data) -> Void)?
    private var window = ContinuousClock.now
    private var count = 0

    private var sealer = LiveSealer()
    private var peers: [String: Peer] = [:]
    private var checking = Set<String>()
    /// Nonces that arrived before their sender's hello was checked.
    private var earlyAnswers: [String: String] = [:]
    private var outgoing: Task<Void, Never>?
    private var greeting: Task<Void, Never>?
    private var incomingStreams = 0

    init(roomID: String, sender: String, device: String, access: Access,
         credentials: @escaping (_ member: String) async throws -> (String, String),
         receive: @escaping (ChatPacket) -> Void,
         receiveMessage: @escaping (_ sender: String, LiveMessage, _ picture: Data) -> Void) {
        self.roomID = roomID
        self.sender = sender
        self.device = device
        self.access = access
        self.receive = receive
        self.receiveMessage = receiveMessage
        super.init()
        socket.add(delegate: self)
        connection = Task { [weak self, socket, member] in
            try? await socket.registerByteStreamHandler(for: LiveFrame.topic) { [weak self] reader, identity in
                await self?.receiveStream(reader, from: identity.stringValue)
            }
            var delay = 3
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(300))
                    let (url, jwt) = try await credentials(member)
                    try Task.checkCancellation()
                    try await socket.connect(url: url, token: jwt, connectOptions: ConnectOptions(autoSubscribe: false))
                    delay = 3
                    self?.greet()
                    while socket.connectionState != .disconnected {
                        try await Task.sleep(for: .seconds(2))
                    }
                } catch LiveKitCredentialError.sfuURLNotFound { return }
                catch { }
                await socket.disconnect()
                if Task.isCancelled { return }
                self?.forgetPeers()
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 120)
            }
        }
    }

    isolated deinit { stop() }

    func stop() {
        receive = nil
        receiveMessage = nil
        connection?.cancel()
        connection = nil
        greeting?.cancel()
        outgoing?.cancel()
        forgetPeers()
    }

    /// Participants whose messages can be read here, and who can read ours.
    var readyPeers: Int {
        let encrypted = access.isEncrypted()
        return peers.values.filter { !encrypted || ($0.opener.isReady && $0.answer != nil) }.count
    }

    private func forgetPeers() {
        peers.removeAll()
        earlyAnswers.removeAll()
        sealer.rotate()
    }

    // MARK: - Typing and event IDs

    func publish(event: String? = nil, typing: Bool? = nil) {
        guard socket.connectionState == .connected else { return }
        let packet = ChatPacket(sender: sender, member: member, event: event, typing: typing)
        Task { [weak self, socket] in
            guard self?.receive != nil else { return }
            let options = DataPublishOptions(topic: ChatPacket.topic, reliable: true)
            try? await socket.localParticipant.publish(data: JSONEncoder().encode(packet), options: options)
        }
    }

    // MARK: - Introductions

    /// To everyone, asking for a hello back, or in answer to one participant.
    private func hello(answering identity: String? = nil) async {
        guard socket.connectionState == .connected else { return }
        let header = LiveFrame.Header(kind: .hello, sender: sender, member: member, device: device, asks: identity == nil)
        guard let data = try? LiveFrame(header: header).encoded() else { return }
        try? await socket.localParticipant.publish(
            data: data, options: DataPublishOptions(
                destinationIdentities: identity.map { [Participant.Identity(from: $0)] } ?? [],
                topic: LiveFrame.topic, reliable: true))
    }

    /// A participant's data channel can open after it is announced, so repeat
    /// until everyone present has answered, a few times at most.
    private func greet() {
        greeting?.cancel()
        greeting = Task { [weak self] in
            for delay in [0, 1, 2, 4, 8] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                await self.hello()
                for peer in self.peers.values where !peer.opener.isReady { await self.challenge(peer) }
                if delay > 0, self.readyPeers >= self.socket.remoteParticipants.count { return }
            }
        }
    }

    private func handleHello(_ header: LiveFrame.Header, identity: String) async {
        // It may have missed ours: its data channel can open after we stop
        // introducing ourselves.
        if header.asks == true { await hello(answering: identity) }
        guard let device = header.device, !device.isEmpty, device.utf8.count <= 255, peers[identity] == nil,
              peers.count + checking.count < Self.maximumPeers, checking.insert(identity).inserted else { return }
        defer { checking.remove(identity) }
        guard await access.isMember(header.sender) else { return }
        let isVerified = access.isEncrypted()
        if isVerified { guard await access.isTrusted(header.sender, device) else { return } }
        // It may have left while this was being checked.
        guard receive != nil, peers[identity] == nil,
              socket.remoteParticipants.keys.contains(where: { $0.stringValue == identity }) else { return }
        var peer = Peer(sender: header.sender, member: header.member, device: device, isVerified: isVerified)
        peer.answer = earlyAnswers.removeValue(forKey: identity)
        peers[identity] = peer
        guard access.isEncrypted() else { return }
        await challenge(peer)
        if peer.answer != nil { await sendKey(to: peer) }
    }

    // MARK: - Keys

    private func challenge(_ peer: Peer) async {
        guard peer.isVerified else { return }
        await access.sendKey(["member": member, "to": peer.member, "challenge": peer.challenge], peer.sender, peer.device)
    }

    private func sendKey(to peer: Peer) async {
        guard peer.isVerified, let answer = peer.answer else { return }
        let key = sealer.key.withUnsafeBytes { Data($0) }.base64EncodedString()
        await access.sendKey(["member": member, "to": peer.member, "echo": answer,
                              "epoch": String(sealer.epoch), "key": key], peer.sender, peer.device)
    }

    /// `user` was authenticated by Olm. Never log `content`.
    func receiveKey(from user: String, content: [String: Any]) {
        guard receive != nil, access.isEncrypted(), content["to"] as? String == member,
              let from = content["member"] as? String, !from.isEmpty, from.utf8.count <= 255,
              let identity = ChatPacket.identity(user, from) else { return }
        if let nonce = content["challenge"] as? String, nonce.utf8.count <= 64 {
            guard var peer = peers[identity] else {
                if earlyAnswers.count < Self.maximumPeers { earlyAnswers[identity] = nonce }
                return
            }
            guard peer.isVerified else { return }
            peer.answer = nonce
            peers[identity] = peer
            Task { await sendKey(to: peer) }
        } else if let echo = content["echo"] as? String, echo == peers[identity]?.challenge,
                  let epoch = (content["epoch"] as? String).flatMap(UInt32.init),
                  let key = (content["key"] as? String).flatMap({ Data(base64Encoded: $0) }), key.count == 32 {
            peers[identity]?.opener.install(SymmetricKey(data: key), epoch: epoch)
        }
    }

    // MARK: - Messages

    func publish(_ message: LiveMessage, picture: Data? = nil) {
        guard receive != nil, socket.connectionState == .connected, message.isValid,
              (picture?.count ?? 0) <= LiveMessage.maximumPicture,
              let payload = try? LiveFrame.pack(message, picture: picture) else { return }
        // One at a time, so messages arrive in the order they were sent.
        let previous = outgoing
        outgoing = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.send(payload)
        }
    }

    private func send(_ payload: Data) async {
        // Someone removed from the room can still be connected here.
        var members: [String: Bool] = [:]
        for user in Set(peers.values.map(\.sender)) { members[user] = await access.isMember(user) }
        let removed = peers.filter { members[$0.value.sender] == false }.keys
        if !removed.isEmpty {
            for identity in removed { peers[identity] = nil }
            await rotate()
        }
        let encrypted = access.isEncrypted()
        let targets = peers.filter { members[$0.value.sender] == true && (!encrypted || $0.value.answer != nil) }.keys
            .map { Participant.Identity(from: $0) }
        guard receive != nil, !targets.isEmpty else { return }
        do {
            let frame = encrypted
                ? try sealer.seal(payload, room: roomID, sender: sender, member: member)
                : LiveFrame(header: .init(kind: .message, sender: sender, member: member), payload: payload)
            let data = try frame.encoded()
            if data.count <= LiveFrame.maximumPacket {
                try await socket.localParticipant.publish(data: data, options: DataPublishOptions(
                    destinationIdentities: targets, topic: LiveFrame.topic, reliable: true))
            } else {
                let writer = try await socket.localParticipant.streamBytes(options: StreamByteOptions(
                    topic: LiveFrame.topic, destinationIdentities: targets, totalSize: data.count))
                do { try await writer.write(data) } catch {
                    try? await writer.close(reason: "failed")
                    throw error
                }
                try await writer.close()
            }
        } catch { }  // Matrix delivers it.
    }

    /// After someone leaves, what is sent next must not open with a key they had.
    private func rotate() async {
        sealer.rotate()
        guard access.isEncrypted() else { return }
        for peer in peers.values { await sendKey(to: peer) }
    }

    private func handleFrame(_ data: Data, identity: String) async {
        guard receive != nil, let frame = LiveFrame(data),
              ChatPacket.identity(frame.header.sender, frame.header.member) == identity,
              frame.header.sender != sender else { return }
        if frame.header.kind == .hello { return await handleHello(frame.header, identity: identity) }
        guard let peer = peers[identity] else { return }
        let payload: Data
        if access.isEncrypted() {
            // An unsealed frame has no epoch and never opens.
            guard let opened = peers[identity]?.opener.open(frame, room: roomID) else { return }
            payload = opened
        } else {
            guard frame.header.epoch == nil else { return }
            payload = frame.payload
        }
        guard let (message, picture) = LiveFrame.unpack(payload), await access.isMember(peer.sender) else { return }
        receiveMessage?(peer.sender, message, picture)
    }

    private func receiveStream(_ reader: ByteStreamReader, from identity: String) async {
        guard peers[identity] != nil, incomingStreams < 4,
              let total = reader.info.totalLength, total <= LiveFrame.maximumSize else { return }
        incomingStreams += 1
        defer { incomingStreams -= 1 }
        var data = Data()
        do {
            for try await chunk in reader {
                data.append(chunk)
                guard data.count <= total else { return }
            }
        } catch { return }
        guard data.count == total else { return }
        await handleFrame(data, identity: identity)
    }

    private func allowPacket() -> Bool {
        if window.duration(to: .now) >= .seconds(1) { window = .now; count = 0 }
        count += 1
        return count <= 48
    }

    // MARK: - RoomDelegate

    nonisolated func room(_ room: LiveKit.Room, participantDidConnect participant: RemoteParticipant) {
        Task { @MainActor [weak self] in self?.greet() }
    }

    nonisolated func room(_ room: LiveKit.Room, participantDidDisconnect participant: RemoteParticipant) {
        guard let identity = participant.identity?.stringValue else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            earlyAnswers[identity] = nil
            if peers.removeValue(forKey: identity) != nil { await rotate() }
        }
    }

    nonisolated func room(_ room: LiveKit.Room, participant: RemoteParticipant?, didReceiveData data: Data,
                          forTopic topic: String, encryptionType: LiveKit.EncryptionType) {
        guard let identity = participant?.identity?.stringValue else { return }
        if topic == LiveFrame.topic {
            guard data.count <= LiveFrame.maximumPacket + 1024 else { return }
            Task { @MainActor [weak self] in
                guard let self, allowPacket() else { return }
                await handleFrame(data, identity: identity)
            }
            return
        }
        guard topic == ChatPacket.topic, data.count <= 8192,
              let packet = try? JSONDecoder().decode(ChatPacket.self, from: data), packet.matches(identity) else { return }
        Task { @MainActor [weak self] in
            guard let self, packet.sender != sender, allowPacket() else { return }
            receive?(packet)
        }
    }
}
