// TuwunelExtensions.swift
//
// The extensions of tuwunel-ext, as its crates/ext_admin_api serves them: one's
// own server-managed encryption, and what its administrators get beyond the
// Synapse Admin API. A server without them answers 404 and nothing shows.
//
// Not here: what takes an application service's token only, and opening a
// session as someone else.

import Foundation
import MatrixRustSDK
import RelayInterface

/// Who holds a user's encryption keys.
public nonisolated struct ManagedEncryption: Sendable, Equatable {
    public enum State: String, Sendable {
        case unprovisioned
        case serverManaged = "server_managed"
        case userManaged = "user_managed"
    }

    public let state: State
    public let backupVersion: String?
    public let provisionedAt: Date?
    /// For administrators only.
    public let sessions: Int?
    public let decryptedEvents: Int?
}

public nonisolated struct RecoverySummary: Sendable, Equatable {
    public let storedSecrets: [String]
    public let hasDefaultKey: Bool
    public let backups: Int
    public let hasCrossSigning: Bool
}

public nonisolated struct ProfileSource: Sendable, Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let value: String?
}

/// Where a bridged person's name or picture comes from.
public nonisolated struct ProfileField: Sendable, Identifiable, Equatable {
    public let id: String
    public let effective: String?
    public let published: String?
    public let isLocked: Bool
    public let sources: [ProfileSource]
}

public nonisolated struct RoomSettings: Sendable, Equatable {
    public var name = ""
    public var topic = ""
    public var canonicalAlias = ""
    public var joinRule = ""
    public var historyVisibility = ""
    public var guestAccess = ""
    public var isPublic = false
    public var isFederationDisabled = false
    public var aliases: [String] = []
    public var isAdminJoined = false

    public static let empty = RoomSettings()

    /// These settings with only what differs from `old` kept, over `new`.
    public func rebased(from old: RoomSettings, onto new: RoomSettings) -> RoomSettings {
        var result = new
        func keep<Value: Equatable>(_ field: WritableKeyPath<RoomSettings, Value>) {
            if self[keyPath: field] != old[keyPath: field] { result[keyPath: field] = self[keyPath: field] }
        }
        keep(\.name)
        keep(\.topic)
        keep(\.canonicalAlias)
        keep(\.joinRule)
        keep(\.historyVisibility)
        keep(\.guestAccess)
        keep(\.isPublic)
        keep(\.isFederationDisabled)
        return result
    }
}

public nonisolated struct AdminEvent: Sendable, Identifiable {
    public let id: String
    public let roomId: String?
    public let sender: String
    public let type: String
    public let date: Date?
    public let text: String
    public let isRedacted: Bool
}

public nonisolated struct AdminEventPage: Sendable {
    public let events: [AdminEvent]
    public let next: String?
    /// Encrypted ones the server left out.
    public let skipped: Int
}

public nonisolated struct AdminMedia: Sendable, Identifiable, Hashable {
    public let id: String
    public let server: String
    public let mediaId: String
    public let type: String?
    public let name: String?
    public let size: Int?
    public let uploader: String?
    public let date: Date?
}

public nonisolated struct SearchIndexStatus: Sendable, Equatable {
    public let isConfigured: Bool
    public let state: String
    public let needsReindex: Bool
    public let error: String?
}

public nonisolated struct ImpersonationSession: Sendable, Identifiable {
    public var id: String { userId + deviceId }
    public let userId: String
    public let deviceId: String
    public let name: String?
    public let lastSeen: Date?
}

public nonisolated enum AdminMemberAction: String, Sendable {
    case kick, ban, unban
}

extension MatrixService {
    private func ext(
        _ method: String, _ path: [String], query: [String: String] = [:], body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        try await http {
            var http = $0
            http.root = "/_tuwunel/ext/"
            let items = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            guard case .ok(let json) = try await http.send(method, path, query: items, body: body) else {
                throw MatrixHTTPError(status: 401, code: "M_UNAUTHORIZED", message: "")
            }
            return json
        }
    }

    func extAdmin(
        _ method: String, _ path: [String], query: [String: String] = [:], body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        try await ext(method, ["admin", "v1"] + path, query: query, body: body)
    }

    // MARK: One's own account

    /// Nil when the server does not manage encryption, or is not a Tuwunel
    /// with these extensions.
    public func managedEncryption() async -> ManagedEncryption? {
        (try? await ext("GET", ["user", "v1", "e2ee"])).flatMap(Self.managedEncryption)
    }

    public func managedRecoveryKey() async throws -> String {
        try Self.key(try await ext("POST", ["user", "v1", "e2ee", "recovery_key"]))
    }

    public func setUpManagedEncryption() async throws {
        _ = try await ext("POST", ["user", "v1", "e2ee", "provision"])
    }

    /// Verifies this session with the key the server keeps, as typing it in would.
    public func recoverWithManagedKey() async throws {
        guard let client = currentClient else { throw RoomToolError.unavailable }
        try await client.encryption().recover(recoveryKey: try await managedRecoveryKey())
    }

    /// Whether the server takes encryption out of new rooms, which clients
    /// learn from its well-known file (`io.element.e2ee`). A room would be
    /// made without it even when asked for.
    public func serverDisablesEncryption() async -> Bool {
        guard let userId = userId(), let colon = userId.firstIndex(of: ":"),
              let url = URL(string: "https://\(userId[userId.index(after: colon)...])/.well-known/matrix/client"),
              let json = try? await MatrixHTTP.document(at: url) else { return false }
        return Self.disablesEncryption(json)
    }

    static func disablesEncryption(_ wellKnown: [String: Any]) -> Bool {
        (wellKnown["io.element.e2ee"] as? [String: Any])?["force_disable"] as? Bool ?? false
    }

    /// For settings that follow the person to another device.
    public func knownAccount() -> (userId: String, homeserver: String)? {
        guard let session = try? currentClient?.session() else { return nil }
        return (session.userId, session.homeserverUrl)
    }

    // MARK: Administration

    /// Whether the server has the extensions, for someone who administers it.
    public func hasAdminExtensions() async -> Bool {
        (try? await extAdmin("GET", ["e2ee", "settings"])) != nil
    }

    public func adminManagesEncryption() async throws -> Bool {
        try await extAdmin("GET", ["e2ee", "settings"])["mode"] as? String == "server_managed"
    }

    public func adminEncryption(_ userId: String) async throws -> ManagedEncryption? {
        Self.managedEncryption(try await extAdmin("GET", ["users", userId, "e2ee"]))
    }

    /// - Parameter force: Replaces keys the user made themselves, for good.
    public func adminProvision(_ userId: String, force: Bool) async throws {
        _ = try await extAdmin("POST", ["users", userId, "e2ee", "provision"], body: ["force": force])
    }

    public func adminProvisionAll() async throws -> (provisioned: Int, skipped: Int, failed: Int) {
        let json = try await extAdmin("POST", ["e2ee", "provision_all"])
        return (json["provisioned"] as? Int ?? 0, json["skipped"] as? Int ?? 0, json["failed"] as? Int ?? 0)
    }

    public func adminRecoveryKey(_ userId: String) async throws -> String {
        try Self.key(try await extAdmin("POST", ["users", userId, "e2ee", "recovery_key"]))
    }

    public func adminRotateRecoveryKey(_ userId: String) async throws {
        _ = try await extAdmin("POST", ["users", userId, "e2ee", "rotate"])
    }

    public func adminRecovery(_ userId: String) async throws -> RecoverySummary {
        Self.recoverySummary(try await extAdmin("GET", ["users", userId, "recovery"]))
    }

    /// Clears secret storage, key backups and cross-signing, so the user can
    /// set them up anew.
    public func adminDeleteRecovery(_ userId: String) async throws {
        _ = try await extAdmin("DELETE", ["users", userId, "recovery"])
    }

    public func adminSignOutEverywhere(_ userId: String) async throws {
        _ = try await extAdmin("DELETE", ["users", try notSelf(userId), "devices"])
    }

    /// Deactivates and erases the account with all its data. No way back.
    public func adminHardDelete(_ userId: String) async throws {
        _ = try await extAdmin("DELETE", ["users", try notSelf(userId), "hard_delete"])
    }

    /// - Parameter content: A JSON object, or nil to remove the entry.
    public func adminSetAccountData(_ userId: String, type: String, content: String?) async throws {
        if let content {
            _ = try await extAdmin("PUT", ["users", userId, "account_data", type], body: try Self.object(content))
        } else {
            _ = try await extAdmin("DELETE", ["users", userId, "account_data", type])
        }
    }

    public func adminImpersonations() async throws -> [ImpersonationSession] {
        let json = try await extAdmin("GET", ["impersonate", "sessions"])
        return (json["sessions"] as? [[String: Any]] ?? []).compactMap { item in
            guard let user = item["user_id"] as? String, let device = item["device_id"] as? String else { return nil }
            return ImpersonationSession(
                userId: user, deviceId: device, name: item["display_name"] as? String, lastSeen: Self.time(item["last_seen_ts"])
            )
        }
    }

    public func adminClose(_ session: ImpersonationSession) async throws {
        _ = try await extAdmin("DELETE", ["users", session.userId, "impersonate", session.deviceId])
    }

    // MARK: Profile sources

    /// Nil when the server does not keep them.
    public func adminProfile(_ userId: String) async throws -> [ProfileField]? {
        Self.profileFields(try await extAdmin("GET", ["users", userId, "profile_sources"]))
    }

    /// - Parameter value: Nil takes the administrator's value away.
    public func adminSetProfile(_ userId: String, field: String, value: String?) async throws {
        let path = ["users", userId, "profile_sources", field, "manual"]
        if let value {
            _ = try await extAdmin("PUT", path, body: ["value": value])
        } else {
            _ = try await extAdmin("DELETE", path)
        }
    }

    /// Locks to the value shown now, or unlocks.
    public func adminLockProfile(_ userId: String, field: String, _ isLocked: Bool) async throws {
        let path = ["users", userId, "profile_sources", field, "lock"]
        _ = isLocked ? try await extAdmin("PUT", path, body: [:]) : try await extAdmin("DELETE", path)
    }

    public func adminRemoveProfileSource(_ userId: String, field: String, source: String) async throws {
        _ = try await extAdmin("DELETE", ["users", userId, "profile_sources", field, "sources", source])
    }

    public func adminResolveProfile(_ userId: String) async throws {
        _ = try await extAdmin("POST", ["users", userId, "profile_sources", "resolve"])
    }

    // MARK: Rooms

    /// The rooms two people talk in, however they came to be.
    public func adminDirectRooms() async throws -> Set<String> {
        let json = try await extAdmin("GET", ["rooms", "direct"])
        return Set((json["rooms"] as? [[String: Any]] ?? []).compactMap { $0["room_id"] as? String })
    }

    public func adminSettings(roomId: String) async throws -> RoomSettings {
        Self.roomSettings(try await extAdmin("GET", ["rooms", roomId, "ext_meta"]))
    }

    /// Sends what differs only. The server joins the administrator to the room
    /// to do it, when they are not in it yet.
    public func adminChange(roomId: String, from old: RoomSettings, to new: RoomSettings) async throws -> RoomSettings {
        let body = Self.changes(from: old, to: new)
        guard !body.isEmpty else { return old }
        return Self.roomSettings(try await extAdmin("PUT", ["rooms", roomId, "settings"], body: body))
    }

    public func adminAddAlias(_ alias: String, roomId: String) async throws {
        _ = try await extAdmin("POST", ["rooms", roomId, "aliases"], body: ["alias": alias])
    }

    public func adminRemoveAlias(_ alias: String, roomId: String) async throws {
        _ = try await extAdmin("DELETE", ["rooms", roomId, "aliases", alias])
    }

    public func adminMembers(roomId: String) async throws -> [String] {
        try await http {
            var http = $0
            http.root = "/_synapse/admin/"
            return try await http.call("GET", ["v1", "rooms", roomId, "members"])["members"] as? [String] ?? []
        }
    }

    public func adminAct(_ action: AdminMemberAction, on userId: String, roomId: String, reason: String) async throws {
        var body: [String: Any] = [:]
        if !reason.isEmpty { body["reason"] = reason }
        _ = try await extAdmin("POST", ["rooms", roomId, "members", try notSelf(userId), action.rawValue], body: body)
    }

    public func adminSendState(roomId: String, type: String, key: String, content: String) async throws {
        let path = ["rooms", roomId, "state", type] + (key.isEmpty ? [] : [key])
        _ = try await extAdmin("PUT", path, body: ["content": try Self.object(content)])
    }

    public func adminMessages(roomId: String, from: String?) async throws -> AdminEventPage {
        var query = ["limit": "50"]
        query["from"] = from
        return Self.eventPage(try await extAdmin("GET", ["rooms", roomId, "messages"], query: query))
    }

    /// Those of an encrypted room the server has keys for.
    public func adminDecryptedMessages(roomId: String, from: String?) async throws -> AdminEventPage {
        var query = ["limit": "50"]
        query["from"] = from
        return Self.eventPage(try await extAdmin("GET", ["rooms", roomId, "e2ee", "events"], query: query))
    }

    /// Decrypts the whole room with the keys there are by now.
    public func adminDecrypt(roomId: String) async throws -> (decrypted: Int, missingKeys: Int) {
        var from: String?
        var decrypted = 0, missing = 0
        repeat {
            let json = try await extAdmin(
                "POST", ["rooms", roomId, "e2ee", "decrypt"], query: from.map { ["from": $0] } ?? [:]
            )
            let decryptedCount = json["decrypted"] as? Int ?? 0
            let missingCount = json["missing_keys"] as? Int ?? 0
            let decryptedSum = decrypted.addingReportingOverflow(decryptedCount)
            let missingSum = missing.addingReportingOverflow(missingCount)
            guard decryptedCount >= 0, missingCount >= 0,
                  !decryptedSum.overflow, !missingSum.overflow else { throw RoomToolError.unavailable }
            decrypted = decryptedSum.partialValue
            missing = missingSum.partialValue
            let next = Self.string(json["next"])
            guard next != from else { break }
            from = next
            try Task.checkCancellation()
        } while from != nil
        return (decrypted, missing)
    }

    /// Redacts the event, or, where this account may not, removes it on this
    /// server only.
    public func adminDelete(event eventId: String, roomId: String) async throws {
        _ = try await extAdmin("DELETE", ["rooms", roomId, "events", eventId])
    }

    // MARK: Search and media

    public func adminSearchStatus() async throws -> SearchIndexStatus {
        let json = try await extAdmin("GET", ["search", "status"])
        let reindex = json["reindex"] as? [String: Any]
        return SearchIndexStatus(
            isConfigured: json["configured"] as? Bool ?? false, state: reindex?["state"] as? String ?? "idle",
            needsReindex: json["reindex_required"] as? Bool ?? false, error: reindex?["error"] as? String
        )
    }

    public func adminReindex() async throws {
        _ = try await extAdmin("POST", ["search", "reindex"], body: [:])
    }

    public func adminSearch(_ text: String, from: String?) async throws -> AdminEventPage {
        var query = ["q": text, "limit": "50"]
        query["offset"] = from
        let json = try await extAdmin("GET", ["search", "messages"], query: query)
        let page = Self.eventPage(json)
        return AdminEventPage(
            events: page.events, next: json["has_more"] as? Bool == true ? Self.string(json["next_offset"]) : nil, skipped: 0
        )
    }

    public func adminMedia(search: String, from: String?) async throws -> AdminPage<AdminMedia> {
        guard let start = Int(from ?? "0"), start >= 0 else { throw RoomToolError.unavailable }
        var query = ["from": String(start), "limit": "50"]
        if !search.isEmpty { query["q"] = search }
        let json = try await extAdmin("GET", ["media"], query: query)
        let rows = json["media"] as? [[String: Any]] ?? []
        let total = json["total"] as? Int
        let sum = start.addingReportingOverflow(rows.count)
        guard !sum.overflow, (total ?? 0) >= 0 else { throw RoomToolError.unavailable }
        let end = sum.partialValue
        return AdminPage(
            items: rows.compactMap(Self.media), next: !rows.isEmpty && end < total ?? 0 ? String(end) : nil, total: total
        )
    }

    public func adminRefreshMedia() async throws {
        _ = try await extAdmin("POST", ["media", "refresh_meta"])
    }

    public func adminDelete(media: AdminMedia) async throws {
        _ = try await http {
            var http = $0
            http.root = "/_synapse/admin/"
            return try await http.call("DELETE", ["v1", "media", media.server, media.mediaId])
        }
    }

    // MARK: Reading answers

    private func notSelf(_ userId: String) throws -> String {
        guard userId != self.userId() else {
            throw AdminError(errorDescription: "You cannot do this to your own account here.")
        }
        return userId
    }

    private static func key(_ json: [String: Any]) throws -> String {
        guard let key = json["recovery_key"] as? String else { throw RoomToolError.unavailable }
        return key
    }

    private static func object(_ text: String) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw AdminError(errorDescription: "That is not a JSON object.")
        }
        return object
    }

    private static func time(_ milliseconds: Any?) -> Date? {
        (milliseconds as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
    }

    private static func string(_ value: Any?) -> String? { value as? String ?? (value as? NSNumber)?.stringValue }

    static func managedEncryption(_ json: [String: Any]) -> ManagedEncryption? {
        guard let state = (json["state"] as? String).flatMap(ManagedEncryption.State.init) else { return nil }
        return ManagedEncryption(
            state: state, backupVersion: string(json["backup_version"]), provisionedAt: time(json["provisioned_at"]),
            sessions: json["sessions"] as? Int, decryptedEvents: json["decrypted_events"] as? Int
        )
    }

    static func recoverySummary(_ json: [String: Any]) -> RecoverySummary {
        let storage = json["secret_storage"] as? [String: Any]
        return RecoverySummary(
            storedSecrets: storage?["stored_secrets"] as? [String] ?? [],
            hasDefaultKey: storage?["default_key"] as? String != nil,
            backups: (json["key_backups"] as? [Any])?.count ?? 0,
            hasCrossSigning: (json["cross_signing"] as? [String: Any])?["has_master"] as? Bool ?? false
        )
    }

    static func profileFields(_ json: [String: Any]) -> [ProfileField]? {
        guard json["enabled"] as? Bool == true, let fields = json["fields"] as? [String: [String: Any]] else { return nil }
        return fields.map { name, field in
            ProfileField(
                id: name, effective: (field["effective"] as? [String: Any])?["value"] as? String,
                published: field["published"] as? String, isLocked: field["lock"] is [String: Any],
                sources: (field["candidates"] as? [[String: Any]] ?? []).compactMap { source in
                    (source["source"] as? String).map { ProfileSource(name: $0, value: source["value"] as? String) }
                }
            )
        }.sorted { $0.id > $1.id }
    }

    static func roomSettings(_ json: [String: Any]) -> RoomSettings {
        func text(_ key: String) -> String { json[key] as? String ?? "" }
        return RoomSettings(
            name: text("name"), topic: text("topic"), canonicalAlias: text("canonical_alias"), joinRule: text("join_rule"),
            historyVisibility: text("history_visibility"), guestAccess: text("guest_access"),
            isPublic: json["public"] as? Bool ?? false, isFederationDisabled: json["federation_disabled"] as? Bool ?? false,
            aliases: json["local_aliases"] as? [String] ?? [], isAdminJoined: json["admin_joined"] as? Bool ?? false
        )
    }

    static func changes(from old: RoomSettings, to new: RoomSettings) -> [String: Any] {
        var body: [String: Any] = [:]
        func text(_ key: String, _ path: KeyPath<RoomSettings, String>) {
            if old[keyPath: path] != new[keyPath: path] { body[key] = new[keyPath: path] }
        }
        text("name", \.name)
        text("topic", \.topic)
        text("canonical_alias", \.canonicalAlias)
        text("join_rule", \.joinRule)
        text("history_visibility", \.historyVisibility)
        text("guest_access", \.guestAccess)
        if old.isPublic != new.isPublic { body["public"] = new.isPublic }
        if old.isFederationDisabled != new.isFederationDisabled { body["federation_disabled"] = new.isFederationDisabled }
        return body
    }

    static func eventPage(_ json: [String: Any]) -> AdminEventPage {
        let events = (json["events"] as? [[String: Any]] ?? []).compactMap { event -> AdminEvent? in
            guard let id = event["event_id"] as? String, let sender = event["sender"] as? String else { return nil }
            let content = event["content"] as? [String: Any]
            let type = event["type"] as? String ?? event["event_type"] as? String ?? "m.room.message"
            return AdminEvent(
                id: id, roomId: event["room_id"] as? String, sender: sender, type: type,
                date: time(event["origin_server_ts"]), text: event["body"] as? String ?? content?["body"] as? String ?? type,
                isRedacted: event["redacted"] as? Bool ?? false
            )
        }
        return AdminEventPage(
            events: events, next: string(json["next_token"]) ?? string(json["next"]), skipped: json["encrypted_skipped"] as? Int ?? 0
        )
    }

    static func media(_ json: [String: Any]) -> AdminMedia? {
        guard let mxc = json["mxc"] as? String, let server = json["server_name"] as? String, !server.isEmpty,
              let id = json["media_id"] as? String, !id.isEmpty else { return nil }
        return AdminMedia(
            id: mxc, server: server, mediaId: id, type: json["media_type"] as? String, name: json["upload_name"] as? String,
            size: json["media_length"] as? Int, uploader: json["user_id"] as? String, date: time(json["created_ts"])
        )
    }
}
