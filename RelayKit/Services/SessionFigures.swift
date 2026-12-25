import Foundation
import MatrixRustSDK

/// Numbers of this session for the Sync Status in Settings: how long messages
/// took to reach the server, and events the SDK listed twice. In memory only,
/// and without any room, user or address.
@Observable
@MainActor
public final class SessionFigures {
    public static let shared = SessionFigures()

    public private(set) var deliveries = DeliveryTimes()
    /// Events left out of a conversation because they were there already.
    public private(set) var repeatsLeftOut = 0
    /// A timeline meets the same ones each time it is drawn.
    @ObservationIgnored private var repeats = Set<String>()

    /// The queue tells of what waited in it from an earlier launch, as if new,
    /// when it is first followed. Nobody knows when those were sent.
    @ObservationIgnored private var tellsOldOnes = false
    @ObservationIgnored private var oldOnesUntil: SuspendingClock.Instant?

    init() {}

    func willFollowQueue() { (tellsOldOnes, oldOnesUntil) = (true, nil) }
    /// They come at once; a message sent in the same moment is not timed either.
    func followsQueue(now: SuspendingClock.Instant = .now) { oldOnesUntil = now + .seconds(2) }

    private func isOld(_ now: SuspendingClock.Instant) -> Bool {
        if let end = oldOnesUntil, now > end { tellsOldOnes = false }
        return tellsOldOnes
    }

    /// Signed out: the next account starts anew.
    func reset() {
        deliveries = DeliveryTimes()
        repeats = []
        repeatsLeftOut = 0
    }

    func note(_ update: RoomSendQueueUpdate, now: SuspendingClock.Instant = .now) {
        switch update {
        case .newLocalEvent(let id): if !isOld(now) { deliveries.began(id, now: now) }
        case .retryEvent(let id): deliveries.began(id, now: now)
        case .sentEvent(let id, _): deliveries.arrived(id, now: now)
        // An upload tells of its size, not of the way.
        case .cancelledLocalEvent(let id), .mediaUpload(let id, _, _, _): deliveries.forget(id)
        case .sendError(let id, _, let recoverable): if !recoverable { deliveries.forget(id) }
        default: break
        }
    }

    func noteRepeat(_ event: String) {
        if repeats.insert(event).inserted { repeatsLeftOut += 1 }
    }
}

/// From handing a message to the SDK to the server's answer, for the last few.
public nonisolated struct DeliveryTimes: Equatable, Sendable {
    static let kept = 50

    private var times: [Duration] = []
    /// By the clock that stands still while the device sleeps.
    private var waiting: [String: SuspendingClock.Instant] = [:]

    public var count: Int { times.count }
    /// Nil before the first message.
    public var median: Duration? { times.isEmpty ? nil : times.sorted()[(times.count - 1) / 2] }
    public var slowest: Duration? { times.max() }

    mutating func began(_ id: String, now: SuspendingClock.Instant = .now) { waiting[id] = now }

    /// One from before this session has no beginning, and does not count.
    mutating func arrived(_ id: String, now: SuspendingClock.Instant = .now) {
        guard let began = waiting.removeValue(forKey: id) else { return }
        times.append(began.duration(to: now))
        if times.count > Self.kept { times.removeFirst() }
    }

    mutating func forget(_ id: String) { waiting[id] = nil }
}
