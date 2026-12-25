import CryptoKit
import Foundation

/// The identity key last accepted for each user, kept by Metrix itself.
///
/// The SDK reports replaced identities, but drops a report when it cannot load
/// the member list, which a homeserver can arrange. So live messages compare
/// the keys as well. The first key seen here is accepted, even if the SDK knew
/// another before.
///
/// This narrows the gap without closing it: the keys come from the homeserver,
/// and one that lies at the right moments is not noticed.
@MainActor
final class IdentityPins {
    private let store: UserDefaults
    private let name: String
    private var pins: [String: String]

    init(account: String, store: UserDefaults = .standard) {
        self.store = store
        name = "chat.identities." + Self.hash(account)
        pins = store.dictionary(forKey: name) as? [String: String] ?? [:]
    }

    /// False if another key was accepted before.
    func matches(_ user: String, _ key: String) -> Bool {
        guard let pinned = pins[Self.hash(user)] else {
            accept(user, key)
            return true
        }
        return pinned == key
    }

    func accept(_ user: String, _ key: String) {
        guard pins[Self.hash(user)] != key else { return }
        pins[Self.hash(user)] = key
        store.set(pins, forKey: name)
    }

    private static func hash(_ text: String) -> String { Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString() }
}
