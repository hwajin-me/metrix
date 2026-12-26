import Foundation

nonisolated struct ContactLinkFields: OptionSet, Sendable, Hashable {
    let rawValue: Int
    init(rawValue: Int) { self.rawValue = rawValue }
    static let phoneNumbers = Self(rawValue: 1 << 0)
    static let emailAddresses = Self(rawValue: 1 << 1)
    static let instantMessage = Self(rawValue: 1 << 2)
    static let socialProfiles = Self(rawValue: 1 << 3)
    static let urls = Self(rawValue: 1 << 4)
    /// Whatever field of the card has the person's own label, such as "Matrix".
    static let labelled = Self(rawValue: 1 << 5)
    static let all: Self = [.phoneNumbers, .emailAddresses, .instantMessage, .socialProfiles, .urls, .labelled]
    static let matrixIDs: Self = [.instantMessage, .socialProfiles, .urls, .labelled]
    static func allowed(in spaces: Set<String>, rules: [String: Int]) -> Self {
        spaces.reduce(Self.all) { fields, space in
            fields.intersection(Self(rawValue: rules[space] ?? Self.all.rawValue))
        }
    }

    static let labelKey = "contacts.customLabel"
    static let standardLabel = "Matrix"
    /// The label, or the service, that marks a Matrix ID on a card.
    static func label(in defaults: UserDefaults = .standard) -> String {
        let label = defaults.string(forKey: labelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return label.isEmpty ? standardLabel : label
    }
    static let defaultsKey = "contacts.linkFields"
    static let enabledKey = "contacts.enabled"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard defaults.object(forKey: defaultsKey) != nil else { return .all }
        return Self(rawValue: defaults.integer(forKey: defaultsKey))
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

nonisolated struct ContactRecord: Identifiable, Sendable, Equatable {
    typealias ID = String
    let id: ID
    let displayName: String
    var phones: [String] = []
    var emails: [String] = []
    var matrixIDs: [String] = []
    /// Where on the card each of ``matrixIDs`` stands.
    var matrixFields: [ContactMatrixField] = []
    var hasImage: Bool = false
}

/// A field of a contact's card that holds a Matrix ID.
nonisolated struct ContactMatrixField: Identifiable, Sendable, Hashable {
    enum Kind: String, Sendable { case instantMessage, socialProfile, url, related }
    /// The field's own identifier on the card.
    let id: String
    let kind: Kind
    let matrixID: String

    var title: String {
        switch kind {
        case .instantMessage: "Instant message"
        case .socialProfile: "Social profile"
        case .url: "Web address"
        case .related: "Related name"
        }
    }
}

nonisolated struct ContactPerson: Identifiable, Sendable, Equatable {
    let id: ContactRecord.ID
    let name: String
    let hasImage: Bool
}

/// Only unique keys identify a person. Shared numbers and addresses stay unresolved.
nonisolated struct ContactMatcher: Sendable {
    private var index: [String: Set<ContactRecord.ID>] = [:]
    private let fields: ContactLinkFields

    init(records: [ContactRecord], fields: ContactLinkFields = .all) {
        self.fields = fields
        for record in records {
            if fields.contains(.phoneNumbers) {
                for value in record.phones { add(Self.phoneKeys(value, indexing: true), id: record.id) }
            }
            if fields.contains(.emailAddresses) {
                for value in record.emails {
                    if let email = Self.email(value) { add(["e:" + email], id: record.id) }
                }
            }
            // The directory filters Matrix IDs by their source field before indexing.
            if !fields.intersection(.matrixIDs).isEmpty {
                for value in record.matrixIDs {
                    if let identity = Self.matrixID(value) { add(["m:" + identity], id: record.id) }
                }
            }
        }
    }

    func match(roomName: String?, directUserId: String?, directDisplayName: String?, allowed: ContactLinkFields = .all) -> ContactRecord.ID? {
        var matches: Set<ContactRecord.ID> = []
        for value in [roomName, directUserId, directDisplayName].compactMap({ $0 }) {
            for key in keys(for: value, allowed: allowed) {
                if let ids = index[key] { matches.formUnion(ids) }
            }
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// The one contact whose card holds this Matrix ID, whole.
    func match(matrixID value: String) -> ContactRecord.ID? {
        guard let identity = Self.matrixID(value), let ids = index["m:" + identity], ids.count == 1 else { return nil }
        return ids.first
    }

    /// Only full Matrix IDs, never numbers, mail addresses or display-name suggestions.
    var uniqueMatrixLinks: [String: ContactRecord.ID] {
        guard !fields.isDisjoint(with: .matrixIDs) else { return [:] }
        var result: [String: ContactRecord.ID] = [:]
        for (key, ids) in index where key.hasPrefix("m:") && ids.count == 1 {
            result[String(key.dropFirst(2))] = ids.first
        }
        return result
    }

    private mutating func add(_ keys: [String], id: ContactRecord.ID) {
        for key in keys { index[key, default: []].insert(id) }
    }

    private func keys(for value: String, allowed: ContactLinkFields) -> [String] {
        let fields = self.fields.intersection(allowed)
        var keys: [String] = []
        if !fields.isDisjoint(with: .matrixIDs), let identity = Self.matrixID(value) { keys.append("m:" + identity) }
        let candidate = Self.contactAddress(value)
        if fields.contains(.emailAddresses), let email = Self.email(candidate) { keys.append("e:" + email) }
        if fields.contains(.phoneNumbers) { keys += Self.phoneKeys(candidate, indexing: false) }
        return keys
    }

    private static func contactAddress(_ value: String) -> String {
        // Keep the complete email even when the notification shows just a service number.
        var candidate = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let bridge = BridgeAddress(candidate) { return bridge.address }
        if candidate.hasPrefix("@"), let colon = candidate.firstIndex(of: ":") {
            candidate = String(candidate[candidate.index(after: candidate.startIndex)..<colon])
        } else if let colon = candidate.firstIndex(of: ":"), !candidate.contains("://") {
            candidate = String(candidate[..<colon])
        }
        if candidate.hasPrefix("@") { candidate.removeFirst() }
        if let underscore = candidate.firstIndex(of: "_") {
            let prefix = candidate[..<underscore]
            let remainder = String(candidate[candidate.index(after: underscore)...])
            if !prefix.isEmpty, prefix.allSatisfy({ $0.isLetter }),
               remainder.first?.isNumber == true || remainder.contains("@") || remainder.contains("=40") {
                candidate = remainder
            }
        }
        return candidate.replacingOccurrences(of: "=40", with: "@")
    }

    private static func email(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
              !value.contains(where: { $0.isWhitespace }), !value.contains(":") else { return nil }
        return value
    }

    static func matrixID(_ value: String) -> String? {
        var value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("https://matrix.to/#/") {
            value = String(value.dropFirst("https://matrix.to/#/".count).split(separator: "?", maxSplits: 1).first ?? "")
            value = value.removingPercentEncoding ?? value
        } else if value.lowercased().hasPrefix("matrix:u/") {
            value = "@" + String(value.dropFirst("matrix:u/".count).split(separator: "?", maxSplits: 1).first ?? "")
            value = value.removingPercentEncoding ?? value
        }
        guard value.hasPrefix("@"), let colon = value.firstIndex(of: ":"),
              value.distance(from: value.startIndex, to: colon) > 1,
              value.index(after: colon) < value.endIndex,
              !value.contains(where: { $0.isWhitespace }) else { return nil }
        // Only the server's name is free of case: `@Alice` and `@alice` may
        // be two accounts on an old server.
        return String(value[..<colon]) + value[colon...].lowercased()
    }

    /// The keys of a phone number. Whole numbers are compared, never their
    /// ends alone: two people's numbers may end alike. A number written for
    /// use inside its country ("010…") meets the same number written with
    /// its country code ("+82 10…") through the keys of its national part,
    /// which a number is filed under (`indexing`) in the one form and looked
    /// up under in the other. Two numbers with different country codes so
    /// never meet.
    private static func phoneKeys(_ value: String, indexing: Bool) -> [String] {
        guard value.allSatisfy({ $0.isASCII && ($0.isNumber || "+-(). ".contains($0)) }) else { return [] }
        var digits = value.filter(\.isNumber)
        if digits.hasPrefix("00") { digits.removeFirst(2) }
        guard digits.count >= 7 else { return [] }
        var keys = ["p:" + digits]
        let (national, international) = indexing ? ("n:", "i:") : ("i:", "n:")
        if digits.hasPrefix("0") {
            keys.append(national + digits.dropFirst())
        } else {
            // A country code has one to three digits.
            for length in 1...3 where digits.count - length >= 7 {
                keys.append(international + digits.dropFirst(length))
            }
            // Some countries dial no 0 before a national number.
            if digits.count <= 10, !value.contains("+") { keys.append(national + digits) }
        }
        return keys
    }
}
