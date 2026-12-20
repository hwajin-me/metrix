// MatrixService+RoomTools.swift
//
// What the Matrix SDK offers for a room or an account beyond the service
// protocol. The views reach these by casting the service they are given to
// MatrixService, so the protocol and its previews stay small.

import Foundation
import MatrixRustSDK
import RelayInterface

/// Someone named in one of these lists.
public struct ToolPerson: Identifiable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let avatarURL: String?
    public let reason: String?
}

/// A request to join a room whose join rule is knock.
public struct JoinRequest: Identifiable {
    public let id: String
    public let person: ToolPerson
    let actions: KnockRequestActions

    public func accept() async throws { try await actions.accept() }
    public func decline() async throws { try await actions.decline(reason: nil) }
    public func declineAndBan() async throws { try await actions.declineAndBan(reason: nil) }
}

/// A thread of a room, as its list shows it.
public struct ThreadRow: Identifiable, Sendable {
    /// The root message's event ID.
    public let id: String
    public let sender: String
    public let replies: Int
    public let latest: Date

    public init(id: String, sender: String, replies: Int, latest: Date) {
        self.id = id
        self.sender = sender
        self.replies = replies
        self.latest = latest
    }
}

/// What the signed-in user may do in a room, of what these tools offer.
public struct RoomToolPermissions: Sendable {
    public var canEnableEncryption = false
    public var canAnswerRequests = false
    public var canBan = false

    public init() {}

    init(canEnableEncryption: Bool, canAnswerRequests: Bool, canBan: Bool) {
        self.canEnableEncryption = canEnableEncryption
        self.canAnswerRequests = canAnswerRequests
        self.canBan = canBan
    }
}

/// An account identity reset that the server wants confirmed.
public struct IdentityReset {
    public enum Confirmation {
        /// On the account's own web page. ``confirm(password:)`` waits for it.
        case web(URL)
        case password
    }

    public let confirmation: Confirmation
    let handle: IdentityResetHandle
    let userId: String

    public func confirm(password: String? = nil) async throws {
        try await handle.reset(auth: password.map {
            .password(passwordDetails: AuthDataPasswordDetails(identifier: userId, password: $0))
        })
    }

    public func cancel() async { await handle.cancel() }
}

public enum RoomToolError: LocalizedError {
    case unavailable
    case badResetPage

    public var errorDescription: String? {
        switch self {
        case .unavailable: "This room or account is not available right now."
        case .badResetPage: "The server sent a confirmation page Metrix cannot open."
        }
    }
}

extension MatrixService {
    private func toolRoom(_ id: String) throws -> Room {
        guard let room = room(id: id) else { throw RoomToolError.unavailable }
        return room
    }

    private func toolClient() throws -> ClientProxy {
        guard let client = currentClient else { throw RoomToolError.unavailable }
        return client
    }

    // MARK: Rooms

    public func roomToolPermissions(roomId: String) async throws -> RoomToolPermissions {
        let levels = try await toolRoom(roomId).getPowerLevels()
        return RoomToolPermissions(
            canEnableEncryption: levels.canOwnUserSendState(stateEvent: .roomEncryption),
            canAnswerRequests: levels.canOwnUserInvite(),
            canBan: levels.canOwnUserBan()
        )
    }

    /// Turns on encryption. A room can never turn it off again.
    public func enableRoomEncryption(roomId: String) async throws {
        try await toolRoom(roomId).enableEncryption()
    }

    public func bannedMembers(roomId: String) async throws -> [ToolPerson] {
        let members = try await toolRoom(roomId).members()
        var banned: [ToolPerson] = []
        while let chunk = members.nextChunk(chunkSize: 200) {
            for member in chunk where member.membership == .ban {
                banned.append(ToolPerson(
                    id: member.userId, name: member.displayName ?? member.userId,
                    avatarURL: member.avatarUrl, reason: member.membershipChangeReason
                ))
            }
        }
        return banned
    }

    /// The room's open requests to join: the list now, then at each change,
    /// until the task reading it is cancelled.
    public func joinRequests(roomId: String) async throws -> AsyncStream<[JoinRequest]> {
        let room = try toolRoom(roomId)
        let (stream, continuation) = AsyncStream.makeStream(of: [KnockRequest].self)
        let handle = try await room.subscribeToKnockRequests(
            listener: JoinRequestsListener { continuation.yield($0) }
        )
        continuation.onTermination = { _ in handle.cancel() }
        return AsyncStream { output in
            let task = Task {
                for await requests in stream {
                    output.yield(requests.map { request in
                        JoinRequest(
                            id: request.eventId,
                            person: ToolPerson(
                                id: request.userId, name: request.displayName ?? request.userId,
                                avatarURL: request.avatarUrl, reason: request.reason
                            ),
                            actions: request.actions
                        )
                    })
                }
                output.finish()
            }
            output.onTermination = { _ in task.cancel() }
        }
    }

    /// The room's threads, newest activity first, up to `pages` pages.
    public func threads(roomId: String, pages: Int = 5) async throws -> [ThreadRow] {
        let service = try toolRoom(roomId).threadListService()
        for _ in 0..<pages {
            try Task.checkCancellation()
            if case .idle(let endReached) = service.paginationState(), endReached { break }
            try await service.paginate()
        }
        return service.items().map { item in
            let root = item.rootEvent
            var name = root.sender
            if case .ready(let displayName?, _, _) = root.senderProfile { name = displayName }
            let latest = item.latestEvent?.timestamp ?? root.timestamp
            return ThreadRow(
                id: root.eventId, sender: name, replies: Int(item.numReplies),
                latest: Date(timeIntervalSince1970: TimeInterval(latest) / 1000)
            )
        }
        .sorted { $0.latest > $1.latest }
    }

    // MARK: Account

    public func ignoredUserIds() async throws -> [String] {
        try await toolClient().ignoredUsers().sorted()
    }

    /// Turns off recovery, which also deletes the key backup on the server.
    public func disableRecovery() async throws {
        try await toolClient().encryption().disableRecovery()
    }

    /// Starts replacing the account's cryptographic identity. Returns what
    /// the server wants as confirmation, or nil when it is already done.
    public func beginIdentityReset() async throws -> IdentityReset? {
        let client = try toolClient()
        guard let userId = userId() else { throw RoomToolError.unavailable }
        guard let handle = try await client.encryption().resetIdentity() else { return nil }
        switch handle.authType() {
        case .uiaa:
            return IdentityReset(confirmation: .password, handle: handle, userId: userId)
        case .oAuth(let info):
            // Opened in the browser, so it must be a web page and no other link.
            guard let url = URL(string: info.approvalUrl), url.scheme == "https", url.host() != nil else {
                await handle.cancel()
                throw RoomToolError.badResetPage
            }
            return IdentityReset(confirmation: .web(url), handle: handle, userId: userId)
        }
    }
}

nonisolated private final class JoinRequestsListener: KnockRequestsListener {
    private let onUpdate: @Sendable ([KnockRequest]) -> Void

    init(_ onUpdate: @escaping @Sendable ([KnockRequest]) -> Void) { self.onUpdate = onUpdate }

    func call(joinRequests: [KnockRequest]) { onUpdate(joinRequests) }
}
