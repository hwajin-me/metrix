// ServerAdmin.swift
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

    public func adminUsers(search: String, from: String?, deactivated: Bool? = nil, adminsOnly: Bool = false) async throws -> AdminPage<AdminUser> {
        var query = ["limit": String(AdminPage<AdminUser>.size), "deactivated": String(deactivated ?? true), "locked": "true", "guests": "false"]
        if !search.isEmpty { query["name"] = search }
        query["from"] = from
        if adminsOnly { query["admins"] = "true" }
        let json: [String: Any]
        do {
            // Only v3 interprets true as exclusively deactivated.
            json = try await admin("GET", [deactivated == true ? "v3" : "v2", "users"], query: query)
        } catch let error as MatrixHTTPError where deactivated == true && [404, 405].contains(error.status) {
            json = try await admin("GET", ["v2", "users"], query: query)
        }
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
            createdAt: created.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 > 100_000_000_000 ? $0 / 1000 : $0) : nil }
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

// Only known admin operations can be addressed. Path values remain individual MatrixHTTP segments.
public nonisolated struct AdminOperation: Identifiable, Sendable {
    public let title: String
    public let method: String
    public let route: String
    public let example: String
    public let extended: Bool
    public var id: String { method + " " + route + (extended ? " ext" : "") }
    public var fields: [String] { route.components(separatedBy: "/").filter { $0.hasPrefix(":") } }

    private init(_ title: String, _ route: String, _ method: String = "GET", _ example: String = "{}", extended: Bool = false) {
        self.title = title
        self.method = method
        self.route = route
        self.example = example
        self.extended = extended
    }

    func path(_ values: [String: String]) throws -> [String] {
        try route.components(separatedBy: "/").map { part in
            guard part.hasPrefix(":") else { return part }
            guard let value = values[part]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty, value != ".", value != "..", !value.contains("/") else {
                throw AdminError(errorDescription: "Check the value for " + part)
            }
            return value
        }
    }

    public var queryExample: String {
        switch route {
        case "v1/username_available": #"{"username":""}"#
        case "v1/rooms/:room_id/timestamp_to_event": #"{"ts":"","dir":"f"}"#
        case "v1/media/delete", "v1/purge_media_cache": #"{"before_ts":""}"#
        default: "{}"
        }
    }

    public static let all: [Self] = [
        .init("Scheduled tasks", "v1/scheduled_tasks"),
        .init("Federation destinations", "v1/federation/destinations"),
        .init("Destination details", "v1/federation/destinations/:destination"),
        .init("Destination rooms", "v1/federation/destinations/:destination/rooms"),
        .init("Reset federation connection", "v1/federation/destinations/:destination/reset_connection", "POST"),
        .init("Send server notice", "v1/send_server_notice", "POST", #"{"user_id":"","content":{"msgtype":"m.text","body":""}}"#),
        .init("Send notice with transaction ID", "v1/send_server_notice/:txn_id", "PUT", #"{"user_id":"","content":{"msgtype":"m.text","body":""}}"#),
        .init("Username availability", "v1/username_available"),
        .init("Look up email or phone", "v1/threepid/:medium/users/:address"),
        .init("Administrator status", "v1/users/:user_id/admin"),
        .init("Joined rooms", "v1/users/:user_id/joined_rooms"),
        .init("Memberships", "v1/users/:user_id/memberships"),
        .init("Account data", "v1/users/:user_id/accountdata"),
        .init("Pushers", "v1/users/:user_id/pushers"),
        .init("Connection history", "v1/whois/:user_id"),
        .init("Device details", "v2/users/:user_id/devices/:device_id"),
        .init("Rename device", "v2/users/:user_id/devices/:device_id", "PUT", #"{"display_name":""}"#),
        .init("Create device", "v2/users/:user_id/devices", "POST", #"{"device_id":""}"#),
        .init("Delete selected devices", "v2/users/:user_id/delete_devices", "POST", #"{"devices":[]}"#),
        .init("Redact user messages", "v1/user/:user_id/redact", "POST", #"{"rooms":["!room:example.org"],"reason":""}"#),
        .init("Redaction status", "v1/user/redact_status/:redact_id"),
        .init("Room details", "v1/rooms/:room_id"),
        .init("Room state", "v1/rooms/:room_id/state"),
        .init("Room hierarchy", "v1/rooms/:room_id/hierarchy"),
        .init("Room history", "v1/rooms/:room_id/messages"),
        .init("Event context", "v1/rooms/:room_id/context/:event_id"),
        .init("Find event by timestamp", "v1/rooms/:room_id/timestamp_to_event"),
        .init("Fetch event", "v1/fetch_event/:event_id"),
        .init("Join user to room", "v1/join/:room_id_or_alias", "POST", #"{"user_id":""}"#),
        .init("Shut down room immediately", "v1/rooms/:room_id", "DELETE", #"{"block":false,"purge":false}"#),
        .init("Room deletion status", "v2/rooms/:room_id/delete_status"),
        .init("Deletion job", "v2/rooms/delete_status/:delete_id"),
        .init("Forward extremities", "v1/rooms/:room_id_or_alias/forward_extremities"),
        .init("Clear forward extremities", "v1/rooms/:room_id_or_alias/forward_extremities", "DELETE"),
        .init("Purge history by time", "v1/purge_history/:room_id", "POST", #"{"purge_up_to_ts":0}"#),
        .init("Purge history before event", "v1/purge_history/:room_id/:event_id", "POST"),
        .init("History purge status", "v1/purge_history_status/:purge_id"),
        .init("Media statistics", "v1/statistics/users/media"),
        .init("Media details", "v1/media/:server_name/:media_id"),
        .init("Room media", "v1/room/:room_id/media"),
        .init("User media", "v1/users/:user_id/media"),
        .init("Delete user media", "v1/users/:user_id/media", "DELETE"),
        .init("Delete media by age and size", "v1/media/delete", "POST"),
        .init("Purge remote media cache", "v1/purge_media_cache", "POST"),
        .init("Registration token details", "v1/registration_tokens/:token"),
        .init("Update registration token", "v1/registration_tokens/:token", "PUT"),
        .init("Registration settings and tokens", "registration_tokens", extended: true),
        .init("Create custom token", "registration_tokens", "POST", #"{"uses_allowed":1}"#, extended: true),
        .init("Edit token limits", "registration_tokens/:token", "PUT", #"{"uses_allowed":1}"#, extended: true),
        .init("Remove custom token", "registration_tokens/:token", "DELETE", extended: true)
    ]
}

extension MatrixService {
    public func runAdminOperation(_ operation: AdminOperation, values: [String: String], query: String, body: String) async throws -> String {
        let path = try operation.path(values)
        let parameters = try JSONDecoder().decode([String: String].self, from: Data(query.utf8))
        var payload: [String: Any]?
        if (operation.method == "DELETE" && body != "{}") || ["POST", "PUT"].contains(operation.method) {
            guard let object = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else {
                throw AdminError(errorDescription: "Enter a JSON object.")
            }
            payload = object
        }
        if operation.method != "GET", let target = values[":user_id"] {
            _ = try other(target.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let response: [String: Any]
        if operation.extended {
            response = try await extAdmin(operation.method, path, query: parameters, body: payload)
        } else {
            response = try await admin(operation.method, path, query: parameters, body: payload)
        }
        let data = try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
}
