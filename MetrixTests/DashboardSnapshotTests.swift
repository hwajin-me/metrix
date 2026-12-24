// SPDX-License-Identifier: Apache-2.0

import Foundation
import RelayInterface
import Testing
@testable import Metrix

@MainActor
struct DashboardSnapshotTests {
    @Test func messageAndMentionTotalsAgreeAcrossOverlappingSpaces() {
        let one = RoomSummary(id: "one", name: "One", notificationCount: 7, highlightCount: 3)
        one.parentSpaceIds = ["a", "b"]
        let two = RoomSummary(id: "two", name: "Two", highlightCount: 2)
        two.parentSpaceIds = ["b"]
        let muted = RoomSummary(id: "muted", name: "Muted", notificationCount: 10, highlightCount: 4)
        muted.notificationMode = .mute
        muted.parentSpaceIds = ["a"]
        let rooms = [one, two, muted]
        let home = HomeDigest.compute(rooms, hidden: [])
        let spaces = SpaceUnread.snapshot(rooms)
        #expect(home.unreadCount == 9)
        #expect(home.mentionCount == 5)
        #expect(home.unreadRooms == 2)
        #expect(spaces.bySpace["a"]?.messages == 7)
        #expect(spaces.bySpace["b"]?.mentions == 5)
        #expect(spaces.together(["a", "b"]).messages == home.unreadCount)
        #expect(spaces.elsewhere(selected: "a").mentions == 2)
        #expect(spaces.elsewhere(selected: "a").messages == 2)
    }

    @Test func digestEqualityTracksCountsAndRoomReplacement() {
        let room = RoomSummary(id: "room", name: "Room", notificationCount: 1)
        let initial = HomeDigest.compute([room], hidden: [])
        #expect(initial == HomeDigest.compute([room], hidden: []))
        room.notificationCount = 0
        #expect(initial != HomeDigest.compute([room], hidden: []))
        let replacement = RoomSummary(id: "room", name: "Replacement", notificationCount: 1)
        #expect(initial != HomeDigest.compute([replacement], hidden: []))
    }

    @Test func excludesHiddenRoomsAndSpaces() {
        let hidden = RoomSummary(id: "hidden", name: "Hidden", notificationCount: 2)
        let space = RoomSummary(id: "space", name: "Space", isSpace: true)
        let joined = RoomSummary(id: "joined", name: "Joined")
        let invite = RoomSummary(id: "invite", name: "Invite", membership: .invited)
        let digest = HomeDigest.compute([hidden, space, joined, invite], hidden: [hidden.id])
        #expect(digest.joinedCount == 1)
        #expect(digest.inviteCount == 1)
        #expect(digest.invites.map(\.id) == [invite.id])
        #expect(digest.unreadCount == 0)
    }

    @Test func countsAllRoomsButBoundsSections() {
        let rooms = (0..<30).map { index in
            RoomSummary(id: "\(index)", name: "Room", notificationCount: 1,
                        highlightCount: index < 10 ? 1 : 0)
        }
        let digest = HomeDigest.compute(rooms, hidden: [])
        #expect(digest.joinedCount == 30)
        #expect(digest.mentionCount == 10)
        #expect(digest.unreadCount == 30)
        #expect(digest.mentions.count == 5)
        #expect(digest.unread.count == 8)
        #expect(Set(digest.mentions.map(\.id)).isDisjoint(with: digest.unread.map(\.id)))
    }

    @Test func manuallyUnreadRoomIsNotAlsoRecent() {
        let room = RoomSummary(id: "manual", name: "Room", lastMessageTimestamp: .now)
        room.isMarkedUnread = true
        let digest = HomeDigest.compute([room], hidden: [])
        #expect(digest.unread.map(\.id) == [room.id])
        #expect(digest.recent.isEmpty)
        room.isMarkedUnread = false
        #expect(HomeDigest.compute([room], hidden: []).recent.first === room)
    }

    @Test func mutedAndMarkedUnreadAndRecentOrdering() {
        let rooms = (0..<12).map { index in
            RoomSummary(id: "\(index)", name: "Room",
                        lastMessageTimestamp: Date(timeIntervalSince1970: Double(index)))
        }
        rooms[0].notificationMode = .mute
        rooms[0].notificationCount = 3
        rooms[1].isMarkedUnread = true
        let digest = HomeDigest.compute(rooms, hidden: [])
        #expect(digest.unreadCount == 1)
        #expect(digest.unread.map(\.id) == ["1"])
        #expect(digest.recent.map(\.id) == (4..<12).reversed().map { "\($0)" })
        rooms[1].isMarkedUnread = false
        #expect(digest.unreadCount == 1)
        #expect(HomeDigest.compute(rooms, hidden: []).unreadCount == 0)
    }

    @Test func refreshesWithoutRoomCountChangesAndStops() async throws {
        let room = RoomSummary(id: "room", name: "Room")
        let model = HomeDashboardModel()
        var refreshes = 0
        model.start {
            refreshes += 1
            return HomeDigest.compute([room], hidden: [])
        }
        defer { model.stop() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(refreshes == 1)
        room.notificationCount = 1
        #expect(model.snapshot.unreadCount == 0)
        try await Task.sleep(for: .milliseconds(1100))
        #expect(model.snapshot.unreadCount == 1)
        model.stop()
        let stopped = refreshes
        try await Task.sleep(for: .milliseconds(1100))
        #expect(refreshes == stopped)
    }
}


@MainActor
struct RoomListOrderingTests {
    private struct Generator {
        var state: UInt64 = 0x4d4554524958
        mutating func next(_ limit: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(limit))
        }
    }

    @Test func incrementalMatchesFullSortAcrossSeededUpdates() {
        var random = Generator()
        let cache = RoomListOrdering.Cache()
        var rooms = (0..<1500).map {
            RoomSummary(id: "room-\($0)", name: "Name \($0 % 17)",
                        lastMessageTimestamp: $0 % 7 == 0 ? nil : Date(timeIntervalSince1970: Double($0 % 23)))
        }
        for step in 0..<240 {
            // Sparse edits exercise insertion; broad edits exercise the fallback.
            for _ in 0..<(step % 19 == 0 ? 100 : 3) {
                let room = rooms[random.next(rooms.count)]
                room.name = "Name \(random.next(17))"
                room.lastMessageTimestamp = random.next(5) == 0 ? nil
                    : Date(timeIntervalSince1970: Double(random.next(23)))
                room.notificationMode = random.next(4) == 0 ? .mute : nil
            }
            if step % 13 == 0 { rooms.swapAt(random.next(rooms.count), random.next(rooms.count)) }
            if step % 29 == 0 {
                let index = random.next(rooms.count)
                // A new object with the same ID must replace the previous reference.
                rooms[index] = RoomSummary(id: rooms[index].id, name: "Replacement")
            }
            if step % 31 == 0 { rooms.removeLast() }
            if step % 37 == 0 { rooms.append(RoomSummary(id: "added-\(step)", name: "Added")) }
            let order: RoomSortOrder = (step / 40) % 2 == 0 ? .lastMessage : .name
            let direction: RoomSortDirection = (step / 20) % 2 == 0 ? .descending : .ascending
            let expected = RoomListOrdering.ordered(rooms, by: order, direction: direction)
            let actual = cache.ordered(rooms, by: order, direction: direction)
            #expect(actual.map(ObjectIdentifier.init) == expected.map(ObjectIdentifier.init))
            #expect(cache.ordered(rooms, by: order, direction: direction).map(\.id) == expected.map(\.id))
        }
    }

    @Test func olderPagesMatchFullSort() {
        for order in [RoomSortOrder.lastMessage, .name] {
            for direction in [RoomSortDirection.ascending, .descending] {
                let cache = RoomListOrdering.Cache()
                var rooms: [RoomSummary] = []
                for page in 0..<12 {
                    if page == 6 { rooms[1].name = "Updated"; rooms[1].lastMessageTimestamp = nil }
                    for i in (page * 100)..<((page + 1) * 100) {
                        let date = i % 9 == 0 ? nil : Date(timeIntervalSince1970: Double(5000 - i / 3))
                        let room = RoomSummary(id: "r\(i)", name: "Room \(i % 23)", lastMessageTimestamp: date)
                        if i % 17 == 0 { room.notificationMode = .mute }
                        rooms.append(room)
                    }
                    let actual = cache.ordered(rooms, by: order, direction: direction)
                    let expected = RoomListOrdering.ordered(rooms, by: order, direction: direction)
                    #expect(actual.map(\.id) == expected.map(\.id))
                }
            }
        }
    }

    @Test func cachedSectionsPreserveFiltersAndTags() {
        let cache = RoomListOrdering.Cache()
        let rooms = (0..<80).map {
            RoomSummary(id: "room-\($0)", name: "Name \($0 % 5)",
                        lastMessageTimestamp: Date(timeIntervalSince1970: Double($0)))
        }
        for (index, room) in rooms.enumerated() {
            room.isDirect = index % 2 == 0
            room.isFavourite = index % 7 == 0
            room.isLowPriority = index % 3 == 0
            room.isMarkedUnread = index % 4 == 0
            room.parentSpaceIds = index % 2 == 0 ? ["space"] : []
        }
        for type in [RoomTypeFilter.all, .rooms, .directMessages] {
            for hidden in [false, true] {
                for unread in [false, true] {
                    for space in [nil, "space"] as [String?] {
                        let baseline = RoomListSections(rooms, hidden: ["room-0", "room-3"], showsHidden: hidden,
                            space: space, unreadOnly: unread, type: type, archived: false,
                            order: .lastMessage, direction: .descending)
                        let cached = RoomListSections(rooms, hidden: ["room-0", "room-3"], showsHidden: hidden,
                            space: space, unreadOnly: unread, type: type, archived: false,
                            order: .lastMessage, direction: .descending, ordering: cache)
                        #expect(baseline.invites.map(\.id) == cached.invites.map(\.id))
                        #expect(baseline.pinned.map(\.id) == cached.pinned.map(\.id))
                        #expect(baseline.regular.map(\.id) == cached.regular.map(\.id))
                    }
                }
            }
        }
    }
}
