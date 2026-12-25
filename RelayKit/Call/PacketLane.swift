import Synchronization

/// Sends one packet at a time in a LiveKit room.
///
/// The SDK numbers a reliable packet before it queues it, so two that are sent
/// at the same moment can leave in the wrong order. The LiveKit server drops
/// the one that then has the lower number, and nobody is told.
///
/// The SDK can also keep a packet for good, when a connection breaks with much
/// under way. A lane is therefore made for one connection and closed with it.
nonisolated final class PacketLane: Sendable {
    private struct State {
        var last: Task<Void, Never>?
        var waiting: [UInt64: CheckedContinuation<Void, any Error>] = [:]
        var next: UInt64 = 0
        /// When the packet that is being sent was given to LiveKit.
        var began: ContinuousClock.Instant?
        var isClosed = false
    }

    private let state = Mutex(State())

    /// Runs `send` after everything that was given before it. Throws at the
    /// latest when the lane is closed.
    func run(_ send: @escaping @Sendable () async throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let isClosed = state.withLock { state -> Bool in
                guard !state.isClosed else { return true }
                state.next += 1
                let key = state.next, before = state.last
                state.waiting[key] = continuation
                state.last = Task {
                    await before?.value
                    guard self.begin() else { return }
                    let result: Result<Void, any Error>
                    do { result = .success(try await send()) } catch { result = .failure(error) }
                    self.state.withLock {
                        $0.began = nil
                        return $0.waiting.removeValue(forKey: key)
                    }?.resume(with: result)
                }
                return false
            }
            if isClosed { continuation.resume(throwing: CancellationError()) }
        }
    }

    private func begin() -> Bool {
        state.withLock {
            guard !$0.isClosed else { return false }
            $0.began = .now
            return true
        }
    }

    /// Whether LiveKit has kept one packet for this long. It gives up by
    /// itself after 17 seconds when it can.
    func isStuck(for limit: Duration = .seconds(30)) -> Bool {
        state.withLock { $0.began.map { $0.duration(to: .now) > limit } ?? false }
    }

    func close() {
        let waiting = state.withLock { state in
            state.isClosed = true
            state.began = nil
            defer { state.waiting = [:] }
            return Array(state.waiting.values)
        }
        for continuation in waiting { continuation.resume(throwing: CancellationError()) }
    }
}
