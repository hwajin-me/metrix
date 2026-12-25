import Foundation
import MatrixRustSDK

/// Announces this device in a room's call and withdraws it, trying again until
/// the server has it: a device that hung up offline would otherwise stay
/// announced for hours. Outlives the calls it does this for.
///
/// Calls of one room share one state event, and a request cannot be taken back.
/// So each call claims the event, and when a request of an earlier one arrives
/// late, what the latest call last said is said again.
@MainActor
final class CallDepartures {
    static let shared = CallDepartures()

    private struct Claim {
        let number: Int
        var announce: (() async throws -> Void)?
        /// Set once the call has ended.
        var withdraw: (() async throws -> Void)?
    }

    private var claims: [String: Claim] = [:]
    private var lastClaim = 0
    private var leaving: [String: Task<Void, Never>] = [:]
    private let wait: (Int) -> Duration

    init(wait: @escaping (Int) -> Duration = CallDepartures.wait(after:)) { self.wait = wait }

    nonisolated static func wait(after attempt: Int) -> Duration {
        .seconds(min(2 << min(attempt, 10), 300))
    }

    /// A new call takes over `membership`, which names the room and the
    /// event's state key.
    func claim(_ membership: String) -> Int {
        lastClaim += 1
        claims[membership] = Claim(number: lastClaim)
        return lastClaim
    }

    /// Announces the call, or renews that.
    func announce(_ membership: String, claim: Int, send: @escaping () async throws -> Void) async throws {
        if claims[membership]?.number == claim { claims[membership]?.announce = send }
        defer {
            // Also when it failed: it may have arrived all the same.
            if let current = claims[membership], current.number != claim || current.withdraw != nil {
                sayAgain(membership)
            }
        }
        try await send()
    }

    private func sayAgain(_ membership: String) {
        guard let current = claims[membership] else { return }
        if let withdraw = current.withdraw {
            leave(membership, claim: current.number, send: withdraw)
        } else if let send = current.announce {
            Task { try? await announce(membership, claim: current.number, send: send) }
        }
    }

    /// Does nothing when a newer call has claimed `membership`.
    ///
    /// - Parameters:
    ///   - lifetime: When the membership has lapsed anyway.
    func leave(_ membership: String, claim: Int, lifetime: Duration = .seconds(4 * 3600),
               send: @escaping () async throws -> Void) {
        guard claims[membership]?.number == claim else { return }
        claims[membership]?.withdraw = send
        let previous = leaving[membership]
        previous?.cancel()
        let end = ContinuousClock.now + lifetime
        leaving[membership] = Task { [wait] in
            await previous?.value
            var attempt = 0
            // Once at least, however late this gets to run.
            while !Task.isCancelled, attempt == 0 || ContinuousClock.now < end {
                do {
                    try await send()
                    return
                } catch {
                    if Self.isFinal(error) { return }
                }
                try? await Task.sleep(for: wait(attempt))
                attempt += 1
            }
        }
    }

    /// Returns once `membership` is withdrawn or given up.
    func finished(_ membership: String) async { await leaving[membership]?.value }

    /// Before a new call announces the same membership. A request already on
    /// its way is waited for, but not for ever.
    func stop(_ membership: String, within limit: Duration = .seconds(3)) async {
        guard let task = leaving.removeValue(forKey: membership) else { return }
        task.cancel()
        let (first, continuation) = AsyncStream.makeStream(of: Bool.self)
        let timer = Task {
            try? await Task.sleep(for: limit)
            continuation.yield(false)
        }
        Task {
            await task.value
            continuation.yield(true)
        }
        for await inTime in first {
            timer.cancel()
            if inTime { return }
            break
        }
        Task {
            await task.value
            sayAgain(membership)
        }
    }

    /// The session these were sent with has ended.
    func stopAll() {
        leaving.values.forEach { $0.cancel() }
        leaving = [:]
        claims = [:]
    }

    /// Asking again would get the same answer: not in the room, or signed out.
    static func isFinal(_ error: any Error) -> Bool {
        if error is CallEncryptionError { return true }
        guard case .MatrixApi(let kind, _, _, _) = error as? ClientError else { return false }
        if case .forbidden = kind { return true }
        return NetworkErrorClassifier.isAuthenticationError(error)
    }
}
