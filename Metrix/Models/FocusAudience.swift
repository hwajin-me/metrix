import CryptoKit
import Foundation
import Synchronization

/// One explicit selection. Contact cards are resolved in the editor, never
/// from a push. Neither the address book nor profile names go to the extension.
nonisolated struct FocusAudience: Codable, Equatable, Sendable, Identifiable {
    enum Mode: String, Codable, Sendable { case account, allow, silence }
    var id = UUID().uuidString
    let owner: String
    var name = ""
    var mode = Mode.allow
    var senders = Set<String>()
    var rooms = Set<String>()
    var alerts: MessageAlert.Filter? // Older lists inherit all message types.

    var valid: Bool {
        !owner.isEmpty && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (mode == .account || !senders.isEmpty || !rooms.isEmpty)
    }

    static let activeKey = "notifications.focus.audienceID"
    static let revisionKey = "notifications.focus.audienceRevision"
    static let dataKey = "notifications.focus.audienceData"
    static let suppressed = "metrix.message.outsideAudience"

    static func canonical(_ value: String) -> String {
        guard let colon = value.firstIndex(of: ":") else { return value }
        return String(value[..<colon]) + value[colon...].lowercased()
    }

    private static func token(_ value: String) -> Data {
        Data(SHA256.hash(data: Data(value.utf8)).prefix(16))
    }

    static let directID = "apple-direct-conditions"
    static let matchedKey = "metrixFocusRevision"

    /// Apple's direct conditions narrow a list, or apply independently to the signed-in account.
    struct Conditions: Codable, Equatable, Sendable {
        private let senders: Set<Data>
        private let phrase: String
        private let silence: Bool
        private let invalid: Bool

        init?(senders raw: String?, phrase: String?, silence: Bool) {
            let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.phrase = phrase?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !raw.isEmpty || !self.phrase.isEmpty else { return nil }
            let ids = raw.split(whereSeparator: { $0 == "," || $0.isNewline })
                .map { $0.trimmingCharacters(in: .whitespaces) }
            invalid = (!raw.isEmpty && ids.isEmpty) || ids.contains { id in
                guard id.hasPrefix("@"), let colon = id.firstIndex(of: ":"),
                      colon > id.index(after: id.startIndex), id.index(after: colon) < id.endIndex
                else { return true }
                return id.contains(where: \.isWhitespace)
            }
            senders = Set(ids.map { token(canonical($0)) })
            self.silence = silence
        }

        func allows(sender: String?, body: String?, checked: Bool = false) -> Bool {
            guard !invalid else { return false }
            if !senders.isEmpty {
                guard let sender, !sender.isEmpty else { return false }
                guard senders.contains(token(canonical(sender))) else { return silence }
            }
            if !phrase.isEmpty {
                // A prior check can stand in for redacted text only, never for the sender.
                if checked && body == nil { return true }
                guard let body else { return false }
                if body.utf8.count >= 128 && body.utf8.allSatisfy({ $0 < 128 }) && phrase.utf8.allSatisfy({ $0 < 128 }) {
                    return (body.lowercased().range(of: phrase.lowercased(), options: .literal) != nil) != silence
                }
                return (body.range(of: phrase, options: .caseInsensitive) != nil) != silence
            }
            return !silence
        }
    }

    struct Selection: Codable, Sendable, Equatable {
        let id: String
        private let owner: Data
        private let mode: Mode
        private let people: Set<Data>
        private let rooms: Set<Data>

        private let conditions: Conditions?

        init(_ list: FocusAudience, conditions: Conditions? = nil) {
            self.conditions = conditions
            id = list.id
            owner = token(canonical(list.owner))
            mode = list.mode
            people = Set(list.senders.map { token(canonical($0)) })
            rooms = Set(list.rooms.map { token($0) })
        }

        func allows(owner user: String?, sender: String?, room: String, body: String? = nil, checked: Bool = false) -> Bool {
            guard let user, !user.isEmpty else { return false }
            if id == directID {
                guard conditions != nil else { return false }
            } else if token(canonical(user)) != owner { return false }
            guard matchesList(sender: sender, room: room) else { return false }
            return conditions?.allows(sender: sender, body: body, checked: checked) ?? true
        }

        private func matchesList(sender: String?, room: String) -> Bool {
            if mode == .account { return true }
            let roomMatches = !rooms.isEmpty && rooms.contains(token(room))
            if roomMatches { return mode == .allow }
            guard !people.isEmpty else { return mode == .silence }
            guard let sender, !sender.isEmpty else { return false }
            return people.contains(token(canonical(sender))) == (mode == .allow)
        }
    }

    /// A single immutable snapshot is shared with the notification extension.
    /// Avoid rebuilding two sets on every message.
    private static let cache = Mutex<(String, Selection)?>(nil)

    static func allows(in store: UserDefaults?, owner: String?, sender: String?, room: String, body: String? = nil, checkedRevision: String? = nil) -> Bool {
        guard let store, let id = store.string(forKey: activeKey), !id.isEmpty else { return true }
        guard let revision = store.string(forKey: revisionKey) else { return false }
        let selection = cache.withLock { entry -> Selection? in
            if let (known, value) = entry, known == revision { return value }
            guard let data = store.data(forKey: dataKey),
                  let value = try? PropertyListDecoder().decode(Selection.self, from: data) else { return nil }
            entry = (revision, value)
            return value
        }
        guard let selection, selection.id == id else { return false }
        return selection.allows(owner: owner, sender: sender, room: room, body: body, checked: checkedRevision == revision)
    }

    // The app alone writes snapshots. Re-reading the same system Focus on activation
    // must not hash every sender and decode all membership sets again.
    @MainActor private static var lastWrite: (list: FocusAudience, conditions: Conditions?, revision: String)?
    @MainActor static func activate(id: String?, list: FocusAudience?, in store: UserDefaults?, conditions: Conditions? = nil) {
        guard let store else { return }
        guard let id else {
            lastWrite = nil
            guard store.object(forKey: activeKey) != nil || store.object(forKey: dataKey) != nil
                    || store.object(forKey: revisionKey) != nil else { return }
            store.removeObject(forKey: activeKey)
            store.removeObject(forKey: revisionKey)
            store.removeObject(forKey: dataKey)
            cache.withLock { $0 = nil }
            return
        }
        let source = id == directID && conditions != nil
            ? FocusAudience(id: directID, owner: directID, name: directID, mode: .account) : list
        if let lastWrite, lastWrite.list == source, lastWrite.list.id == id, lastWrite.conditions == conditions,
           store.string(forKey: activeKey) == id, store.string(forKey: revisionKey) == lastWrite.revision,
           store.object(forKey: dataKey) != nil { return }
        lastWrite = nil
        let selection = source.flatMap { $0.id == id && $0.valid ? Selection($0, conditions: conditions) : nil }
        if store.string(forKey: activeKey) == id, let revision = store.string(forKey: revisionKey),
           let source, let selection, let data = store.data(forKey: dataKey),
           (try? PropertyListDecoder().decode(Selection.self, from: data)) == selection {
            lastWrite = (source, conditions, revision)
            return
        }
        store.removeObject(forKey: revisionKey)
        store.set(id, forKey: activeKey)
        if let source, let selection, let data = try? PropertyListEncoder().encode(selection) {
            store.set(data, forKey: dataKey)
            let revision = UUID().uuidString
            store.set(revision, forKey: revisionKey)
            lastWrite = (source, conditions, revision)
        } else {
            // A stale system reference must not silently turn into "all".
            store.removeObject(forKey: dataKey)
            cache.withLock { $0 = nil }
        }
    }
}
