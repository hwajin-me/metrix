import Foundation
import Network

nonisolated final class FakeHomeserver: @unchecked Sendable {
    enum Outcome: Sendable {
        case accept, status(Int, String, Int?), html(Int), acceptThenDrop, drop, delay(TimeInterval)
    }
    struct SendRequest: Sendable { let txn: String; let body: Data; let time: Date }
    /// What becomes of every request: answered, left waiting, or cut off.
    enum Reach: Sendable { case up, silent, down }
    struct SyncRequest: Sendable { let connection: String; let position: String?; let timeout: Int?; let time: Date; var last: Int? }
    static let user = "@tester:localhost"
    static let bot = "@bridge:localhost"
    static let room = "!fault:localhost"
    private let queue = DispatchQueue(label: "fake.homeserver")
    private let lock = NSLock()
    private var script: [Outcome]
    private var requests: [SendRequest] = []
    private var flagEcho: [String: Any]?
    private var flags: [(String, Bool)] = []
    var unreadRequests: [(String, Bool)] { lock.withLock { flags } }
    private var events: [[String: Any]] = []
    private var pending: [[String: Any]] = []
    private var transactions: [String: String] = [:]
    private var connections: [NWConnection] = []
    private var position = 0
    private var hasSentRoom = false
    private let listener: NWListener
    private var port: UInt16?
    private var startError: String?
    private var reachNow = Reach.up
    private var probeStatus: Int?
    private var syncs: [SyncRequest] = []
    private var answered = 0
    private var probed = 0
    private var mediaAsked = 0
    private var slowness: TimeInterval = 0
    private var listed = 1
    /// How many rooms it says the list has. There is only ever one.
    var roomCount: Int {
        get { lock.withLock { listed } }
        set { lock.withLock { listed = newValue } }
    }
    var probes: Int { lock.withLock { probed } }
    /// Requests for files and thumbnails.
    var mediaRequests: Int { lock.withLock { mediaAsked } }
    /// How much longer each answer to a sync takes.
    var syncDelay: TimeInterval {
        get { lock.withLock { slowness } }
        set { lock.withLock { slowness = newValue } }
    }
    var syncRequests: [SyncRequest] { lock.withLock { syncs } }
    /// Answers to the room list's sync.
    var roomAnswers: Int { lock.withLock { answered } }
    /// Another way of reaching it also ends the connections there are.
    var reach: Reach {
        get { lock.withLock { reachNow } }
        set { lock.withLock { reachNow = newValue; connections.forEach { $0.cancel() }; connections.removeAll() } }
    }
    /// A status for `/versions` alone, as behind a proxy that blocks it.
    var versionsStatus: Int? {
        get { lock.withLock { probeStatus } }
        set { lock.withLock { probeStatus = newValue } }
    }
    init(_ script: [Outcome] = []) throws {
        self.script = script
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.lock.withLock {
                if case .ready = state { self.port = self.listener.port?.rawValue }
                if case .failed(let error) = state { self.startError = String(describing: error) }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            guard self.reach != .down else { connection.cancel(); return }
            self.lock.withLock { self.connections.append(connection) }
            connection.start(queue: self.queue)
            self.receive(connection, buffer: Data())
        }
        listener.start(queue: queue)
    }
    var address: String? { lock.withLock { port.map { "http://127.0.0.1:\($0)" } } }
    var failure: String? { lock.withLock { startError } }
    var sends: [SendRequest] { lock.withLock { requests } }
    var storedIDs: [String] { lock.withLock { events.compactMap { $0["event_id"] as? String } } }
    var storedBodies: [String] { lock.withLock { events.compactMap { ($0["content"] as? [String: Any])?["body"] as? String } } }
    func stop() { listener.cancel(); lock.withLock { connections.forEach { $0.cancel() }; connections.removeAll() } }
    func bridgeNotice(replyTo: String) {
        queue.async { self.pending.append(self.event(type: "m.room.message", sender: Self.bot, content: ["msgtype": "m.notice", "body": "⚠️ Your message was not bridged: not logged in", "m.relates_to": ["m.in_reply_to": ["event_id": replyTo]]], id: "$notice")) }
    }
    private func event(type: String, sender: String = user, content: [String: Any], id: String, stateKey: String? = nil) -> [String: Any] {
        var value: [String: Any] = ["type": type, "sender": sender, "content": content, "event_id": id, "origin_server_ts": Int(Date().timeIntervalSince1970 * 1000)]
        if let stateKey { value["state_key"] = stateKey }
        return value
    }
    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var bytes = buffer
            if let data { bytes.append(data) }
            guard error == nil, !done else { connection.cancel(); return }
            guard let split = bytes.range(of: Data("\r\n\r\n".utf8)), let header = String(data: bytes[..<split.lowerBound], encoding: .utf8) else { self.receive(connection, buffer: bytes); return }
            let lines = header.components(separatedBy: "\r\n")
            let length = lines.dropFirst().compactMap { line -> Int? in
                let parts = line.split(separator: ":", maxSplits: 1)
                return parts.first?.lowercased() == "content-length" ? Int(parts.last!.trimmingCharacters(in: .whitespaces)) : nil
            }.first ?? 0
            guard bytes.count >= split.upperBound + length else { self.receive(connection, buffer: bytes); return }
            let first = lines[0].split(separator: " ")
            guard first.count >= 2 else { connection.cancel(); return }
            let body = bytes.subdata(in: split.upperBound..<(split.upperBound + length))
            let rest = Data(bytes.dropFirst(split.upperBound + length))
            self.route(String(first[0]), target: String(first[1]), body: body, connection: connection) {
                self.receive(connection, buffer: rest)
            }
        }
    }
    private func reply(_ connection: NWConnection, status: Int = 200, json: [String: Any] = [:], html: Bool = false, then: @escaping @Sendable () -> Void) {
        let body = html ? Data("<html>Bad gateway</html>".utf8) : (try! JSONSerialization.data(withJSONObject: json))
        var bytes = Data("HTTP/1.1 \(status) Response\r\nContent-Type: \(html ? "text/html" : "application/json")\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\n\r\n".utf8)
        bytes.append(body)
        connection.send(content: bytes, completion: .contentProcessed { error in if error == nil { then() } else { connection.cancel() } })
    }
    private func route(_ method: String, target: String, body: Data, connection: NWConnection, then: @escaping @Sendable () -> Void) {
        let path = String(target.split(separator: "?")[0]).removingPercentEncoding ?? target
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        if path.hasSuffix("/sync") {
            let query = URLComponents(string: "http://localhost" + target)?.queryItems ?? []
            func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
            lock.withLock {
                syncs.append(.init(connection: json["conn_id"] as? String ?? "", position: value("pos"),
                                   timeout: value("timeout").flatMap(Int.init), time: Date(),
                                   last: (json["lists"] as? [String: [String: Any]])?["all_rooms"].flatMap { ($0["ranges"] as? [[Int]])?.last?.last }))
            }
        }
        guard reach == .up else { return }
        if path.hasSuffix("/versions") { lock.withLock { probed += 1 } }
        if path.hasSuffix("/versions"), let versionsStatus {
            reply(connection, status: versionsStatus, html: true, then: then)
            return
        }
        if path.contains("/media/") {
            lock.withLock { mediaAsked += 1 }
            reply(connection, json: ["a": "file"], then: then)
            return
        }
        if method == "PUT", path.contains("/rooms/" + Self.room + "/account_data/"),
           let unread = json["unread"] as? Bool {
            flagEcho = ["type": "m.marked_unread", "content": ["unread": unread]]
            lock.withLock { flags.append((String(path.split(separator: "/").last!), unread)) }
            reply(connection, then: then)
        } else if method == "PUT", path.contains("/send/") {
            let txn = String(path.split(separator: "/").last!)
            lock.withLock { requests.append(.init(txn: txn, body: body, time: Date())) }
            let outcome = script.isEmpty ? .accept : script.removeFirst()
            func accept() -> String {
                if let id = transactions[txn] { return id }
                let id = "$event\(transactions.count)"
                transactions[txn] = id
                var value = event(type: "m.room.message", content: json, id: id)
                value["unsigned"] = ["transaction_id": txn]
                lock.withLock { events.append(value) }; pending.append(value)
                return id
            }
            switch outcome {
            case .accept: reply(connection, json: ["event_id": accept()], then: then)
            case .acceptThenDrop: _ = accept(); connection.cancel()
            case .drop: connection.cancel()
            case .status(let code, let errcode, let retry):
                var value: [String: Any] = ["errcode": errcode, "error": "Scripted failure"]
                if let retry { value["retry_after_ms"] = retry }
                reply(connection, status: code, json: value, then: then)
            case .html(let code): reply(connection, status: code, html: true, then: then)
            case .delay(let seconds):
                let id = accept()
                queue.asyncAfter(deadline: .now() + seconds) { self.reply(connection, json: ["event_id": id], then: then) }
            }
        } else if path.hasSuffix("/sync") {
            // The SDK keeps two: one for the rooms, one for encryption keys.
            // Only the first may take the waiting events.
            let isRooms = (json["conn_id"] as? String) != "encryption"
            position += 1
            let first = isRooms && !hasSentRoom
            if first { hasSentRoom = true }
            let state = [event(type: "m.room.create", content: ["creator": Self.user, "room_version": "10"], id: "$create", stateKey: ""), event(type: "m.room.member", content: ["membership": "join"], id: "$member", stateKey: Self.user), event(type: "m.room.member", sender: Self.bot, content: ["membership": "join"], id: "$bot", stateKey: Self.bot), event(type: "m.room.power_levels", content: ["users": [Self.user: 100]], id: "$power", stateKey: "")]
            let timeline = isRooms ? pending : []; if isRooms { pending.removeAll() }
            let lists = (json["lists"] as? [String: Any] ?? [:]).mapValues { _ in ["count": roomCount, "ops": [["op": "SYNC", "range": [0, 0], "room_ids": [Self.room]]]] as [String: Any] }
            var rooms: [String: Any] = [:]
            if isRooms, first || !timeline.isEmpty {
                rooms[Self.room] = ["name": "Fault room", "initial": first, "required_state": first ? state : [], "timeline": timeline, "joined_count": 2, "invited_count": 0, "notification_count": 0, "highlight_count": 0, "prev_batch": "empty"] as [String: Any]
            }
            var response: [String: Any] = ["pos": String(position), "txn_id": json["txn_id"] ?? "", "lists": lists, "rooms": rooms, "extensions": ["e2ee": ["device_lists": ["changed": [], "left": []], "device_one_time_keys_count": ["signed_curve25519": 50]]]]
            if isRooms, let flagEcho {
                var extensions = response["extensions"] as? [String: Any] ?? [:]
                extensions["account_data"] = ["global": [], "rooms": [Self.room: [flagEcho]]] as [String: Any]
                response["extensions"] = extensions
                self.flagEcho = nil
            }
            let components = URLComponents(string: "http://localhost" + target)
            let timeout = Double(components?.queryItems?.first { $0.name == "timeout" }?.value ?? "1000") ?? 1000
            queue.asyncAfter(deadline: .now() + syncDelay + (first || !timeline.isEmpty ? 0 : min(1, max(0.01, timeout / 1000)))) {
                guard self.reach == .up else { return }
                if isRooms { self.lock.withLock { self.answered += 1 } }
                self.reply(connection, json: response, then: then)
            }
        } else if path.hasSuffix("/versions") {
            reply(connection, json: ["versions": (1...11).map { "v1.\($0)" }, "unstable_features": ["org.matrix.simplified_msc3575": true]], then: then)
        } else if path.hasSuffix("/login") {
            reply(connection, json: ["user_id": Self.user, "access_token": "fake-token", "device_id": "TESTDEVICE", "home_server": "localhost"], then: then)
        } else if path.hasSuffix("/whoami") { reply(connection, json: ["user_id": Self.user, "device_id": "TESTDEVICE", "is_guest": false], then: then)
        } else if path.hasSuffix("/capabilities") { reply(connection, json: ["capabilities": [:]], then: then)
        } else if path.hasSuffix("/filter") { reply(connection, json: ["filter_id": "0"], then: then)
        } else if path.hasSuffix("/keys/upload") { reply(connection, json: ["one_time_key_counts": ["signed_curve25519": 50]], then: then)
        } else if path.hasSuffix("/keys/query") { reply(connection, json: ["device_keys": [:], "failures": [:]], then: then)
        } else if path.contains("/pushrules") { reply(connection, json: ["global": ["content": [], "override": [], "room": [], "sender": [], "underride": []]], then: then)
        } else if path.contains("/profile/") { reply(connection, json: ["displayname": "Tester"], then: then)
        } else if path.hasSuffix("/members") {
            reply(connection, json: ["chunk": [event(type: "m.room.member", content: ["membership": "join"], id: "$member", stateKey: Self.user), event(type: "m.room.member", sender: Self.bot, content: ["membership": "join"], id: "$bot", stateKey: Self.bot)]], then: then)
        } else if path.contains("/rooms/" + Self.room + "/event/"),
                  let stored = lock.withLock({ events.first { $0["event_id"] as? String == path.split(separator: "/").last.map(String.init) } }) {
            reply(connection, json: stored, then: then)
        } else if path.contains("/rooms/" + Self.room + "/relations/") {
            reply(connection, json: ["chunk": []], then: then)
        } else if path.hasSuffix("/messages") { reply(connection, json: ["chunk": [], "start": "empty", "end": "empty"], then: then)
        } else if path.hasSuffix("/read_markers") || path.contains("/receipt/") { reply(connection, then: then)
        } else { reply(connection, status: 404, json: ["errcode": "M_UNRECOGNIZED", "error": "Unknown route"], then: then) }
    }
}
