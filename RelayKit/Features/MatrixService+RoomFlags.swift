// MatrixService+RoomFlags.swift
//
// Low priority and marked unread, for the room list.

import Foundation
import MatrixRustSDK
import RelayInterface

extension MatrixService {
    public func setLowPriority(roomId: String, isLowPriority: Bool) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await room.setIsLowPriority(isLowPriority: isLowPriority, tagOrder: nil)
    }

    public func setMarkedUnread(roomId: String, isMarkedUnread: Bool) async throws {
        guard room(id: roomId) != nil, let owner = userId() else { throw RelayError.roomNotFound(roomId) }
        let session = sessionGeneration
        let summary = rooms.first { $0.id == roomId }
        // What the server holds, to go back to on failure: with writes still
        // under way, the summary shows what was asked for instead.
        if unreadWrites[roomId] == nil { confirmedUnread[roomId] = summary?.isMarkedUnread }
        summary?.isMarkedUnread = isMarkedUnread
        if isMarkedUnread { clearReadReceipt(roomId: roomId) }
        let prior = unreadWrites[roomId]
        let token = UUID()
        let write = Task { @MainActor in
            _ = await prior?.task.result
            try Task.checkCancellation()
            guard session == self.sessionGeneration, owner == self.userId() else { throw CancellationError() }
            // The SDK setter may skip the inverse operation before the first
            // /sync echo. Send both intents, ordered within this room only.
            try await self.http { http in
                try await http.putUnread(owner: owner, room: roomId, value: isMarkedUnread)
            }
            if session == self.sessionGeneration { self.confirmedUnread[roomId] = isMarkedUnread }
        }
        unreadWrites[roomId] = (token, write)
        defer {
            if unreadWrites[roomId]?.token == token {
                unreadWrites[roomId] = nil
                confirmedUnread[roomId] = nil
            }
        }
        do {
            try await write.value
            guard sessionGeneration == session else { throw CancellationError() }
            if unreadWrites[roomId]?.token == token { summary?.isMarkedUnread = isMarkedUnread }
        } catch {
            if let confirmed = confirmedUnread[roomId], sessionGeneration == session, unreadWrites[roomId]?.token == token {
                summary?.isMarkedUnread = confirmed
            }
            throw error
        }
    }
}

extension MatrixHTTP {
    func putUnread(owner: String, room: String, value: Bool) async throws {
        try await call("PUT", ["v3", "user", owner, "rooms", room, "account_data", "m.marked_unread"],
                       body: ["unread": value])
    }
}
