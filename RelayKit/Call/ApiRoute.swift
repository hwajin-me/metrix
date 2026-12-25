import Foundation

/// Which way requests go to the homeserver, and why it last changed: for the
/// Sync Status in Settings. Holds no address.
public nonisolated struct ApiRoute: Equatable, Sendable {
    public enum Way: Sendable { case https, tunnel }
    public enum Reason: String, Sendable, CaseIterable {
        case turnedOff, notYet, notOffered, unreachable
        /// Low Data Mode.
        case held
        case connected, lost
        /// The tunnel is up, and did not lead to the homeserver just now.
        case avoided
    }

    public private(set) var way = Way.https
    public private(set) var reason = Reason.turnedOff
    /// Nil while requests have gone the same way all along.
    public private(set) var changedAt: Date?

    /// Asked again and again while a tunnel is up: only a change counts.
    mutating func change(to way: Way, for reason: Reason, now: Date = .now) {
        guard way != self.way else { return }
        (self.way, self.reason, changedAt) = (way, reason, now)
    }

    /// Why there is no tunnel. Once there was one, why it went is what counts,
    /// not that the tries since then failed as well.
    mutating func remains(for reason: Reason) {
        guard way == .https, changedAt == nil else { return }
        self.reason = reason
    }
}
