// ServerAdmin.swift (this fork's overlay)
//
// What an administrator of the homeserver can do: the Synapse Admin API, which
// Tuwunel speaks as well. The server decides who is one, on every request.

import Foundation
import RelayInterface

public nonisolated struct AdminUser: Identifiable, Sendable, Hashable {
    public let id: String
    public var displayName: String?
    public var isAdmin: Bool
    public var isDeactivated: Bool
    public var isLocked: Bool
    public var isSuspended: Bool
    public let createdAt: Date?
}

public nonisolated struct AdminDevice: Identifiable, Sendable {
    public let id: String
    public let name: String?
    public let lastSeen: Date?
    public let address: String?
}

public nonisolated struct AdminRoom: Identifiable, Sendable, Hashable {
    public let id: String
    public let name: String?
    public let alias: String?
    public let members: Int
    public let localMembers: Int
    public let isEncrypted: Bool
    public let isPublic: Bool
    public let creator: String?
}

public nonisolated struct AdminToken: Identifiable, Sendable {
    public let id: String
    public let usesAllowed: Int?
    public let completed: Int
    public let expiresAt: Date?
}

public nonisolated struct AdminPage<Item: Sendable>: Sendable {
    public let items: [Item]
    /// Where the next page starts, or nil at the end.
    public let next: String?
    public let total: Int?
}

nonisolated extension AdminPage { static var size: Int { 50 } }

public nonisolated struct AdminError: LocalizedError {
    public let errorDescription: String?
}

extension MatrixService {
    private func admin(
        _ method: String, _ path: [String], query: [String: String] = [:], body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        try await http {
            var http = $0
            http.root = "/_synapse/admin/"
            let items = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            guard case .ok(let json) = try await http.send(method, path, query: items, body: body) else {
                throw MatrixHTTPError(status: 401, code: "M_UNAUTHORIZED", message: "")
            }
            return json
        }
    }

    /// Whether the server lets this account administer it. Servers without
    /// this API answer no as well.
    public func isServerAdmin() async -> Bool {
        (try? await admin("GET", ["v2", "users"], query: ["limit": "1"])) != nil
    }

    public func adminServerVersion() async -> String? {
        try? await admin("GET", ["v1", "server_version"])["server_version"] as? String
    }

    // MARK: Users

    public func adminUsers(search: String, from: String?) async throws -> AdminPage<AdminUser> {
        var query = ["limit": String(AdminPage<AdminUser>.size), "deactivated": "true", "guests": "false"]
        if !search.isEmpty { query["name"] = search }
        query["from"] = from
        let json = try await admin("GET", ["v2", "users"], query: query)
        return AdminPage(
            items: (json["users"] as? [[String: Any]] ?? []).compactMap(Self.adminUser),
            next: Self.text(json["next_token"]), total: json["total"] as? Int
        )
    }

    /// The list leaves out some of it, depending on the server.
    public func adminUser(_ userId: String) async throws -> AdminUser {
        guard let user = Self.adminUser(try await admin("GET", ["v2", "users", userId])) else {
            throw RoomToolError.unavailable
        }
        return user
    }

    public func adminCreateUser(name: String, displayName: String, password: String, isAdmin: Bool) async throws -> AdminUser {
        guard let own = userId(), let colon = own.firstIndex(of: ":") else { throw RoomToolError.unavailable }
        guard name.wholeMatch(of: /[a-z0-9._=\/+\-]+/) != nil else {
            throw AdminError(errorDescription: "A username has small letters, digits and . _ = - / + only.")
        }
        let id = "@\(name)\(own[colon...])"
        // The same request changes a user that exists, password included.
        // The API has none that only creates, and Tuwunel does not say which it
        // did: a name taken in the instant after this look is not noticed.
        do {
            _ = try await admin("GET", ["v2", "users", id])
            throw AdminError(errorDescription: "\(id) exists already.")
        } catch let error as MatrixHTTPError where error.status == 404 {}
        var body: [String: Any] = ["password": password, "admin": isAdmin]
        if !displayName.isEmpty { body["displayname"] = displayName }
        _ = try await admin("PUT", ["v2", "users", id], body: body)
        return try await adminUser(id)
    }

    public func adminSet(_ userId: String, isAdmin: Bool) async throws {
        _ = try await admin("PUT", ["v2", "users", try other(userId)], body: ["admin": isAdmin])
    }

    public func adminSet(_ userId: String, isLocked: Bool) async throws {
        _ = try await admin("PUT", ["v2", "users", try other(userId)], body: ["locked": isLocked])
    }

    public func adminSet(_ userId: String, isSuspended: Bool) async throws {
        _ = try await admin("PUT", ["v1", "suspend", try other(userId)], body: ["suspend": isSuspended])
    }

    public func adminResetPassword(_ userId: String, to password: String, signOut: Bool) async throws {
        _ = try await admin(
            "POST", ["v1", "reset_password", try other(userId)], body: ["new_password": password, "logout_devices": signOut]
        )
    }

    public func adminDeactivate(_ userId: String, erase: Bool) async throws {
        _ = try await admin("POST", ["v1", "deactivate", try other(userId)], body: ["erase": erase])
    }

    public func adminDevices(_ userId: String) async throws -> [AdminDevice] {
        let json = try await admin("GET", ["v2", "users", userId, "devices"])
        return (json["devices"] as? [[String: Any]] ?? []).compactMap { device in
            guard let id = device["device_id"] as? String else { return nil }
            return AdminDevice(
                id: id, name: device["display_name"] as? String, lastSeen: Self.date(device["last_seen_ts"]),
                address: device["last_seen_ip"] as? String
            )
        }
    }

    public func adminSignOut(_ userId: String, device: String) async throws {
        _ = try await admin("DELETE", ["v2", "users", try other(userId), "devices", device])
    }

    /// One's own account has its own screens, and an administrator who locks
    /// or demotes themselves may leave the server with none.
    private func other(_ userId: String) throws -> String {
        guard userId != self.userId() else {
            throw AdminError(errorDescription: "You cannot do this to your own account here.")
        }
        return userId
    }

    // MARK: Rooms

    public func adminRooms(search: String, from: String?) async throws -> AdminPage<AdminRoom> {
        var query = ["limit": String(AdminPage<AdminRoom>.size), "order_by": "name"]
        if !search.isEmpty { query["search_term"] = search }
        query["from"] = from
        let json = try await admin("GET", ["v1", "rooms"], query: query)
        return AdminPage(
            items: (json["rooms"] as? [[String: Any]] ?? []).compactMap(Self.adminRoom),
            next: Self.text(json["next_batch"]), total: json["total_rooms"] as? Int
        )
    }

    public func adminIsBlocked(roomId: String) async throws -> Bool {
        Self.flag(try await admin("GET", ["v1", "rooms", roomId, "block"])["block"])
    }

    public func adminBlock(roomId: String, _ isBlocked: Bool) async throws {
        _ = try await admin("PUT", ["v1", "rooms", roomId, "block"], body: ["block": isBlocked])
    }

    /// Gives this account the highest power level someone local can pass on.
    public func adminTakeOver(roomId: String) async throws {
        guard let own = userId() else { throw RoomToolError.unavailable }
        _ = try await admin("POST", ["v1", "rooms", roomId, "make_room_admin"], body: ["user_id": own])
    }

    /// Removes everyone local and the room's history from the server. Returns
    /// when the server is done, or gives up watching after a few minutes.
    public func adminDelete(roomId: String, block: Bool) async throws {
        let json = try await admin("DELETE", ["v2", "rooms", roomId], body: ["block": block, "purge": true])
        guard let id = json["delete_id"] as? String else { return }
        for attempt in 0..<60 {
            try await Task.sleep(for: .seconds(attempt < 10 ? 1 : 3))
            let status = try await admin("GET", ["v2", "rooms", "delete_status", id])
            switch status["status"] as? String {
            case "complete": return
            case "failed":
                throw AdminError(errorDescription: status["error"] as? String ?? "The server could not delete the room.")
            case nil: throw RoomToolError.unavailable
            default: continue
            }
        }
        throw AdminError(errorDescription: "The server is still deleting this room. Look again later.")
    }

    // MARK: Registration tokens

    public func adminTokens() async throws -> [AdminToken] {
        let json = try await admin("GET", ["v1", "registration_tokens"])
        return (json["registration_tokens"] as? [[String: Any]] ?? []).compactMap(Self.adminToken)
    }

    public func adminCreateToken(uses: Int?, expiresAt: Date?) async throws {
        var body: [String: Any] = [:]
        body["uses_allowed"] = uses
        body["expiry_time"] = expiresAt.map { Int($0.timeIntervalSince1970 * 1000) }
        _ = try await admin("POST", ["v1", "registration_tokens", "new"], body: body)
    }

    public func adminDelete(token: String) async throws {
        _ = try await admin("DELETE", ["v1", "registration_tokens", token])
    }

    // MARK: Reading answers

    static func adminUser(_ json: [String: Any]) -> AdminUser? {
        guard let id = json["name"] as? String else { return nil }
        // Seconds in one answer, milliseconds in another.
        let created = (json["creation_ts"] as? NSNumber)?.doubleValue
        return AdminUser(
            id: id, displayName: json["displayname"] as? String, isAdmin: flag(json["admin"]),
            isDeactivated: flag(json["deactivated"]), isLocked: flag(json["locked"]), isSuspended: flag(json["suspended"]),
            createdAt: created.map { Date(timeIntervalSince1970: $0 > 100_000_000_000 ? $0 / 1000 : $0) }
        )
    }

    static func adminRoom(_ json: [String: Any]) -> AdminRoom? {
        guard let id = json["room_id"] as? String else { return nil }
        return AdminRoom(
            id: id, name: json["name"] as? String, alias: json["canonical_alias"] as? String,
            members: json["joined_members"] as? Int ?? 0, localMembers: json["joined_local_members"] as? Int ?? 0,
            isEncrypted: json["encryption"] as? String != nil, isPublic: flag(json["public"]), creator: json["creator"] as? String
        )
    }

    static func adminToken(_ json: [String: Any]) -> AdminToken? {
        guard let token = json["token"] as? String else { return nil }
        return AdminToken(
            id: token, usesAllowed: json["uses_allowed"] as? Int, completed: json["completed"] as? Int ?? 0,
            expiresAt: date(json["expiry_time"])
        )
    }

    /// A truth value, which some versions write as 0 and 1.
    private static func flag(_ value: Any?) -> Bool { (value as? NSNumber)?.boolValue ?? false }

    /// A page's start, which is a string for users and a number for rooms.
    private static func text(_ value: Any?) -> String? { value as? String ?? (value as? NSNumber)?.stringValue }

    private static func date(_ milliseconds: Any?) -> Date? {
        (milliseconds as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
    }
}
