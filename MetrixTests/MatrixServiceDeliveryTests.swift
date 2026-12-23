import Foundation
import Testing
@testable import RelayKit

struct MatrixServiceDeliveryTests {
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
