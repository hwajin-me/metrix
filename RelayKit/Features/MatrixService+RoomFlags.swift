// MatrixService+RoomFlags.swift
//
// Low priority and marked unread, for the room list.

import Foundation
import MatrixRustSDK
import RelayInterface

extension MatrixService {
    /// Counts mark-unread requests per room, so a failed request only rolls
    /// back the flag when no later one has been made.
    private static var markedUnreadGeneration: [String: Int] = [:]

    public func setLowPriority(roomId: String, isLowPriority: Bool) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await room.setIsLowPriority(isLowPriority: isLowPriority, tagOrder: nil)
    }

    public func setMarkedUnread(roomId: String, isMarkedUnread: Bool) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        // Shown at once; the room info listener confirms it from the server.
        // On failure the old value comes back, unless something newer has
        // already replaced the one set here.
        let summary = rooms.first(where: { $0.id == roomId })
        let previous = summary?.isMarkedUnread
        summary?.isMarkedUnread = isMarkedUnread
        // A receipt still waiting to be sent would mark it read again.
        if isMarkedUnread { clearReadReceipt(roomId: roomId) }
        let generation = (Self.markedUnreadGeneration[roomId] ?? 0) + 1
        Self.markedUnreadGeneration[roomId] = generation
        do {
            try await room.setUnreadFlag(newValue: isMarkedUnread)
        } catch {
            // Only the latest request for the room may roll back.
            if let summary, let previous, Self.markedUnreadGeneration[roomId] == generation {
                summary.isMarkedUnread = previous
            }
            throw error
        }
    }
}
