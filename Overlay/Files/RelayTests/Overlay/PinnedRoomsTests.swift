// PinnedRoomsTests.swift (this fork's overlay)

import CoreGraphics
import Testing
@testable import Relay

struct PinnedRoomsTests {
    private struct Item: Identifiable { let id: String }

    private func arranged(_ order: PinnedOrder, _ ids: String...) -> [String] {
        order.arrange(ids.map(Item.init)).map(\.id)
    }

    @Test func keepsItsPlacesWhateverOrderRoomsComeIn() {
        var order = PinnedOrder()
        order.add(["a", "b"])
        #expect(arranged(order, "b", "new", "a") == ["a", "b", "new"])
        #expect(PinnedOrder(rawValue: order.rawValue) == order)
        #expect(PinnedOrder(rawValue: "").ids.isEmpty)
    }

    @Test func movesPastHiddenRooms() {
        var order = PinnedOrder(ids: ["a", "hidden", "b"])
        order.move("b", by: -1, shown: ["a", "b"])
        #expect(order.ids == ["b", "hidden", "a"])
        order.move("b", by: -1, shown: ["b", "a"])
        #expect(order.ids == ["b", "hidden", "a"])
    }

    @Test func laysOutEachStyle() {
        #expect(PinnedStyle.messages.columns(count: 1, width: 360) == 1)
        #expect(PinnedStyle.messages.columns(count: 2, width: 360) == 2)
        #expect(PinnedStyle.messages.columns(count: 7, width: 360) == 3)
        #expect(PinnedStyle.four.columns(count: 1, width: 360) == 4)
        #expect(PinnedStyle.four.columns(count: 8, width: 60) == 1)
        #expect(PinnedStyle.three.pages(Array(0..<10)).map(\.count) == [9, 1])
        #expect(PinnedStyle.four.pages(Array(0..<16)).count == 1)
        #expect(PinnedStyle.one.pages([1, 2]) == [[1], [2]])
        #expect(PinnedStyle.one.pages([Int]()).isEmpty)
    }
}
