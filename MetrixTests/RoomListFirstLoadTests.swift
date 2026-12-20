import Foundation
import Testing
import RelayInterface

struct RoomListFirstLoadTests {
    @Test func testOldHistoryInEmptyRoomIsOnlyBaseline() {
        #expect(RoomNotificationTiming.classify(timestampMilliseconds: 90_000,
            sessionStarted: Date(timeIntervalSince1970: 100), hasEarlierEvent: false) == .baseline)
    }
    @Test func testOldHistoryAfterExistingBaselineIsCatchUp() {
        #expect(RoomNotificationTiming.classify(timestampMilliseconds: 90_000,
            sessionStarted: Date(timeIntervalSince1970: 100), hasEarlierEvent: true) == .catchUp)
    }
    @Test func testFirstLiveMessageAndClockSkewGrace() {
        for timestamp: UInt64 in [95_000, 100_000, 110_000] {
            #expect(RoomNotificationTiming.classify(timestampMilliseconds: timestamp,
                sessionStarted: Date(timeIntervalSince1970: 100), hasEarlierEvent: false) == .live)
        }
    }
}
