import CryptoKit
import Foundation
import LiveKit
import RelayInterface
import Synchronization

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

    /// From a homeserver that signs LiveKit tokens itself.
    func nativeCredentials(roomID: String, member: String, slot: String = ChatPacket.slot) async throws -> (String, String) {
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
                if let later = RetryLater(response, data) { throw later }
                if status != 404 && status != 405 { throw LiveKitCredentialError.serverError }
            }
            throw LiveKitCredentialError.sfuURLNotFound
        }
        let discovery = try await request(["v1/rtc/transports", "unstable/org.matrix.msc4143/rtc/transports"])
        let url = try Self.chatTransport(discovery)
        let data = try await request(["v1/rtc/livekit/get_token", "unstable/io.element.msc4195/rtc/livekit/get_token"],
                                     body: ["url": url, "room_id": roomID, "member_id": member, "slot_id": slot])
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
/// which goes only to participants paired through ``ChatKeyring``. A key is
/// accepted only when it echoes a nonce sent to that same participant.
/// The SFU sees who is connected, sizes and times, never the contents.
@MainActor
final class RealtimeChat: NSObject, RoomDelegate {
    struct Access {
        /// Nil while unknown: then nothing is sent or accepted.
        let isEncrypted: () -> Bool?
        /// False when others should not learn that this user has the room open.
        var introduces: () -> Bool = { true }
        /// Whether the user is joined to the Matrix room and not ignored. Nil when it cannot
        /// be told right now.
        let isMember: (String) async -> Bool?
        /// False while any member's identity has changed without being accepted,
        /// or changes are not being watched. Asked at every use.
        let identitiesHold: () -> Bool
        /// The room's keyring, made on first use. Encrypted rooms only.
        let keyring: () -> ChatKeyring?
    }

    private struct Peer {
        let sender: String
        let member: String
        /// In an encrypted room only.
        let key: String?
        let pair: ChatPair?
        /// Sent to the device; its key must come back with it.
        let challenge = UUID().uuidString
        /// Received from the device; our key goes back with it.
        var answer: String?
        var opener = LiveOpener()
    }

    /// Participants beyond this many get messages through Matrix alone.
    static let maximumPeers = 50
    private static let maximumDevices = 8
    private static let streamTimeout = Duration.seconds(60)

    /// New for each connection, so that nothing of a broken one is left.
    private var socket = makeLiveKitRoom()
    /// Everything sent in the room goes through it.
    private var lane = PacketLane()
    private let member = UUID().uuidString
    private let sender: String
    private let device: String
    private let roomID: String
    private let access: Access
    private var connection: Task<Void, Never>?
    private var receive: ((ChatPacket) -> Void)?
    private var receiveMessage: ((String, LiveMessage, Data) async -> Void)?
    private var window = ContinuousClock.now
    private var counts: [String: Int] = [:]

    private var sealer = LiveSealer()
    /// A key change that is due. No message is sealed before it has happened.
    private var rotation: Task<Void, Never>?
    /// The present key being handed out.
    private var handingOut: Task<Void, Never>?
    /// Each participant's packets are handled in the order they came.
    private var lanes: [String: Task<Void, Never>] = [:]
    /// Bytes waiting there.
    private var backlog: [String: Int] = [:]
    private static let maximumBacklog = 2 << 20
    /// When each that named no key may be answered again.
    private var vague: [String: ContinuousClock.Instant] = [:]
    private var peers: [String: Peer] = [:]
    /// The sender of each participant being checked.
    private var checking: [String: String] = [:]
    /// Sealed keys that arrived while their sender was being checked.
    private var early: [String: Data] = [:]
    /// The public key last introduced here. Peers are paired with it.
    private var ownKey: String?
    /// When each may next be asked for a key that did not arrive.
    private var asked: [String: ContinuousClock.Instant] = [:]
    /// Those whose half of the pairing has not arrived, with their sender.
    private var unseen: [String: String] = [:]
    /// This user's other devices, which need nothing from here.
    private var ownDevices = Set<String>()
    private var outgoing: Task<Void, Never>?
    private var greeting: Task<Void, Never>?
    private var incoming: [UUID: (identity: String, sender: String, read: Task<Data?, Never>)] = [:]
    /// The room's encryption when the present peers were let in.
    private var mode: Bool?
    /// Devices refused lately, so that repeated hellos cost no more lookups.
    private var refused: [String: ContinuousClock.Instant] = [:]

    init(roomID: String, sender: String, device: String, access: Access, log activityLog: ActivityLog? = nil,
         credentials: @escaping (_ member: String) async throws -> (String, String),
         receive: @escaping (ChatPacket) -> Void,
         receiveMessage: @escaping (_ sender: String, LiveMessage, _ picture: Data) async -> Void) {
        self.roomID = roomID
        self.sender = sender
        self.device = device
        self.access = access
        self.receive = receive
        self.receiveMessage = receiveMessage
        super.init()
        let log = AttemptLog(activityLog)
        func note(_ severity: ActivityEvent.Severity, _ summary: String) {
            log.log(category: .network, severity: severity, source: "RealtimeChat", summary: summary, roomId: roomID)
        }
        connection = Task { [weak self, member] in
            var delay = 3
            while !Task.isCancelled {
                guard let (socket, lane) = await self?.renew() else { return }
                log.begin()
                do {
                    try await Task.sleep(for: .milliseconds(300))
                    let (url, jwt) = try await credentials(member)
                    try Task.checkCancellation()
                    try await socket.connect(url: url, token: jwt, connectOptions: ConnectOptions(autoSubscribe: false))
                    delay = 3
                    note(.info, "Live chat connected")
                    self?.greet()
                    while socket.connectionState != .disconnected, !socket.isHollow, !lane.isStuck() {
                        try await Task.sleep(for: .seconds(2))
                    }
                    note(.info, "Live chat lost its connection")
                } catch LiveKitCredentialError.sfuURLNotFound { return note(.debug, "The server offers no live chat") }
                catch let later as RetryLater { delay = max(delay, Int(later.seconds.rounded(.up))) }
                catch { if !Task.isCancelled { note(.info, "Live chat did not connect") } }
                lane.close()
                // Not waited for: it can hang when the connection is broken.
                Task { await socket.disconnect() }
                if Task.isCancelled { return }
                self?.forgetPeers()
                // Not all at once when a media server comes back.
                try? await Task.sleep(for: .seconds(Double(delay) * .random(in: 1...1.25)))
                delay = min(delay * 2, 120)
            }
        }
    }

    private func renew() async -> (LiveKit.Room, PacketLane) {
        let socket = makeLiveKitRoom(), lane = PacketLane()
        socket.add(delegate: self)
        try? await socket.registerByteStreamHandler(for: LiveFrame.topic) { [weak self, weak socket] reader, identity in
            await Self.receive(reader, from: identity.stringValue, for: { [weak self] in self?.socket === socket ? self : nil })
        }
        (self.socket, self.lane) = (socket, lane)
        return (socket, lane)
    }

    isolated deinit { stop() }

    func stop() {
        receive = nil
        receiveMessage = nil
        connection?.cancel()
        connection = nil
        lane.close()
        greeting?.cancel()
        outgoing?.cancel()
        for stream in incoming.values { stream.read.cancel() }
        incoming.removeAll()
        forgetPeers()
    }

    var isConnected: Bool { socket.connectionState == .connected && !socket.isHollow }

    /// Participants whose messages can be read here, and who can read ours.
    var readyPeers: Int {
        guard let encrypted = currentMode() else { return 0 }
        return peers.values.filter { !encrypted || ($0.opener.isReady && $0.answer != nil) }.count
    }

    private func isReady(_ identity: String) -> Bool {
        guard let peer = peers[identity] else { return false }
        return mode == false || (peer.opener.isReady && peer.answer != nil)
    }

    /// Peers let in under one setting were not checked for the other, and a
    /// key made for one must not serve the other, so a change starts over.
    private func currentMode() -> Bool? {
        // Someone who does not want to be seen here takes no part at all.
        let now = access.introduces() ? access.isEncrypted() : nil
        if now != mode {
            forgetPeers()
            mode = now
            if now != nil, socket.connectionState == .connected { greet() }
        }
        return now
    }

    private func forgetPeers() {
        peers.removeAll()
        early.removeAll()
        unseen.removeAll()
        asked.removeAll()
        ownKey = nil
        rotation?.cancel()
        rotation = nil
        refused.removeAll()
        sealer.rotate()
    }

    // MARK: - Typing and event IDs

    func publish(event: String? = nil, typing: Bool? = nil) {
        let event = access.introduces() ? event : nil
        guard socket.connectionState == .connected, event != nil || typing != nil, !peers.isEmpty else { return }
        let packet = ChatPacket(sender: sender, member: member, event: event, typing: typing)
        Task { [weak self, socket, lane] in
            // Named, so that someone who left the room and is still connected
            // learns nothing.
            guard let readers = await self?.presentPeers(), !readers.isEmpty,
                  self?.receive != nil, let data = try? JSONEncoder().encode(packet) else { return }
            try? await lane.run {
                try await socket.localParticipant.publish(
                    data: data, options: DataPublishOptions(destinationIdentities: readers, topic: ChatPacket.topic, reliable: true))
            }
        }
    }

    private func presentPeers() async -> [Participant.Identity] {
        var present: Set<String> = []
        for user in Set(peers.values.map(\.sender)) where await access.isMember(user) == true { present.insert(user) }
        return peers.filter { present.contains($0.value.sender) }.map { Participant.Identity(from: $0.key) }
    }

    // MARK: - Introductions

    /// `asks` wants a hello back.
    private func hello(to identities: [String], asks: Bool, missing: Bool = false) async {
        guard socket.connectionState == .connected, let encrypted = currentMode() else { return }
        let key = encrypted ? access.keyring()?.ready : nil
        let header = LiveFrame.Header(kind: .hello, sender: sender, member: member, device: encrypted ? device : nil, key: key,
                                      missing: missing ? true : nil, asks: asks)
        await publish(LiveFrame(header: header), to: identities)
    }

    private func publish(_ frame: LiveFrame, to identities: [String]) async {
        guard !identities.isEmpty, let data = try? frame.encoded() else { return }
        try? await lane.run { [socket] in
            try await socket.localParticipant.publish(data: data, options: DataPublishOptions(
                destinationIdentities: identities.map { Participant.Identity(from: $0) }, topic: LiveFrame.topic, reliable: true))
        }
    }

    /// Everyone has to be paired again after this device's key changes, and
    /// told of the new one.
    private func adopt(_ key: String) {
        guard ownKey != key else { return }
        if ownKey != nil { forgetPeers() }
        ownKey = key
        greet()
    }

    /// A participant's data channel can open after it is announced, so repeat
    /// until everyone present has answered. Later rounds are for those refused
    /// because of something that may have passed, such as a failed request.
    private func greet() {
        greeting?.cancel()
        greeting = Task { [weak self] in
            for round in 0... {
                let delays = [0, 1, 2, 4, 8, 15, 30, 60, 120]
                let delay = round < delays.count ? delays[round] : 300
                try? await Task.sleep(for: .seconds(delay))
                // Only those still missing: in a full room, greeting everyone
                // on each arrival would add up.
                guard !Task.isCancelled, let self, self.socket.connectionState == .connected else { return }
                let waiting = self.socket.remoteParticipants.keys.map(\.stringValue)
                    .filter { !self.isReady($0) && !self.ownDevices.contains($0) }
                if waiting.isEmpty { return }
                await self.hello(to: waiting, asks: true)
                for identity in waiting { await self.challenge(identity) }
            }
        }
    }

    /// A member's identity was replaced, or the change was accepted. Everyone
    /// goes at once, and nobody comes back on the strength of what they could
    /// read before: the keyring starts over as well.
    func identityChanged() {
        guard mode == true else { return }
        forgetPeers()
        greet()
    }

    /// A half arrived from one of the user's devices, which may be let in now.
    func keysChanged(_ user: String) {
        guard mode == true else { return }
        let identities = unseen.filter { $0.value == user }.map(\.key)
        guard !identities.isEmpty else { return }
        for identity in identities {
            unseen[identity] = nil
            refused[identity] = nil
        }
        Task { await hello(to: identities, asks: true) }
    }

    private func handleHello(_ header: LiveFrame.Header, identity: String) async {
        guard let encrypted = currentMode() else { return }
        if encrypted, header.key == nil {
            guard (vague[identity] ?? .now) <= .now else { return }
            vague[identity] = .now.advanced(by: .milliseconds(500))
        }
        // It may have missed ours: its data channel can open after we stop
        // introducing ourselves. It may also have reconnected without our
        // seeing it leave, and need our challenge again.
        if header.asks == true, await access.isMember(header.sender) == true { await hello(to: [identity], asks: false) }
        if encrypted, header.missing == true, let device = header.device, peers[identity] != nil {
            _ = await access.keyring()?.share(with: header.sender, device: device)
        }
        if let peer = peers[identity], !encrypted || peer.key == header.key {
            if header.asks == true { await challenge(identity) }
            return
        }
        if let until = refused[identity], until > .now { return }
        guard peers.count + checking.count < Self.maximumPeers,
              peers.values.filter({ $0.sender == header.sender }).count
                + checking.values.filter({ $0 == header.sender }).count < Self.maximumDevices,
              checking[identity] == nil else { return }
        checking[identity] = header.sender
        defer { checking[identity] = nil }
        var allowed = await access.isMember(header.sender)
        var pair: ChatPair?
        if allowed == true, encrypted {
            guard access.identitiesHold(), let keyring = access.keyring() else { return refuse(identity, seconds: 2) }
            // One that was signed out may come back with the secret it has.
            await keyring.checkDevices().value
            guard let mine = await keyring.current() else { return refuse(identity, seconds: 2) }
            guard receive != nil, currentMode() == true else { return }
            adopt(mine)
            if let device = header.device, device.utf8.count <= 255 {
                _ = await keyring.share(with: header.sender, device: device)
            }
            // It knows our key now, and answers with its own.
            guard receive != nil, currentMode() == true, ownKey == mine, let key = header.key else { return }
            pair = keyring.pair(with: header.sender, key: key)
            if pair == nil {
                refuse(identity, seconds: 1)
                if unseen.count < Self.maximumPeers { unseen[identity] = header.sender }
                return await hello(to: [identity], asks: false, missing: true)
            }
        }
        guard receive != nil else { return }
        guard allowed == true else { return refuse(identity, seconds: allowed == nil ? 2 : 20) }
        // It may have left, or the room changed, while this was being checked.
        guard currentMode() == encrypted, peers[identity] == nil || encrypted,
              socket.remoteParticipants.keys.contains(where: { $0.stringValue == identity }) else { return }
        peers[identity] = Peer(sender: header.sender, member: header.member, key: header.key, pair: pair)
        guard encrypted else { return }
        await challenge(identity)
        if let data = early.removeValue(forKey: identity) { await handleKey(data, identity: identity) }
    }

    private func refuse(_ identity: String, seconds: Int) {
        if refused.count >= 256 { refused.removeAll() }
        refused[identity] = .now.advanced(by: .seconds(seconds))
    }

    // MARK: - Keys

    private var here: ChatPair.End { .init(sender: sender, member: member) }

    private func tell(_ content: [String: String], to identity: String) async {
        guard mode == true, let peer = peers[identity],
              let data = peer.pair?.seal(content, from: here, to: .init(sender: peer.sender, member: peer.member)) else { return }
        await publish(LiveFrame(header: .init(kind: .key, sender: sender, member: member), payload: data), to: [identity])
    }

    private func challenge(_ identity: String) async {
        guard let peer = peers[identity] else { return }
        await tell(["challenge": peer.challenge], to: identity)
    }

    private func accept(_ nonce: String, from identity: String) async {
        guard let peer = peers[identity] else { return }
        peers[identity]?.answer = nonce
        if peer.answer == nonce, rotation == nil { await sendKey(to: identity, challenge: peer.challenge) }
        // Someone new must not be able to open what was sent before.
        else { rotateSoon() }
    }

    /// The peer is looked up again here, and the key read without a pause, so
    /// one that left while others were being served gets nothing newer.
    private func sendKey(to identity: String, challenge: String) async {
        guard currentMode() == true, let peer = peers[identity], peer.challenge == challenge,
              access.identitiesHold(), let answer = peer.answer else { return }
        let key = sealer.key.withUnsafeBytes { Data($0) }.base64EncodedString()
        await tell(["echo": answer, "epoch": String(sealer.epoch), "after": String(sealer.counter), "key": key], to: identity)
    }

    /// Never log what this opens.
    private func handleKey(_ data: Data, identity: String) async {
        guard let peer = peers[identity] else {
            if checking[identity] != nil { early[identity] = data }
            return
        }
        guard receive != nil, currentMode() == true, access.identitiesHold(),
              let content = peer.pair?.open(data, from: .init(sender: peer.sender, member: peer.member), to: here) else { return }
        if let nonce = content["challenge"], !nonce.isEmpty, nonce.utf8.count <= 64 {
            await accept(nonce, from: identity)
        } else if content["echo"] == peer.challenge, let epoch = content["epoch"].flatMap(UInt32.init),
                  let counter = content["after"].flatMap(UInt64.init),
                  let key = content["key"].flatMap({ Data(base64Encoded: $0) }), key.count == 32 {
            peers[identity]?.opener.install(SymmetricKey(data: key), epoch: epoch, after: counter)
        }
    }

    // MARK: - Messages

    func publish(_ message: LiveMessage, picture: Data? = nil) {
        guard receive != nil, socket.connectionState == .connected, message.isValid,
              (picture?.count ?? 0) <= LiveMessage.maximumPicture,
              let payload = try? LiveFrame.pack(message, picture: picture) else { return }
        // One at a time, so messages arrive in the order they were sent.
        let previous = outgoing
        let queued = ContinuousClock.now
        outgoing = Task { [weak self] in
            await previous?.value
            // Matrix has delivered it by now if a picture held it up this long.
            guard !Task.isCancelled, message.withdrawn == true || queued.duration(to: .now) < .seconds(10) else { return }
            await self?.send(payload)
        }
    }

    private func send(_ payload: Data) async {
        guard let encrypted = currentMode(), !peers.isEmpty else { return }
        if encrypted {
            // Someone who has left may have helped another in. Then everyone
            // starts over, and Matrix alone delivers this one.
            guard let mine = await access.keyring()?.current() else { return }
            guard mine == ownKey else { return adopt(mine) }
        }
        // Someone removed from the room can still be connected here.
        var members: [String: Bool] = [:]
        for user in Set(peers.values.map(\.sender)) { members[user] = await access.isMember(user) }
        // Nor does LiveKit say who left while the connection was gone.
        let present = Set(socket.remoteParticipants.keys.map(\.stringValue))
        let removed = peers.filter { members[$0.value.sender] == false || !present.contains($0.key) }.keys
        if !removed.isEmpty {
            for identity in removed { peers[identity] = nil }
            await rotate()
            greet()  // They may be let in again later.
        }
        guard await settleKey() else { return }
        // Checked again after the waits above.
        guard receive != nil, currentMode() == encrypted,
              !encrypted || (access.identitiesHold() && access.keyring()?.ready == ownKey) else { return }
        let targets = peers.filter { members[$0.value.sender] == true && (!encrypted || $0.value.answer != nil) }.keys
            .map { Participant.Identity(from: $0) }
        guard !targets.isEmpty else { return }
        // All of it in one connection.
        let (socket, lane) = (socket, lane)
        do {
            let frame = encrypted
                ? try sealer.seal(payload, room: roomID, sender: sender, member: member)
                : LiveFrame(header: .init(kind: .message, sender: sender, member: member), payload: payload)
            let data = try frame.encoded()
            if data.count <= LiveFrame.maximumPacket {
                try await lane.run { [socket] in
                    try await socket.localParticipant.publish(data: data, options: DataPublishOptions(
                        destinationIdentities: targets, topic: LiveFrame.topic, reliable: true))
                }
            } else {
                let options = StreamByteOptions(
                    topic: LiveFrame.topic, attributes: [Self.digestKey: Self.digest(data)],
                    destinationIdentities: targets, totalSize: data.count)
                let opened = Mutex<ByteStreamWriter?>(nil)
                try await lane.run { [socket] in
                    let writer = try await socket.localParticipant.streamBytes(options: options)
                    opened.withLock { $0 = writer }
                }
                guard let writer = opened.withLock({ $0 }) else { return }
                do {
                    // In pieces of one packet, so that others can go between them.
                    for start in stride(from: 0, to: data.count, by: LiveFrame.maximumPacket) {
                        let piece = Data(data[start..<min(start + LiveFrame.maximumPacket, data.count)])
                        try await lane.run { try await writer.write(piece) }
                    }
                } catch {
                    try? await lane.run { try await writer.close(reason: "failed") }
                    throw error
                }
                try await lane.run { try await writer.close() }
            }
        } catch { }  // Matrix delivers it.
    }

    /// Many can come or go together, and each change means a key for everyone.
    private func rotateSoon() {
        guard rotation == nil else { return }
        rotation = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            // Not cancelled by the change it makes.
            self.rotation = nil
            await self.rotate()
        }
    }

    /// After someone joins or leaves. Each change makes its own newer key, so
    /// an older round stops where it is.
    private func rotate() async {
        rotation?.cancel()
        rotation = nil
        sealer.rotate()
        guard currentMode() == true else { return }
        let epoch = sealer.epoch, present = peers
        let task = Task { [weak self] in
            for (identity, peer) in present {
                guard let self, self.sealer.epoch == epoch else { return }
                await self.sendKey(to: identity, challenge: peer.challenge)
            }
        }
        handingOut = task
        await task.value
    }

    /// Waits until everyone has been sent the key that will be used. False if
    /// people come and go too fast for that.
    private func settleKey() async -> Bool {
        for _ in 0..<20 {
            if rotation != nil { await rotate() }
            let epoch = sealer.epoch
            await handingOut?.value
            if rotation == nil, sealer.epoch == epoch { return true }
        }
        return false
    }

    private func handleFrame(_ data: Data, identity: String) async {
        guard receive != nil, let frame = LiveFrame(data),
              ChatPacket.identity(frame.header.sender, frame.header.member) == identity else { return }
        guard frame.header.sender != sender else {
            ownDevices.insert(identity)
            return
        }
        switch frame.header.kind {
        case .hello: return await handleHello(frame.header, identity: identity)
        case .key: return await handleKey(frame.payload, identity: identity)
        case .message: break
        }
        guard let encrypted = currentMode(), let peer = peers[identity] else { return }
        let payload: Data
        if encrypted {
            // An unsealed frame has no epoch and never opens.
            // Its key did not get here. Asking again brings the present one.
            if let epoch = frame.header.epoch, epoch > peer.opener.epoch ?? 0,
               (asked[identity] ?? .now) <= .now {
                asked[identity] = .now.advanced(by: .seconds(2))
                await challenge(identity)
            }
            // Opened first: a newer key could arrive during the checks.
            guard access.identitiesHold(), let opened = peers[identity]?.opener.open(frame, room: roomID),
                  let keyring = access.keyring() else { return }
            guard await keyring.isCurrent(ownKey) else {
                // It may have started over just now. Everyone is told, or
                // nothing would be readable here until this device sends.
                if receive != nil, currentMode() == true, let mine = keyring.ready { adopt(mine) }
                return
            }
            payload = opened
        } else {
            guard frame.header.epoch == nil else { return }
            payload = frame.payload
        }
        guard let (message, picture) = LiveFrame.unpack(payload), await access.isMember(peer.sender) == true,
              currentMode() == encrypted else { return }
        await receiveMessage?(peer.sender, message, picture)
    }

    // MARK: - Streams

    private static let digestKey = "sha256"
    private nonisolated static func digest(_ data: Data) -> String { Data(SHA256.hash(data: data)).base64EncodedString() }

    /// Never holds the chat while waiting: LiveKit leaves a stream open when
    /// its sender goes away.
    private static func receive(_ reader: ByteStreamReader, from identity: String, for chat: @MainActor () -> RealtimeChat?) async {
        guard let total = reader.info.totalLength, total <= LiveFrame.maximumSize,
              let digest = reader.info.attributes[digestKey] else { return }
        let read = Task.detached { () -> Data? in
            var data = Data()
            do {
                for try await chunk in reader {
                    data.append(chunk)
                    guard data.count <= total else { return nil }
                }
            } catch { return nil }
            // LiveKit matches pieces by stream, not by sender.
            return data.count == total && Self.digest(data) == digest ? data : nil
        }
        let id = UUID()
        guard chat()?.begin(id, read, from: identity) == true else { return read.cancel() }
        let deadline = Task { try await Task.sleep(for: streamTimeout); read.cancel() }
        let data = await read.value
        deadline.cancel()
        guard let chat = chat(), chat.incoming.removeValue(forKey: id) != nil, let data else { return }
        await chat.handleFrame(data, identity: identity)
    }

    private func begin(_ id: UUID, _ read: Task<Data?, Never>, from identity: String) -> Bool {
        guard receive != nil, let sender = peers[identity]?.sender, incoming.count < 6,
              incoming.values.filter({ $0.sender == sender }).count < 2 else { return false }
        incoming[id] = (identity, sender, read)
        return true
    }

    /// Per participant, so that one cannot use up everyone's share. Well above
    /// a burst of messages together with a round of keys.
    private func allowPacket(from identity: String) -> Bool {
        if window.duration(to: .now) >= .seconds(1) { window = .now; counts.removeAll() }
        counts[identity, default: 0] += 1
        return counts[identity, default: 0] <= 150
    }

    // MARK: - RoomDelegate

    nonisolated func room(_ room: LiveKit.Room, didUpdateConnectionState state: ConnectionState, from old: ConnectionState) {
        guard state == .connected else { return }
        // Those present when a lost connection returns are not announced.
        Task { @MainActor [weak self] in if self?.socket === room { self?.greet() } }
    }

    nonisolated func room(_ room: LiveKit.Room, participantDidConnect participant: RemoteParticipant) {
        Task { @MainActor [weak self] in if self?.socket === room { self?.greet() } }
    }

    nonisolated func room(_ room: LiveKit.Room, participantDidDisconnect participant: RemoteParticipant) {
        guard let identity = participant.identity?.stringValue else { return }
        Task { @MainActor [weak self] in
            guard let self, socket === room else { return }
            lanes[identity] = nil
            vague[identity] = nil
            asked[identity] = nil
            early[identity] = nil
            unseen[identity] = nil
            ownDevices.remove(identity)
            refused[identity] = nil
            for stream in incoming.values where stream.identity == identity { stream.read.cancel() }
            if peers.removeValue(forKey: identity) != nil { rotateSoon() }
        }
    }

    nonisolated func room(_ room: LiveKit.Room, participant: RemoteParticipant?, didReceiveData data: Data,
                          forTopic topic: String, encryptionType: LiveKit.EncryptionType) {
        guard let identity = participant?.identity?.stringValue else { return }
        if topic == LiveFrame.topic {
            guard data.count <= LiveFrame.maximumPacket + 1024 else { return }
            Task { @MainActor [weak self] in
                guard let self, socket === room, allowPacket(from: identity) else { return }
                guard backlog[identity, default: 0] + data.count <= Self.maximumBacklog else { return }
                backlog[identity, default: 0] += data.count
                let previous = lanes[identity]
                lanes[identity] = Task { [weak self] in
                    await previous?.value
                    await self?.handleFrame(data, identity: identity)
                    guard let self, let left = backlog[identity] else { return }
                    backlog[identity] = left > data.count ? left - data.count : nil
                }
            }
            return
        }
        guard topic == ChatPacket.topic, data.count <= 8192,
              let packet = try? JSONDecoder().decode(ChatPacket.self, from: data), packet.matches(identity) else { return }
        Task { @MainActor [weak self] in
            guard let self, socket === room, packet.sender != sender, allowPacket(from: identity) else { return }
            receive?(packet)
        }
    }
}
