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
    var preview: String?

    static func permitsPreview(_ body: String) -> Bool {
        !body.isEmpty && body.utf8.count <= 4096
    }

    func matches(_ identity: String) -> Bool {
        guard sender.hasPrefix("@"), sender.contains(":"), !member.isEmpty,
              [event != nil, typing != nil, preview != nil].filter({ $0 }).count == 1 else { return false }
        if let preview, !Self.permitsPreview(preview) { return false }
        if let event {
            guard event.hasPrefix("$"), event.utf8.count <= 255,
                  event.count > 1, !event.contains(where: { $0.isWhitespace || $0.isNewline }) else { return false }
        }
        // MSC4195 canonical JSON array, SHA-256, standard unpadded base64.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode([sender, member]) else { return false }
        return Data(SHA256.hash(data: data)).base64EncodedString().dropLast() == identity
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

@MainActor
final class RealtimeChat: NSObject, RoomDelegate {
    private let socket = LiveKit.Room()
    private let member = UUID().uuidString
    private let sender: String
    private var connection: Task<Void, Never>?
    private var receive: ((ChatPacket) -> Void)?
    private var window = ContinuousClock.now
    private var count = 0

    init(roomID: String, credentials: LiveKitCredentialService, receive: @escaping (ChatPacket) -> Void) {
        sender = credentials.userID
        self.receive = receive
        super.init()
        socket.add(delegate: self)
        connection = Task { [socket, member] in
            var delay = 3
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(300))
                    let (url, jwt) = try await credentials.chatCredentials(roomID: roomID, member: member)
                    try Task.checkCancellation()
                    try await socket.connect(url: url, token: jwt, connectOptions: ConnectOptions(autoSubscribe: false))
                    delay = 3
                    while socket.connectionState != .disconnected {
                        try await Task.sleep(for: .seconds(2))
                    }
                } catch LiveKitCredentialError.sfuURLNotFound { return }
                catch { }
                await socket.disconnect()
                if Task.isCancelled { return }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 120)
            }
        }
    }

    isolated deinit { stop() }

    func stop() {
        receive = nil
        connection?.cancel()
        connection = nil
    }

    func publish(event: String? = nil, typing: Bool? = nil, preview: String? = nil) {
        guard socket.connectionState == .connected else { return }
        let packet = ChatPacket(sender: sender, member: member, event: event, typing: typing, preview: preview)
        Task { [weak self, socket] in
            guard self?.receive != nil else { return }
            let options = DataPublishOptions(topic: ChatPacket.topic, reliable: true)
            try? await socket.localParticipant.publish(data: JSONEncoder().encode(packet), options: options)
        }
    }

    nonisolated func room(_ room: LiveKit.Room, participant: RemoteParticipant?, didReceiveData data: Data,
                          forTopic topic: String, encryptionType: LiveKit.EncryptionType) {
        guard topic == ChatPacket.topic, data.count <= 8192, let identity = participant?.identity?.stringValue,
              let packet = try? JSONDecoder().decode(ChatPacket.self, from: data), packet.matches(identity) else { return }
        Task { @MainActor [weak self] in
            guard let self, packet.sender != sender else { return }
            if window.duration(to: .now) >= .seconds(1) { window = .now; count = 0 }
            guard count < 16 else { return }
            count += 1
            receive?(packet)
        }
    }
}
