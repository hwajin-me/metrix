import Foundation

/// One frame of "Matrix API over MatrixRTC", version 1. The server's
/// `docs/matrixrtc-api.md` describes the protocol.
nonisolated struct TunnelFrame: Equatable, Sendable {
    enum Kind: UInt8, Sendable { case open = 1, opened, data, credit, end, reset, ping, pong }
    enum Reason: UInt8, Sendable { case refused = 1, unreachable, limit, protocolError, idle, sessionLost }

    static let topic = "us.myong.metrix.api.v1"
    static let maximumSize = 14336
    static let maximumPayload = maximumSize - 5
    /// Bytes each side may send on a stream before it is given more.
    static let window = 262_144
    static let creditStep = 65536

    let kind: Kind
    let stream: UInt32
    var payload = Data()

    init(_ kind: Kind, _ stream: UInt32, _ payload: Data = Data()) {
        self.kind = kind
        self.stream = stream
        self.payload = payload
    }

    static func credit(_ stream: UInt32, _ bytes: Int) -> TunnelFrame { .init(.credit, stream, bigEndian(UInt32(bytes))) }
    static func reset(_ stream: UInt32, _ reason: Reason) -> TunnelFrame { .init(.reset, stream, Data([reason.rawValue])) }

    init?(_ data: Data) {
        guard (5...Self.maximumSize).contains(data.count), let kind = Kind(rawValue: data[data.startIndex]) else { return nil }
        let stream = Self.number(data.dropFirst().prefix(4)), payload = Data(data.dropFirst(5))
        let isValid = switch kind {
        case .open, .opened, .end: payload.isEmpty
        case .data: true
        case .credit: payload.count == 4
        case .reset: payload.count == 1
        case .ping, .pong: payload.count == 8
        }
        guard isValid, (stream == 0) == (kind == .ping || kind == .pong) else { return nil }
        self.init(kind, stream, payload)
    }

    var encoded: Data { Data([kind.rawValue]) + Self.bigEndian(stream) + payload }
    var number: UInt32 { Self.number(payload) }

    private static func bigEndian(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    static func number(_ data: Data) -> UInt32 { data.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }
}

nonisolated enum TunnelError: Error, Equatable { case closed, tooManyStreams, reset(UInt8) }

/// The client's end of all TCP connections in one tunnel session. Nothing in a
/// stream is looked at: it is TLS between the caller and the homeserver.
actor ApiTunnel {
    private struct Stream {
        /// What may still be sent, and who waits for more.
        var credit = TunnelFrame.window
        var writer: CheckedContinuation<Void, any Error>?
        var inbox: [Data] = []
        /// What the gateway may still send.
        var allowance = TunnelFrame.window
        /// Taken by the reader and not yet given back as credit.
        var taken = 0
        var reader: CheckedContinuation<Data?, any Error>?
        var hasEnded = false
        var remoteEnded = false
    }

    static let maximumStreams = 64

    private let send: @Sendable (Data) async throws -> Void
    private var streams: [UInt32: Stream] = [:]
    /// Starts anywhere: the gateway may still remember the numbers that this
    /// device used before it reconnected.
    private var last = UInt32.random(in: 0 ..< 1 << 31)
    private var isClosed = false
    private var pong: Data?

    init(send: @escaping @Sendable (Data) async throws -> Void) { self.send = send }

    var count: Int { streams.count }
    /// How many connections it has carried.
    private(set) var opened = 0

    func open() async throws -> UInt32 {
        guard !isClosed, last < .max else { throw TunnelError.closed }
        guard streams.count < Self.maximumStreams else { throw TunnelError.tooManyStreams }
        last += 1
        opened += 1
        let id = last
        streams[id] = Stream()
        do { try await send(TunnelFrame(.open, id).encoded) } catch {
            fail(id, error)
            throw error
        }
        return id
    }

    /// Returns once all of it was sent, which waits for the gateway's credit.
    func write(_ data: Data, to id: UInt32) async throws {
        var rest = data[...]
        while !rest.isEmpty {
            guard let stream = streams[id], !stream.hasEnded else { throw TunnelError.closed }
            if stream.credit == 0 {
                try await withCheckedThrowingContinuation { streams[id]?.writer = $0 }
                continue
            }
            let piece = rest.prefix(min(stream.credit, TunnelFrame.maximumPayload))
            rest = rest.dropFirst(piece.count)
            streams[id]?.credit -= piece.count
            try await send(TunnelFrame(.data, id, Data(piece)).encoded)
        }
    }

    /// Nil once the other side has ended and everything was read.
    func read(from id: UInt32) async throws -> Data? {
        guard let stream = streams[id] else { throw TunnelError.closed }
        guard let data = stream.inbox.first else {
            if stream.remoteEnded { return nil }
            let data = try await withCheckedThrowingContinuation { streams[id]?.reader = $0 }
            if let data { await giveBack(data.count, id) }
            return data
        }
        streams[id]?.inbox.removeFirst()
        await giveBack(data.count, id)
        return data
    }

    private func giveBack(_ count: Int, _ id: UInt32) async {
        guard var stream = streams[id] else { return }
        stream.taken += count
        let due = stream.taken >= TunnelFrame.creditStep && !stream.remoteEnded ? stream.taken : 0
        if due > 0 {
            stream.taken = 0
            stream.allowance += due
        }
        streams[id] = stream
        if due > 0 { try? await send(TunnelFrame.credit(id, due).encoded) }
    }

    /// Nothing more will be written.
    func end(_ id: UInt32) async {
        guard let stream = streams[id], !stream.hasEnded else { return }
        streams[id]?.hasEnded = true
        try? await send(TunnelFrame(.end, id).encoded)
    }

    /// The caller is done with the stream.
    func finish(_ id: UInt32) async {
        guard let stream = streams[id] else { return }
        let isWhole = stream.hasEnded && stream.remoteEnded
        fail(id, TunnelError.closed)
        if !isWhole { try? await send(TunnelFrame.reset(id, .refused).encoded) }
    }

    func receive(_ data: Data) async {
        guard !isClosed else { return }
        guard let frame = TunnelFrame(data) else {
            // Too long to be a frame: the stream's bytes are no longer whole.
            guard data.count > TunnelFrame.maximumSize, data.first == TunnelFrame.Kind.data.rawValue else { return }
            let id = TunnelFrame.number(data.dropFirst().prefix(4))
            guard streams[id] != nil else { return }
            fail(id, TunnelError.reset(TunnelFrame.Reason.protocolError.rawValue))
            try? await send(TunnelFrame.reset(id, .protocolError).encoded)
            return
        }
        let id = frame.stream
        switch frame.kind {
        case .ping: return await answer(frame)
        case .pong: return pong = frame.payload
        default: break
        }
        guard var stream = streams[id] else { return }
        switch frame.kind {
        case .data:
            guard !frame.payload.isEmpty else { return }
            guard !stream.remoteEnded, frame.payload.count <= stream.allowance else {
                fail(id, TunnelError.reset(TunnelFrame.Reason.protocolError.rawValue))
                try? await send(TunnelFrame.reset(id, .protocolError).encoded)
                return
            }
            stream.allowance -= frame.payload.count
            let reader = stream.reader
            stream.reader = nil
            if reader == nil { stream.inbox.append(frame.payload) }
            streams[id] = stream
            reader?.resume(returning: frame.payload)
        case .credit:
            stream.credit = min(stream.credit + Int(frame.number), 16 * TunnelFrame.window)
            let writer = stream.writer
            stream.writer = nil
            streams[id] = stream
            writer?.resume()
        case .end:
            stream.remoteEnded = true
            let reader = stream.reader
            stream.reader = nil
            streams[id] = stream
            reader?.resume(returning: nil)
        case .reset: fail(id, TunnelError.reset(frame.payload[frame.payload.startIndex]))
        case .open, .opened, .ping, .pong: break
        }
    }

    private func answer(_ frame: TunnelFrame) async { try? await send(TunnelFrame(.pong, 0, frame.payload).encoded) }

    /// Whether the gateway answers. Asks again each second: LiveKit can lose
    /// what is sent right after joining.
    func isAlive(within limit: Duration = .seconds(10)) async -> Bool {
        let mark = Data((0..<8).map { _ in UInt8.random(in: .min ... .max) }), end = ContinuousClock.now + limit
        var next = ContinuousClock.now
        while ContinuousClock.now < end, !isClosed, !Task.isCancelled {
            if pong == mark { return true }
            if ContinuousClock.now >= next {
                next = .now + .seconds(1)
                try? await send(TunnelFrame(.ping, 0, mark).encoded)
                continue
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func fail(_ id: UInt32, _ error: any Error) {
        guard let stream = streams.removeValue(forKey: id) else { return }
        stream.writer?.resume(throwing: error)
        stream.reader?.resume(throwing: error)
    }

    /// The session is lost. Nothing is resumed: HTTP asks again.
    func close() {
        isClosed = true
        for id in Array(streams.keys) { fail(id, TunnelError.closed) }
    }
}
