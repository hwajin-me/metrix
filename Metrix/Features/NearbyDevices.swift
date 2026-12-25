// NearbyDevices.swift
//
// Metrix on the person's other devices on the same network: a device signed
// out learns the account and server at once, and a device signed in to the
// same account hears of new messages before its own sync brings them, shows
// them in the list and syncs at once.
//
// Only devices of the same iCloud account find and reach each other: the
// connection is TLS keyed with a secret kept in iCloud Keychain, which only
// that account's devices can read, and what is advertised on the network is
// a fresh random value with a proof made with that secret, which names nobody
// and ties no two devices together. Off until turned on.

import CryptoKit
import Foundation
import Network
import Observation
import RelayInterface
import RelayKit
import Security
import SwiftUI
import os
#if os(iOS)
import UIKit
#endif

/// What one Metrix tells another.
struct NearbyMessage: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// The first message each side sends: who is signed in, if anyone.
        case hello
        /// The newest message of a room.
        case activity
        /// The spaces chosen to be shown together, and when.
        case spaces
        case priority
    }

    var kind: Kind
    var supportsPriority: Bool?
    var priority: NotificationRouting.Pulse?
    var userId: String?
    var homeserver: String?
    var deviceName: String?
    var roomId: String?
    var author: String?
    var senderId: String?
    var body: String?
    /// Seconds since 1970 of the message in ``body``, or of the choice of
    /// ``spaceIds``.
    var time: Double?
    var spaceIds: [String]?
    /// In a hello: the Matrix device this Metrix is signed in as.
    var matrixDeviceId: String?

    /// The room's entry in an ``Kind/activity`` message.
    var entry: ActivityEntry? {
        guard kind == .activity, let roomId, let time else { return nil }
        return ActivityEntry(roomId: roomId, author: author, senderId: senderId, body: body, time: time)
    }

    init(
        kind: Kind, userId: String? = nil, homeserver: String? = nil, deviceName: String? = nil, roomId: String? = nil,
        author: String? = nil, senderId: String? = nil, body: String? = nil, time: Double? = nil, spaceIds: [String]? = nil
    ) {
        self.kind = kind
        self.userId = userId
        self.homeserver = homeserver
        self.deviceName = deviceName
        self.roomId = roomId
        self.author = author
        self.senderId = senderId
        self.body = body
        self.time = time
        self.spaceIds = spaceIds
    }

    init(_ entry: ActivityEntry) {
        self.init(
            kind: .activity, roomId: entry.roomId, author: entry.author, senderId: entry.senderId, body: entry.body,
            time: entry.time)
    }
}

/// Messages on the wire: each is four bytes of length, big-endian, then JSON.
enum NearbyFrame {
    static let largest = 64 * 1024

    enum Failure: Error { case tooLarge }

    static func encode(_ message: NearbyMessage) throws -> Data {
        let json = try JSONEncoder().encode(message)
        guard json.count <= largest else { throw Failure.tooLarge }
        var length = UInt32(json.count).bigEndian
        var data = Data(bytes: &length, count: 4)
        data.append(json)
        return data
    }

    /// Takes the whole frames off the front of `buffer`; a partial one stays.
    /// A frame that is not a message is skipped.
    static func decode(_ buffer: inout Data) throws -> [NearbyMessage] {
        var messages: [NearbyMessage] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length = buffer[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
            guard length <= largest else { throw Failure.tooLarge }
            guard buffer.count >= 4 + length else { break }
            let json = buffer[start + 4..<start + 4 + length]
            if let message = try? JSONDecoder().decode(NearbyMessage.self, from: Data(json)) {
                messages.append(message)
            }
            buffer = Data(buffer[(start + 4 + length)...])
        }
        return messages
    }
}

/// Where the secret of the person's devices is kept.
protocol NearbySecretStore: AnyObject {
    func read() -> Data?
    @discardableResult func write(_ secret: Data) -> Bool
}

/// iCloud Keychain: end-to-end encrypted, and on every device of the account.
final class KeychainNearbySecret: NearbySecretStore {
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrService as String: "us.myong.metrix.nearby",
            kSecAttrAccount as String: "secret",
            kSecAttrAccessGroup as String: AppGroup.identifier,
            kSecAttrSynchronizable as String: true,
        ]
    }

    func read() -> Data? {
        var match = query
        match[kSecReturnData as String] = true
        match[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(match as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    func write(_ secret: Data) -> Bool {
        var item = query
        item[kSecValueData as String] = secret
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}

/// The keys of one iCloud account's devices, from the secret they share.
struct NearbyKeys: Equatable {
    static let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))

    let secret: Data
    /// What TLS is keyed with.
    let psk: Data

    init(secret: Data) {
        self.secret = secret
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret), info: Data("metrix.nearby.psk.v1".utf8), outputByteCount: 32)
        psk = key.withUnsafeBytes { Data($0) }
    }

    /// The proof that goes with `nonce` in an advertisement.
    func proof(for nonce: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(
            for: Data("metrix.nearby.ad|\(nonce)".utf8), using: SymmetricKey(data: secret))
        return Data(code).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// What a device puts in its Bonjour record: new each time it starts.
    func advertisement() -> [String: String] {
        let nonce = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        return ["n": nonce, "p": proof(for: nonce)]
    }

    /// Whether a record was made by a device with the same secret.
    func accepts(_ record: [String: String]) -> Bool {
        guard let nonce = record["n"], let proof = record["p"], nonce.count == 32 else { return false }
        return proof == self.proof(for: nonce)
    }

    /// The shared secret, made by this device when there is none yet.
    static func load(store: any NearbySecretStore, creating: Bool) -> NearbyKeys? {
        if let data = store.read(), data.count == 32 { return NearbyKeys(secret: data) }
        guard creating else { return nil }
        let data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        guard store.write(data) else {
            // Another device's arrived meanwhile.
            return store.read().flatMap { $0.count == 32 ? NearbyKeys(secret: $0) : nil }
        }
        return NearbyKeys(secret: data)
    }

    /// TLS 1.2 keyed by ``psk`` alone: no certificate is taken, so only a
    /// device with the secret gets through.
    func parameters() -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let key = psk.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("metrix.nearby".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, identity as __DispatchData)
        if let suite = Self.suite { sec_protocol_options_append_tls_ciphersuite(options, suite) }
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_verify_block(options, { _, _, complete in complete(false) }, .main)
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = true
        return parameters
    }

    /// Whether `connection` was keyed by the secret, not by anything else.
    static func isKeyedBySecret(_ connection: NWConnection) -> Bool {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              let suite else { return false }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata.securityProtocolMetadata) == suite
    }
}

/// One connection to another device.
@MainActor
final class NearbyLink {
    let connection: NWConnection
    /// The Bonjour name this device dialled, for one it reached out to.
    let dialledName: String?
    let opened = Date.now
    /// The other device's latest ``NearbyMessage/Kind/hello``.
    private(set) var hello: NearbyMessage?
    private(set) var isReady = false
    var onReady: ((NearbyLink) -> Void)?
    var onMessage: ((NearbyLink, NearbyMessage) -> Void)?
    var onClose: ((NearbyLink) -> Void)?
    private var buffer = Data()
    private(set) var isClosed = false
    private var budgetStart = ContinuousClock.now
    private var receivedCount = 0
    var sentSnapshot = false
    var canReceive: (() -> Bool)?

    init(connection: NWConnection, dialledName: String? = nil) {
        self.connection = connection
        self.dialledName = dialledName
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.changed(to: state) }
        }
        connection.start(queue: .main)
        receive()
    }

    func send(_ message: NearbyMessage) {
        guard !isClosed, isReady, let data = try? NearbyFrame.encode(message) else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        let handler = onClose
        onClose = nil
        handler?(self)
    }

    private func changed(to state: NWConnection.State) {
        switch state {
        case .ready:
            guard NearbyKeys.isKeyedBySecret(connection) else {
                close()
                return
            }
            isReady = true
            onReady?(self)
        case .failed, .cancelled, .waiting:
            // A peer that is gone, or one whose key differs, does not come back;
            // the browser finds it again if it is still there.
            close()
        default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: NearbyFrame.largest) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                guard self.canReceive?() == true else { self.close(); return }
                if let data { self.buffer.append(data) }
                do {
                    for message in try NearbyFrame.decode(&self.buffer) where self.isReady {
                        guard !self.isClosed, self.canReceive?() == true else { self.close(); return }
                        if self.budgetStart.duration(to: .now) >= .seconds(60) {
                            self.budgetStart = .now
                            self.receivedCount = 0
                        }
                        self.receivedCount += 1
                        // Past the budget messages are dropped; far past it the
                        // peer is misbehaving and the link closes.
                        guard self.receivedCount <= 1_200 else { self.close(); return }
                        guard self.receivedCount <= 300 else { continue }
                        if message.kind == .hello {
                            guard self.hello == nil else { self.close(); return }
                            self.hello = message
                        }
                        self.onMessage?(self, message)
                    }
                } catch {
                    self.close()
                    return
                }
                if isComplete || error != nil {
                    self.close()
                } else {
                    self.receive()
                }
            }
        }
    }
}

/// Finds this person's other devices and keeps them in step.
@MainActor
@Observable
final class NearbyDevices {
    static let shared = NearbyDevices()
    static let serviceType = "_metrix-nearby._tcp"
    private static let enabledKey = "nearby.isOn"
    /// Rooms sent to a device of the same account when it connects, and at
    /// most in one look.
    static let batchSize = 50
    /// Devices that said who they are, and ones still being let in.
    static let mostPeers = 8
    static let mostPending = 4
    /// How long a connection may take to say who it is.
    static let helloDeadline: TimeInterval = 10
    private static let logger = Logger(subsystem: "us.myong.metrix", category: "NearbyDevices")

    /// A device connected now.
    struct Peer: Identifiable, Equatable {
        enum Standing: Equatable { case sameAccount, otherAccount, signedOut }
        let id: ObjectIdentifier
        let name: String
        let standing: Standing
        /// The Matrix device it is signed in as, for a device of the same account.
        var matrixDeviceId: String?
    }

    var isOn: Bool {
        didSet {
            defaults.set(isOn, forKey: Self.enabledKey)
            if !isOn { stop() }
        }
    }
    private(set) var peers: [Peer] = []
    /// The account a signed-in device nearby told this signed-out one of.
    private(set) var offeredAccount: KnownAccount?
    /// Why nothing can be found, when something is in the way.
    private(set) var problem: String?

    @ObservationIgnored private let store: any NearbySecretStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let ownName = UUID().uuidString
    @ObservationIgnored private var keys: NearbyKeys?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var links: [ObjectIdentifier: NearbyLink] = [:]
    @ObservationIgnored private var dialled: Set<String> = []
    /// What the browser last saw, to dial again from.
    @ObservationIgnored private var lastResults: Set<NWBrowser.Result> = []
    @ObservationIgnored private var redials = 0
    @ObservationIgnored private var redialTask: Task<Void, Never>?
    /// When the shared secret was last read: the Keychain is not asked at
    /// every look.
    @ObservationIgnored private var keysRead: ContinuousClock.Instant?
    static let keysLifetime: Duration = .seconds(60)
    /// Failures of the listener or browser in a row, and when to start again.
    @ObservationIgnored private var startFailures = 0
    @ObservationIgnored private var startAgain: ContinuousClock.Instant?
    @ObservationIgnored private var startedAt: ContinuousClock.Instant?
    /// What keeps this device from being found, and from finding others.
    @ObservationIgnored private var listenerProblem: String?
    @ObservationIgnored private var browserProblem: String?
    /// The most rooms kept as shared by peers.
    private static let mostShared = 2_000
    /// The newest message of each room that devices nearby already have.
    @ObservationIgnored private var shared: [String: Date] = [:]
    /// Whose rooms ``shared`` is about.
    @ObservationIgnored private var sharedFor: String?
    /// Who this device said it was in its last hello.
    @ObservationIgnored private var greetedAs: String??
    @ObservationIgnored private var service: (any MatrixServiceProtocol)?
    @ObservationIgnored private var runners = 0
    @ObservationIgnored private var syncsSoon = false
    /// When the newest choice of spaces sent to devices nearby was made.
    @ObservationIgnored private var sentSpaces: Double = 0

    init(store: any NearbySecretStore = KeychainNearbySecret(), defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        isOn = defaults.bool(forKey: Self.enabledKey)
    }

    /// Runs for as long as the calling view is on screen; with more windows,
    /// until the last one goes.
    func run(service: any MatrixServiceProtocol) async {
        guard service is MatrixService else { return }
        if greetedAs != nil && greetedAs != .some(userId) { stop() }
        runners += 1
        defer {
            runners -= 1
            if runners == 0 {
                stop()
                self.service = nil
            }
        }
        while !Task.isCancelled {
            self.service = service
            tick()
            // Off: nothing to look after until it is turned on.
            guard isOn else {
                await waits(until: { self.isOn })
                continue
            }
            try? await Task.sleep(for: .seconds(links.isEmpty ? 3 : 1), tolerance: .milliseconds(links.isEmpty ? 500 : 100))
        }
    }

    private func tick() {
        guard isOn else {
            if listener != nil { stop() }
            problem = nil
            return
        }
        if greetedAs != nil && greetedAs != .some(userId) { stop() }
        if let service, let userId {
            CombinedSpaces.shared.updateSpaces(service.spaces, account: userId)
        }
        if keys == nil || keysRead.map({ ContinuousClock.now - $0 >= Self.keysLifetime }) ?? true {
            // Waiting after a failure: nothing to start, so nothing to read.
            if listener == nil, let startAgain, ContinuousClock.now < startAgain { return }
            guard let current = NearbyKeys.load(store: store, creating: true) else {
                if listener != nil { stop() }
                problem = String(localized: "iCloud Keychain is not available.")
                return
            }
            if current != keys { stop() }
            keysRead = .now
            if listener == nil { start(keys: current) }
        }
        let now = Date.now
        for link in Array(links.values) where link.hello == nil && now.timeIntervalSince(link.opened) > Self.helloDeadline {
            link.close()
        }
        if greetedAs != .some(userId) {
            greetedAs = .some(userId)
            accountDevices = nil
            devicesAccount = nil
            devicesRequest = nil
            devicesFetched = nil
            sentSpaces = 0
            if userId != nil { offeredAccount = nil }
            for link in links.values where link.isReady {
                greet(link)
                if isSameAccount(link) { sendSnapshot(to: link) }
            }
            refreshPeers()
        }
        if links.values.contains(where: { $0.isReady && $0.hello?.userId == userId && !isSameAccount($0) }) {
            refreshAccountDevices()
        }
        shareNewMessages()
        shareSpaces()
    }

    // MARK: - Network

    private func start(keys: NearbyKeys) {
        self.keys = keys
        startedAt = .now
        let parameters = keys.parameters()
        do {
            let listener = try NWListener(using: parameters)
            listener.service = NWListener.Service(
                name: ownName, type: Self.serviceType, txtRecord: NWTXTRecord(keys.advertisement()))
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated { () -> Void in _ = self?.adopt(connection, dialledName: nil) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                // Typed: Xcode 26 cannot infer it from the switch's branches.
                MainActor.assumeIsolated { () -> Void in
                    switch state {
                    case .ready:
                        self?.listenerProblem = nil
                        self?.showProblem()
                    case .waiting(let error):
                        Self.logger.error("Listener waits: \(error.localizedDescription, privacy: .public)")
                        self?.listenerProblem = Self.notAllowed
                        self?.showProblem()
                    case .failed(let error):
                        Self.logger.error("Listener: \(error.localizedDescription, privacy: .public)")
                        self?.failedToRun()
                    default:
                        break
                    }
                }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            Self.logger.error("No listener: \(error.localizedDescription, privacy: .public)")
            failedToRun()
            return
        }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.found(results) }
        }
        // One that failed, as after the app was suspended, never finds
        // anything again: both start over.
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated { () -> Void in
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .ready:
                    self.browserProblem = nil
                    self.showProblem()
                case .waiting(let error):
                    Self.logger.error("Browser waits: \(error.localizedDescription, privacy: .public)")
                    self.browserProblem = Self.notAllowed
                    self.showProblem()
                case .failed(let error):
                    Self.logger.error("Browser: \(error.localizedDescription, privacy: .public)")
                    self.failedToRun()
                default:
                    break
                }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    private static var notAllowed: String {
        String(localized: "Metrix may not use the local network. Allow it in Privacy & Security.")
    }

    private func showProblem() {
        let next = listenerProblem ?? browserProblem
        if problem != next { problem = next }
    }

    /// How long to wait after the given number of failures in a row.
    nonisolated static func startDelay(failures: Int) -> Duration {
        .seconds(min(60, 1 << min(max(failures, 1), 6)))
    }

    private func failedToRun() {
        // One that ran a while and then failed is not the same trouble again.
        let ranLong = startedAt.map { ContinuousClock.now - $0 > .seconds(120) } ?? false
        stop()
        startFailures = ranLong ? 1 : startFailures + 1
        startAgain = .now + Self.startDelay(failures: startFailures)
        // The first may only be the network changing: said if it lasts.
        problem = startFailures > 1 ? Self.notAllowed : nil
    }

    func stop() {
        listenerProblem = nil
        browserProblem = nil
        keysRead = nil
        startAgain = nil
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        for link in Array(links.values) { link.close() }
        links = [:]
        dialled = []
        lastResults = []
        redialTask?.cancel()
        redialTask = nil
        redials = 0
        accountDevices = nil
        devicesAccount = nil
        devicesRequest = nil
        devicesFetched = nil
        peers = []
        keys = nil
        greetedAs = nil
    }

    /// Dials again a device still advertised whose link dropped: the
    /// browser tells only of changes, and it has not changed. Waits longer
    /// each time, up to a minute.
    private func redial() {
        redials = min(redials + 1, 6)
        let wait = Duration.seconds(min(60, 2 << redials))
        redialTask?.cancel()
        redialTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.redialTask = nil
            guard self.browser != nil else { return }
            self.found(self.lastResults)
        }
    }

    private func found(_ results: Set<NWBrowser.Result>) {
        lastResults = results
        guard isOn, browser != nil, let keys else { return }
        var present: Set<String> = []
        var refused = false
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            present.insert(name)
            guard case .bonjour(let record) = result.metadata, keys.accepts(record.dictionary) else { continue }
            // One connection for two devices: the one whose name sorts first dials.
            guard ownName < name, !dialled.contains(name) else { continue }
            guard adopt(NWConnection(to: result.endpoint, using: keys.parameters()), dialledName: name) else {
                // No room for it now, and the browser will not name it again.
                refused = true
                continue
            }
            dialled.insert(name)
        }
        dialled.formIntersection(present)
        if refused, redialTask == nil || redialTask?.isCancelled == true { redial() }
    }

    @discardableResult
    private func adopt(_ connection: NWConnection, dialledName: String?) -> Bool {
        let pending = links.values.filter { $0.hello == nil }.count
        let greeted = links.count - pending
        guard isOn, listener != nil, pending < Self.mostPending, greeted < Self.mostPeers else {
            connection.cancel()
            return false
        }
        let link = NearbyLink(connection: connection, dialledName: dialledName)
        links[ObjectIdentifier(link)] = link
        link.canReceive = { [weak self, weak link] in
            guard let self, let link else { return false }
            return self.isOn && self.links[ObjectIdentifier(link)] === link
                && self.greetedAs == .some(self.userId)
        }
        link.onReady = { [weak self] link in
            self?.redials = 0
            self?.greet(link)
        }
        link.onMessage = { [weak self] link, message in self?.received(message, from: link) }
        link.onClose = { [weak self] link in
            guard let self else { return }
            links[ObjectIdentifier(link)] = nil
            if let name = link.dialledName {
                dialled.remove(name)
                redial()
            }
            refreshPeers()
        }
        link.start()
        return true
    }

    private func greet(_ link: NearbyLink) {
        var hello = NearbyMessage(kind: .hello, deviceName: Self.deviceName)
        hello.supportsPriority = true
        if userId != nil, let account = (service as? MatrixService)?.knownAccount() {
            hello.userId = account.userId
            hello.homeserver = account.homeserver
            hello.matrixDeviceId = service?.deviceId()
        }
        link.send(hello)
    }

    // MARK: - Messages

    private var userId: String? {
        guard let service, case .loggedIn = service.authState else { return nil }
        return service.userId()
    }

    private func isSameAccount(_ link: NearbyLink) -> Bool {
        guard let userId, let other = link.hello?.userId, userId == other else { return false }
        // Share only after the server lists this device for the current account.
        guard devicesAccount == userId, let devices = accountDevices else { return false }
        guard let device = link.hello?.matrixDeviceId else { return false }
        return devices.contains(device)
    }

    /// The account's devices, as the server lists them, for checking peers.
    @ObservationIgnored private var accountDevices: Set<String>?
    @ObservationIgnored private var devicesAccount: String?
    @ObservationIgnored private var devicesRequest: UUID?
    @ObservationIgnored private var devicesFetched: ContinuousClock.Instant?

    /// Fetched now and then: a device signed in since shows up.
    private func refreshAccountDevices() {
        guard let service, let account = userId else { return }
        if devicesAccount != account {
            accountDevices = nil
            devicesFetched = nil
            devicesRequest = nil
            devicesAccount = account
        }
        guard devicesRequest == nil else { return }
        if let devicesFetched, ContinuousClock.now - devicesFetched < .seconds(60) { return }
        devicesFetched = .now
        let request = UUID()
        devicesRequest = request
        Task { @MainActor [weak self] in
            let list = try? await service.getDevices()
            guard let self, devicesRequest == request else { return }
            devicesRequest = nil
            guard userId == account, devicesAccount == account else { return }
            let previouslyAllowed = Set(links.values.filter { isSameAccount($0) }.map { ObjectIdentifier($0) })
            accountDevices = list.map { Set($0.map(\.id)) }
            refreshPeers()
            guard list != nil else { return }
            for link in links.values where link.isReady && isSameAccount(link)
                && !previouslyAllowed.contains(ObjectIdentifier(link)) {
                sendSnapshot(to: link)
            }
        }
    }

    private func received(_ message: NearbyMessage, from link: NearbyLink) {
        guard isOn, !link.isClosed, links[ObjectIdentifier(link)] === link,
              greetedAs == .some(userId) else { link.close(); return }
        switch message.kind {
        case .hello:
            refreshAccountDevices()
            refreshPeers()
            if userId == nil, let account = Self.account(in: message) {
                offeredAccount = account
            }
            if isSameAccount(link) { sendSnapshot(to: link) }
        case .priority:
            guard isSameAccount(link), let userId, let pulse = message.priority else { return }
            NotificationPriority.receive(pulse, account: userId)
        case .activity:
            guard isSameAccount(link) else { return }
            apply(message)
        case .spaces:
            guard isSameAccount(link), let userId, let ids = message.spaceIds, let time = message.time else { return }
            CombinedSpaces.shared.adopt(ids, chosenAt: time, account: userId)
        }
    }

    /// The account in a hello, if it is one the sign-in page may show.
    static func account(in message: NearbyMessage) -> KnownAccount? {
        guard let userId = message.userId, let homeserver = message.homeserver, userId.hasPrefix("@"),
              userId.count <= 255, URL(string: homeserver)?.scheme == "https" else { return nil }
        return KnownAccount(userId: userId, homeserver: homeserver)
    }

    /// Shows a message from a device nearby in its room's row, if it is newer
    /// than what this device has, and has this device sync now. The row's
    /// next update from the server replaces it.
    func apply(_ message: NearbyMessage) {
        // Checked before trimming: a time far ahead is refused, not made "now".
        guard let service, let userId, sharedFor == userId, let raw = message.entry, raw.isPlausible else { return }
        let entry = raw.trimmed
        // Only rooms this account is in: anything else is not kept, so what
        // a peer sends cannot grow without end.
        guard let room = service.rooms.first(where: { $0.id == entry.roomId }) else { return }
        let time = Date(timeIntervalSince1970: entry.time)
        shared[entry.roomId] = max(shared[entry.roomId] ?? .distantPast, time)
        if shared.count > Self.mostShared {
            let known = Set(service.rooms.map(\.id))
            shared = shared.filter { known.contains($0.key) }
        }
        syncSoon()
        entry.apply(to: room)
    }

    /// One sync for any number of messages that came together.
    private func syncSoon() {
        guard !syncsSoon else { return }
        syncsSoon = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            syncsSoon = false
            service?.startSyncIfNeeded()
        }
    }

    private func activity(of room: RoomSummary) -> NearbyMessage? {
        ActivityEntry(room).map(NearbyMessage.init)
    }

    func sharePriority() {
        guard isOn, greetedAs == .some(userId) else { return }
        for link in links.values where link.isReady && isSameAccount(link) { sendPriority(to: link) }
    }

    private func sendPriority(to link: NearbyLink) {
        guard link.hello?.supportsPriority == true, let current = NotificationPriority.current, current.account == userId else { return }
        var message = NearbyMessage(kind: .priority)
        message.priority = current.pulse
        link.send(message)
    }

    private func sendSnapshot(to link: NearbyLink) {
        guard isOn, !link.isClosed, !link.sentSnapshot, let service else { return }
        link.sentSnapshot = true
        sendPriority(to: link)
        for entry in ActivityEntry.newest(in: service.rooms, limit: Self.batchSize) {
            link.send(NearbyMessage(entry))
        }
        if let message = spacesMessage() { link.send(message) }
    }

    /// The account's choice of spaces shown together, if one was made here
    /// or came from another device.
    private func spacesMessage() -> NearbyMessage? {
        guard let userId, let choice = CombinedSpaces.shared.choice(account: userId) else { return nil }
        return NearbyMessage(kind: .spaces, time: choice.time, spaceIds: choice.ids)
    }

    /// Tells the devices of the same account of a new choice of spaces.
    private func shareSpaces() {
        guard let userId, CombinedSpaces.shared.choiceTime(account: userId) > sentSpaces,
              let message = spacesMessage(), let time = message.time else { return }
        sentSpaces = time
        for link in links.values where link.isReady && isSameAccount(link) { link.send(message) }
    }

    /// Sends the rooms whose newest message changed since the last look.
    /// Until this device's own sync runs, what changes is what it loads, not news.
    private func shareNewMessages() {
        guard let service, let userId else { return }
        if sharedFor != userId {
            shared = [:]
            sharedFor = userId
        }
        let receivers = links.values.filter { $0.isReady && isSameAccount($0) }
        // With no peers, advance the baseline without sorting a backlog every tick.
        let isNews = !receivers.isEmpty && service.syncState == .running
        var changed: [RoomSummary] = []
        for room in service.rooms {
            guard let time = room.lastMessageTimestamp else { continue }
            if let known = shared[room.id], known >= time { continue }
            if isNews {
                changed.append(room)
            } else {
                shared[room.id] = time
            }
        }
        guard !changed.isEmpty else { return }
        let batch = changed
            .sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }
            .prefix(Self.batchSize)
        for room in batch {
            shared[room.id] = room.lastMessageTimestamp
            guard let message = activity(of: room) else { continue }
            for link in receivers { link.send(message) }
        }
    }

    private func refreshPeers() {
        let next = links.values
            .filter { $0.hello != nil }
            .map { link in
                let standing: Peer.Standing = link.hello?.userId == nil
                    ? .signedOut : isSameAccount(link) ? .sameAccount : .otherAccount
                return Peer(
                    id: ObjectIdentifier(link), name: String((link.hello?.deviceName ?? "Metrix").prefix(64)), standing: standing,
                    matrixDeviceId: standing == .sameAccount ? link.hello?.matrixDeviceId.map { String($0.prefix(64)) } : nil)
            }
            .sorted { $0.name < $1.name }
        if next != peers { peers = next }
    }

    private static var deviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        UIDevice.current.name
        #endif
    }
}

/// In the Devices & Sync settings.
struct NearbyDevicesSection: View {
    @Bindable private var nearby = NearbyDevices.shared

    var body: some View {
        Section {
            Toggle("Share with Nearby Devices", isOn: $nearby.isOn)
            if nearby.isOn {
                if let problem = nearby.problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                } else if nearby.peers.isEmpty {
                    LabeledContent("Devices", value: String(localized: "None found"))
                } else {
                    ForEach(nearby.peers) { peer in
                        LabeledContent(peer.name, value: Self.describe(peer.standing))
                    }
                }
            }
        } header: {
            Text("Nearby Devices")
        } footer: {
            Text("Metrix on your other devices on the same network shows new messages before the server sends them, and a device that is signed out learns your Matrix ID and server. Only devices with your iCloud Keychain can connect, and the connection is encrypted. Turn this on on each device.")
        }
    }

    private static func describe(_ standing: NearbyDevices.Peer.Standing) -> String {
        switch standing {
        case .sameAccount: String(localized: "Connected")
        case .otherAccount: String(localized: "Other account")
        case .signedOut: String(localized: "Signed out")
        }
    }
}
