// DeepLinks.swift
//
// Opening matrix: and metrix: links, for both the Mac's and iOS's main view

import RelayInterface
import SwiftUI

extension MatrixServiceProtocol {
    /// The room a link names, if the user is in it or invited to it.
    func knownRoom(_ identifier: String) -> RoomSummary? {
        rooms.first { $0.id == identifier || $0.canonicalAlias == identifier }
            ?? spaces.first { $0.id == identifier || $0.canonicalAlias == identifier }
    }

    /// Waits a little for the first rooms. A link that launched the app comes
    /// before them, and would offer to join a room the user is already in.
    func waitForRooms() async {
        for _ in 0..<50 where rooms.isEmpty && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Joins the room and waits for sync to bring it in, so it can be shown.
    ///
    /// - Returns: The room's ID, as a link may name it by an alias.
    func joinAndWait(_ room: DirectoryRoom) async throws -> String {
        let id = try await joinRoom(idOrAlias: room.alias ?? room.roomId, via: room.via)
        await waitForRoom(id, seconds: 5)
        return id
    }

    func waitForRoom(_ id: String, seconds: Int) async {
        for _ in 0..<max(0, seconds * 10) where knownRoom(id) == nil && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

extension DirectoryRoom {
    /// The room a link names, known by nothing but the link.
    init(link: MatrixURI) {
        let name = link.identifier
        self.init(roomId: name, alias: name.hasPrefix("#") ? name : nil, via: link.via)
    }
}

extension MatrixURI {
    /// The same link once its room is joined, and known by `roomId`.
    func joined(as roomId: String) -> MatrixURI {
        if case .event(_, let eventId, _) = self { return .event(roomId: roomId, eventId: eventId, via: []) }
        return .roomId(id: roomId, via: [])
    }
}

extension View {
    /// Asks before starting a conversation with the user a link names: a link
    /// alone must not invite anyone.
    func messageUserPrompt(_ userId: Binding<String?>, message: @escaping (String) -> Void) -> some View {
        alert(
            "Start a Conversation?",
            isPresented: Binding(get: { userId.wrappedValue != nil }, set: { if !$0 { userId.wrappedValue = nil } }),
            presenting: userId.wrappedValue
        ) { id in
            Button("Message") { message(id) }
            Button("Cancel", role: .cancel) {}
        } message: { id in
            Text(verbatim: id)
        }
    }
}
