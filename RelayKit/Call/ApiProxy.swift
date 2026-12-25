import Foundation
import Network
import Synchronization

/// An HTTP proxy inside the app, on the loopback interface, that both the
/// Matrix SDK and `URLSession` can use. It answers `CONNECT` only and sends
/// each connection through the tunnel when one is up and leads to that host,
/// or straight to the host otherwise.
///
/// Other programs on this computer cannot use it without its password.
nonisolated final class ApiProxy: Sendable {
    private struct State {
        var listener: NWListener?
        var port: UInt16 = 0
        /// Made without the tunnel: where to, and when bytes last went by.
        var direct: [UUID: Direct] = [:]
        var starting: Task<Void, any Error>?
        var isStopped = true
        var tunnel: (host: String, port: UInt16, tunnel: ApiTunnel)?
        /// The tunnel could not reach the homeserver.
        var avoidUntil = ContinuousClock.now
        /// Failures without a stream that opened between them.
        var failures = 0
    }

    private struct Direct {
        let host: String
        let port: UInt16
        let connection: NWConnection
        var used = ContinuousClock.now
    }

    private static let maximumHead = 8192
    private let password: String
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "us.myong.metrix.api-proxy")

    /// How long a direct connection must have been silent to be moved: so a
    /// long poll moves, and no request is cut off that had a good chance left
    /// (the SDK waits 30 s). Whether one is waiting cannot be told: in HTTP/2
    /// the server's last word may have been about something else.
    private let quiet: Duration

    init(password: String = UUID().uuidString, quiet: Duration = .seconds(20)) {
        self.password = password
        self.quiet = quiet
    }

    var port: UInt16 { state.withLock { $0.port } }

    /// For the SDK. Holds the password: it must never be logged.
    var url: String { "http://metrix:\(password)@127.0.0.1:\(port)" }

    /// For `URLSession`.
    var configuration: ProxyConfiguration? {
        guard let port = NWEndpoint.Port(rawValue: port), port != 0 else { return nil }
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        proxy.applyCredential(username: "metrix", password: password)
        proxy.allowFailover = true
        return proxy
    }

    /// Listens, on the same port as before if there was one: the SDK keeps the
    /// address for as long as its client lives, and iOS closes the listener
    /// while the app is suspended.
    ///
    /// Only one start runs at a time; callers share it.
    func start() async throws {
        let task = state.withLock { state in
            state.isStopped = false
            if let running = state.starting { return running }
            let task = Task {
                defer { self.state.withLock { $0.starting = nil } }
                if self.isListening { return }
                let before = self.port
                for wait in [100, 200, 400, 800] where before != 0 {
                    guard self.state.withLock({ !$0.isStopped }) else { throw CancellationError() }
                    do { return try await self.listen(on: before) } catch { try await Task.sleep(for: .milliseconds(wait)) }
                }
                guard self.state.withLock({ !$0.isStopped }) else { throw CancellationError() }
                try await self.listen(on: before)
            }
            state.starting = task
            return task
        }
        try await task.value
    }

    /// Makes sure that connections are accepted: after iOS suspended the app
    /// the listener can still say that it is ready.
    func ensure() async throws {
        if isListening, let port = NWEndpoint.Port(rawValue: port) {
            let probe = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
            defer { probe.cancel() }
            if await probe.open(on: queue, within: .seconds(1)) { return }
        }
        state.withLock {
            guard $0.starting == nil else { return }
            $0.listener?.cancel()
            $0.listener = nil
        }
        do { try await start() } catch {
            restore()
            throw error
        }
    }

    /// The SDK has no other way to the homeserver, so this never gives up.
    private func restore() {
        Task { [weak self] in
            var wait = 1
            while let self, self.state.withLock({ !$0.isStopped }), !self.isListening {
                if (try? await self.start()) != nil { return }
                try? await Task.sleep(for: .seconds(wait))
                wait = min(wait * 2, 30)
            }
        }
    }

    func listen(on port: UInt16) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: port) ?? .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            Task { await self.serve(connection) }
        }
        state.withLock { old in
            old.listener?.cancel()
            old.listener = listener
        }
        let once = Mutex(false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            @Sendable func finish(_ result: Result<Void, any Error>) {
                guard once.withLock({ let first = !$0; $0 = true; return first }) else { return }
                continuation.resume(with: result)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] status in
                switch status {
                case .ready:
                    if let port = listener?.port?.rawValue { self?.state.withLock { $0.port = port } }
                    finish(.success(()))
                case .failed(let error), .waiting(let error):
                    let wasReady = once.withLock { $0 }
                    // It would wait for as long as the port is taken.
                    finish(.failure(error))
                    if case .waiting = status { listener?.cancel() }
                    if wasReady, let self, self.state.withLock({ $0.listener === listener }) { self.restore() }
                case .cancelled: finish(.failure(CancellationError()))
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    var isListening: Bool { state.withLock { $0.listener?.state == .ready } }

    func stop() {
        state.withLock {
            $0.listener?.cancel()
            $0.listener = nil
            $0.tunnel = nil
            $0.isStopped = true
        }
    }

    /// Nil when there is none. Direct connections to that host are closed when
    /// they fall silent, so that no request is cut off half way: HTTP clients
    /// open them again, now through the tunnel.
    func use(_ tunnel: ApiTunnel?, host: String = "", port: UInt16 = 443) {
        let name = host.lowercased()
        state.withLock {
            $0.tunnel = tunnel.map { (name, port, $0) }
            $0.failures = 0
            $0.avoidUntil = .now
        }
        guard let tunnel else { return }
        Task { [weak self, quiet] in
            while let old = self?.silent(tunnel, name, port) {
                for connection in old { connection.cancel() }
                try? await Task.sleep(for: min(quiet, .seconds(1)))
            }
        }
    }

    /// Stops using this one, unless another has taken its place.
    func drop(_ tunnel: ApiTunnel) {
        state.withLock { if $0.tunnel?.tunnel === tunnel { $0.tunnel = nil } }
    }

    /// Nil once the tunnel is no longer in use.
    func silent(_ tunnel: ApiTunnel, _ host: String, _ port: UInt16, now: ContinuousClock.Instant = .now) -> [NWConnection]? {
        state.withLock { state in
            guard state.tunnel?.tunnel === tunnel else { return nil }
            guard state.avoidUntil <= now else { return [] }
            return state.direct.values.filter {
                $0.host == host && $0.port == port && $0.used.duration(to: now) >= quiet
            }.map(\.connection)
        }
    }

    private func avoid(_ tunnel: ApiTunnel) {
        state.withLock {
            // Several that fail together are one failure.
            guard $0.tunnel?.tunnel === tunnel, $0.avoidUntil <= .now else { return }
            $0.avoidUntil = .now + .seconds(30 << min($0.failures, 5))
            $0.failures += 1
        }
    }

    /// For tests: as when the time to avoid it is over.
    func forgive() { state.withLock { $0.avoidUntil = .now } }

    /// There is a tunnel, and requests go around it for now.
    var isAvoiding: Bool { state.withLock { $0.tunnel != nil && $0.avoidUntil > .now } }

    /// It answers pings and is of no use.
    func isUseless(_ tunnel: ApiTunnel) -> Bool {
        state.withLock { $0.tunnel?.tunnel === tunnel && $0.failures >= 3 }
    }

    // MARK: - Connections

    private func serve(_ client: NWConnection) async {
        defer { client.linger() }
        let deadline = Task { try await Task.sleep(for: .seconds(10)); client.cancel() }
        guard let (host, port, rest) = await head(client) else { return deadline.cancel() }
        deadline.cancel()
        let route = state.withLock { state -> ApiTunnel? in
            guard let tunnel = state.tunnel, tunnel.host == host, tunnel.port == port, state.avoidUntil <= .now else { return nil }
            return tunnel.tunnel
        }
        if let route {
            do {
                let stream = try await route.open()
                state.withLock { if $0.tunnel?.tunnel === route { $0.failures = 0 } }
                return await relay(client, route, stream, first: rest)
            } catch TunnelError.tooManyStreams { } catch { avoid(route) }
        }
        await relay(client, to: host, port, first: rest)
    }

    /// Reads the request. Nil after refusing it.
    private func head(_ client: NWConnection) async -> (String, UInt16, Data)? {
        var buffer = Data()
        let mark = Data("\r\n\r\n".utf8)
        while buffer.range(of: mark) == nil {
            guard buffer.count < Self.maximumHead, let more = try? await client.read() else { return nil }
            buffer.append(more)
        }
        guard let end = buffer.range(of: mark) else { return nil }
        let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let expected = "Basic " + Data("metrix:\(password)".utf8).base64EncodedString()
        let isAllowed = lines.dropFirst().contains { line in
            let parts = line.split(separator: ":", maxSplits: 1)
            return parts.count == 2 && parts[0].lowercased() == "proxy-authorization"
                && parts[1].trimmingCharacters(in: .whitespaces) == expected
        }
        guard isAllowed else {
            try? await client.write(Data("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Metrix\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return nil
        }
        guard let target = Self.target(lines[0]) else {
            try? await client.write(Data("HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return nil
        }
        return (target.host, target.port, Data(buffer[end.upperBound...]))
    }

    static func target(_ line: String) -> (host: String, port: UInt16)? {
        let words = line.split(separator: " ")
        guard words.count == 3, words[0] == "CONNECT", let colon = words[1].lastIndex(of: ":"),
              let port = UInt16(words[1][words[1].index(after: colon)...]), port != 0 else { return nil }
        let host = words[1][..<colon].trimmingCharacters(in: ["[", "]"]).lowercased()
        return host.isEmpty ? nil : (host, port)
    }

    private static let accepted = Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)

    private func relay(_ client: NWConnection, _ tunnel: ApiTunnel, _ stream: UInt32, first: Data) async {
        let up = Task {
            do {
                try await client.write(Self.accepted)
                if !first.isEmpty { try await tunnel.write(first, to: stream) }
                while let data = try await client.read() { try await tunnel.write(data, to: stream) }
                await tunnel.end(stream)
            } catch { await tunnel.finish(stream) }
        }
        do {
            while let data = try await tunnel.read(from: stream) { try await client.write(data) }
            try? await client.finishWriting()
            await up.value
            return await tunnel.finish(stream)
        } catch TunnelError.reset(let reason) where reason <= TunnelFrame.Reason.protocolError.rawValue {
            // Not after the gateway lost its place in the room and came back:
            // new streams work, and one that does not open goes around.
            // The caller tries again, and gets there without the tunnel.
            avoid(tunnel)
        } catch { }
        client.cancel()
        await tunnel.finish(stream)
        await up.value
    }

    private func relay(_ client: NWConnection, to host: String, _ port: UInt16, first: Data) async {
        guard let number = NWEndpoint.Port(rawValue: port) else { return }
        let server = NWConnection(host: .init(host), port: number, using: .tcp), id = UUID()
        defer { server.cancel() }
        guard await server.open(on: queue) else {
            try? await client.write(Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        state.withLock { $0.direct[id] = Direct(host: host, port: port, connection: server) }
        @Sendable func touch() { state.withLock { $0.direct[id]?.used = .now } }
        defer { state.withLock { $0.direct[id] = nil } }
        do {
            try await client.write(Self.accepted)
            if !first.isEmpty { try await server.write(first) }
        } catch { return }
        let up = Task {
            do {
                while let data = try await client.read() {
                    touch()
                    try await server.write(data)
                    touch()
                }
                try await server.finishWriting()
            } catch { server.cancel() }
        }
        do {
            while let data = try await server.read() {
                touch()
                try await client.write(data)
            }
            try? await client.finishWriting()
        } catch { client.cancel() }
        await up.value
    }
}

nonisolated extension NWConnection {
    /// False if it fails or takes too long.
    func open(on queue: DispatchQueue, within limit: Duration = .seconds(15)) async -> Bool {
        let once = Mutex(false)
        let deadline = Task { try await Task.sleep(for: limit); self.cancel() }
        defer { deadline.cancel() }
        return await withCheckedContinuation { continuation in
            @Sendable func finish(_ value: Bool) {
                guard once.withLock({ let first = !$0; $0 = true; return first }) else { return }
                continuation.resume(returning: value)
            }
            stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                // It would try again when the network changes.
                case .waiting(.posix(.ECONNREFUSED)), .waiting(.dns): finish(false)
                case .waiting: queue.asyncAfter(deadline: .now() + 2) { if self.state != .ready { finish(false) } }
                default: break
                }
            }
            start(queue: queue)
        }
    }

    /// Closes it once what was written had time to leave: a write counts as
    /// done when it is queued, and closing drops the queue.
    func linger() {
        Task {
            try? await Task.sleep(for: .seconds(10))
            self.cancel()
        }
    }

    /// Nil at the end of the other side's data.
    func read() async throws -> Data? {
        while true {
            let (data, isDone): (Data?, Bool) = try await withCheckedThrowingContinuation { continuation in
                receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isDone, error in
                    // Asked again after its last data, it answers with this.
                    if error == .posix(.ENODATA) { continuation.resume(returning: (data, true)) }
                    else if let error, data?.isEmpty != false { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: (data, isDone)) }
                }
            }
            if let data, !data.isEmpty { return data }
            if isDone { return nil }
        }
    }

    func write(_ data: Data) async throws { try await write(data, isLast: false) }
    func finishWriting() async throws { try await write(nil, isLast: true) }

    private func write(_ data: Data?, isLast: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            send(content: data, contentContext: isLast ? .finalMessage : .defaultMessage, isComplete: isLast,
                 completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
}
