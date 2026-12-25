import CryptoKit
import Foundation

/// This device's half of every pairing in one encrypted room.
///
/// It posts a public key and a random secret in an ordinary encrypted room
/// event. The SDK lets only devices signed by their owner's identity read
/// that (`identityBasedStrategy`). Two devices derive their shared key from both
/// key pairs and both secrets, so each proves that it could read the other's
/// event. A homeserver can add an event for a device it made up, but never
/// learns the secret that device would need, so it gains nothing.
///
/// What this does not stop is a member, who can read everyone's secret, working
/// together with the homeserver to pass as another member.
@MainActor
final class ChatKeyring {
    struct Members {
        var joined: Set<String>
        var left: Set<String> = []
    }

    private static let maximumKeysPerUser = 16
    private static let maximumKeys = 1024

    private let room: String
    /// Posts the event, encrypted. False if it could not be sent.
    private let post: (_ content: [String: String]) async -> Bool
    /// Nil when it cannot be told right now.
    private let members: () async -> Members?
    private let clock: () -> ContinuousClock.Instant

    private var privateKey = Curve25519.KeyAgreement.PrivateKey()
    private var secret = ChatKeyring.random()
    private var generation = 0
    /// Everyone who may have read the present secret. Nil until it is posted.
    private var readers: Set<String>?
    private var left: Set<String> = []
    private var posting: Task<Void, Never>?
    private var nextPost: ContinuousClock.Instant
    private var spacing = 3
    private var others: [String: [(key: String, secret: Data)]] = [:]

    /// Called when another device's event arrives.
    var changed: (() -> Void)?

    init(room: String, post: @escaping ([String: String]) async -> Bool, members: @escaping () async -> Members?,
         clock: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.room = room
        self.post = post
        self.members = members
        self.clock = clock
        nextPost = clock()
    }

    private static func random() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    private var publicKey: String { privateKey.publicKey.rawRepresentation.base64EncodedString() }

    /// Starts over, so that whoever read the last secret cannot use it again.
    func renew() {
        generation += 1
        privateKey = .init()
        secret = Self.random()
        readers = nil
        left = []
    }

    /// This device's public key, once its event is posted and as long as
    /// everyone who could read that is still a member.
    func current() async -> String? {
        await posting?.value
        guard let now = await members() else { return nil }
        if let readers {
            if readers.isSubset(of: now.joined), now.left.isSubset(of: left) {
                self.readers = readers.union(now.joined)
                return publicKey
            }
            renew()
        }
        await send(to: now)
        return readers == nil ? nil : publicKey
    }

    /// For a device that could not read the event: it had not joined, had not
    /// signed in, or was not listening.
    func repeatPost() async {
        guard readers != nil, posting == nil, let now = await members() else { return }
        await send(to: now)
    }

    /// At growing intervals, so that nobody can make this fill the room. They
    /// shrink again after a quiet minute.
    private func send(to before: Members) async {
        if let posting { return await posting.value }
        let now = clock()
        guard nextPost <= now else { return }
        if nextPost.duration(to: now) > .seconds(60) { spacing = 3 }
        nextPost = now.advanced(by: .seconds(spacing))
        spacing = min(spacing * 2, 60)
        let sent = generation
        let content = ["key": publicKey, "secret": secret.base64EncodedString()]
        let task = Task {
            let known = readers
            guard await post(content), let after = await members(), generation == sent else { return }
            if known == nil { left = before.left }
            readers = (known ?? []).union(before.joined).union(after.joined)
        }
        posting = task
        await task.value
        posting = nil
    }

    /// `content` holds a secret: it must never be logged.
    func receive(from user: String, content: [String: Any]) {
        guard let key = content["key"] as? String, key != publicKey, Data(base64Encoded: key)?.count == 32,
              let secret = (content["secret"] as? String).flatMap({ Data(base64Encoded: $0) }), secret.count == 32 else { return }
        var known = others[user] ?? []
        known.removeAll { $0.key == key }
        if known.count >= Self.maximumKeysPerUser { known.removeFirst() }
        guard others.values.reduce(0, { $0 + $1.count }) < Self.maximumKeys else { return }
        known.append((key, secret))
        others[user] = known
        changed?()
    }

    /// Nil when that device's event has not been seen here.
    func pair(with user: String, key: String) -> ChatPair? {
        guard readers != nil, let other = others[user]?.first(where: { $0.key == key }),
              let raw = Data(base64Encoded: key), let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw),
              let agreed = try? privateKey.sharedSecretFromKeyAgreement(with: peer) else { return nil }
        let halves = [(publicKey, secret), (key, other.secret)].sorted { $0.0 < $1.0 }
        var input = agreed.withUnsafeBytes { Data($0) }
        for half in halves { input.append(half.1) }
        let info = "metrix chat pair v1|\(room)|\(halves[0].0)|\(halves[1].0)"
        return ChatPair(key: HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: input),
                                                    info: Data(info.utf8), outputByteCount: 32), room: room)
    }
}

/// Seals what two participants say to each other about chat keys.
nonisolated struct ChatPair: Sendable {
    struct End: Sendable {
        let sender: String
        let member: String
    }

    fileprivate let key: SymmetricKey
    fileprivate let room: String

    private func context(_ from: End, _ to: End) throws -> Data {
        try JSONEncoder().encode(["key", room, from.sender, from.member, to.sender, to.member])
    }

    func seal(_ content: [String: String], from: End, to: End) -> Data? {
        guard let data = try? JSONEncoder().encode(content), let context = try? context(from, to) else { return nil }
        return try? AES.GCM.seal(data, using: key, authenticating: context).combined
    }

    func open(_ data: Data, from: End, to: End) -> [String: String]? {
        guard let context = try? context(from, to), let box = try? AES.GCM.SealedBox(combined: data),
              let opened = try? AES.GCM.open(box, using: key, authenticating: context) else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: opened)
    }
}
