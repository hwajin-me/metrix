// CriticalAlertTests.swift (this fork's overlay)

import Testing
import UserNotifications
@testable import RelayKit

struct CriticalAlertTests {
    private func content(sound: UNNotificationSound?, level: UNNotificationInterruptionLevel = .active) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.sound = sound
        content.interruptionLevel = level
        return content
    }

    @Test func onlyChosenRooms() {
        let chosen = content(sound: .default), other = content(sound: .default)
        CriticalAlerts.apply(to: chosen, roomId: "a", rooms: ["a"])
        CriticalAlerts.apply(to: other, roomId: "b", rooms: ["a"])
        #expect(chosen.interruptionLevel == .critical)
        #expect(other.interruptionLevel == .active)
    }

    @Test func quietOnesStayQuiet() {
        let silent = content(sound: nil), watched = content(sound: .default, level: .passive)
        CriticalAlerts.apply(to: silent, roomId: "a", rooms: ["a"])
        CriticalAlerts.apply(to: watched, roomId: "a", rooms: ["a"])
        #expect(silent.interruptionLevel == .active && silent.sound == nil)
        #expect(watched.interruptionLevel == .passive)
        // Critical before it was read, silent once it was.
        let read = content(sound: .default)
        CriticalAlerts.apply(to: read, roomId: "a", rooms: ["a"])
        read.sound = nil
        CriticalAlerts.apply(to: read, roomId: "a", rooms: ["a"])
        #expect(read.interruptionLevel == .active && read.sound == nil)
    }
}

struct ServerAdminTests {
    @Test func readsBothWaysServersWriteFlagsAndTimes() throws {
        let one = try #require(MatrixService.adminUser(["name": "@a:b", "admin": 1, "deactivated": 0, "creation_ts": 1_700_000_000]))
        let two = try #require(MatrixService.adminUser(["name": "@a:b", "admin": true, "creation_ts": 1_700_000_000_000]))
        #expect(one.isAdmin && two.isAdmin && !one.isDeactivated)
        #expect(one.createdAt == two.createdAt)
        #expect(MatrixService.adminUser(["displayname": "x"]) == nil)
    }
}
