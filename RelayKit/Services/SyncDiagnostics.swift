import Foundation

/// The last time the connection was made again, for the Sync Status in
/// Settings. Holds no address, room or user.
public nonisolated struct SyncDiagnostics: Equatable, Sendable {
    public enum Reason: String, Sendable, CaseIterable {
        case networkLost, networkChanged, wake, connectionLost, startFailed
    }

    public private(set) var reason: Reason?
    /// Tries since the connection was lost, the one that worked included.
    public private(set) var tries = 0
    public private(set) var recoveredAt: Date?
    /// From losing the connection, or from waking, to the server's answer.
    public private(set) var recoverySeconds: TimeInterval?
    private var since: Date?
    /// Outages that are over, in this session, and the seconds they took.
    private var ended = 0
    private var secondsDown: TimeInterval = 0

    /// How often the sync was down in this session and for how long in all,
    /// the outage there is now included. Waking takes a moment each time: it
    /// only counts when the first try did not do, or takes long.
    public func outages(now: Date = .now) -> (times: Int, seconds: TimeInterval) {
        guard let since, counts(for: now.timeIntervalSince(since)) else { return (ended, secondsDown) }
        return (ended + 1, secondsDown + max(0, now.timeIntervalSince(since)))
    }

    private func counts(for lasting: TimeInterval) -> Bool { reason != .wake || tries > 1 || lasting > 10 }

    private mutating func end(now: Date) {
        (ended, secondsDown) = outages(now: now)
        since = nil
    }

    /// The first reason counts: what follows is the same outage.
    mutating func lost(_ reason: Reason, now: Date = .now) {
        guard since == nil else { return }
        var next = Self()
        (next.ended, next.secondsDown) = (ended, secondsDown)
        next.reason = reason
        self = next
        since = now
    }

    mutating func tried() {
        if since != nil { tries += 1 }
    }

    mutating func recovered(now: Date = .now) {
        guard let since else { return }
        recoveredAt = now
        recoverySeconds = max(0, now.timeIntervalSince(since))
        end(now: now)
    }

    /// Asleep: the time until waking is no outage.
    mutating func slept(now: Date = .now) {
        end(now: now)
    }
}
