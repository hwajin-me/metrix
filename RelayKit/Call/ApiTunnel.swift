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
        /// Until the gateway has reached the homeserver.
        var opener: CheckedContinuation<Void, any Error>?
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
    /// When anything last came from the gateway.
    private var heard = ContinuousClock.now
    /// Packets given to LiveKit that it has not taken yet, and when it last
    /// took one.
    private var sending: [UInt64: CheckedContinuation<Void, any Error>] = [:]
    private var number: UInt64 = 0
    private var progress = ContinuousClock.now

    init(send: @escaping @Sendable (Data) async throws -> Void) { self.send = send }

    /// Returns at the latest when the tunnel is closed: LiveKit can keep a
    /// packet for minutes while it reconnects, or for good.
    private func transmit(_ frame: TunnelFrame) async throws {
        guard !isClosed else { throw TunnelError.closed }
        number += 1
        let key = number, data = frame.encoded
        if sending.isEmpty { progress = .now }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            sending[key] = continuation
            Task {
                let result: Result<Void, any Error>
                do { result = .success(try await send(data)) } catch { result = .failure(error) }
                progress = .now
                sending.removeValue(forKey: key)?.resume(with: result)
            }
        }
    }

    /// For answers, which nothing waits for.
    private func post(_ frame: TunnelFrame) { Task { try? await transmit(frame) } }

    /// Whether LiveKit has taken nothing for this long although it was asked.
    func isStuck(for limit: Duration = .seconds(8)) -> Bool {
        !sending.isEmpty && progress.duration(to: .now) > limit
    }

    var count: Int { streams.count }
    /// How many connections it has carried.
    private(set) var opened = 0

    /// Returns once the gateway has reached the homeserver.
    func open(within limit: Duration = .seconds(5)) async throws -> UInt32 {
        guard !isClosed, last < .max else { throw TunnelError.closed }
        guard streams.count < Self.maximumStreams else { throw TunnelError.tooManyStreams }
        last += 1
        opened += 1
        let id = last
        streams[id] = Stream()
        let deadline = Task {
            try await Task.sleep(for: limit)
            guard streams[id]?.opener != nil else { return }
            fail(id, TunnelError.closed)
            post(.reset(id, .refused))
        }
        defer { deadline.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            streams[id]?.opener = continuation
            Task { do { try await transmit(TunnelFrame(.open, id)) } catch { fail(id, error) } }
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
            try await transmit(TunnelFrame(.data, id, Data(piece)))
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
        if due > 0 { try? await transmit(TunnelFrame.credit(id, due)) }
    }

    /// Nothing more will be written.
    func end(_ id: UInt32) async {
        guard let stream = streams[id], !stream.hasEnded else { return }
        streams[id]?.hasEnded = true
        try? await transmit(TunnelFrame(.end, id))
    }

    /// The caller is done with the stream.
    func finish(_ id: UInt32) async {
        guard let stream = streams[id] else { return }
        let isWhole = stream.hasEnded && stream.remoteEnded
        fail(id, TunnelError.closed)
        if !isWhole { post(.reset(id, .refused)) }
    }

    func receive(_ data: Data) {
        guard !isClosed else { return }
        heard = .now
        guard let frame = TunnelFrame(data) else {
            // Too long to be a frame: the stream's bytes are no longer whole.
            guard data.count > TunnelFrame.maximumSize, data.first == TunnelFrame.Kind.data.rawValue else { return }
            let id = TunnelFrame.number(data.dropFirst().prefix(4))
            guard streams[id] != nil else { return }
            fail(id, TunnelError.reset(TunnelFrame.Reason.protocolError.rawValue))
            return post(.reset(id, .protocolError))
        }
        let id = frame.stream
        switch frame.kind {
        case .ping:
            if sending.count < 4 * Self.maximumStreams { post(TunnelFrame(.pong, 0, frame.payload)) }
            return
        case .pong: return pong = frame.payload
        default: break
        }
        guard var stream = streams[id] else { return }
        switch frame.kind {
        case .data:
            guard !frame.payload.isEmpty else { return }
            guard !stream.remoteEnded, frame.payload.count <= stream.allowance else {
                fail(id, TunnelError.reset(TunnelFrame.Reason.protocolError.rawValue))
                return post(.reset(id, .protocolError))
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
        case .opened:
            let opener = stream.opener
            stream.opener = nil
            streams[id] = stream
            opener?.resume()
        case .open, .ping, .pong: break
        }
    }

    /// Whether the gateway answers. Asks again each second: LiveKit can lose
    /// what is sent right after joining. Once it is known to answer, anything
    /// it sends will do: the question may stand behind a large upload.
    func isAlive(within limit: Duration = .seconds(10), orSends: Bool = false) async -> Bool {
        let began = ContinuousClock.now
        let mark = Data((0..<8).map { _ in UInt8.random(in: .min ... .max) }), end = ContinuousClock.now + limit
        var next = ContinuousClock.now
        while ContinuousClock.now < end, !isClosed, !Task.isCancelled {
            if pong == mark || (orSends && heard > began) { return true }
            if ContinuousClock.now >= next {
                next = .now + .seconds(1)
                post(TunnelFrame(.ping, 0, mark))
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
        stream.opener?.resume(throwing: error)
    }

    /// The session is lost. Nothing is resumed: HTTP asks again.
    func close() {
        isClosed = true
        for id in Array(streams.keys) { fail(id, TunnelError.closed) }
        for waiting in sending.values { waiting.resume(throwing: TunnelError.closed) }
        sending = [:]
    }
}
