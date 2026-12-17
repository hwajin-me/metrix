// RoomUpgrade.swift (this fork's overlay)
//
// Replaces a room with one of a newer version. Plic already follows the link
// an upgraded room leaves behind.

import Foundation
import MatrixRustSDK
import RelayInterface

public struct RoomUpgradeOffer: Sendable {
    public let current: String
    public let target: String
}

extension MatrixService {
    /// The version the server would upgrade a room to, or nil when the room is
    /// on it already or the user may not.
    public func roomUpgradeOffer(roomId: String) async throws -> RoomUpgradeOffer? {
        guard let room = room(id: roomId) else { throw RoomToolError.unavailable }
        let levels = try await room.getPowerLevels()
        guard levels.canOwnUserSendState(stateEvent: .roomTombstone) else { return nil }
        let info = try await room.roomInfo()
        guard info.successorRoom == nil else { return nil }
        let reply = try await http { try await $0.call("GET", ["v3", "capabilities"]) }
        let versions = (reply["capabilities"] as? [String: Any])?["m.room_versions"] as? [String: Any]
        guard let target = versions?["default"] as? String else { return nil }
        let current = info.roomVersion ?? "1"
        // Versions are opaque names, but the stable ones are numbers, and a
        // room is never taken back to a lower one.
        guard let from = Int(current), let to = Int(target), to > from else { return nil }
        return RoomUpgradeOffer(current: current, target: target)
    }

    /// - Returns: The new room, and whom it could not invite.
    public func upgradeRoom(
        roomId: String, to version: String, invitingMembers: Bool
    ) async throws -> (roomId: String, notInvited: [String]) {
        guard let room = room(id: roomId) else { throw RoomToolError.unavailable }
        // Read first: afterwards people start leaving the old room.
        var members: [String] = []
        if invitingMembers {
            let iterator = try await room.members()
            while let chunk = iterator.nextChunk(chunkSize: 200) {
                members += chunk.filter { $0.membership == .join || $0.membership == .invite }.map(\.userId)
            }
            members.removeAll { $0 == userId() }
        }
        let reply = try await http {
            try await $0.call("POST", ["v3", "rooms", roomId, "upgrade"], body: ["new_version": version])
        }
        guard let newRoom = reply["replacement_room"] as? String else { throw RoomToolError.unavailable }

        var failed: [String] = []
        for (index, member) in members.enumerated() {
            do {
                try await invite(member, to: newRoom)
            } catch is CancellationError {
                return (newRoom, failed + members[index...])
            } catch {
                failed.append(member)
            }
        }
        return (newRoom, failed)
    }

    /// Waits out the server's limit, as often as it asks within reason.
    private func invite(_ userId: String, to roomId: String) async throws {
        for attempt in 0..<5 {
            do {
                _ = try await http {
                    try await $0.call("POST", ["v3", "rooms", roomId, "invite"], body: ["user_id": userId])
                }
                return
            } catch let error as MatrixHTTPError where error.code == "M_LIMIT_EXCEEDED" && attempt < 4 {
                try await Task.sleep(for: .seconds(2 << attempt))
            }
        }
    }
}
