import Foundation
import MatrixRustSDK

/// Withdraws this device's call memberships, trying again until the server
/// has it: a device that hung up offline would otherwise stay announced in the
/// call for hours. Outlives the call it withdraws.
@MainActor
final class CallDepartures {
    static let shared = CallDepartures()

    private var leaving: [String: Task<Void, Never>] = [:]
    private let wait: (Int) -> Duration

    init(wait: @escaping (Int) -> Duration = CallDepartures.wait(after:)) { self.wait = wait }

    nonisolated static func wait(after attempt: Int) -> Duration {
        .seconds(min(2 << min(attempt, 10), 300))
    }

    /// - Parameters:
    ///   - membership: Names the room and the event's state key.
    ///   - lifetime: When the membership has lapsed anyway.
    func leave(_ membership: String, lifetime: Duration = .seconds(4 * 3600),
               send: @escaping () async throws -> Void) {
        let previous = leaving[membership]
        previous?.cancel()
        let end = ContinuousClock.now + lifetime
        leaving[membership] = Task { [wait] in
            await previous?.value
            var attempt = 0
            while !Task.isCancelled, ContinuousClock.now < end {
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

    /// Before a new call announces the same membership.
    func stop(_ membership: String) async {
        let task = leaving.removeValue(forKey: membership)
        task?.cancel()
        await task?.value
    }

    /// The session these were sent with has ended.
    func stopAll() {
        leaving.values.forEach { $0.cancel() }
        leaving = [:]
    }

    /// Asking again would get the same answer: not in the room, or signed out.
    static func isFinal(_ error: any Error) -> Bool {
        if error is CallEncryptionError { return true }
        guard case .MatrixApi(let kind, _, _, _) = error as? ClientError else { return false }
        if case .forbidden = kind { return true }
        return NetworkErrorClassifier.isAuthenticationError(error)
    }
}
