import Foundation
import CryptoKit

public nonisolated struct PushAppearance: Codable, Equatable, Sendable {
    public var mute = false
    public var silent = false
    // Missing on older gateways. Preserve absence on unrelated edits.
    public var background: Bool?
    public var hideBadge = false
    public var hidePreview = false
    public var hideIcon = false
    public var hideImage = false
    public var group = false
    public var icon = ""
    public var image = ""
    public init() {}
}

public nonisolated struct PushPreferences: Codable, Equatable, Sendable {
    public var defaults: PushAppearance
    public var bridges: [String: PushAppearance]
    public var spaces: [String: PushAppearance]
    public var rooms: [String: PushAppearance]
    public var devices: [String: PushAppearance]
    public var blocked: [String]
    public var quiet: [Int]?

    public enum LocalAlert: Sendable { case normal, silent, blocked }

    public func localAlert(device: String, room: String, sender: String,
                           spaceIDs: [String], now: Date = .now) -> LocalAlert {
        localPresentation(device: device, room: room, sender: sender, spaceIDs: spaceIDs,
                          bridgeIDs: [], now: now).alert
    }

    public func localPresentation(device: String, room: String, sender: String,
                                  spaceIDs: [String], bridgeIDs: [String]?, now: Date = .now)
        -> (alert: LocalAlert, generic: Bool) {
        if blocked.contains(sender) || (sender.isEmpty && !blocked.isEmpty) { return (.blocked, true) }
        if let quiet, quiet.count == 2 {
            let minute = Int(now.timeIntervalSince1970 / 60) % 1440
            let start = quiet[0], end = quiet[1]
            if start < end ? (start..<end).contains(minute) : (minute >= start || minute < end) {
                return (.blocked, true)
            }
        }
        var result = LocalAlert.normal
        var generic = false
        var rules = [defaults, devices[device], rooms[room]].compactMap { $0 }
        rules += spaceIDs.compactMap { spaces[$0] }
        // A confirmed empty match differs from an unavailable resolver.
        if let bridgeIDs { rules += bridgeIDs.compactMap { bridges[$0] } }
        else { rules += bridges.values }
        for rule in rules {
            if rule.mute || rule.background == true { return (.blocked, true) }
            if rule.silent { result = .silent }
            if rule.hidePreview { generic = true }
        }
        return (result, generic)
    }

    /// Without the server's answer: which bridge the sender is of, as far as
    /// its ID tells. None for an account of another server or of a plain name;
    /// nil when it may be of a bridge the rules know by another name.
    public func likelyBridges(sender: String, owner: String, known: [String]) -> [String]? {
        guard !sender.isEmpty, let colon = owner.firstIndex(of: ":") else { return nil }
        let server = String(owner[owner.index(after: colon)...])
        if let prefix = BridgeFinder.prefix(of: sender, ownServer: server) {
            return known.contains(prefix) ? [prefix] : nil
        }
        let name = sender.lowercased()
        if let bot = known.first(where: { name == "@\($0)bot:\(server)".lowercased() }) { return [bot] }
        return name.hasSuffix("bot:" + server.lowercased()) ? nil : []
    }

    /// Quiet hours are kept in UTC and chosen in the device's own time.
    public static func utcMinute(ofLocal minute: Int, in zone: TimeZone = .current, at date: Date = .now) -> Int {
        ((minute - zone.secondsFromGMT(for: date) / 60) % 1440 + 1440) % 1440
    }

    public func permitsLocalFallback(device: String) -> Bool {
        func unrestricted(_ rule: PushAppearance) -> Bool {
            !rule.mute && !rule.silent && rule.background != true && !rule.hidePreview
        }
        return blocked.isEmpty && quiet == nil && unrestricted(defaults)
            && (devices[device].map(unrestricted) ?? true)
            && bridges.values.allSatisfy(unrestricted) && spaces.values.allSatisfy(unrestricted)
            && rooms.values.allSatisfy(unrestricted)
    }
}

public nonisolated struct PushSnapshot: Codable, Equatable, Sendable {
    public let revision: String
    public var policy: PushPreferences
    public let active: Bool
    public let deliveryReady: Bool?
    public let registeredPushers: [String]?
    public let readyPushers: [String]?

    // Same opaque ID as the gateway. No raw device token in preferences or logs.
    public static func pusherID(app: String, token: String) -> String {
        SHA256.hash(data: Data((app + "\0" + token).utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
    }
    public let device: String
    public let bridgeIds: [String]
}

extension MatrixService {
    public func notificationBridges(owner: String, event: String, sender: String, revision: String) async throws -> [String] {
        guard userId() == owner else { throw RoomToolError.unavailable }
        return try await http { http in
            guard self.userId() == owner else { throw RoomToolError.unavailable }
            let result = try await http.call("POST", ["unstable", "us.myong.metrix", "push", "bridges"],
                                             body: ["event_id": event])
            guard result["sender"] as? String == sender, result["revision"] as? String == revision,
                  let ids = result["bridge_ids"] as? [String] else { throw RoomToolError.unavailable }
            return ids
        }
    }


    /// Only the account associated with this session can be edited.
    public func pushPreferences(owner: String, saving snapshot: PushSnapshot? = nil, compact: Bool = false) async throws -> PushSnapshot {
        guard userId() == owner else { throw RoomToolError.unavailable }
        return try await http { http in
            guard self.userId() == owner else { throw RoomToolError.unavailable }
            var body: [String: Any]?
            if let snapshot {
                let encoder = JSONEncoder()
                encoder.keyEncodingStrategy = .convertToSnakeCase
                body = ["revision": snapshot.revision,
                        "policy": try JSONSerialization.jsonObject(with: encoder.encode(snapshot.policy))]
            }
            let query = compact && snapshot == nil ? [URLQueryItem(name: "compact", value: "true")] : []
            guard case .ok(let result) = try await http.send(snapshot == nil ? "GET" : "PUT",
                ["unstable", "us.myong.metrix", "push"], query: query, body: body)
            else { throw RoomToolError.unavailable }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(PushSnapshot.self, from: JSONSerialization.data(withJSONObject: result))
        }
    }

    /// Whether the homeserver has the push gateway. One that has none would
    /// only be handed a device token it cannot use.
    public func hasPushGateway(owner: String) async throws -> Bool {
        do {
            _ = try await pushPreferences(owner: owner, compact: true)
            return true
        } catch where Self.lacksPushRules(error) {
            return false
        }
    }

    nonisolated public static func lacksPushRules(_ error: any Error) -> Bool {
        guard let error = error as? MatrixHTTPError else { return false }
        return error.code == "M_UNRECOGNIZED" || [404, 405, 501].contains(error.status)
    }

    public func uploadPushArtwork(_ data: Data, mimeType: String, owner: String) async throws -> String {
        guard userId() == owner, let client = currentClient, data.count <= 2_097_152,
              ["image/jpeg", "image/png"].contains(mimeType) else { throw RoomToolError.unavailable }
        return try await client.uploadMedia(mimeType: mimeType, data: data, progressWatcher: nil)
    }
}
