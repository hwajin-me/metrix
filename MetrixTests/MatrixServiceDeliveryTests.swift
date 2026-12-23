import Foundation
import Testing
@testable import RelayKit

struct MatrixServiceDeliveryTests {
    @Test func visibleRoomsShareOnePreparationAndReserveAnOpenSlot() {
        let plan = MatrixService.preparationPlan(visible: ["a", "a", "b", "c", "d"],
                                                 cached: ["a"], prepared: [], capacity: 4)
        #expect(plan.drop.isEmpty)
        #expect(plan.load == ["b", "c"])
    }

    @Test func scrollingReplacesOnlyUnopenedOffscreenRooms() {
        let plan = MatrixService.preparationPlan(visible: ["stay", "next", "another"],
                                                 cached: ["open", "gone", "stay"],
                                                 prepared: ["gone", "stay"], capacity: 4)
        #expect(plan.drop == ["gone"])
        #expect(plan.load == ["next"])
    }

    @Test func fullCacheProtectsOpenedRooms() {
        let plan = MatrixService.preparationPlan(visible: ["other"], cached: ["a", "b", "c"],
                                                 prepared: ["a"], capacity: 3)
        #expect(plan.load.isEmpty)
        #expect(plan.drop.isEmpty)
    }

    @Test func emptyReceiptBatch() {
        #expect(MatrixService.receiptBatch(keys: [], cursor: 42).isEmpty)
    }

    @Test func receiptRotationIsFairAndCapped() {
        let keys = (0..<40).map { String($0) }
        let first = MatrixService.receiptBatch(keys: keys, cursor: 0)
        let second = MatrixService.receiptBatch(keys: keys, cursor: 16)
        let third = MatrixService.receiptBatch(keys: keys, cursor: 32)
        #expect(first.count == 16)
        #expect(second.count == 16)
        #expect(third.count == 16)
        #expect(Set(first + second + third) == Set(keys))
        #expect(MatrixService.receiptBatch(keys: ["room"], cursor: 99) == ["room"])
    }
}

struct WaitingReceiptTests {
    @Test func staysPrivateUnlessAskedAndAllowed() {
        #expect(MatrixService.sendsPublicly(asked: true, allowed: true))
        #expect(!MatrixService.sendsPublicly(asked: false, allowed: true))
        #expect(!MatrixService.sendsPublicly(asked: true, allowed: false))
    }

    @Test func newerMessagesAreNotTakenForRead() {
        let mark = Date(timeIntervalSince1970: 100)
        #expect(!MatrixService.isOutdated(mark: mark, newest: mark))
        #expect(MatrixService.isOutdated(mark: mark, newest: mark.addingTimeInterval(1)))
        #expect(MatrixService.isOutdated(mark: nil, newest: mark))
        #expect(!MatrixService.isOutdated(mark: nil, newest: nil))
    }
}
