// Copyright 2026 Denis Florent Media Group SRL
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import SwiftUI
import UIKit
import PushKit
import RelayKit

/// Where the homeserver sends this device's notifications, and the token
/// Apple gave the device to receive them.
@Observable
final class PushRegistration {
    /// The one the app delegate fills in and the app reads.
    static let shared = PushRegistration()

    enum State { case waiting, registering, registered, retrying, removing, disabled, invalid, unsupported }
    var state = State.waiting
    var tokenFailed = false
    var retry = 0

    func retryRegistration() {
        tokenFailed = false
        UIApplication.shared.registerForRemoteNotifications()
        retry += 1
    }

    /// Set until the next sign-in: a launch in between asks for no token.
    private static let signedOutKey = "push.signedOut"
    var isSignedOut: Bool { store.bool(forKey: Self.signedOutKey) }

    func signedIn() {
        store.removeObject(forKey: Self.signedOutKey)
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// Offline, the server never learns of it and goes on pushing: Apple is
    /// told to deliver none of it.
    func signedOut() {
        store.set(true, forKey: Self.signedOutKey)
        deviceToken = nil
        UIApplication.shared.unregisterForRemoteNotifications()
    }

    static let appId = APNsDestination.configured?.appID

    /// The device token, in hexadecimal, once Apple has given one.
    var deviceToken: String?

    /// A successful registration is distinct from an active gateway or a
    /// recent visible APNs acceptance. None proves that the user saw a push.
    private var preferences: PushSnapshot?
    private var account: String?
    private var lastPolicy: (policy: PushPreferences, device: String, revision: String)?
    @ObservationIgnored private var knownBridges: [String] = []
    /// Whether the server was asked since this launch.
    @ObservationIgnored private var asked = false

    /// The last rules the server gave. Kept on the device: iOS may start the
    /// app in the background, where the server is not asked for them.
    struct Saved: Codable {
        let owner: String
        let snapshot: PushSnapshot
        /// Whether pushes were seen to arrive then, through which registration.
        var ready: Bool
        let date: Date
        let pusher: String?
        let gateway: String
    }
    static let savedKey = "push.lastRules"
    /// How long an earlier launch's evidence of delivery counts.
    private static let evidence: TimeInterval = 6 * 3600
    private static var chosenGateway: String { UserDefaults.standard.string(forKey: PushServer.storageKey) ?? "" }

    @ObservationIgnored private lazy var saved: Saved? = store.data(forKey: Self.savedKey)
        .flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
    @ObservationIgnored private let store: UserDefaults

    init(store: UserDefaults = .standard) { self.store = store }

    /// Takes up the rules of an earlier launch until the server gives its own.
    private func restore(for owner: String) {
        guard lastPolicy == nil, account == nil || account == owner, let saved, saved.owner == owner else { return }
        account = owner
        knownBridges = saved.snapshot.bridgeIds
        lastPolicy = (saved.snapshot.policy, saved.snapshot.device, saved.snapshot.revision)
    }

    /// Not asked yet since the launch, but the same registration worked a few
    /// hours ago.
    private func workedLately(for owner: String) -> Bool {
        guard !asked, !tokenFailed, let saved, saved.owner == owner, saved.ready,
              store.object(forKey: PushServer.enabledKey) as? Bool != false,
              saved.gateway == Self.chosenGateway, let currentPusher, currentPusher == saved.pusher,
              abs(saved.date.timeIntervalSinceNow) < Self.evidence else { return false }
        return switch state {
        case .waiting, .registering, .registered: true
        case .retrying, .removing, .disabled, .invalid, .unsupported: false
        }
    }

    private func save(_ result: PushSnapshot?, owner: String) {
        if let result {
            let next = Saved(owner: owner, snapshot: result, ready: acceptsVisiblePush(for: owner), date: .now,
                             pusher: currentPusher, gateway: Self.chosenGateway)
            // Renew positive delivery evidence periodically, not on every poll.
            if let old = saved, old.owner == next.owner, old.pusher == next.pusher,
               old.gateway == next.gateway, old.ready == next.ready, old.snapshot == result,
               !next.ready || (0..<Self.evidence / 12).contains(next.date.timeIntervalSince(old.date)) {
                return
            }
            saved = next
        } else {
            guard saved?.owner == owner, saved?.ready == true else { return }
            saved?.ready = false
        }
        if let data = try? JSONEncoder().encode(saved) { store.set(data, forKey: Self.savedKey) }
    }

    /// The registration is being made anew: what was known of its delivery is
    /// void, the account's restrictions are not.
    func invalidate(for owner: String?) {
        guard let owner else { return receive(nil, owner: nil) }
        restore(for: owner)
        guard account == owner else { return receive(nil, owner: owner) }
        preferenceGeneration &+= 1
        preferences = nil
    }

    /// Signed out.
    func forget() {
        receive(nil, owner: nil)
        saved = nil
        store.removeObject(forKey: Self.savedKey)
    }
    @ObservationIgnored private var matches: [String: (ids: [String], expiry: Date)] = [:]
    @ObservationIgnored private var resolving: [String: (id: UUID, task: Task<[String]?, Never>)] = [:]
    private(set) var preferenceGeneration = 0
    var policyRevision: String? { lastPolicy?.revision }
    var gatewayActive: Bool? { preferences?.active }
    private var currentPusher: String? {
        guard let appID = Self.appId else { return nil }
        return deviceToken.map { PushSnapshot.pusherID(app: appID, token: $0) }
    }
    @ObservationIgnored private var repair = PushServer.RegistrationRepair()

    func checkRegistration(owner: String) {
        guard owner == account, state == .registered, !tokenFailed, let currentPusher else { return }
        if repair.shouldRetry(owner: owner, identifier: currentPusher, registered: preferences?.registeredPushers) {
            // The APNs token is still valid. Repeat only the Matrix pusher request.
            retry += 1
        }
    }

    var registrationMissing: Bool {
        guard state == .registered, let currentPusher, let ids = preferences?.registeredPushers else { return false }
        return !ids.contains(currentPusher)
    }
    var isDelivering: Bool {
        state == .registered && !tokenFailed && !registrationMissing && gatewayActive == true
    }

    func confirmedAlert(for owner: String?) -> Bool {
        guard acceptsVisiblePush(for: owner), let currentPusher else { return false }
        return preferences?.readyPushers?.contains(currentPusher) == true
    }

    func acceptsVisiblePush(for owner: String?) -> Bool {
        guard let owner, account == owner, isDelivering else { return false }
        guard preferences?.deliveryReady == true, let currentPusher else { return false }
        return preferences?.readyPushers?.contains(currentPusher) ?? true
    }

    /// Only an applicable restriction or a confirmed route should suppress fallback.
    func expectsRemoteAlert(for owner: String?, generic: Bool, duringWake: Bool) -> Bool {
        guard let owner else { return duringWake }
        restore(for: owner)
        guard owner == account, lastPolicy != nil else { return duringWake }
        return acceptsVisiblePush(for: owner) || workedLately(for: owner) || (generic && (isDelivering || duringWake))
    }

    // A task group waits for even an uncancellable child when leaving scope.
    // Closing the stream releases the banner immediately; late results are discarded.
    nonisolated static func boundedBridgeLookup(
        timeout: Duration = .seconds(2),
        lookup: @escaping @Sendable () async -> [String]?
    ) async -> [String]? {
        guard !Task.isCancelled else { return nil }
        let (stream, result) = AsyncStream<[String]>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let request = Task {
            if let ids = await lookup(), !Task.isCancelled { result.yield(ids) }
            result.finish()
        }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            result.finish()
        }
        defer {
            result.finish()
            request.cancel()
            timer.cancel()
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }

    func bridges(service: MatrixService, owner: String, event: String?, sender: String) async -> [String]? {
        await resolveBridges(owner: owner, event: event, sender: sender) { event, revision in
            try? await service.notificationBridges(owner: owner, event: event, sender: sender, revision: revision)
        }
    }

    func cachedBridges(owner: String, sender: String) -> [String]? {
        guard owner == account, let cached = matches[owner + "\0" + sender], cached.expiry > .now else { return nil }
        return cached.ids
    }

    func resolveBridges(owner: String, event: String?, sender: String,
                        lookup: @escaping @Sendable (String, String) async -> [String]?) async -> [String]? {
        restore(for: owner)
        guard owner == account, let lastPolicy, lastPolicy.policy.bridges.values.contains(where: {
            $0.mute || $0.background == true || $0.silent || $0.hidePreview
        }) else { return [] }
        guard !sender.isEmpty else { return nil }
        let key = owner + "\0" + sender
        if let cached = cachedBridges(owner: owner, sender: sender) { return cached }
        let revision = lastPolicy.revision
        // The server matches the sender namespace, independent of the room.
        // Concurrent messages share the lookup. Receipts stay event-specific.
        let flight: (id: UUID, task: Task<[String]?, Never>)
        if let existing = resolving[key] {
            flight = existing
        } else {
            guard let event, event.hasPrefix("$") else { return nil }
            flight = (UUID(), Task {
                await Self.boundedBridgeLookup { await lookup(event, revision) }
            })
            resolving[key] = flight
        }
        let resolved = await flight.task.value
        if resolving[key]?.id == flight.id { resolving[key] = nil }
        guard let ids = resolved, !flight.task.isCancelled, owner == account,
              self.lastPolicy?.revision == revision else { return nil }
        if matches.count >= 512 { matches.removeAll(keepingCapacity: true) }
        matches[key] = (ids, Date.now.addingTimeInterval(60))
        return ids
    }

    func receive(_ result: PushSnapshot?, owner: String?) {
        preferenceGeneration &+= 1
        // A failed refresh invalidates delivery evidence, not the same
        // account's restrictions. Never carry them across logout or switch.
        if owner == nil || account != owner || (result != nil && result?.revision != lastPolicy?.revision) {
            matches.removeAll()
            for flight in resolving.values { flight.task.cancel() }
            resolving.removeAll()
            lastPolicy = nil
        }
        if let result {
            lastPolicy = (result.policy, result.device, result.revision)
            knownBridges = result.bridgeIds
        }
        account = owner
        preferences = result
        if let owner {
            asked = true
            save(result, owner: owner)
        }
    }

    func presentation(owner: String?, room: String, sender: String, bridges: [String]?,
                      spaces: @autoclosure () -> [String]) -> (alert: PushPreferences.LocalAlert, generic: Bool) {
        guard let owner else { return (.normal, false) }
        restore(for: owner)
        guard account == owner, let lastPolicy else { return (.normal, false) }
        let policy = lastPolicy.policy
        // Not answered: a muted bridge must not silence everyone else.
        let bridges = bridges ?? policy.likelyBridges(sender: sender, owner: owner, known: knownBridges)
        return policy.localPresentation(device: lastPolicy.device, room: room, sender: sender,
                                        spaceIDs: policy.spaces.isEmpty ? [] : spaces(), bridgeIDs: bridges)
    }
}

/// Receives the device token, which only an application delegate is told.
final class MetrixAppDelegate: NSObject, UIApplicationDelegate {
    private var voip: PKPushRegistry?

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        await BackgroundFetch.shared.receivePush(userInfo, active: application.applicationState == .active)
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        if !push.isSignedOut { application.registerForRemoteNotifications() }
        guard CallPush.ringsClosedApp else { return true }
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        voip = registry
        registry.desiredPushTypes = [.voIP]
        return true
    }

    private var push: PushRegistration { .shared }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        push.tokenFailed = false
        push.deviceToken = deviceToken.map { byte in
            let hex = String(byte, radix: 16)
            return byte < 0x10 ? "0" + hex : hex
        }.joined()
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        // Messages still arrive while the app runs; with it closed, nothing
        // does until a later launch registers.
        push.tokenFailed = true
        push.deviceToken = nil
    }
}

// This token has no gateway pusher: only the decrypting extension forwards calls.
extension MetrixAppDelegate: @preconcurrency PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {}

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping () -> Void) {
        CallCenter.shared.receivePush(payload.dictionaryPayload, mustReport: true, completion: completion)
    }

    @available(iOS 26.4, *)
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingVoIPPushWith payload: PKPushPayload,
                      metadata: PKVoIPPushMetadata, withCompletionHandler completion: @escaping () -> Void) {
        CallCenter.shared.receivePush(payload.dictionaryPayload, mustReport: metadata.mustReport, completion: completion)
    }
}
