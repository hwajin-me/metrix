import Foundation
import CryptoKit

/// Device-local references only. Neither display names nor the address book are
/// copied to shared defaults. A push must match the decrypted event's identity.
nonisolated struct NotificationContactIndex: Codable, Equatable, Sendable {
    struct Link: Codable, Equatable, Sendable {
        let sender: String
        let identifier: String
    }

    let owner: String
    init(owner: String) { self.owner = owner }
    var trustedServer: String?
    private var matrixLinks: [String: String] = [:]
    var directRooms: [String: Link] = [:]
    // Only verified sender IDs may be reused between groups, and only under
    // identical field permissions. A manual room link never enters this table.
    var groupRules: [String: Int] = [:]
    var members: [Int: [String: String]] = [:]

    private func key(_ id: String) -> String {
        Data(SHA256.hash(data: Data((owner + "\0" + id).utf8))).base64EncodedString()
    }

    mutating func includeMatrixLinks(_ links: [String: String]) {
        guard groupRules.values.contains(where: { !ContactLinkFields(rawValue: $0).isDisjoint(with: .matrixIDs) }) else { return }
        for (id, reference) in links where id != owner { matrixLinks[key(id)] = reference }
    }

    func identifier(owner: String, room: String, sender: String, direct: Bool) -> String? {
        guard !owner.isEmpty, self.owner == owner, !room.isEmpty, !sender.isEmpty, sender != owner else { return nil }
        if direct {
            guard let link = directRooms[room], link.sender == sender, !link.identifier.isEmpty else { return nil }
            return link.identifier
        }
        guard let rule = groupRules[room] else { return nil }
        if let id = members[rule]?[sender], !id.isEmpty { return id }
        guard !ContactLinkFields(rawValue: rule).isDisjoint(with: .matrixIDs),
              let identity = ContactMatcher.matrixID(sender) else { return nil }
        return matrixLinks[key(identity)]
    }

    /// A targeted lookup is allowed only for the authenticated event sender,
    /// on the explicitly trusted homeserver, within this group's field policy.
    struct BridgeQuery: Equatable, Sendable {
        let phone: String?
        let email: String?
    }

    func bridgeQuery(owner: String, room: String, sender: String, direct: Bool) -> BridgeQuery? {
        guard !direct, self.owner == owner, !owner.isEmpty, sender != owner, sender.hasPrefix("@"),
              let server = trustedServer, !server.isEmpty, let colon = sender.firstIndex(of: ":"),
              sender[sender.index(after: colon)...].lowercased() == server.lowercased(),
              let raw = groupRules[room], let bridge = BridgeAddress(sender) else { return nil }
        let allowed = ContactLinkFields(rawValue: raw)
        let phone = allowed.contains(.phoneNumbers) && !bridge.display.contains("@") ? bridge.display : nil
        let email = allowed.contains(.emailAddresses) && bridge.address.contains("@") ? bridge.address : nil
        guard phone != nil || email != nil else { return nil }
        return BridgeQuery(phone: phone, email: email)
    }

    private static let key = "notifications.contactLinks.v1"

    static func save(_ index: Self?, in defaults: UserDefaults?) {
        guard let defaults else { return }
        guard let index, !index.directRooms.isEmpty || !index.groupRules.isEmpty,
              let data = try? PropertyListEncoder().encode(index) else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(data, forKey: key)
    }

    static func load(from defaults: UserDefaults?) -> Self? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? PropertyListDecoder().decode(Self.self, from: data)
    }
}
