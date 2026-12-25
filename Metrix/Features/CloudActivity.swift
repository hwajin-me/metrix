// CloudActivity.swift
//
// The newest message of each room, passed between a person's devices so one
// that wakes up shows what came in before its own sync catches up. Nearby
// devices pass it directly (``NearbyDevices``); the rest get it through
// iCloud's key-value store, sealed with a key only the person's devices have:
// it comes from the secret in iCloud Keychain, which is end-to-end encrypted.
// iCloud only ever holds the sealed bytes. The Matrix server stays the
// source of truth: a row from here is replaced by the server's next update.

import CryptoKit
import Foundation
import Observation
import RelayInterface
import RelayKit
import SwiftUI
import os

extension String {
    /// At most `bytes` of UTF-8, cut between characters: one character may
    /// be any number of bytes, so a count of characters bounds nothing.
    func prefix(utf8Bytes bytes: Int) -> String {
        guard utf8.count > bytes else { return self }
        var used = 0
        var end = startIndex
        for character in self {
            used += character.utf8.count
            guard used <= bytes else { break }
            end = index(after: end)
        }
        return String(self[..<end])
    }
}

/// The newest message of one room, as devices pass it on.
struct ActivityEntry: Codable, Equatable, Sendable {
    var roomId: String
    var author: String?
    var senderId: String?
    var body: String?
    /// Seconds since 1970.
    var time: Double

    /// In bytes of UTF-8.
    static let longestBody = 1_000
    static let longestName = 255
    /// How far ahead of this device's clock another's may be.
    static let leeway: TimeInterval = 300

    /// What a room's row shows now, if it shows a message.
    @MainActor
    init?(_ room: RoomSummary, longestBody: Int = Self.longestBody) {
        guard !room.isInvited, let time = room.lastMessageTimestamp else { return nil }
        self.init(
            roomId: room.id, author: room.lastAuthor, senderId: room.lastSenderId,
            body: room.lastMessage.map { String($0.characters) }, time: time.timeIntervalSince1970, longestBody: longestBody)
    }

    init(roomId: String, author: String?, senderId: String?, body: String?, time: Double, longestBody: Int = Self.longestBody) {
        self.roomId = roomId
        self.author = author?.prefix(utf8Bytes: Self.longestName)
        self.senderId = senderId?.prefix(utf8Bytes: Self.longestName)
        self.body = body?.prefix(utf8Bytes: longestBody)
        // To the millisecond, so a time that went through a `Date` and back
        // is still the same time.
        self.time = time.isFinite ? (time * 1_000).rounded() / 1_000 : time
    }

    /// Whether it could be a real room's message: what another device sent
    /// is not trusted further than that. A time far ahead would otherwise
    /// stay the newest for good.
    var isPlausible: Bool {
        roomId.hasPrefix("!") && roomId.utf8.count <= Self.longestName && time.isFinite && time > 0
            && time <= Date.now.timeIntervalSince1970 + Self.leeway
    }

    /// The same entry, no later than now and no longer than allowed.
    var trimmed: ActivityEntry {
        ActivityEntry(
            roomId: roomId, author: author, senderId: senderId, body: body,
            time: min(time, Date.now.timeIntervalSince1970))
    }

    /// Shows the entry in `room`'s row when it is newer than what this
    /// device has. Returns whether it did.
    @MainActor
    @discardableResult
    func apply(to room: RoomSummary) -> Bool {
        guard isPlausible, room.id == roomId else { return false }
        let entry = trimmed
        let date = Date(timeIntervalSince1970: entry.time)
        guard date > (room.lastMessageTimestamp ?? .distantPast) else { return false }
        room.lastAuthor = entry.author
        room.lastSenderId = entry.senderId
        room.lastMessage = entry.body.map { AttributedString($0) }
        room.lastMessageTimestamp = date
        room.publishListOrder()
        return true
    }

    /// Shows each entry whose room this device has; returns how many.
    @MainActor
    @discardableResult
    static func apply(_ entries: [ActivityEntry], to rooms: [RoomSummary]) -> Int {
        guard !entries.isEmpty else { return 0 }
        let byId = Dictionary(rooms.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return entries.reduce(0) { count, entry in
            guard let room = byId[entry.roomId] else { return count }
            return entry.apply(to: room) ? count + 1 : count
        }
    }

    /// The newest `limit` rooms that show a message.
    @MainActor
    static func newest(in rooms: [RoomSummary], limit: Int, longestBody: Int = Self.longestBody) -> [ActivityEntry] {
        rooms
            .filter { !$0.isInvited && $0.lastMessageTimestamp != nil }
            .sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }
            .prefix(limit)
            .compactMap { ActivityEntry($0, longestBody: longestBody) }
    }
}

/// What one account's record in iCloud holds once opened.
struct CloudActivityRecord: Codable, Equatable, Sendable {
    static let version = 1
    /// Older than this, a room's message is no news to anyone.
    static let oldest: TimeInterval = 30 * 24 * 3600
    var version = Self.version
    /// Whose rooms these are, checked again after opening.
    var userId: String
    var rooms: [ActivityEntry]

    /// Keeps the newest entry of each room, and the newest rooms only.
    static func merged(_ lists: [ActivityEntry]..., limit: Int) -> [ActivityEntry] {
        let cutoff = Date.now.timeIntervalSince1970 - oldest
        var newest: [String: ActivityEntry] = [:]
        for entry in lists.joined() where entry.isPlausible && entry.time >= cutoff {
            let entry = entry.trimmed
            if let known = newest[entry.roomId], known.time > entry.time { continue }
            newest[entry.roomId] = entry
        }
        return newest.values
            .sorted { $0.time == $1.time ? $0.roomId < $1.roomId : $0.time > $1.time }
            .prefix(limit)
            .map { $0 }
    }
}

/// Seals and opens an account's record. Its keys come from the devices'
/// shared secret through HKDF, so they are never the key TLS uses nearby.
struct CloudActivitySeal {
    enum Failure: Error, Equatable { case unreadable, otherAccount, tooLarge }

    private let key: SymmetricKey
    private let nameKey: SymmetricKey

    init(secret: Data) {
        let material = SymmetricKey(data: secret)
        key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: material, info: Data("metrix.cloud.activity.v1".utf8), outputByteCount: 32)
        nameKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: material, info: Data("metrix.cloud.activity.name.v1".utf8), outputByteCount: 32)
    }

    /// Where an account's record is kept. Keyed by the secret: iCloud cannot
    /// tell whose it is, and devices that do not share the secret yet (iCloud
    /// Keychain still syncing) write apart instead of over each other.
    /// A store key has 64 bytes at most.
    func storeKey(for userId: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Data(userId.utf8), using: nameKey)
        return Data(code).prefix(12).map { String(format: "%02x", $0) }.joined() + CloudActivity.suffix
    }

    /// Tells secrets apart without showing them.
    var fingerprint: String { storeKey(for: "") }

    /// `name` is the store's key, so a record cannot be passed off as
    /// another account's by moving it.
    func seal(_ record: CloudActivityRecord, as name: String, largest: Int) throws -> Data {
        let json = try JSONEncoder().encode(record)
        let box = try ChaChaPoly.seal(json, using: key, authenticating: Data(name.utf8)).combined
        guard box.count <= largest else { throw Failure.tooLarge }
        return box
    }

    /// Seals as many of the newest rooms as fit in `largest`.
    func sealFitting(_ record: CloudActivityRecord, as name: String, largest: Int) throws -> (Data, CloudActivityRecord) {
        var record = record
        while true {
            do {
                return (try seal(record, as: name, largest: largest), record)
            } catch Failure.tooLarge where !record.rooms.isEmpty {
                record.rooms.removeLast(max(1, record.rooms.count / 10))
            }
        }
    }

    func open(_ data: Data, as name: String, for userId: String) throws -> CloudActivityRecord {
        guard let box = try? ChaChaPoly.SealedBox(combined: data),
              let json = try? ChaChaPoly.open(box, using: key, authenticating: Data(name.utf8)),
              let record = try? JSONDecoder().decode(CloudActivityRecord.self, from: json),
              record.version == CloudActivityRecord.version else { throw Failure.unreadable }
        guard record.userId == userId else { throw Failure.otherAccount }
        return record
    }
}

/// Keeps the newest message of each room in iCloud, for the person's devices.
@MainActor
@Observable
final class CloudActivity {
    static let shared = CloudActivity()
    static let enabledKey = "cloudActivity.isOn"
    private static let identityKey = "cloudActivity.identity"
    /// The suffix of every record's key, so they can all be removed.
    nonisolated static let suffix = ".activity"
    /// The rooms in a record: those with the newest messages.
    static let mostRooms = 100
    /// In bytes; shorter than nearby, as the store holds 1 MB for everything.
    static let longestBody = 400
    static let largest = 96 * 1024
    /// iCloud throttles a store written too often; nearby devices get news
    /// at once anyway.
    static let leastInterval: TimeInterval = 120
    /// How long the secret read from the Keychain is used before reading again.
    static let secretLifetime: TimeInterval = 300
    private static let logger = Logger(subsystem: "us.myong.metrix", category: "CloudActivity")

    private(set) var isOn: Bool
    /// Why nothing is shared, when something is in the way.
    private(set) var problem: String?
    /// When this device last wrote or read the record.
    private(set) var lastShared: Date?

    @ObservationIgnored private let cloud: any SettingsCloud
    @ObservationIgnored private let secrets: any NearbySecretStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var service: (any MatrixServiceProtocol)?
    /// The account being shared.
    @ObservationIgnored private var userId: String?
    /// The account signed out of, which nothing is sent for until it signs in again.
    @ObservationIgnored private var endedUser: String?
    @ObservationIgnored private var seal: (value: CloudActivitySeal, read: Date)?
    /// Last shared content, including edits and cleared message text.
    @ObservationIgnored private var signature: [ActivityEntry]?
    /// Whether iCloud may lack something this device has.
    @ObservationIgnored private var isDirty = true
    @ObservationIgnored private var needsPull = true
    /// How many rooms there were at the last pull: rooms that load later
    /// may have news in the record too.
    @ObservationIgnored private var pulledRooms = 0
    @ObservationIgnored private var lastWrite: Date = .distantPast
    @ObservationIgnored private var observer: (any NSObjectProtocol)?
    @ObservationIgnored private var runners = 0
    @ObservationIgnored private var loopOwner: UUID?
    @ObservationIgnored private let identity: () -> Data?

    init(
        cloud: any SettingsCloud = NSUbiquitousKeyValueStore.default,
        secrets: any NearbySecretStore = KeychainNearbySecret(),
        defaults: UserDefaults = .standard,
        identity: @escaping () -> Data? = CloudActivity.iCloudIdentity
    ) {
        self.cloud = cloud
        self.secrets = secrets
        self.defaults = defaults
        self.identity = identity
        isOn = defaults.bool(forKey: Self.enabledKey)
    }

    /// Which iCloud account this device uses, archived as Apple advises;
    /// nil without one.
    nonisolated static func iCloudIdentity() -> Data? {
        guard let token = FileManager.default.ubiquityIdentityToken else { return nil }
        return try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
    }

    /// Whether two archived identities are the same account. Tokens are
    /// compared as objects: their archives need not match byte for byte.
    nonisolated static func isSameIdentity(_ one: Data?, _ other: Data?) -> Bool {
        guard let one, let other else { return one == nil && other == nil }
        if one == other { return true }
        func token(_ data: Data) -> NSObject? {
            guard let reader = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
            reader.requiresSecureCoding = false
            defer { reader.finishDecoding() }
            return reader.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? NSObject
        }
        guard let first = token(one), let second = token(other) else { return false }
        return first.isEqual(second)
    }

    func turn(on value: Bool) {
        isOn = value
        defaults.set(value, forKey: Self.enabledKey)
        defaults.set(value ? identity() : nil, forKey: Self.identityKey)
        reset()
        setProblem(nil)
        if value { step() }
    }

    /// Takes the messages of every account out of iCloud, for the other
    /// devices as well.
    func erase() {
        turn(on: false)
        for key in cloud.keys where key.hasSuffix(Self.suffix) { cloud.delete(key) }
        cloud.flush()
        lastShared = nil
        lastWrite = .distantPast
    }

    /// At sign-out, before the account's rooms go: nothing more of it is sent.
    func end() {
        // Off, no step would forget it again.
        endedUser = isOn ? userId ?? signedInUser : nil
        userId = nil
        reset()
    }

    /// For tests, and for ``run(service:)``.
    func use(_ service: (any MatrixServiceProtocol)?) {
        self.service = service
    }

    /// Runs for as long as the calling view is on screen.
    func run(service: any MatrixServiceProtocol) async {
        guard service is MatrixService else { return }
        let me = UUID()
        // A new run is a new session: an account signed out of before may
        // be signed in to again.
        if runners == 0 { endedUser = nil }
        runners += 1
        observe()
        checkIdentity()
        defer {
            runners -= 1
            if runners == 0 { flushNews() }
            if loopOwner == me { loopOwner = nil }
            if runners == 0 { use(nil) }
        }
        // One window does the work; another takes over when it closes.
        while !Task.isCancelled {
            if loopOwner == nil { loopOwner = me }
            if loopOwner == me {
                use(service)
                step()
            }
            // Off: nothing to share until it is turned on.
            guard isOn else {
                await waits(until: { self.isOn })
                continue
            }
            try? await Task.sleep(for: .seconds(10), tolerance: .seconds(3))
        }
    }

    // MARK: - Steps

    private var signedInUser: String? {
        guard let service, case .loggedIn = service.authState else { return nil }
        return service.userId()
    }

    private func reset() {
        signature = nil
        isDirty = true
        needsPull = true
        pulledRooms = 0
    }

    private func setProblem(_ text: String?) {
        if problem != text { problem = text }
    }

    /// Another iCloud account since this was turned on: its owner must not get
    /// this person's messages, so it stops until turned on again.
    private func checkIdentity() {
        guard isOn else { return }
        guard !Self.isSameIdentity(defaults.data(forKey: Self.identityKey), identity()) else { return }
        turn(on: false)
        setProblem(String(localized: "Turned off because this device uses another iCloud account."))
    }

    func step() {
        guard let service else { return }
        // Signed out now: whoever signs in next may be shared again.
        guard let current = signedInUser else {
            endedUser = nil
            return
        }
        guard isOn else { return }
        guard current != endedUser else { return }
        if current != userId {
            userId = current
            reset()
        }
        guard let seal = currentSeal() else { return }
        let name = seal.storeKey(for: current)
        // Not before the rooms are there to show it in.
        pulledRooms = min(pulledRooms, service.rooms.count)
        if needsPull || service.rooms.count > pulledRooms, !service.rooms.isEmpty {
            needsPull = false
            pulledRooms = service.rooms.count
            pull(name: name, seal: seal, userId: current, service: service)
        }
        // Until this device's own sync runs, what changes is what it loads
        // from its store, not news.
        guard service.syncState == .running else { return }
        let next = ActivityEntry.newest(in: service.rooms, limit: Self.mostRooms, longestBody: Self.longestBody)
        if next != signature {
            signature = next
            isDirty = true
        }
        guard isDirty, Date.now.timeIntervalSince(lastWrite) >= Self.leastInterval else { return }
        push(name: name, seal: seal, userId: current, service: service)
    }

    /// The least time between writes when the app is left.
    static let leastIntervalLeaving: TimeInterval = 20

    /// On leaving the app: what came since the last write would otherwise
    /// wait here until it is opened again.
    func flushNews() {
        guard isOn, Date.now.timeIntervalSince(lastWrite) >= Self.leastIntervalLeaving else { return }
        let written = lastWrite
        lastWrite = .distantPast
        step()
        if lastWrite == .distantPast { lastWrite = written }
    }

    private func currentSeal() -> CloudActivitySeal? {
        if let seal, Date.now.timeIntervalSince(seal.read) < Self.secretLifetime { return seal.value }
        guard let keys = NearbyKeys.load(store: secrets, creating: true) else {
            seal = nil
            setProblem(String(localized: "iCloud Keychain is not available."))
            return nil
        }
        let value = CloudActivitySeal(secret: keys.secret)
        // Another secret reached the Keychain: the record is somewhere else now.
        if let old = seal?.value, old.fingerprint != value.fingerprint {
            // This device's old slot only takes room now; a device still on
            // the old secret writes it again until its Keychain catches up.
            if let userId { cloud.delete(old.storeKey(for: userId)) }
            reset()
        }
        seal = (value, .now)
        setProblem(nil)
        return value
    }

    private func pull(name: String, seal: CloudActivitySeal, userId: String, service: any MatrixServiceProtocol) {
        cloud.flush()
        guard let data = cloud.value(name) as? Data, let record = try? seal.open(data, as: name, for: userId) else {
            // Missing or damaged: what this device has goes back.
            isDirty = true
            return
        }
        lastShared = .now
        // News from another device: this one's own sync brings the rest.
        if ActivityEntry.apply(record.rooms, to: service.rooms) > 0 { service.startSyncIfNeeded() }
    }

    private func push(name: String, seal: CloudActivitySeal, userId: String, service: any MatrixServiceProtocol) {
        lastWrite = .now
        isDirty = false
        let local = ActivityEntry.newest(in: service.rooms, limit: Self.mostRooms, longestBody: Self.longestBody)
        let remote = (cloud.value(name) as? Data).flatMap { try? seal.open($0, as: name, for: userId) }
        let rooms = CloudActivityRecord.merged(remote?.rooms ?? [], local, limit: Self.mostRooms)
        // Nothing new for iCloud: no write, so no wake-up on other devices.
        guard rooms != remote?.rooms else { return }
        do {
            let (data, _) = try seal.sealFitting(CloudActivityRecord(userId: userId, rooms: rooms), as: name, largest: Self.largest)
            cloud.put(data, name)
            lastShared = .now
            setProblem(nil)
        } catch {
            Self.logger.error("Could not seal recent messages: \(error)")
            setProblem(String(localized: "Recent messages could not be shared."))
        }
    }

    // MARK: - iCloud

    private func observe() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: nil, queue: .main
        ) { [weak self] note in
            let reason = note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]
            MainActor.assumeIsolated { self?.changed(reason: reason, keys: keys) }
        }
    }

    func changed(reason: Int?, keys: [String]?) {
        switch reason {
        case NSUbiquitousKeyValueStoreAccountChange:
            guard isOn else { return }
            turn(on: false)
            setProblem(String(localized: "Turned off because this device uses another iCloud account."))
        case NSUbiquitousKeyValueStoreQuotaViolationChange:
            Self.logger.error("iCloud's store is full")
            setProblem(String(localized: "iCloud has no more room for Metrix."))
        default:
            guard let userId, let seal else { return }
            if let keys, !keys.contains(seal.value.storeKey(for: userId)) { return }
            // Read what came, and put back what another device's write lost.
            needsPull = true
            isDirty = true
            step()
        }
    }
}

/// In the Devices & Sync settings, beside syncing settings.
struct CloudActivitySection: View {
    private var activity = CloudActivity.shared
    private var sync = SettingsSync.shared
    @State private var confirmsErase = false

    var body: some View {
        Section {
            Toggle(
                "Share New Messages through iCloud",
                isOn: Binding(get: { activity.isOn }, set: { activity.turn(on: $0) })
            )
            .disabled(!sync.isAvailable && !activity.isOn)
            if let problem = activity.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            } else if let last = activity.lastShared, activity.isOn {
                SwiftUI.TimelineView(.periodic(from: .now, by: 30)) { _ in
                    LabeledContent("Last Shared") {
                        Text(last, format: .relative(presentation: .named))
                    }
                }
            }
            Button("Remove Messages from iCloud\u{2026}", role: .destructive) { confirmsErase = true }
                .disabled(!sync.isAvailable)
                .confirmationDialog(
                    "Remove the messages Metrix keeps in iCloud?", isPresented: $confirmsErase, titleVisibility: .visible
                ) {
                    Button("Remove", role: .destructive) { activity.erase() }
                } message: {
                    Text("Messages stay on your Matrix server and on your devices. Sharing turns off on this device; another device that still shares puts its own back.")
                }
        } header: {
            Text("Messages in iCloud")
        } footer: {
            Text(sync.isAvailable
                 ? "Your other devices show the newest message of up to 100 recently active rooms, with its sender, before they finish syncing. It is sealed with a key in iCloud Keychain that only your devices have, so Apple cannot read it; iCloud sees only its size and when it changes. Every device signed in to this iCloud account can read it. Turn this on on each device."
                 : "This build of Metrix was not signed for iCloud.")
        }
    }
}
