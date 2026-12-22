import Foundation
import MatrixRustSDK
import RelayInterface
import Synchronization

/// Follows a reply typed in a notification until the server has it.
///
/// The SDK does not say which transaction a send became, so it is the first
/// new one in that conversation after the send began.
@MainActor
final class QuickReplyWaits {
    private struct Wait {
        let roomId: String
        var transaction: String?
        var result: MatrixService.QuickReplyResult?
        var resume: (() -> Void)?
    }
    private var waits: [UUID: Wait] = [:]

    /// Call before sending: the queue may report before the send returns.
    func begin(roomId: String) -> UUID {
        let id = UUID()
        waits[id] = Wait(roomId: roomId)
        return id
    }

    func end(_ id: UUID) { waits.removeValue(forKey: id)?.resume?() }

    func note(_ update: RoomSendQueueUpdate, roomId: String) {
        guard !waits.isEmpty else { return }
        switch update {
        case .newLocalEvent(let transaction):
            guard let id = waits.first(where: { $0.value.roomId == roomId && $0.value.transaction == nil })?.key else { return }
            waits[id]?.transaction = transaction
        case .sentEvent(let transaction, _): finish(transaction, .sent)
        case .cancelledLocalEvent(let transaction): finish(transaction, .failed(String(localized: "The message was cancelled.")))
        case .sendError(let transaction, let error, let recoverable):
            // A recoverable one is tried again and may still go in time.
            if !recoverable { finish(transaction, .failed(Self.reason(error))) }
        default: break
        }
    }

    /// `.queued` when the time is over first: it stays in the queue.
    func result(of id: UUID, limit: Duration) async -> MatrixService.QuickReplyResult {
        if let result = waits[id]?.result { return result }
        guard waits[id] != nil else { return .queued }
        let (ended, end) = AsyncStream<Void>.makeStream()
        waits[id]?.resume = { end.finish() }
        let timeout = Task { try? await Task.sleep(for: limit); end.finish() }
        for await _ in ended {}
        timeout.cancel()
        return waits[id]?.result ?? .queued
    }

    private static func reason(_ error: QueueWedgeError) -> String {
        if case .genericApiError(let message) = error { return message }
        return String(localized: "Open the conversation to see why.")
    }

    private func finish(_ transaction: String, _ result: MatrixService.QuickReplyResult) {
        guard let id = waits.first(where: { $0.value.transaction == transaction })?.key else { return }
        waits[id]?.result = result
        waits[id]?.resume?()
    }
}

/// Lets through about five progress reports a second for each upload, and
/// always the last.
nonisolated final class UploadProgressThrottle: Sendable {
    private let last = Mutex<[String: ContinuousClock.Instant]>([:])

    func admits(_ id: String, isLast: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        last.withLock { times in
            if isLast { times.removeValue(forKey: id); return true }
            if let time = times[id], now - time < .milliseconds(200) { return false }
            // Cancelled uploads never report a last one.
            if times.count > 64 { times = times.filter { now - $0.value < .seconds(60) } }
            times[id] = now
            return true
        }
    }
}
