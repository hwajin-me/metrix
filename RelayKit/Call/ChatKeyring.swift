import CryptoKit
import Foundation

/// This device's half of every pairing in one encrypted room.
///
/// It posts a public key and a random secret in an ordinary encrypted room
/// event. The SDK lets only devices signed by their owner's identity read
/// that (`identityBasedStrategy`). Two devices derive their shared key from both
/// key pairs and both secrets, so each proves that it could read the other's
/// event. A homeserver can add an event for a device it made up, but that
/// device lacks the secret it would need.
///
/// The SDK does share room keys with a replaced identity nobody had verified.
/// So nothing is posted or used while any member's identity is unsettled.
///
/// What this does not stop is a member, who can read everyone's secret, working
/// together with the homeserver to pass as another member.
@MainActor
final class ChatKeyring {
    struct Members {
        /// Joined or invited: those the SDK may share room keys with.
        var present: Set<String>
        var left: Set<String> = []
        /// The identity key of each one present who has one.
        var identities: [String: String] = [:]
    }

    private static let maximumKeysPerUser = 16
    private static let maximumKeys = 1024
    private static let maximumPostsPerHour = 20
    /// Counted apart, so that others' requests cannot use up the rest.
    private static let maximumRepeatsPerHour = 10

    private let room: String
    /// Posts the event, encrypted. False if it may not have been sent.
    private let post: (_ content: [String: String]) async -> Bool
    /// Nil when it cannot be told right now.
    private let members: () async -> Members?
    /// Names one unbroken stretch in which no member's identity changed. Nil
    /// while a change is not accepted, or changes are not being watched.
    private let trust: () -> UUID?
    private let clock: () -> ContinuousClock.Instant

    private var privateKey = Curve25519.KeyAgreement.PrivateKey()
    private var secret = ChatKeyring.random()
    private var generation = 0
    /// Everyone who may have read the present secret. Nil until it is posted.
    private var readers: Set<String>?
    private var left: Set<String> = []
    private var identities: [String: String] = [:]
    private var stretch: UUID?
    private var checked: ContinuousClock.Instant?
    private var posting: Task<Void, Never>?
    private var posts: [(at: ContinuousClock.Instant, isRepeat: Bool)] = []
    private var nextPost: ContinuousClock.Instant
    private var spacing = 3
    /// Oldest first.
    private var others: [(user: String, key: String, secret: Data)] = []

    /// Called when another device's event arrives.
    var changed: ((_ user: String) -> Void)?

    init(room: String, post: @escaping ([String: String]) async -> Bool, members: @escaping () async -> Members?,
         trust: @escaping () -> UUID?, clock: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.room = room
        self.post = post
        self.members = members
        self.trust = trust
        self.clock = clock
        nextPost = clock()
    }

    private static func random() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    private var publicKey: String { privateKey.publicKey.rawRepresentation.base64EncodedString() }

    /// This device's public key if its event is posted. Does not look at members.
    var posted: String? { readers != nil && trust() == stretch ? publicKey : nil }

    /// Starts over, so that whoever read the last secret cannot use it again.
    private func renew() {
        generation += 1
        privateKey = .init()
        secret = Self.random()
        readers = nil
        left = []
        identities = [:]
        checked = nil
    }

    /// Starts over if someone who could read the secret has left, or an
    /// identity has changed since.
    private func retire(_ now: Members, _ stretch: UUID) {
        guard let readers else { return }
        guard readers.isSubset(of: now.present), now.left.isSubset(of: left), stretch == self.stretch,
              now.identities.allSatisfy({ identities[$0.key] == nil || identities[$0.key] == $0.value }) else { return renew() }
        self.readers = readers.union(now.present)
        identities.merge(now.identities) { $1 }
        checked = clock()
    }

    /// This device's public key, posted if need be, once it is certain that
    /// everyone who could read the secret still may.
    func current() async -> String? {
        await posting?.value
        guard let stretch = trust(), let now = await members(), trust() == stretch else { return nil }
        retire(now, stretch)
        if readers == nil { await send(to: now, stretch) }
        return posted
    }

    /// The same without posting, looking at members every two seconds at most.
    func isCurrent() async -> Bool {
        guard posted != nil else { return false }
        if let checked, checked.duration(to: clock()) < .seconds(2) { return true }
        guard let stretch = trust(), let now = await members(), trust() == stretch else { return false }
        retire(now, stretch)
        return posted != nil
    }

    /// For a device that could not read the event: it had not joined, had not
    /// signed in, or was not listening. False if it is too soon.
    func repeatPost() async -> Bool {
        guard posting == nil, await isCurrent(), let stretch, let now = await members(), posted != nil else { return false }
        return await send(to: now, stretch)
    }

    /// At growing intervals that shrink again after a quiet minute, and no more
    /// than a fixed number each hour: these events stay in the room.
    @discardableResult
    private func send(to before: Members, _ stretch: UUID) async -> Bool {
        if let posting { await posting.value; return false }
        let now = clock()
        let isRepeat = readers != nil
        posts.removeAll { $0.at.duration(to: now) > .seconds(3600) }
        guard nextPost <= now, posts.filter({ $0.isRepeat == isRepeat }).count
                < (isRepeat ? Self.maximumRepeatsPerHour : Self.maximumPostsPerHour) else { return false }
        if nextPost.duration(to: now) > .seconds(60) { spacing = 3 }
        nextPost = now.advanced(by: .seconds(spacing))
        spacing = min(spacing * 2, 60)
        posts.append((now, isRepeat))
        let sent = generation
        if isRepeat { readers?.formUnion(before.present) }
        let content = ["key": publicKey, "secret": secret.base64EncodedString()]
        let task = Task {
            let ok = await post(content)
            let after = ok ? await members() : nil
            guard generation == sent else { return }
            // It may have been read all the same, by nobody knows whom, or
            // sending it may have shown that an identity changed.
            guard let after, trust() == stretch else {
                return renew()
            }
            if !isRepeat {
                left = before.left
                identities = before.identities
                self.stretch = stretch
            }
            readers = (readers ?? []).union(before.present)
            retire(.init(present: before.present.union(after.present), left: left, identities: after.identities), stretch)
        }
        posting = task
        await task.value
        posting = nil
        return true
    }

    /// `content` holds a secret: it must never be logged.
    func receive(from user: String, content: [String: Any]) {
        guard let key = content["key"] as? String, key != publicKey, Data(base64Encoded: key)?.count == 32,
              let secret = (content["secret"] as? String).flatMap({ Data(base64Encoded: $0) }), secret.count == 32 else { return }
        others.removeAll { $0.user == user && $0.key == key }
        if others.filter({ $0.user == user }).count >= Self.maximumKeysPerUser,
           let oldest = others.firstIndex(where: { $0.user == user }) { others.remove(at: oldest) }
        if others.count >= Self.maximumKeys { others.removeFirst() }
        others.append((user, key, secret))
        changed?(user)
    }

    /// Nil when that device's event has not been seen here.
    func pair(with user: String, key: String) -> ChatPair? {
        guard posted != nil, let other = others.first(where: { $0.user == user && $0.key == key }),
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
