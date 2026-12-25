import CryptoKit
import Foundation
import Network
import Testing
@testable import RelayKit

/// Follows the protocol as the server's gateway does, for one destination.
private actor Gateway {
    private var credit: [UInt32: Int] = [:]
    private var servers: [UInt32: NWConnection] = [:]
    private var waiting: [UInt32: CheckedContinuation<Void, Never>] = [:]
    private(set) var opened = 0
    let port: UInt16
    private var deliver: (@Sendable (Data) async -> Void)?

    init(port: UInt16) { self.port = port }
    func connect(_ deliver: @escaping @Sendable (Data) async -> Void) { self.deliver = deliver }

    func receive(_ data: Data) async {
        guard let frame = TunnelFrame(data) else { return }
        let id = frame.stream
        switch frame.kind {
        case .ping: await deliver?(TunnelFrame(.pong, 0, frame.payload).encoded)
        case .open:
            opened += 1
            credit[id] = TunnelFrame.window
            let server = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
            servers[id] = server
            guard await server.open(on: .global()) else {
                await deliver?(TunnelFrame.reset(id, .unreachable).encoded)
                return
            }
            await deliver?(TunnelFrame(.opened, id).encoded)
            Task { await self.pump(server, id) }
        case .data:
            try? await servers[id]?.write(frame.payload)
            await deliver?(TunnelFrame.credit(id, frame.payload.count).encoded)
        case .credit:
            credit[id, default: 0] += Int(frame.number)
            waiting.removeValue(forKey: id)?.resume()
        case .end: try? await servers[id]?.finishWriting()
        case .reset:
            servers.removeValue(forKey: id)?.cancel()
            waiting.removeValue(forKey: id)?.resume()
        default: break
        }
    }

    private func pump(_ server: NWConnection, _ id: UInt32) async {
        while let data = try? await server.read() {
            var rest = data[...]
            while !rest.isEmpty {
                guard servers[id] != nil else { return }
                let left = credit[id] ?? 0
                if left == 0 {
                    await withCheckedContinuation { waiting[id] = $0 }
                    continue
                }
                let piece = rest.prefix(min(left, TunnelFrame.maximumPayload))
                rest = rest.dropFirst(piece.count)
                credit[id] = left - piece.count
                await deliver?(TunnelFrame(.data, id, Data(piece)).encoded)
            }
        }
        await deliver?(TunnelFrame(.end, id).encoded)
    }
}

/// Sends back what it is sent.
private final class Echo: Sendable {
    let listener: NWListener
    init() throws {
        listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Task {
                while let data = try? await connection.read() { try? await connection.write(data) }
                try? await connection.finishWriting()
                connection.linger()
            }
        }
        listener.start(queue: .global())
    }
    func port() async throws -> UInt16 {
        for _ in 0..<200 {
            if let port = listener.port?.rawValue, port != 0 { return port }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TunnelError.closed
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ApiTunnelTests {
    private func pair(port: UInt16) async -> (ApiTunnel, Gateway) {
        let gateway = Gateway(port: port)
        let (stream, feed) = AsyncStream.makeStream(of: Data.self)
        let tunnel = ApiTunnel { feed.yield($0) }
        let (back, backFeed) = AsyncStream.makeStream(of: Data.self)
        await gateway.connect { backFeed.yield($0) }
        Task { for await data in stream { await gateway.receive(data) } }
        Task { for await data in back { await tunnel.receive(data) } }
        return (tunnel, gateway)
    }

    /// Asks the proxy for a connection and returns it with the answer's first line.
    private func dial(_ proxy: ApiProxy, _ target: String, password: String) async throws -> (NWConnection, String) {
        let connection = NWConnection(host: "127.0.0.1", port: .init(rawValue: proxy.port)!, using: .tcp)
        try #require(await connection.open(on: .global()))
        let word = Data("metrix:\(password)".utf8).base64EncodedString()
        try await connection.write(Data("CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: Basic \(word)\r\n\r\n".utf8))
        let answer = String(decoding: try await connection.read() ?? Data(), as: UTF8.self)
        return (connection, String(answer.prefix { $0 != "\r\n" }))
    }

    @Test func frames() {
        #expect(TunnelFrame(.open, 1).encoded == Data([1, 0, 0, 0, 1]))
        #expect(TunnelFrame.credit(258, 65536).encoded == Data([4, 0, 0, 1, 2, 0, 1, 0, 0]))
        #expect(TunnelFrame.reset(3, .limit).encoded == Data([6, 0, 0, 0, 3, 3]))
        for frame in [TunnelFrame(.data, .max, Data([1, 2])), .init(.end, 9), .init(.ping, 0, Data(count: 8))] {
            #expect(TunnelFrame(frame.encoded) == frame)
        }
        for bad in [[], [1, 0, 0, 0], [0, 0, 0, 0, 1], [9, 0, 0, 0, 1], [1, 0, 0, 0, 0], [1, 0, 0, 0, 1, 1],
                    [4, 0, 0, 0, 1, 1], [7, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0]] as [[UInt8]] {
            #expect(TunnelFrame(Data(bad)) == nil)
        }
        #expect(TunnelFrame(Data([3, 0, 0, 0, 1]) + Data(count: TunnelFrame.maximumPayload)) != nil)
        #expect(TunnelFrame(Data([3, 0, 0, 0, 1]) + Data(count: TunnelFrame.maximumPayload + 1)) == nil)
    }

    /// The same file as the server's `docs/matrixrtc-api-vectors.json`.
    @Test func framesAreTheServers() throws {
        struct Vectors: Decodable {
            struct Fill: Decodable { let byte: String; let count: Int }
            struct Item: Decodable { let name: String; let frame: String; let fill: Fill?; let type: UInt8?; let stream: UInt32?; let payload: String? }
            let topic: String, max_frame_bytes: Int, initial_credit_bytes: Int, min_credit_step_bytes: Int
            let valid: [Item], ignored: [Item]
        }
        func bytes(_ hex: String) -> Data {
            Data(stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! })
        }
        func fill(_ item: Vectors.Item) -> Data { item.fill.map { Data(repeating: bytes($0.byte)[0], count: $0.count) } ?? Data() }
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "matrixrtc-api-vectors.json")
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
        #expect(vectors.topic == TunnelFrame.topic && vectors.max_frame_bytes == TunnelFrame.maximumSize)
        #expect(vectors.initial_credit_bytes == TunnelFrame.window && vectors.min_credit_step_bytes == TunnelFrame.creditStep)
        for item in vectors.valid {
            let data = bytes(item.frame) + fill(item), frame = TunnelFrame(data)
            #expect(frame?.kind.rawValue == item.type && frame?.stream == item.stream, "\(item.name)")
            #expect(frame?.payload == bytes(item.payload ?? "") + fill(item) && frame?.encoded == data, "\(item.name)")
        }
        for item in vectors.ignored { #expect(TunnelFrame(bytes(item.frame) + fill(item)) == nil, "\(item.name)") }
    }

    /// A real LiveKit, the server's gateway, and a homeserver that offers the
    /// session route at `METRIX_RTC_API`, `http://mx.invalid:PORT`: only the
    /// gateway can reach that name, so nothing here can go around it.
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["METRIX_RTC_API"] != nil)) func throughARealGateway() async throws {
        let home = try #require(ProcessInfo.processInfo.environment["METRIX_RTC_API"]), base = try #require(URL(string: home))
        let link = ApiLink()
        link.requiresTLS = false
        link.sessionHome = home.replacing("mx.invalid", with: "127.0.0.1")
        _ = try #require(await link.prepare(isEnabled: true))
        let service = LiveKitCredentialService(homeserver: home, accessToken: "good", userID: "@a:x", deviceID: "D",
                                               serverName: "x", activityLog: nil)
        link.connect { service }
        defer { link.disconnect() }
        for _ in 0..<300 where !link.isUp { try await Task.sleep(for: .milliseconds(50)) }
        try #require(link.isUp)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [try #require(link.proxy.configuration)]
        configuration.httpMaximumConnectionsPerHost = 16
        let session = URLSession(configuration: configuration)
        let before = await link.carried
        let clock = ContinuousClock(), first = try await clock.measure { _ = try await session.data(from: base.appending(path: "a")) }
        var times: [Duration] = []
        for _ in 0..<50 { times.append(try await clock.measure { _ = try await session.data(from: base.appending(path: "a")) }) }
        let (big, _) = try await session.data(from: base.appending(path: "big"))
        #expect(big.count == 5_120_000 && big[1000] == UInt8(1000 % 256))
        var upload = URLRequest(url: base.appending(path: "up"))
        upload.httpMethod = "POST"
        let body = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 >> 2) })
        let (digest, _) = try await session.upload(for: upload, from: body)
        #expect(String(decoding: digest, as: UTF8.self) == SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined())
        // Many at once, beside a long poll.
        async let poll = session.data(from: base.appending(path: "wait"))
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<60 { group.addTask { try await session.data(from: base.appending(path: "a")).0.count } }
            for try await count in group { #expect(count == 22) }
        }
        #expect(try await poll.0.count == 22)
        #expect(await link.carried > before)
        print("LIVE tunnel first=\(first) median=\(times.sorted()[25]) p98=\(times.sorted()[48]) streams=\(await link.carried)")
    }

    @Test func bigTransfersNeedCreditAndArriveWhole() async throws {
        let echo = try Echo(), (tunnel, _) = await pair(port: try await echo.port())
        #expect(await tunnel.isAlive())
        let sent = Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for index in 0..<4 {
                group.addTask {
                    let mine = sent + Data([UInt8(index)]), id = try await tunnel.open()
                    async let writing: Void = { try await tunnel.write(mine, to: id); await tunnel.end(id) }()
                    var got = Data()
                    while let data = try await tunnel.read(from: id) { got.append(data) }
                    try await writing
                    await tunnel.finish(id)
                    return got == mine
                }
            }
            for try await isWhole in group { #expect(isWhole) }
        }
        #expect(await tunnel.count == 0)
    }

    @Test func aReaderThatStopsHoldsTheSender() async throws {
        let sent = Counter(), tunnel = ApiTunnel { data in if TunnelFrame(data)?.kind == .data { await sent.add(data.count - 5) } }
        let id = try await tunnel.open()
        let writing = Task { try await tunnel.write(Data(count: 1_000_000), to: id) }
        /// Gets there, and then sends no more.
        func stops(at total: Int) async throws -> Bool {
            for _ in 0..<1000 where await sent.total < total { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(200))
            return await sent.total == total
        }
        #expect(try await stops(at: TunnelFrame.window))
        await tunnel.receive(TunnelFrame.credit(id, 100).encoded)
        #expect(try await stops(at: TunnelFrame.window + 100))
        await tunnel.close()
        await #expect(throws: TunnelError.closed) { try await writing.value }
    }

    @Test func moreThanAllowedEndsTheStream() async throws {
        let tunnel = ApiTunnel { _ in }
        let id = try await tunnel.open()
        for _ in 0..<(TunnelFrame.window / TunnelFrame.maximumPayload + 1) {
            await tunnel.receive(TunnelFrame(.data, id, Data(count: TunnelFrame.maximumPayload)).encoded)
        }
        await #expect(throws: TunnelError.closed) { try await tunnel.read(from: id) }
        let long = try await tunnel.open()
        let header = TunnelFrame(.data, long, Data([0])).encoded.prefix(5)
        await tunnel.receive(header + Data(count: TunnelFrame.maximumPayload + 1))
        await #expect(throws: TunnelError.closed) { try await tunnel.read(from: long) }
        for _ in 0..<ApiTunnel.maximumStreams { _ = try await tunnel.open() }
        await #expect(throws: TunnelError.tooManyStreams) { try await tunnel.open() }
    }

    /// LiveKit can lose what is sent right after joining.
    @Test func asksAgainUntilTheGatewayAnswers() async throws {
        let asked = Mailbox()
        let tunnel = ApiTunnel { await asked.add($0) }
        async let alive = tunnel.isAlive(within: .seconds(20))
        while await asked.all.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        let pings = await asked.all.compactMap { TunnelFrame($0) }
        #expect(pings.allSatisfy { $0.kind == .ping } && pings[0].payload == pings[1].payload)
        await tunnel.receive(TunnelFrame(.pong, 0, pings[0].payload).encoded)
        #expect(await alive)
        #expect(await !ApiTunnel { _ in }.isAlive(within: .milliseconds(200)))
    }

    /// The gateway may still remember the numbers of an earlier connection.
    @Test func startsAtAnotherNumberEachTime() async throws {
        let first = ApiTunnel { _ in }, second = ApiTunnel { _ in }
        let one = try await first.open()
        #expect(try await first.open() == one + 1)
        #expect(try await second.open() != one)
        #expect(await first.opened == 2)
    }

    private actor Mailbox { var all: [Data] = []; func add(_ data: Data) { all.append(data) } }

    private actor Counter { var total = 0; func add(_ value: Int) { total += value } }

    @Test func proxyRoutes() async throws {
        let echo = try Echo(), port = try await echo.port(), (tunnel, gateway) = await pair(port: port)
        let proxy = ApiProxy(password: "right")
        try await proxy.start()
        defer { proxy.stop() }
        func talk(_ target: String) async throws -> Bool {
            let (connection, answer) = try await dial(proxy, target, password: "right")
            defer { connection.cancel() }
            guard answer.hasPrefix("HTTP/1.1 200") else { return false }
            let data = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
            async let writing: Void = { try await connection.write(data); try await connection.finishWriting() }()
            var got = Data()
            while let more = try await connection.read() { got.append(more) }
            try await writing
            return got == data
        }
        let here = "127.0.0.1:\(port)"
        #expect(try await talk(here))
        #expect(await gateway.opened == 0)
        proxy.use(tunnel, host: "127.0.0.1", port: port)
        #expect(try await talk(here))
        #expect(await gateway.opened == 1)
        // Another host does not go through.
        #expect(try await talk("localhost:\(port)"))
        #expect(await gateway.opened == 1)
        proxy.use(nil)
        #expect(try await talk(here))
        #expect(await gateway.opened == 1)

        let (stranger, refused) = try await dial(proxy, here, password: "wrong")
        stranger.cancel()
        #expect(refused.contains("407"))
        let (nowhere, unreachable) = try await dial(proxy, "127.0.0.1:1", password: "right")
        nowhere.cancel()
        #expect(!unreachable.contains("200"))

        // As after iOS suspended the app: same address.
        let before = proxy.port
        proxy.stop()
        try await Task.sleep(for: .milliseconds(200))
        try await proxy.start()
        #expect(proxy.port == before)
        #expect(try await talk(here))
    }

    @Test func aTunnelThatLeadsNowhereIsAvoided() async throws {
        let echo = try Echo(), port = try await echo.port(), (tunnel, gateway) = await pair(port: 1)
        let proxy = ApiProxy(password: "p")
        try await proxy.start()
        defer { proxy.stop() }
        proxy.use(tunnel, host: "127.0.0.1", port: port)
        let (first, _) = try await dial(proxy, "127.0.0.1:\(port)", password: "p")
        _ = try? await first.read()
        first.cancel()
        try await Task.sleep(for: .milliseconds(200))
        let (second, answer) = try await dial(proxy, "127.0.0.1:\(port)", password: "p")
        try await second.write(Data("hello".utf8))
        #expect(answer.contains("200"))
        #expect(try await second.read() == Data("hello".utf8))
        second.cancel()
        #expect(await gateway.opened == 1)
    }

    /// Nothing may hang if the port was taken while the app slept.
    @Test func aTakenPortIsAnError() async throws {
        let echo = try Echo(), port = try await echo.port(), proxy = ApiProxy()
        await #expect(throws: (any Error).self) { try await proxy.listen(on: port) }
        try await proxy.start()
        #expect(proxy.isListening && proxy.port != port)
        proxy.stop()
    }

    @MainActor @Test func callsOnTheHomeserversOwnTokens() {
        // What Tuwunel gives: the hash of user and member, in one canonical array.
        #expect(LiveKitCredentialService.nativeIdentity("@a:x", "DEV") == ChatPacket.identity("@a:x", "@a:x:DEV"))
        #expect(CallEncryptionService.focus("wss://sfu.x", roomID: "!r")["url"] as? String == "wss://sfu.x")
        #expect(CallEncryptionService.focus("wss://sfu.x", roomID: "!r")["livekit_service_url"] == nil)
        #expect(CallEncryptionService.focus("https://jwt.x", roomID: "!r")["livekit_service_url"] as? String == "https://jwt.x")
    }

    @Test func onlyTheHomeserverItself() {
        func session(_ host: String, _ port: UInt16 = 443, url: String = "wss://sfu.example.org", version: Int = 1) -> ApiLink.Session {
            .init(url: url, jwt: "j", gateway: "g", host: host, port: port, version: version)
        }
        let home = "https://matrix.example.org"
        #expect(session("Matrix.example.org").isAcceptable(for: home))
        #expect(!session("other.example.org").isAcceptable(for: home))
        #expect(!session("matrix.example.org", 8448).isAcceptable(for: home))
        #expect(!session("matrix.example.org", url: "ws://sfu.example.org").isAcceptable(for: home))
        #expect(!session("matrix.example.org", version: 2).isAcceptable(for: home))
    }
}
