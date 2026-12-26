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

    @Test func navigationKeepsPreparingAfterManyOpens() {
        var cache: [String] = []
        for i in 0..<40 {
            cache.append(String(i))
            let retired = MatrixService.retiredRooms(cached: cache, prepared: [], capacity: 16)
            cache.removeAll { retired.contains($0) }
        }
        #expect(cache == (28..<40).map(String.init))
        #expect(MatrixService.retiredRooms(cached: cache + ["x"], prepared: [], capacity: 16,
                                           visible: ["28", "29"]) == ["30"])
        #expect(MatrixService.retiredRooms(cached: cache + ["x"], prepared: [], capacity: 16,
                                           visible: Set(cache)).isEmpty)
        let plan = MatrixService.preparationPlan(visible: ["x", "y", "z", "w"], cached: cache,
                                                 prepared: [], capacity: 16)
        #expect(plan.load == ["x", "y", "z"])
        #expect(MatrixService.retiredRooms(cached: ["y"] + cache + ["x"], prepared: ["y"], capacity: 16) == ["28"])
    }

    @Test func fourPreloadsFitAlongsideAnOpenWindowAndNavigation() {
        let opened = ["old", "kept", "window", "selected"]
        let retired = MatrixService.retiredRooms(cached: opened, prepared: [], capacity: 8,
                                                 visible: ["window", "selected"], reserved: 5)
        #expect(retired == ["old"])
        let plan = MatrixService.preparationPlan(visible: ["a", "b", "c", "d"],
                                                 cached: opened.filter { !retired.contains($0) },
                                                 prepared: [], capacity: 8)
        #expect(plan.load == ["a", "b", "c", "d"])
    }

    @Test func prewarmCancellationProtectsClaimedSelectedAndVisibleRooms() {
        let running: Set<String> = ["selected", "claimed", "visible", "speculative1", "speculative2"]
        let prepared: Set<String> = ["selected", "claimed", "visible", "speculative1", "speculative3"]

        let cancelled = MatrixService.cancellablePrewarmRooms(
            running: running,
            wanted: [],
            claimed: ["claimed"],
            visible: ["visible"],
            preserving: ["selected"]
        )
        #expect(cancelled == ["speculative1", "speculative2"])

        let obsolete = MatrixService.obsoletePreparedRooms(
            prepared: prepared,
            wanted: ["speculative1"],
            claimed: ["claimed"],
            visible: ["visible"],
            preserving: ["selected"]
        )
        #expect(obsolete == ["speculative3"])

        let obsoleteOnBackground = MatrixService.obsoletePreparedRooms(
            prepared: prepared,
            wanted: [],
            claimed: ["claimed"],
            visible: ["visible"],
            preserving: ["selected"]
        )
        #expect(obsoleteOnBackground == ["speculative1", "speculative3"])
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
