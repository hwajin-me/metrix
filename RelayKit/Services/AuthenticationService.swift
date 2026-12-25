// Copyright 2026 Link Dupont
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

import CryptoKit
import Foundation
import os
import RelayInterface
import Synchronization
#if os(iOS)
import UIKit
#endif

private let logger = Logger(subsystem: "us.myong.metrix", category: "Authentication")

/// Outcome of an attempt to restore a previously saved session.
///
/// Distinguishes "no keychain session at all" (→ login screen) from
/// "session exists but we couldn't reach the homeserver" (→ restore
/// the user into a cache-only experience and retry once connectivity
/// returns).
enum RestoreOutcome {
    /// No saved session in the keychain. Caller should show login.
    case noSavedSession
    /// Session restored successfully and is ready for sync.
    case restored(ClientProxy, userId: String)
    /// A session is saved but the homeserver couldn't be reached
    /// (no network, well-known discovery failed, connection timed out).
    /// Caller should treat the user as logged-in but with sync stuck
    /// offline, and retry the full restore when connectivity returns.
    case offlineWithSavedSession(userId: String, homeserverUrl: String)
    /// A session is saved and local data exists, but the key that encrypted
    /// it is gone from the Keychain. The data is permanently unreadable —
    /// that is what encrypting it bought — so the caller must explain rather
    /// than show a login screen that makes it look like the messages were
    /// lost.
    case localDataUnreadable(userId: String)
    /// The Keychain would not supply the key that encrypts local data, so no
    /// client was built. Distinct from ``localDataUnreadable(userId:)``: the key
    /// may well still exist, and trying again once the Keychain responds can
    /// succeed.
    case keychainUnavailable
    /// A session is saved but restore failed for a non-network reason
    /// (auth invalidated, schema mismatch, etc.). Caller should show
    /// an error.
    case failed(Error)
}

/// Handles Matrix authentication: password login, OAuth/OIDC, session restore, and logout.
///
/// ``AuthenticationService`` encapsulates all authentication-related logic, including
/// building SDK clients via ``ClientBuilderProxy``, managing keychain-persisted sessions,
/// and coordinating OAuth browser flows. It produces an authenticated ``ClientProxy`` that
/// the caller (``MatrixService``) retains for further operations.
///
/// The OAuth browser flow is decoupled from this service: callers provide an `openURL`
/// closure that opens the authorization URL and returns the callback URL. This allows
/// SwiftUI views to use `@Environment(\.webAuthenticationSession)` without coupling
/// the service to AppKit or AuthenticationServices.
/// Thrown when the Keychain will not supply the local store key.
///
/// Metrix stores nothing unencrypted, so without the key it stores nothing: no
/// client is built at all.
struct KeychainUnavailableError: Error {}

/// The homeserver answered over plain `http`, which would carry the password
/// and every access token in the clear.
struct InsecureHomeserverError: LocalizedError {
    let homeserver: String

    var errorDescription: String? {
        "\(homeserver) is not an https server. Metrix only signs in over https."
    }
}

@MainActor
final class AuthenticationService {

    private let networkMonitor: NetworkMonitor
    var activityLog: ActivityLog?

    /// Where the local store key comes from. The Keychain in the app; a stub in
    /// tests, which is the only way to exercise a Keychain that refuses.
    private let storeKey: () -> Data?

    init(networkMonitor: NetworkMonitor, storeKey: @escaping () -> Data? = KeychainService.loadOrCreateStoreKey) {
        self.networkMonitor = networkMonitor
        self.storeKey = storeKey
        // One-time cleanup: builds before the data-protection flag left session
        // tokens in the legacy keychain, outside ThisDeviceOnly protection.
        KeychainService.purgeLegacyItems()
    }

    // MARK: - Data Paths

    /// Where the local message search index lives.
    ///
    /// Kept apart from the SDK's own stores because its lifecycle differs: it
    /// can be deleted and rebuilt without touching crypto state.
    static var searchIndexDirectory: URL {
        applicationSupport.appending(path: searchIndexSubdirectory)
    }

    /// Keeps a directory out of Time Machine and other backups.
    ///
    /// The store and the index hold every decrypted message, under a key
    /// that lives only in this Mac's Keychain. Encrypted or not, a copy on a
    /// backup disk is a copy nobody asked for, and one that outlives sign-out.
    static func excludeFromBackup(_ directory: URL) {
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    #if DEBUG
    private static let searchIndexSubdirectory = "Relay/search-index-debug"
    #else
    private static let searchIndexSubdirectory = "Relay/search-index"
    #endif

    private static var applicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// Records which key wrote the index currently on disk.
    ///
    /// Beside the index rather than inside it: the SDK owns that directory and
    /// replaces its contents wholesale.
    static var searchIndexStampURL: URL {
        applicationSupport.appending(path: searchIndexSubdirectory + ".keycheck")
    }

    /// The index directory to hand the client builder, with any index written
    /// by a different key discarded first.
    ///
    /// The index is encrypted with the Keychain store key, but nothing on disk
    /// recorded *which* key. Change that key — a Keychain reset, a restore onto
    /// another Mac, the legacy purge this app once shipped — and the SDK opens
    /// the stale index and fails per room, mid-search, with "invalid MAC of the
    /// store key". The SQLite stores have a recovery path for exactly that
    /// (``RestoreOutcome/localDataUnreadable(userId:)``); the index had none, so
    /// it stayed broken for good, one alert per keystroke.
    ///
    /// Discarding is the whole answer: the index is derived data, rebuilt from
    /// the store, so there is nothing to preserve and no decision worth putting
    /// in front of anyone.
    static func prepareSearchIndexDirectory(password: String) -> URL? {
        let directory = searchIndexDirectory
        do {
            if try prepareIndex(directory: directory, stamp: searchIndexStampURL, password: password) {
                logger.info("Discarded a stale search index")
            }
            return directory
        } catch {
            // Keep chat available without handing an unusable store to the SDK.
            logger.error("Could not prepare the local message index. Retrying on next launch.")
            return nil
        }
    }

    /// Testable with isolated paths. Returns true only for an actual discard.
    @discardableResult
    static func reconcileSearchIndex(directory: URL, stamp: URL, password: String) -> Bool {
        (try? prepareIndex(directory: directory, stamp: stamp, password: password)) ?? false
    }

    @discardableResult
    static func prepareIndex(directory: URL, stamp: URL, password: String) throws -> Bool {
        let fm = FileManager.default
        let current = searchIndexFingerprint(of: password)
        var isDirectory: ObjCBool = false
        let exists = fm.fileExists(atPath: directory.path, isDirectory: &isDirectory)
        if exists && !isDirectory.boolValue { throw CocoaError(.fileWriteFileExists) }
        let matches = (try? String(contentsOf: stamp, encoding: .utf8)) == current
        if exists && matches {
            excludeFromBackup(directory)
            excludeFromBackup(stamp)
            return false
        }

        // Avoid materializing a list of thousands of room directories.
        var discarded = false
        if exists {
            var enumerationFailed = false
            let children = fm.enumerator(at: directory, includingPropertiesForKeys: [],
                                         options: [.skipsSubdirectoryDescendants]) { _, _ in
                enumerationFailed = true
                return false
            }
            guard let children else { throw CocoaError(.fileReadUnknown) }
            discarded = children.nextObject() != nil
            guard !enumerationFailed else { throw CocoaError(.fileReadUnknown) }
            if discarded { try fm.removeItem(at: directory) }
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        excludeFromBackup(directory)
        if !matches { try current.write(to: stamp, atomically: true, encoding: .utf8) }
        excludeFromBackup(stamp)
        return discarded
    }

    /// Drops the stamp so the next launch rebuilds the index.
    ///
    /// For when the SDK reports the index unreadable anyway — corruption rather
    /// than a key change. An index cannot be replaced underneath a client that
    /// holds it open, so the repair waits one launch, which is exactly what the
    /// message shown to the user promises.
    @discardableResult
    static func invalidateSearchIndexStamp(at stamp: URL = searchIndexStampURL) -> Bool {
        let fm = FileManager.default
        var directory: ObjCBool = false
        if fm.fileExists(atPath: stamp.path, isDirectory: &directory), directory.boolValue { return false }
        do { try fm.removeItem(at: stamp) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return true }
        catch { return false }
        return true
    }

    /// A domain-separated digest of the index password.
    ///
    /// The stamp sits unprotected beside the index, so it holds a hash and
    /// never the key itself. It only has to answer "same key or not".
    private static func searchIndexFingerprint(of password: String) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("us.myong.metrix.search-index.key-check.v1".utf8))
        hasher.update(data: Data(password.utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static var dataDirectory: URL {
        let url = StoreLocation.data
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        excludeFromBackup(url)
        return url
    }

    static var cacheDirectory: URL {
        let url = StoreLocation.cache
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Whether the SDK's data directory holds anything worth a key.
    ///
    /// An empty or absent directory is a first run, not a loss.
    static func hasLocalStoreData() -> Bool {
        localStores() == .present
    }

    enum LocalStores: Equatable { case present, absent, unknown }

    /// Whether the stores are there, kept apart from "cannot tell": a folder
    /// that cannot be read is not an empty one. Creates nothing.
    static func localStores() -> LocalStores {
        #if os(iOS)
        // Without the app group's container the path is the app's own, where
        // the stores never were.
        guard AppGroup.containerURL != nil else { return .unknown }
        #endif
        do {
            let contents = try FileManager.default.contentsOfDirectory(atPath: StoreLocation.data.path)
            return contents.isEmpty ? .absent : .present
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .absent
        } catch {
            return .unknown
        }
    }

    static func resetLocalSessionData() {
        // swiftlint:disable:next identifier_name
        let fm = FileManager.default
        try? fm.removeItem(at: dataDirectory)
        try? fm.removeItem(at: cacheDirectory)
    }

    /// Removes every local store, including the search index.
    ///
    /// ``resetLocalSessionData()`` deliberately leaves the search index alone,
    /// because it is rebuilt from a working store. When the store key is gone
    /// the index is encrypted with that same missing key and is just as
    /// unreadable, so recovering from that state has to take it too.
    static func resetAllLocalData() {
        resetLocalSessionData()
        try? FileManager.default.removeItem(at: searchIndexDirectory)
        try? FileManager.default.removeItem(at: searchIndexStampURL)
    }

    /// Deletes only the rebuildable cache directory (sync state, timeline events),
    /// preserving the data directory (crypto store, device identity).
    static func resetCacheData() {
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    /// The active session delegate, scoped to the current client lifecycle.
    ///
    /// A new delegate is created for each login/restore so that stale
    /// callbacks from a previous SDK client cannot overwrite the new
    /// session's tokens in the keychain.
    var sessionDelegate = KeychainSessionDelegate()

    func sessionForRestore() -> KeychainService.Lookup {
        sessionDelegate.sessionForRestore()
    }

    /// Writes refreshed tokens the Keychain refused before.
    func saveUnsavedSession() {
        sessionDelegate.saveUnsaved()
    }

    /// Throws while an earlier client still syncs. Every account's client uses
    /// the same directories, so none may be opened or deleted until then.
    var waitForStores: () async throws -> Void = {}

    /// The files and the Keychain themselves; tests must not delete them.
    var deleteFiles: (_ withSearchIndex: Bool) -> Void = { $0 ? resetAllLocalData() : resetLocalSessionData() }
    var deleteSession = {
        SessionSaveOrder.shared.barrier { KeychainService.delete() }
        KeychainService.deleteStoreKey()
    }

    /// For signing in, which starts with nothing on disk. `check` throws if
    /// what is there after the wait is another sign-in's.
    func clearStores(check: () throws -> Void = {}) async throws {
        try await waitForStores()
        try check()
        deleteFiles(false)
    }

    // MARK: - Builder Helpers

    /// Creates a ``ClientBuilderProxy`` with common configuration applied.
    ///
    /// Internal rather than private so `SecurityPolicyTests` can assert that
    /// the security posture — recipient strategy, store encryption, encrypted
    /// search index, user agent — actually reaches the builder. Every one of
    /// those guarantees is a single call in this method, and nothing else in
    /// the app would notice if one quietly disappeared.
    ///
    /// - Throws: ``KeychainUnavailableError`` when the Keychain will not supply
    ///   the store key. There is no unencrypted fallback: a store anyone with
    ///   the disk could read is the one outcome worse than not starting.
    /// - Parameter carryingUnsaved: false for a new sign-in, which must not
    ///   take another session's tokens along.
    func makeBuilder(carryingUnsaved: Bool = true) async throws -> ClientBuilderProxy {
        try await waitForStores()
        guard let key = storeKey() else {
            activityLog?.log(
                category: .auth, severity: .error, source: "AuthenticationService",
                summary: "Keychain refused the store key — not opening local storage"
            )
            throw KeychainUnavailableError()
        }
        let proxy = await ApiLink.shared.prepare()

        // Invalidate the previous delegate so any lingering SDK callbacks
        // from an old client are silently dropped.
        if carryingUnsaved { sessionDelegate.saveUnsaved() }
        let unsaved = carryingUnsaved ? sessionDelegate.unsaved : nil
        // Not revoked: a refresh the old client finishes still gets written,
        // or its spent refresh token would be all the Keychain has.
        sessionDelegate.invalidate(revoked: false)
        sessionDelegate = KeychainSessionDelegate(carrying: unsaved)
        sessionDelegate.activityLog = activityLog

        let builder = ClientBuilderProxy()
            // Encrypts the Olm account, Megolm sessions, device keys, cached
            // events and cached media at rest. The key lives in the Keychain,
            // ThisDeviceOnly.
            .encryptedSqliteStore(
                dataPath: Self.dataDirectory.path,
                cachePath: Self.cacheDirectory.path,
                key: key
            )
            .slidingSyncVersionBuilder(.discoverNative)
            .autoEnableCrossSigning(true)
            .autoEnableBackups(true)
            // Threads live in a panel of their own; the SDK keeps them and
            // their summaries current only when told to.
            .threadsEnabled(true, subscriptions: false)
            // MSC4153: only send room keys to devices signed by their owner's
            // published identity. Element switches this on in October 2026; Metrix
            // ships it on from the start, so an unverified device never receives
            // keys rather than receiving them until a deadline passes.
            .roomKeyRecipientStrategy(.identityBasedStrategy)
            .userAgent("Metrix")
            .setSessionDelegate(sessionDelegate)
        if let proxy { builder.proxy(proxy) }

        #if os(iOS)
        // The notification service extension opens the same stores; the
        // lock keeps the two processes from writing them, or refreshing the
        // session's tokens, at the same time.
        builder.crossProcessLockConfig(.multiProcess(holderName: "app"))
        #endif

        // The index holds decrypted message text, so it is encrypted with the
        // same key as the stores: it warrants exactly their protection, and one
        // key is one thing to lose rather than two.
        let password = key.base64EncodedString()
        if let directory = Self.prepareSearchIndexDirectory(password: password) {
            builder.searchIndexStore(path: directory.path, password: password)
        }

        return builder
    }

    // MARK: - Session Restore

    /// Attempts to restore a previously saved session from the keychain.
    ///
    /// Distinguishes "no saved session" from "homeserver couldn't be
    /// reached" so the caller (``MatrixService``) can choose between
    /// going to the login screen and entering an offline-restored
    /// cache-only state. See ``RestoreOutcome``.
    func restoreSession() async -> RestoreOutcome {
        let data: Data
        // Tokens this process was issued and the Keychain refused: the saved
        // ones were spent getting them.
        switch sessionForRestore() {
        case .found(let saved):
            data = saved
        case .notFound:
            activityLog?.log(
                category: .auth, severity: .info, source: "AuthenticationService",
                summary: "No saved session in keychain"
            )
            return .noSavedSession
        case .failed(let status):
            // Not "no session": a Keychain that did not answer. Treating it as
            // absent would send the user to sign in again as a new device.
            activityLog?.log(
                category: .auth, severity: .error, source: "AuthenticationService",
                summary: "Keychain did not answer for the saved session",
                detail: "OSStatus \(status)"
            )
            return .keychainUnavailable
        }
        guard let stored = try? JSONDecoder().decode(StoredSession.self, from: data) else {
            activityLog?.log(
                category: .auth, severity: .warning, source: "AuthenticationService",
                summary: "Saved session could not be decoded"
            )
            return .noSavedSession
        }

        guard Self.canUseSavedHomeserver(stored.homeserverUrl) else { return .noSavedSession }

        #if os(iOS)
        // On iPhone and iPad the keychain outlives the app: deleted and
        // installed again, Metrix finds the session but not the stores that
        // held its encryption keys. Restored, the session would run without
        // them, a device the user's others no longer trust. It is signed out
        // instead, as far as the server can be reached, and forgotten; the
        // user signs in again as a new device.
        //
        // Only when that is certain: revoking is for good. Before the first
        // unlock, when iOS starts the app ahead of time, or when the app
        // group's container or the folder cannot be read, the stores may be
        // there unseen. The session is then kept for a later try.
        switch Self.localStores() {
        case .present:
            break
        case .unknown:
            activityLog?.log(
                category: .auth, severity: .warning, source: "AuthenticationService",
                summary: "Local stores cannot be checked yet — keeping the session"
            )
            return .keychainUnavailable
        case .absent where !UIApplication.shared.isProtectedDataAvailable:
            activityLog?.log(
                category: .auth, severity: .warning, source: "AuthenticationService",
                summary: "Protected data unavailable — keeping the session"
            )
            return .keychainUnavailable
        case .absent:
            activityLog?.log(
                category: .auth, severity: .warning, source: "AuthenticationService",
                summary: "Saved session has no local stores — signing it out",
                metadata: ["userId": stored.userId]
            )
            await Self.signOut(stored)
            // Revoked: never to be written back.
            sessionDelegate.invalidate(revoked: true)
            SessionSaveOrder.shared.barrier { KeychainService.delete() }
            KeychainService.deleteStoreKey()
            return .noSavedSession
        }
        #endif

        // Data on disk with no key to open it. Checked before building,
        // because building would mint a fresh key and then fail deep inside
        // the SDK with a message about SQLite that means nothing to anyone.
        if Self.hasLocalStoreData() {
            switch KeychainService.lookUpStoreKey() {
            case .found:
                break
            case .notFound:
                activityLog?.log(
                    category: .auth, severity: .error, source: "AuthenticationService",
                    summary: "Local store key is missing — cached data cannot be decrypted",
                    metadata: ["userId": stored.userId]
                )
                return .localDataUnreadable(userId: stored.userId)
            case .failed(let status):
                // Not a lost key: a Keychain that did not answer. Reporting it
                // as lost would lead to "Clear Local Data" and destroy a store
                // that its key can still open.
                activityLog?.log(
                    category: .auth, severity: .error, source: "AuthenticationService",
                    summary: "Keychain did not answer for the store key",
                    detail: "OSStatus \(status)"
                )
                return .keychainUnavailable
            }
        }

        do {
            activityLog?.log(
                category: .auth, severity: .debug, source: "AuthenticationService",
                summary: "Restoring session",
                metadata: ["userId": stored.userId]
            )

            // The homeserver and sync version the session already knows:
            // nothing to discover, so the client opens without a network,
            // and the rooms and messages kept on disk show while offline.
            // A session saved with only a server name is looked up as before.
            // "example.org:8448" parses with a scheme of "example.org".
            let hasURL = ["https", "http"].contains(URL(string: stored.homeserverUrl)?.scheme?.lowercased() ?? "")
            let client = try await (hasURL
                ? makeBuilder().homeserverUrl(stored.homeserverUrl).slidingSyncVersionBuilder(.native)
                : makeBuilder().serverNameOrHomeserverUrl(stored.homeserverUrl))
                .buildClient()

            guard Self.canUseSavedHomeserver(client.homeserver()) else { return .noSavedSession }
            let session = Session(
                accessToken: stored.accessToken,
                refreshToken: stored.refreshToken,
                userId: stored.userId,
                deviceId: stored.deviceId,
                homeserverUrl: stored.homeserverUrl,
                oauthData: stored.oauthData,
                slidingSyncVersion: .native
            )
            try await client.restoreSession(session: session)

            let clientProxy = try ClientProxy(client: client)
            activityLog?.log(
                category: .auth, severity: .info, source: "AuthenticationService",
                summary: "Session restored from keychain",
                metadata: ["userId": stored.userId]
            )
            return .restored(clientProxy, userId: stored.userId)
        } catch is KeychainUnavailableError {
            return .keychainUnavailable
        } catch {
            if NetworkErrorClassifier.isOfflineShaped(error) {
                activityLog?.log(
                    category: .auth, severity: .warning, source: "AuthenticationService",
                    summary: "Session restore deferred — homeserver unreachable",
                    detail: error.localizedDescription
                )
                return .offlineWithSavedSession(
                    userId: stored.userId,
                    homeserverUrl: stored.homeserverUrl
                )
            }
            activityLog?.log(
                category: .auth, severity: .error, source: "AuthenticationService",
                summary: "Session restore failed",
                detail: error.localizedDescription
            )
            return .failed(error)
        }
    }

    // MARK: - Password Login

    /// Authenticates with the homeserver using a username and password.
    ///
    /// - Parameters:
    ///   - username: The Matrix username.
    ///   - password: The account password.
    ///   - homeserver: The homeserver URL or server name.
    /// - Returns: The authenticated ``ClientProxy`` and the user's Matrix ID.
    /// Refuses a homeserver reached over anything but `https`.
    ///
    /// The SDK accepts whatever the server name's well-known file points at,
    /// `http://` included, and the user typing a bare name would never see
    /// it. Debug builds exempt this Mac and its network, where the test
    /// server runs in the clear.
    static func requireSecureHomeserver(_ homeserver: String) throws {
        guard let url = URL(string: homeserver), url.scheme?.lowercased() == "https" else {
            #if DEBUG
            if let host = URL(string: homeserver)?.host(), LocalNetworkHost.contains(host) { return }
            #endif
            throw InsecureHomeserverError(homeserver: homeserver)
        }
    }

    func login(username: String, password: String, homeserver: String, deviceId: String? = nil) async throws -> (ClientProxy, String) {
        try await clearStores()

        let client = try await makeBuilder(carryingUnsaved: false)
            .serverNameOrHomeserverUrl(homeserver)
            .buildClient()
        try Self.requireSecureHomeserver(client.homeserver())

        try await client.login(
            username: username,
            password: password,
            initialDeviceName: "Metrix",
            deviceId: deviceId
        )

        let session = try client.session()
        saveSession(session)
        Self.signedInWithSSO = false

        let clientProxy = try ClientProxy(client: client)
        activityLog?.log(
            category: .auth, severity: .info, source: "AuthenticationService",
            summary: "Password login succeeded",
            metadata: ["userId": session.userId]
        )
        return (clientProxy, session.userId)
    }

    // MARK: - OAuth Login


    /// Initiates an OAuth/OIDC login flow, using the provided closure to open the browser.
    ///
    /// The `openURL` closure receives the OIDC authorization URL and must return the
    /// callback URL after the user completes authentication. Callers typically implement
    /// this using SwiftUI's `WebAuthenticationSession` environment value.
    ///
    /// - Parameters:
    ///   - homeserver: The homeserver URL or server name.
    ///   - openURL: A closure that opens the authorization URL in a browser and returns
    ///     the callback URL.
    /// - Returns: The authenticated ``ClientProxy`` and the user's Matrix ID.
    /// - Throws: If the homeserver doesn't support OIDC, the browser flow fails, or the
    ///   user cancels.
    func startOAuthLogin(
        homeserver: String,
        prompt: OAuthPrompt? = nil,
        openURL: @escaping @concurrent @Sendable (URL) async throws -> URL
    ) async throws -> (ClientProxy, String) {
        try await clearStores()

        let client = try await makeBuilder(carryingUnsaved: false)
            .serverNameOrHomeserverUrl(homeserver)
            .buildClient()
        try Self.requireSecureHomeserver(client.homeserver())

        let loginDetails = await client.homeserverLoginDetails()
        guard loginDetails.supportsOauthLogin() else {
            // a server without OAuth may still sign in through its
            // single sign-on page (m.login.sso), in the same browser sheet.
            if loginDetails.supportsSsoLogin() {
                return try await finishSSOLogin(client: client, openURL: openURL)
            }
            activityLog?.log(
                category: .auth, severity: .warning, source: "AuthenticationService",
                summary: "Homeserver does not support OIDC",
                metadata: ["homeserver": homeserver]
            )
            throw RelayError.oauthNotSupported
        }

        let oauthConfig = OAuthConfiguration(
            clientName: "Metrix",
            redirectUri: OAuthClientIdentity.redirectURI,
            clientUri: OAuthClientIdentity.clientURI,
            logoUri: OAuthClientIdentity.logoURI,
            tosUri: nil,
            policyUri: OAuthClientIdentity.policyURI,
            staticRegistrations: [:]
        )

        let authData: OAuthAuthorizationData
        do {
            authData = try await client.urlForOauth(
                oauthConfiguration: oauthConfig,
                prompt: prompt,
                loginHint: nil,
                deviceId: nil,
                additionalScopes: nil
            )
        } catch where prompt == nil && loginDetails.supportsSsoLogin() {
            // Such as a server that registers no new apps.
            activityLog?.log(
                category: .auth, severity: .warning, source: "AuthenticationService",
                summary: "OAuth login refused, using SSO: \(error.localizedDescription)"
            )
            return try await finishSSOLogin(client: client, openURL: openURL)
        }

        let loginURL = authData.loginUrl()
        guard let url = URL(string: loginURL) else {
            throw RelayError.oauthInvalidURL
        }

        activityLog?.log(
            category: .auth, severity: .info, source: "AuthenticationService",
            summary: "OAuth login flow started"
        )

        let callbackURL = try await openURL(url)

        try await client.loginWithOauthCallback(callbackUrl: callbackURL.absoluteString)

        let session = try client.session()
        saveSession(session)
        Self.signedInWithSSO = false

        let clientProxy = try ClientProxy(client: client)
        activityLog?.log(
            category: .auth, severity: .info, source: "AuthenticationService",
            summary: "OAuth login succeeded",
            metadata: ["userId": session.userId]
        )
        return (clientProxy, session.userId)
    }

    /// Signs in with the server's single sign-on (`m.login.sso`).
    /// - Parameter providerId: Which of the server's services to use; nil for
    ///   the server's own choice.
    func startSSOLogin(
        homeserver: String,
        providerId: String?,
        openURL: @escaping @concurrent @Sendable (URL) async throws -> URL
    ) async throws -> (ClientProxy, String) {
        try await clearStores()
        let client = try await makeBuilder(carryingUnsaved: false)
            .serverNameOrHomeserverUrl(homeserver)
            .buildClient()
        try Self.requireSecureHomeserver(client.homeserver())
        return try await finishSSOLogin(client: client, providerId: providerId, openURL: openURL)
    }

    /// Whether this account signed in with single sign-on, and so may have
    /// no password to confirm things with.
    static var signedInWithSSO: Bool {
        get { UserDefaults.standard.bool(forKey: "signedInWithSSO") }
        set { UserDefaults.standard.set(newValue, forKey: "signedInWithSSO") }
    }

    /// The single sign-on flow. The server's page sends the
    /// browser back to Metrix's own URL scheme with a login token.
    private func finishSSOLogin(
        client: Client,
        providerId: String? = nil,
        openURL: @escaping @concurrent @Sendable (URL) async throws -> URL
    ) async throws -> (ClientProxy, String) {
        let handler = try await client.startSsoLogin(
            redirectUrl: "\(OAuthClientIdentity.redirectScheme):/sso", idpId: providerId
        )
        guard let url = URL(string: handler.url()), url.scheme == "https" else {
            throw RelayError.oauthInvalidURL
        }
        activityLog?.log(
            category: .auth, severity: .info, source: "AuthenticationService",
            summary: "SSO login flow started"
        )
        let callbackURL = try await openURL(url)
        try await handler.finish(callbackUrl: callbackURL.absoluteString)

        let session = try client.session()
        saveSession(session)
        Self.signedInWithSSO = true
        // This flow, unlike the others, cannot name the device as it signs in.
        if let http = try? MatrixHTTP(homeserver: session.homeserverUrl, token: session.accessToken) {
            Task { _ = try? await http.call("PUT", ["v3", "devices", session.deviceId], body: ["display_name": "Metrix"]) }
        }
        let clientProxy = try ClientProxy(client: client)
        activityLog?.log(
            category: .auth, severity: .info, source: "AuthenticationService",
            summary: "SSO login succeeded",
            metadata: ["userId": session.userId]
        )
        return (clientProxy, session.userId)
    }

    /// Clears the persisted session and local SDK data.
    ///
    /// Also invalidates the current session delegate so any lingering
    /// SDK callbacks from the old client cannot write stale tokens.
    func clearSession() {
        forgetSession()
        // Everything, not only the stores: the search index holds decrypted
        // text, and the next account must not inherit it.
        deleteFiles(true)
    }

    /// Without the databases, which a sync may still use. Nobody can read them
    /// any more, as their key goes too, and the next sign-in deletes them.
    func forgetSession() {
        sessionDelegate.invalidate(revoked: true)
        deleteSession()
        activityLog?.log(
            category: .auth, severity: .info, source: "AuthenticationService",
            summary: "Session cleared"
        )
    }

    // MARK: - Private

    private static func canUseSavedHomeserver(_ homeserver: String) -> Bool {
        guard let url = URL(string: homeserver), let host = url.host()?.lowercased(),
              url.user == nil, url.password == nil else { return false }
        if url.scheme?.lowercased() == "https" { return true }
        guard url.scheme?.lowercased() == "http" else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
            || host.hasSuffix(".localhost") || host.hasSuffix(".test")
    }

    #if os(iOS)
    /// Signs a session out on its homeserver without building a client for
    /// it, so the device it belongs to is removed. Best effort: offline, or
    /// with a token already revoked, the device simply stays listed.
    private static func signOut(_ stored: StoredSession) async {
        guard Self.canUseSavedHomeserver(stored.homeserverUrl),
              let base = URL(string: stored.homeserverUrl) else { return }
        var request = URLRequest(url: base.appending(path: "_matrix/client/v3/logout"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(stored.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        request.timeoutInterval = 10
        _ = try? await URLSession.withoutRedirects.data(for: request)
    }
    #endif

    func saveSession(_ session: Session) {
        let stored = StoredSession(
            accessToken: session.accessToken,
            refreshToken: session.refreshToken,
            userId: session.userId,
            deviceId: session.deviceId,
            homeserverUrl: session.homeserverUrl,
            oauthData: session.oauthData
        )
        if let encoded = try? JSONEncoder().encode(stored) {
            // Refused, the session would live only in memory and the next
            // launch sign in again as a new device: kept, and written again.
            if !sessionDelegate.saveFirst(encoded) { sessionDelegate.keep(encoded) }
            activityLog?.log(
                category: .auth, severity: .debug, source: "AuthenticationService",
                summary: "Session saved to keychain"
            )
        } else {
            activityLog?.log(
                category: .auth, severity: .warning, source: "AuthenticationService",
                summary: "Failed to encode session for keychain"
            )
        }
    }
}

// MARK: - OIDC Session Delegate

/// The order of the session delegates, one per client: a refresh a replaced
/// client finishes late is written only while the client after it has
/// written nothing newer, and one the Keychain refuses is handed to the
/// newest delegate instead of being lost.
nonisolated final class SessionSaveOrder: Sendable {
    static let shared = SessionSaveOrder()

    private struct State {
        var next = 0
        var newestWritten = -1
        var late: (data: Data, generation: Int)?
    }
    private let state = Mutex(State())

    init() {}

    /// A new delegate's place in the order.
    func begin() -> Int {
        state.withLock { state in
            defer { state.next += 1 }
            return state.next
        }
    }

    /// Whether nothing newer than `generation`'s has been written.
    func mayWrite(_ generation: Int) -> Bool {
        state.withLock { $0.newestWritten <= generation }
    }

    /// Writes `data` for `generation` unless a newer client's tokens were
    /// written first, checked and written as one step across every client.
    /// - Returns: nil when newer tokens are there, else whether it was written.
    func commit(_ data: Data, from generation: Int, with write: (Data) -> Bool) -> Bool? {
        state.withLock { state in
            guard state.newestWritten <= generation else { return nil }
            guard KeychainService.exclusively({ write(data) }) == true else { return false }
            state.newestWritten = max(state.newestWritten, generation)
            if let late = state.late, late.generation <= generation { state.late = nil }
            return true
        }
    }

    /// Runs `body` (signing out: deleting the session) as newer than every
    /// client so far, so none of their late saves can write after it.
    func barrier(_ body: () -> Void) {
        state.withLock { state in
            state.newestWritten = state.next
            state.next += 1
            state.late = nil
            for _ in 0..<3 {
                if KeychainService.exclusively(body) != nil { return }
            }
            // Signing out must happen, so without the lock it deletes all the
            // same; the extension writes only under the lock, and its lock
            // fails as this one did. Whatever it wrote meanwhile of the same
            // session is deleted again once the lock can be had.
            let gone: StoredSession? = if case .found(let data) = KeychainService.lookUpSession() {
                try? JSONDecoder().decode(StoredSession.self, from: data)
            } else { nil }
            body()
            guard let gone else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                _ = KeychainService.exclusively {
                    guard case .found(let data) = KeychainService.lookUpSession(),
                          let held = try? JSONDecoder().decode(StoredSession.self, from: data),
                          held.userId == gone.userId, held.deviceId == gone.deviceId else { return }
                    KeychainService.delete()
                }
            }
        }
    }

    func wrote(_ generation: Int) {
        state.withLock { state in
            state.newestWritten = max(state.newestWritten, generation)
            if let late = state.late, late.generation <= generation { state.late = nil }
        }
    }

    func keepLate(_ data: Data, from generation: Int) {
        state.withLock { state in
            guard state.newestWritten <= generation else { return }
            state.late = (data, generation)
        }
    }

    /// Late tokens nothing newer has replaced.
    func late() -> Data? {
        state.withLock { state in
            guard let late = state.late, state.newestWritten <= late.generation else { return nil }
            return late.data
        }
    }

    func forgetLate() {
        state.withLock { $0.late = nil }
    }
}

final class KeychainSessionDelegate: ClientSessionDelegate, @unchecked Sendable {
    /// Guards against stale callbacks from a previous SDK client.
    ///
    /// When `AuthenticationService` creates a new client (e.g. on re-login),
    /// it invalidates the previous delegate so that any lingering token-refresh
    /// callbacks from the old Rust SDK client are silently dropped instead of
    /// overwriting the new session's tokens in the keychain.
    ///
    /// A mutex, held across the check *and* the write: the SDK calls in on its
    /// own threads while ``invalidate()`` runs on the main actor. With a plain
    /// flag, a refresh from the old client could pass the check, then land
    /// after the new session was saved — storing revoked tokens, and signing
    /// the user out on the next launch.
    private let state = Mutex(State())

    private struct State {
        var isValid = true
        /// Signed out: nothing of the session is written again.
        var isRevoked = false
        /// Tokens the server issued that the Keychain has not taken yet. The
        /// server has already spent the ones before them: they are kept, given
        /// to the SDK when it asks, and written again until one write holds.
        var unsaved: Data?
        /// What the Keychain held when it refused them. Changed since, it was
        /// written by another process, such as the notification service
        /// extension, with newer tokens still: those are kept instead.
        var refusedOver: Held = .unknown
    }

    /// What the Keychain held, as far as it could be read.
    enum Held: Sendable, Equatable {
        /// It could not be read: nothing is known of what another process
        /// wrote, and this process's tokens are the newest it knows.
        case unknown
        case known(Data?)

        init(_ lookup: KeychainService.Lookup) {
            switch lookup {
            case .found(let data): self = .known(data)
            case .notFound: self = .known(nil)
            case .failed: self = .unknown
            }
        }
    }

    /// Whether the kept tokens still are the newest: nil when the Keychain
    /// cannot be read now, and nothing is to be decided.
    private static func keptAreNewest(_ state: State, now: KeychainService.Lookup) -> Bool? {
        let current = Held(now)
        guard current != .unknown else { return nil }
        // Unknown when refused: another process's tokens can't be told from
        // the spent ones, so this process's are kept.
        guard case .known = state.refusedOver else { return true }
        return current == state.refusedOver
    }

    /// Where refreshed sessions are written. The Keychain in the app; a probe
    /// in tests, which must never touch the live session.
    private let write: @Sendable (Data) -> Bool
    private let read: @Sendable () -> KeychainService.Lookup
    /// Which of the delegates, one per client in turn, this one is.
    private let order: SessionSaveOrder
    private let generation: Int

    init(
        write: @escaping @Sendable (Data) -> Bool = { KeychainService.save($0) },
        read: @escaping @Sendable () -> KeychainService.Lookup = { KeychainService.lookUpSession() },
        carrying unsaved: (data: Data, over: Held)? = nil,
        order: SessionSaveOrder = .shared
    ) {
        self.write = write
        self.read = read
        self.order = order
        generation = order.begin()
        if let unsaved { state.withLock { $0.unsaved = unsaved.data; $0.refusedOver = unsaved.over } }
    }

    /// Tokens still to be written, and what the Keychain held when they were
    /// refused, for the delegate of the next client.
    var unsaved: (data: Data, over: Held)? {
        state.withLock { state in state.unsaved.map { ($0, state.refusedOver) } }
    }

    /// Activity log reference for reporting keychain operations.
    ///
    /// Set by ``AuthenticationService/makeBuilder()`` when creating a new delegate.
    /// Because this class is `nonisolated`, all activity log calls dispatch
    /// to `@MainActor`.
    weak var activityLog: ActivityLog?

    /// Marks this delegate as replaced. Its client's retrieve callbacks are
    /// ignored from now on. A refreshed session it is still told of is
    /// written, unless `revoked`, and only over the same account and device:
    /// a refresh spends the old refresh token, so dropping the new one would
    /// end the session.
    func invalidate(revoked: Bool) {
        state.withLock { $0 = State(isValid: false, isRevoked: revoked) }
        if revoked { order.forgetLate() }
    }

    /// Writes tokens the Keychain refused before, if any.
    func saveUnsaved() {
        let read = self.read, order = self.order, generation = self.generation
        let write: (Data) -> Bool = { [write] data in order.commit(data, from: generation, with: write) == true }
        state.withLock { state in
            guard state.isValid else { return }
            // A replaced client's refresh the Keychain refused, still newest,
            // written over the same account's session only.
            if state.unsaved == nil, let late = order.late() {
                guard case .found(let current) = read(),
                      let held = try? JSONDecoder().decode(StoredSession.self, from: current),
                      let kept = try? JSONDecoder().decode(StoredSession.self, from: late),
                      held.userId == kept.userId, held.deviceId == kept.deviceId else { return }
                _ = write(late)
                return
            }
            guard state.unsaved != nil else { return }
            Self.settle(&state, read: read, write: write)
        }
    }

    /// Kept tokens that still are the newest, written where the Keychain
    /// takes them; dropped when another process has written newer ones.
    private static func settle(
        _ state: inout State, read: () -> KeychainService.Lookup, write: ((Data) -> Bool)?
    ) {
        guard let data = state.unsaved else { return }
        switch keptAreNewest(state, now: read()) {
        case nil: return
        case false?: state.unsaved = nil
        case true?: if write?(data) == true { state.unsaved = nil }
        }
    }

    // Use the same winner for recovery and cold starts. A failed write can
    // leave a spent refresh token on disk while the current one is in memory.
    func sessionForRestore() -> KeychainService.Lookup {
        if let data = newestUnsaved() { return .found(data) }
        return read()
    }

    /// The kept tokens, while they still are the newest. Only read: the
    /// writes are left to ``saveUnsaved()``.
    func newestUnsaved() -> Data? {
        let read = self.read
        return state.withLock { state in
            guard state.isValid else { return nil }
            Self.settle(&state, read: read, write: nil)
            if let own = state.unsaved { return own }
            guard let late = order.late() else { return nil }
            // Never another account's or device's tokens.
            if case .found(let current) = read(),
               let held = try? JSONDecoder().decode(StoredSession.self, from: current),
               let kept = try? JSONDecoder().decode(StoredSession.self, from: late),
               held.userId != kept.userId || held.deviceId != kept.deviceId {
                return nil
            }
            return late
        }
    }

    /// The session of a sign-in, written as this client's, newer than any
    /// client's before it.
    func saveFirst(_ data: Data) -> Bool {
        order.commit(data, from: generation, with: write) == true
    }

    /// A session the Keychain refused at sign-in, kept to write again.
    func keep(_ data: Data) {
        // Read before the lock: a slow Keychain must not hold up the SDK's
        // refreshes waiting on it.
        let held = Held(read())
        state.withLock { state in
            guard state.isValid else { return }
            state.unsaved = data
            state.refusedOver = held
        }
    }

    func retrieveSessionFromKeychain(userId: String) throws -> Session {
        let isValid = state.withLock { $0.isValid }
        guard isValid else {
            Task { @MainActor [activityLog] in
                activityLog?.log(
                    category: .auth, severity: .debug, source: "KeychainSessionDelegate",
                    summary: "Stale session retrieve callback ignored"
                )
            }
            throw KeychainSessionError.sessionNotFound
        }
        // The newest tokens, when the Keychain has not taken them yet, unless
        // another process has written newer ones since.
        let saved: Data? = if case .found(let data) = read() { data } else { nil }
        guard let data = newestUnsaved() ?? saved else {
            Task { @MainActor [activityLog] in
                activityLog?.log(
                    category: .auth, severity: .warning, source: "KeychainSessionDelegate",
                    summary: "Keychain load returned no data"
                )
            }
            throw KeychainSessionError.sessionNotFound
        }
        guard let stored = try? JSONDecoder().decode(StoredSession.self, from: data) else {
            Task { @MainActor [activityLog] in
                activityLog?.log(
                    category: .auth, severity: .error, source: "KeychainSessionDelegate",
                    summary: "Failed to decode session from keychain"
                )
            }
            throw KeychainSessionError.sessionNotFound
        }
        guard stored.userId == userId else {
            // Another account's tokens: never this one's to write.
            state.withLock { $0.unsaved = nil }
            Task { @MainActor [activityLog] in
                activityLog?.log(
                    category: .auth, severity: .error, source: "KeychainSessionDelegate",
                    summary: "Keychain userId mismatch",
                    metadata: ["expected": userId, "actual": stored.userId]
                )
            }
            throw KeychainSessionError.sessionNotFound
        }
        return Session(
            accessToken: stored.accessToken,
            refreshToken: stored.refreshToken,
            userId: stored.userId,
            deviceId: stored.deviceId,
            homeserverUrl: stored.homeserverUrl,
            oauthData: stored.oauthData,
            slidingSyncVersion: .native
        )
    }

    func saveSessionInKeychain(session: Session) {
        let stored = StoredSession(
            accessToken: session.accessToken,
            refreshToken: session.refreshToken,
            userId: session.userId,
            deviceId: session.deviceId,
            homeserverUrl: session.homeserverUrl,
            oauthData: session.oauthData
        )
        if let data = try? JSONEncoder().encode(stored) {
            // Checked and written under one lock, so invalidate() cannot slip
            // between them.
            let write = self.write
            let read = self.read
            let order = self.order
            let generation = self.generation
            // Read before the lock, as a slow Keychain must not hold up the
            // SDK: whose session the Keychain holds, for a replaced client.
            let lookup = read()
            let held: StoredSession? = if case .found(let data) = lookup {
                try? JSONDecoder().decode(StoredSession.self, from: data)
            } else { nil }
            let outcome = state.withLock { state -> String in
                guard state.isValid else {
                    guard !state.isRevoked else { return "Stale session save callback ignored" }
                    // The Keychain could not be read (locked, busy): whose
                    // session it holds is unknown, and these tokens may be the
                    // only ones still valid. Handed on, checked when written.
                    if case .failed = lookup {
                        order.keepLate(data, from: generation)
                        return "Late token refresh kept — keychain unreadable"
                    }
                    // Replaced, not signed out: the tokens of the session the
                    // Keychain still holds, unless the client that replaced
                    // this one has written newer ones since.
                    guard let held, held.userId == stored.userId, held.deviceId == stored.deviceId else {
                        return "Stale session save callback ignored"
                    }
                    switch order.commit(data, from: generation, with: write) {
                    case true?: return "Late token refresh saved to keychain"
                    case nil: return "Stale session save callback ignored"
                    case false?:
                        // Spent tokens are all the Keychain has: the next
                        // client writes these, and hands them out meanwhile.
                        order.keepLate(data, from: generation)
                        return "Late token refresh refused by keychain — handed on"
                    }
                }
                if order.commit(data, from: generation, with: write) == true {
                    state.unsaved = nil
                    return "Token refresh saved to keychain"
                }
                if state.unsaved == nil { state.refusedOver = Held(read()) }
                state.unsaved = data
                return "Keychain refused the refreshed session — kept to write again"
            }
            Task { @MainActor [activityLog] in
                activityLog?.log(
                    category: .auth, severity: .debug, source: "KeychainSessionDelegate",
                    summary: outcome
                )
            }
        } else {
            Task { @MainActor [activityLog] in
                activityLog?.log(
                    category: .auth, severity: .error, source: "KeychainSessionDelegate",
                    summary: "Failed to encode refreshed session"
                )
            }
        }
    }
}

enum KeychainSessionError: Error {
    case sessionNotFound
}
