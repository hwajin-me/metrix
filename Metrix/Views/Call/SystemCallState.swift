import Foundation

/// Single-call bookkeeping shared with the system adapter.
@MainActor
protocol SystemCallReporting: AnyObject {
    func ended(_ id: UUID)
    func requestMute(_ id: UUID, muted: Bool)
}

@MainActor
final class SystemCallState {
    private(set) var id: UUID?
    private(set) var answered = false
    private var inApp = false
    private(set) var muted = false
    private let now: () -> Date
    private var deadline = Date.distantFuture
    private var sawOwnAbsent = false
    private var sawRoomCall = false
    private var sawRemote = false
    private var absentSince: Date?
    private(set) var pendingMute = false

    init(now: @escaping () -> Date = { Date.now }) { self.now = now }

    enum RingNotice { case none, silent, ring }
    static func ringNotice(room: String, currentRoom: String?, busy: Bool) -> RingNotice {
        if busy { return room == currentRoom ? .none : .silent }
        return .ring
    }

    static func mayTearDown(expected: Int, current: Int) -> Bool { expected == current }

    func timedOut(connected: Bool) -> Bool { !connected && now() >= deadline }
    func answeredElsewhere(ownUserPresent: Bool, joinedHere: Bool) -> Bool {
        if !ownUserPresent { sawOwnAbsent = true }
        return sawOwnAbsent && ownUserPresent && !answered && !joinedHere
    }
    func roomEnded(hasCall: Bool) -> Bool {
        if hasCall { sawRoomCall = true }
        return sawRoomCall && !hasCall
    }
    func remoteDeparted(present: Bool) -> Bool {
        if present { sawRemote = true; absentSince = nil; return false }
        guard sawRemote else { return false }
        if absentSince == nil { absentSince = now() }
        return now().timeIntervalSince(absentSince!) >= 15
    }
    var shouldPostMissed: Bool { id != nil && !answered && !inApp }
    func joinedInApp() { inApp = true }
    func muteApplied() { pendingMute = false }

    weak var reporter: (any SystemCallReporting)?

    func begin(incoming: Bool = true, busy: Bool = false, id: UUID = UUID()) -> UUID? {
        guard !busy, self.id == nil else { return nil }
        self.id = id
        answered = false
        inApp = false
        muted = false
        pendingMute = false
        sawOwnAbsent = false
        sawRoomCall = false
        sawRemote = false
        absentSince = nil
        deadline = now().addingTimeInterval(incoming ? 30 : 60)
        return id
    }

    func answer(_ id: UUID) -> Bool {
        guard self.id == id, !answered else { return false }
        deadline = now().addingTimeInterval(60)
        answered = true
        return true
    }

    @discardableResult
    func expire(_ id: UUID) -> Bool {
        guard self.id == id, !answered else { return false }
        end()
        return true
    }

    func end(report: Bool = true) {
        guard let id else { return }
        self.id = nil
        if report { reporter?.ended(id) }
    }

    func systemMute(_ id: UUID, muted: Bool) -> Bool {
        guard self.id == id else { return false }
        self.muted = muted
        pendingMute = true
        return true
    }

    func appMute(_ muted: Bool) {
        guard let id, self.muted != muted else { return }
        self.muted = muted
        reporter?.requestMute(id, muted: muted)
    }
}
