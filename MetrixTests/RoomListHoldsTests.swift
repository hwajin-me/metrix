import Testing
@testable import Metrix

@MainActor struct RoomListHoldsTests {
    @Test func unreadBadgeChoicesAndLimits() {
        #expect(ListUnreadStyle.automatic.showsCount)
        #expect(ListUnreadStyle.count.showsCount)
        #expect(!ListUnreadStyle.dot.showsCount)
        #expect(!ListUnreadStyle.hidden.showsCount)
        #expect(ListUnreadStyle.label(1) == "1")
        #expect(ListUnreadStyle.label(99) == "99")
        #expect(ListUnreadStyle.label(100) == "99+")
        #expect(ListUnreadStyle.label(.max) == "99+")
        #expect(TimelineArrivalPreferences.darkText(0xFFFFFF))
        #expect(!TimelineArrivalPreferences.darkText(0))
    }

    /// Waits for what comes in time, however busy the computer is.
    private func wait(until isDone: () -> Bool) async throws {
        for _ in 0..<400 where !isDone() { try await Task.sleep(for: .milliseconds(50)) }
    }

    @Test("Places wait under a finger and are let go just after it lifts")
    func touch() async throws {
        let holds = RoomListHolds()
        var told: [Bool] = []
        holds.touch(true) { told.append(holds.isHeld) }
        #expect(told == [true])
        holds.touch(false) { told.append(holds.isHeld) }
        #expect(holds.isHeld)
        try await wait { told.count > 1 }
        #expect(told == [true, false])
    }

    @Test("Deceleration keeps the list held past idle and cancels on a new scroll")
    func scrollSettle() async throws {
        let holds = RoomListHolds()
        var changes: [Bool] = []
        holds.scroll(true) { changes.append(holds.isHeld) }
        holds.scroll(false) { changes.append(holds.isHeld) }
        #expect(holds.isHeld)
        holds.scroll(true) { changes.append(holds.isHeld) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(changes == [true, true])
        holds.scroll(false) { changes.append(holds.isHeld) }
        try await wait { !holds.isHeld }
        #expect(changes == [true, true, false])
    }

    @Test("A second touch, or a scroll, keeps the hold of the first")
    func overlap() async throws {
        let holds = RoomListHolds()
        holds.touch(true) {}
        holds.touch(false) {}
        holds.touch(true) {}
        try await Task.sleep(for: .milliseconds(400))
        #expect(holds.isHeld)
        holds.isScrolling = true
        holds.touch(false) {}
        try await wait { !holds.isTouched }
        #expect(!holds.isTouched && holds.isHeld)
        holds.release()
        #expect(!holds.isHeld)
    }
}
