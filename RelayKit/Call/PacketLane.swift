import Synchronization

/// Sends one packet at a time in a LiveKit room.
///
/// The SDK numbers a reliable packet before it queues it, so two that are sent
/// at the same moment can leave in the wrong order. The LiveKit server drops
/// the one that then has the lower number, and nobody is told.
nonisolated final class PacketLane: Sendable {
    private let last = Mutex<Task<Void, any Error>?>(nil)

    /// Runs `send` after everything that was given before it.
    func run(_ send: @escaping @Sendable () async throws -> Void) async throws {
        let task = last.withLock { last in
            let before = last
            let task = Task {
                _ = await before?.result
                try await send()
            }
            last = task
            return task
        }
        try await task.value
    }
}
