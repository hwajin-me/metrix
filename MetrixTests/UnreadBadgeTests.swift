import Foundation
import Testing
@testable import RelayKit

struct UnreadBadgeTests {
    @Test func repeatedPushCountsOnce() {
        var state = UnreadBadge.State()
        #expect(state.add("room", eventId: "event", serverUnread: nil) == 1)
        #expect(state.add("room", eventId: "event", serverUnread: nil) == 1)
        #expect(state.add("room", eventId: "next", serverUnread: nil) == 2)
    }

    @Test func eventHistoryIsBoundedAndSurvivesEncoding() throws {
        var state = UnreadBadge.State()
        for index in 0..<300 {
            _ = state.add("room", eventId: String(index), serverUnread: nil)
        }
        #expect(state.events["room"]?.count == 256)
        let data = try PropertyListEncoder().encode(state)
        var restored = try PropertyListDecoder().decode(UnreadBadge.State.self, from: data)
        #expect(restored.add("room", eventId: "299", serverUnread: nil) == 300)
    }

    /// A push delivered after its message was read counts nothing.
    @Test func latePushForAReadMessageIsNotCounted() {
        var state = UnreadBadge.State()
        _ = state.add("room", eventId: "pushed", serverUnread: nil)
        state.replace(counts: [:], countedEventIDs: ["room": (0..<40).map { "s\($0)" }], answered: .distantFuture)
        #expect(state.counts == [:])
        #expect(state.events["room"]?.count == 16)
        #expect(state.add("room", eventId: "s39", serverUnread: nil) == 0)
        #expect(state.add("room", eventId: "new", serverUnread: nil) == 1)
    }

    @Test func serverTotalCannotEraseOtherRooms() {
        var state = UnreadBadge.State()
        _ = state.add("first", eventId: "one", serverUnread: nil)
        #expect(state.add("second", eventId: "two", serverUnread: 1) == 2)
        #expect(state.add("second", eventId: "", serverUnread: 1) == 2)
    }
}
