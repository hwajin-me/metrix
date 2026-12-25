import CryptoKit
import Foundation

/// This device's half of every pairing in one encrypted room.
///
/// It gives a public key and a random secret to each device it meets, in an
/// Olm-encrypted message to that device alone, and only if the device is signed
/// by its owner's identity. Two devices derive their shared key from both key
/// pairs and both secrets, so each proves that it received the other's half.
///
/// Nothing is given or used while any member's identity is unsettled, and all
/// starts over once someone who was given the secret leaves or changes identity,
/// or a device that was given it is signed out.
@MainActor
final class ChatKeyring {
    struct Member {
        /// Joined to the room.
        var isPresent: Bool
        /// The user's identity key, if they have one.
        var identity: String?
    }

    private static let maximumKeysPerUser = 16
    private static let maximumKeys = 1024
    private static let maximumDevicesPerUser = 16
    /// Devices are looked at again in the background after the first, and
    /// before the secret is used after the second.
    private static let recheck = (soon: Duration.seconds(30), now: Duration.seconds(90))
    /// How long the last answer counts while the homeserver gives none.
    private static let unanswered = Duration.seconds(300)

    private let room: String
    /// Sends it to one device, encrypted by Olm.
    private let give: (_ content: [String: String], _ user: String, _ device: String) async -> Bool
    /// Nil when it cannot be told, or the user's identity is not settled.
    private let member: (_ user: String) async -> Member?
    /// Whether every one of these devices still exists and is signed by its
    /// owner's identity. Nil when it cannot be told.
    private let areTrusted: (_ devices: [String: Set<String>]) async -> Bool?
    /// Names one unbroken stretch in which no member's identity changed. Nil
    /// while a change is not accepted, or changes are not being watched.
    private let trust: () -> UUID?
    private let clock: () -> ContinuousClock.Instant

    private var privateKey = Curve25519.KeyAgreement.PrivateKey()
    private var secret = ChatKeyring.random()
    private var generation = 0
    /// Everyone given the present secret, with their identity key then.
    private var holders: [String: Member] = [:]
    /// Their devices that were given it.
    private var devices: [String: Set<String>] = [:]
    /// When those were last found in order, and the look at them under way.
    private var devicesChecked: ContinuousClock.Instant?
    private var checkingDevices: Task<Void, Never>?
    private var stretch: UUID?
    private var checked: ContinuousClock.Instant?
    /// When each device may be given the present secret again, and how often it was.
    private var given: [String: (next: ContinuousClock.Instant, times: Int)] = [:]
    /// Oldest first.
    private var others: [(user: String, key: String, secret: Data)] = []

    /// Called when another device's half arrives.
    var changed: ((_ user: String) -> Void)?

    init(room: String, give: @escaping ([String: String], String, String) async -> Bool,
         member: @escaping (String) async -> Member?, areTrusted: @escaping ([String: Set<String>]) async -> Bool?,
         trust: @escaping () -> UUID?, clock: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.room = room
        self.give = give
        self.member = member
        self.areTrusted = areTrusted
        self.trust = trust
        self.clock = clock
    }

    private static func random() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    private var publicKey: String { privateKey.publicKey.rawRepresentation.base64EncodedString() }

    /// This device's public key if identities are settled. Does not look at members.
    var ready: String? { stretch != nil && trust() == stretch ? publicKey : nil }

    /// Starts over, so that whoever was given the last secret cannot use it again.
    private func renew() {
        generation += 1
        privateKey = .init()
        secret = Self.random()
        holders = [:]
        devices = [:]
        devicesChecked = nil
        checkingDevices = nil
        given = [:]
        checked = nil
        stretch = trust()
    }

    /// This device's public key, once it is certain that everyone given the
    /// secret may still have it.
    func current() async -> String? {
        guard let now = trust() else { return nil }
        if now != stretch { renew() }
        let mine = generation
        for (user, before) in holders {
            guard let member = await member(user), trust() == now else { return nil }
            guard mine == generation else { return ready }
            if !member.isPresent || member.identity != before.identity {
                renew()
                return ready
            }
        }
        await recheckDevices()
        guard mine == generation else { return ready }
        checked = clock()
        return ready
    }

    /// Starts over if a device given the secret is no longer its owner's, or
    /// that could not be told for too long.
    private func recheckDevices() async {
        guard let last = devicesChecked else { return }
        let age = last.duration(to: clock())
        guard age >= Self.recheck.soon else { return }
        let look = checkDevices()
        guard age >= Self.recheck.now else { return }
        let mine = generation
        await look.value
        // Without the one that cannot be checked, the others can go on.
        if mine == generation, let devicesChecked, devicesChecked.duration(to: clock()) >= Self.unanswered { renew() }
    }

    /// Looks at all devices given the secret. For one just met, this is asked
    /// for at once: it may name another device than its own.
    func checkDevices() -> Task<Void, Never> {
        if let checkingDevices { return checkingDevices }
        // Many can arrive together.
        if let devicesChecked, devicesChecked.duration(to: clock()) < .seconds(5) { return Task {} }
        let asked = devices, mine = generation, start = clock()
        let task = Task {
            let answer = asked.isEmpty ? true : await areTrusted(asked)
            guard mine == generation else { return }
            checkingDevices = nil
            if answer == false { renew() } else if answer == true, !asked.isEmpty { devicesChecked = start }
        }
        checkingDevices = task
        return task
    }

    /// The same, looking at members every two seconds at most.
    func isCurrent(_ key: String?) async -> Bool {
        guard let key, ready == key else { return false }
        if let checked, checked.duration(to: clock()) < .seconds(2) { return true }
        return await current() == key
    }

    /// Gives this device's half to another. Repeats are spaced out more and
    /// more. False if it was not sent.
    func share(with user: String, device: String) async -> Bool {
        let name = user + "|" + device, now = clock()
        let before = given[name]
        guard let stretch, ready != nil, before.map({ $0.next <= now }) ?? true,
              before != nil || given.keys.count(where: { $0.hasPrefix(user + "|") }) < Self.maximumDevicesPerUser else { return false }
        let times = (before?.times ?? 0) + 1
        given[name] = (now.advanced(by: .seconds(min(3 << min(times - 1, 7), 300))), times)
        let mine = generation
        guard let member = await member(user), member.isPresent, await areTrusted([user: [device]]) == true,
              mine == generation, trust() == stretch else { return false }
        if let known = holders[user], known.identity != member.identity { renew(); return false }
        holders[user] = member
        devices[user, default: []].insert(device)
        if devicesChecked == nil { devicesChecked = now }
        let sent = await give(["key": publicKey, "secret": secret.base64EncodedString()], user, device)
        // Sending may have shown that an identity changed.
        let after = await self.member(user)
        guard mine == generation else { return false }
        guard let after, after.isPresent, after.identity == member.identity, trust() == stretch else { renew(); return false }
        return sent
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

    /// Nil when that device's half has not arrived.
    func pair(with user: String, key: String) -> ChatPair? {
        guard ready != nil, let other = others.first(where: { $0.user == user && $0.key == key }),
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
