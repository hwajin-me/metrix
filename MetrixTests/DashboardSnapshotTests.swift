// SPDX-License-Identifier: Apache-2.0

import Foundation
import RelayInterface
import Testing
@testable import Metrix

@MainActor
struct DashboardSnapshotTests {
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
