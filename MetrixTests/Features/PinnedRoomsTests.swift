// PinnedRoomsTests.swift

import CoreGraphics
import Foundation
import RelayInterface
import Testing
@testable import Metrix

struct PinnedRoomsTests {
    @MainActor @Test func pinnedPersonSelectsLatestJoinedConversation() {
        let older = RoomSummary(id: "!old", name: "A", lastMessageTimestamp: .distantPast, isDirect: true)
        let newest = RoomSummary(id: "!new", name: "A", lastMessageTimestamp: .now, notificationCount: 105,
                                 isDirect: true, parentSpaceIds: ["!space"])
        let invite = RoomSummary(id: "!invite", name: "A", lastMessageTimestamp: .distantFuture,
                                 isDirect: true, membership: .invited)
        for room in [older, newest, invite] { room.directUserId = "@a:test" }
        for rooms in [[older, newest, invite], [invite, newest, older]] {
            let result = PinnedPeopleRow.conversations(for: ["@a:test"], in: rooms)
            #expect(result["@a:test"] === newest)
            #expect(result["@a:test"]?.notificationCount == 105)
            #expect(result["@a:test"]?.parentSpaceIds == ["!space"])
        }
    }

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

@MainActor
struct ConversationPinTests {
    private final class Service: PreviewMatrixService {
        var writes: [Bool] = []
        var next: (() throws -> Void)?
        override func setFavourite(roomId: String, isFavourite: Bool) async throws {
            writes.append(isFavourite)
            let action = next
            next = nil
            try action?()
        }
    }

    @Test func queuedRoomPinSurvivesOfflineAndTheLatestTapWins() async throws {
        let service = Service()
        let room = RoomSummary(id: "!chat:example.org", name: "Chat")
        service.rooms = [room]
        let owner = try #require(service.userId())
        let defaults = try #require(UserDefaults(suiteName: "test-pin-" + UUID().uuidString))
        let pins = ConversationPins(defaults: defaults)
        pins.toggle(room, service: service)
        #expect(pins.changes("@other:example.org").isEmpty)
        service.next = { throw URLError(.notConnectedToInternet) }
        var interrupted = false
        pins.flush(owner: owner, service: service) { _ in interrupted = true }
        for _ in 0..<100 where !interrupted { await Task.yield() }
        #expect(interrupted)
        let restored = ConversationPins(defaults: defaults)
        #expect(restored.changes(owner) == [room.id: true])
        service.next = { restored.toggle(room, service: service) }
        restored.flush(owner: owner, service: service) { _ in Issue.record("Unexpected failure") }
        for _ in 0..<100 where !restored.changes(owner).isEmpty { await Task.yield() }
        #expect(service.writes == [true, true, false])
        #expect(!room.isFavourite)
        #expect(ConversationPins(defaults: defaults).changes(owner).isEmpty)
    }
}
