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

    /// The first reason counts: what follows is the same outage.
    mutating func lost(_ reason: Reason, now: Date = .now) {
        guard since == nil else { return }
        self = Self()
        self.reason = reason
        since = now
    }

    mutating func tried() {
        if since != nil { tries += 1 }
    }

    mutating func recovered(now: Date = .now) {
        guard let since else { return }
        recoveredAt = now
        recoverySeconds = max(0, now.timeIntervalSince(since))
        self.since = nil
    }

    /// Asleep: the time until waking is no outage.
    mutating func slept() {
        since = nil
    }
}
