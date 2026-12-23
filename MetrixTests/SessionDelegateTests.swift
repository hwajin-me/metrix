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

import Foundation
import RelayInterface
import os
import Testing

@testable import RelayKit

/// Pins that a superseded client can no longer write tokens.
///
/// Uses a probe instead of the Keychain: a test writing the live session is
/// how a test run once signed its developer out.
@MainActor
struct SessionDelegateTests {

    @Test func activationRespectsLogoutAndAccountTransitions() {
        typealias Action = MatrixService.ActivationAction
        for state: AuthState in [.unknown, .loggedOut, .loggingIn, .error("Login failed"),
                                 .localDataUnreadable(userId: "@me:example.org")] {
            #expect(Action.choose(state, needsSignIn: false, busy: false) == .none)
            #expect(Action.choose(state, needsSignIn: true, busy: false) == .none)
        }
        #expect(Action.choose(.keychainUnavailable, needsSignIn: false, busy: true) == .none)
        #expect(Action.choose(.loggedIn(userId: "@me:example.org"), needsSignIn: true, busy: true) == .none)
    }

    @Test func activationRetriesOnlyTheRelevantSessionStep() {
        typealias Action = MatrixService.ActivationAction
        let signedIn = AuthState.loggedIn(userId: "@me:example.org")
        #expect(Action.choose(.keychainUnavailable, needsSignIn: false, busy: false) == .retryKeychain)
        #expect(Action.choose(signedIn, needsSignIn: false, busy: false) == .resumeSync)
        #expect(Action.choose(signedIn, needsSignIn: true, busy: false) == .checkLocalSession)
    }

    @Test func failedDeferredRestoreLeavesNextLoginReadyToSync() async {
        let monitor = NetworkMonitor(monitorsPath: false)
        let manager = SyncManager(networkMonitor: monitor, activityLog: ActivityLog())
        manager.onPendingOnlineRestore = { Issue.record("Stale restore callback") }
        manager.enterPendingOnlineRestore()
        manager.finishPendingRestore()
        #expect(manager.syncState == .idle)
        #expect(manager.onPendingOnlineRestore == nil)
        manager.retryNow()
        await manager.stop()
        monitor.stop()
    }

    private let session = Session(
        accessToken: "access", refreshToken: "refresh", userId: "@me:example.org",
        deviceId: "DEVICE", homeserverUrl: "https://example.org", oauthData: nil,
        slidingSyncVersion: .native
    )

    @Test func persistentLoginIsDefaultAndConfirmationIsDeviceLocal() {
        let name = "session-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(!MatrixService.shouldConfirmLaunch(in: defaults, saved: { .found(Data()) }))
        defaults.set(false, forKey: MatrixService.keepSignedInKey)
        #expect(MatrixService.shouldConfirmLaunch(in: defaults, saved: { .found(Data()) }))
        #expect(MatrixService.shouldConfirmLaunch(in: defaults, saved: { .failed(-25308) }))
        #expect(!MatrixService.shouldConfirmLaunch(in: defaults, saved: { .notFound }))
        defaults.set(true, forKey: MatrixService.keepSignedInKey)
        #expect(!MatrixService.shouldConfirmLaunch(in: defaults, saved: { .found(Data()) }))
    }

    @Test func backgroundLaunchResumesOnlyExistingSessions() {
        typealias Action = MatrixService.ActivationAction
        let signedIn = AuthState.loggedIn(userId: "@me:example.org")
        #expect(Action.background(.unknown, needsSignIn: false) == .retryKeychain)
        #expect(Action.background(.keychainUnavailable, needsSignIn: false) == .retryKeychain)
        #expect(Action.background(signedIn, needsSignIn: true) == .checkLocalSession)
        #expect(Action.background(signedIn, needsSignIn: false) == .resumeSync)
        for state: AuthState in [.loggedOut, .loggingIn, .localDataUnreadable(userId: "@me:example.org"), .error("Failed")] {
            #expect(Action.background(state, needsSignIn: false) == .none)
            #expect(Action.background(state, needsSignIn: true) == .none)
        }
    }

    @Test func backgroundRecoveryUsesTheSameSessionAsColdStart() throws {
        let held = OSAllocatedUnfairLock(initialState: Data("old".utf8))
        let delegate = KeychainSessionDelegate(write: { _ in false },
            read: { .found(held.withLock { $0 }) }, order: SessionSaveOrder())
        delegate.saveSessionInKeychain(session: session)
        guard case .found(let pending) = delegate.sessionForRestore() else {
            Issue.record("Missing delayed save")
            return
        }
        let decoded = try JSONDecoder().decode(StoredSession.self, from: pending)
        #expect(decoded.refreshToken == session.refreshToken)
        let replacement = Data("replacement".utf8)
        held.withLock { $0 = replacement }
        guard case .found(let saved) = delegate.sessionForRestore() else {
            Issue.record("Missing later save")
            return
        }
        #expect(saved == replacement)
        #expect(delegate.unsaved == nil)
    }

    @Test func backgroundRestorePreservesKeychainUnavailable() {
        let delegate = KeychainSessionDelegate(write: { _ in false },
            read: { .failed(-25308) }, order: SessionSaveOrder())
        guard case .failed(-25308) = delegate.sessionForRestore() else {
            Issue.record("A locked Keychain is not a sign-out")
            return
        }
    }

    @Test("A refresh from a live client is saved")
    func liveClientSaves() {
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let delegate = KeychainSessionDelegate(write: { _ in writes.withLock { $0 += 1 }; return true }, read: { .notFound })

        delegate.saveSessionInKeychain(session: session)

        #expect(writes.withLock { $0 } == 1)
    }

    @Test("After invalidation, a stale client's refresh never reaches the Keychain")
    func invalidatedClientWritesNothing() {
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let delegate = KeychainSessionDelegate(write: { _ in writes.withLock { $0 += 1 }; return true }, read: { .notFound })

        delegate.invalidate(revoked: true)
        delegate.saveSessionInKeychain(session: session)

        // Written after the new session's, these tokens would be revoked ones,
        // and the next launch would find itself signed out.
        #expect(writes.withLock { $0 } == 0)
        #expect(throws: (any Error).self) { try delegate.retrieveSessionFromKeychain(userId: "@me:example.org") }
    }

    @Test("A replaced client's late refresh is still written over the same session, never another")
    func replacedClientKeepsLateRefresh() throws {
        func held(_ userId: String, _ deviceId: String) throws -> Data {
            try JSONEncoder().encode(StoredSession(
                accessToken: "old", refreshToken: "spent", userId: userId, deviceId: deviceId,
                homeserverUrl: "https://example.org", oauthData: nil))
        }
        for (keychain, expected) in [
            (try held("@me:example.org", "DEVICE"), 1),
            (try held("@me:example.org", "OTHER"), 0),
            (try held("@you:example.org", "DEVICE"), 0),
        ] {
            let writes = OSAllocatedUnfairLock(initialState: 0)
            let delegate = KeychainSessionDelegate(
                write: { _ in writes.withLock { $0 += 1 }; return true }, read: { .found(keychain) }, order: SessionSaveOrder())
            delegate.invalidate(revoked: false)
            delegate.saveSessionInKeychain(session: session)
            #expect(writes.withLock { $0 } == expected)
            #expect(throws: (any Error).self) { try delegate.retrieveSessionFromKeychain(userId: "@me:example.org") }
        }
        // Signed out meanwhile: nothing comes back.
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let gone = KeychainSessionDelegate(write: { _ in writes.withLock { $0 += 1 }; return true }, read: { .notFound }, order: SessionSaveOrder())
        gone.invalidate(revoked: false)
        gone.saveSessionInKeychain(session: session)
        #expect(writes.withLock { $0 } == 0)
    }

    @Test("Concurrent refreshes and an invalidation never write after it returns")
    func noWriteAfterInvalidate() async {
        let state = OSAllocatedUnfairLock(initialState: (invalidated: false, lateWrites: 0))
        let delegate = KeychainSessionDelegate(write: { _ in
            state.withLock { if $0.invalidated { $0.lateWrites += 1 } }
            return true
        }, read: { .notFound })
        let session = self.session

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<200 {
                group.addTask { delegate.saveSessionInKeychain(session: session) }
            }
            group.addTask { @MainActor in
                delegate.invalidate(revoked: true)
                state.withLock { $0.invalidated = true }
            }
        }

        #expect(state.withLock { $0.lateWrites } == 0)
    }

    @Test("Tokens the Keychain refused are handed out and written again")
    func refusedWriteIsKept() throws {
        let accepts = OSAllocatedUnfairLock(initialState: false)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let delegate = KeychainSessionDelegate(write: { _ in
            writes.withLock { $0 += 1 }
            return accepts.withLock { $0 }
        }, read: { .notFound })

        delegate.saveSessionInKeychain(session: session)
        // The SDK asks for the session it last saved, not the spent one.
        #expect(try delegate.retrieveSessionFromKeychain(userId: "@me:example.org").accessToken == "access")

        accepts.withLock { $0 = true }
        delegate.saveUnsaved()
        delegate.saveUnsaved()
        #expect(writes.withLock { $0 } == 2)
    }

    @Test("Kept tokens survive while the Keychain cannot be read")
    func unreadableKeychainKeepsTokens() throws {
        let readable = OSAllocatedUnfairLock(initialState: false)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let delegate = KeychainSessionDelegate(write: { _ in
            writes.withLock { $0 += 1 }
            return readable.withLock { $0 }
        }, read: {
            readable.withLock { $0 } ? .found(Data("spent".utf8)) : .failed(-25308)
        })

        delegate.saveSessionInKeychain(session: session)
        delegate.saveUnsaved()
        // Unlocked: what it holds are the spent tokens, not newer ones.
        readable.withLock { $0 = true }
        delegate.saveUnsaved()
        #expect(delegate.unsaved == nil)
        #expect(writes.withLock { $0 } == 2)
    }

    @Test("Newer tokens another process wrote win over kept ones")
    func newerTokensElsewhereWin() throws {
        let held = OSAllocatedUnfairLock(initialState: Data("old".utf8))
        let delegate = KeychainSessionDelegate(write: { _ in false }, read: { .found(held.withLock { $0 }) })

        delegate.saveSessionInKeychain(session: session)
        held.withLock { $0 = Data("newer".utf8) }
        #expect(delegate.newestUnsaved() == nil)
    }

    @Test("Another account's kept tokens are never handed out")
    func otherAccountsTokensDropped() {
        let delegate = KeychainSessionDelegate(write: { _ in false }, read: { .notFound })
        delegate.saveSessionInKeychain(session: session)
        #expect(throws: (any Error).self) { try delegate.retrieveSessionFromKeychain(userId: "@other:example.org") }
        #expect(delegate.unsaved == nil)
    }
}

/// Which of several clients' token saves wins.
struct SessionSaveOrderTests {
    @Test func olderClientNeverOverwritesNewer() {
        let order = SessionSaveOrder()
        let old = order.begin()
        let new = order.begin()
        #expect(order.mayWrite(old))
        order.wrote(new)
        #expect(!order.mayWrite(old))
        #expect(order.mayWrite(new))
    }

    @Test func lateValueKeptUntilSomethingNewerIsWritten() {
        let order = SessionSaveOrder()
        let old = order.begin()
        let new = order.begin()
        order.keepLate(Data([1]), from: old)
        #expect(order.late() == Data([1]))
        order.wrote(new)
        #expect(order.late() == nil)
        order.keepLate(Data([2]), from: old)
        #expect(order.late() == nil)
    }

    @Test func signingOutForgetsLateValue() {
        let order = SessionSaveOrder()
        order.keepLate(Data([1]), from: order.begin())
        order.forgetLate()
        #expect(order.late() == nil)
    }
}

extension SessionSaveOrderTests {
    @Test func commitChecksAndWritesAsOneStep() {
        let order = SessionSaveOrder()
        let old = order.begin()
        let new = order.begin()
        #expect(order.commit(Data([2]), from: new) { _ in true } == true)
        var wrote = false
        #expect(order.commit(Data([1]), from: old) { _ in wrote = true; return true } == nil)
        #expect(!wrote)
        #expect(order.commit(Data([3]), from: new) { _ in false } == false)
    }
}

extension SessionSaveOrderTests {
    @Test func signOutBarrierStopsEarlierClients() {
        let order = SessionSaveOrder()
        let old = order.begin()
        order.keepLate(Data([1]), from: old)
        var deleted = false
        order.barrier { deleted = true }
        #expect(deleted)
        #expect(order.late() == nil)
        #expect(order.commit(Data([1]), from: old) { _ in true } == nil)
        let next = order.begin()
        #expect(order.commit(Data([2]), from: next) { _ in true } == true)
    }
}
