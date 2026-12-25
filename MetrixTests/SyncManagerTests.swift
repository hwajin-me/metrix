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

import MatrixRustSDK
import RelayInterface
import Testing
import Foundation

@testable import RelayKit

/// Pins the sync state machine: what each phase does with each input, and
/// how long it waits before trying again.
struct SyncManagerTests {
    @MainActor @Test func activityBurstRespectsRetryAfter() {
        var retry = MatrixService.ActivityRetry()
        let now = ContinuousClock.now
        let running = retry.claim(state: .running, online: true, retryDelay: 0, now: now)
        #expect(!running)
        let noNetwork = retry.claim(state: .offline, online: false, retryDelay: 0, now: now)
        #expect(!noNetwork)
        let rateLimited = retry.claim(state: .offline, online: true, retryDelay: 5, now: now)
        #expect(!rateLimited)
        let first = retry.claim(state: .offline, online: true, retryDelay: 0, now: now)
        #expect(first)
        let duplicate = (0..<1000).contains { i in
            retry.claim(state: .offline, online: true, retryDelay: 0, now: now + .milliseconds(i))
        }
        #expect(!duplicate)
        let afterDelay = retry.claim(state: .idle, online: true, retryDelay: 0, now: now + .seconds(3))
        #expect(afterDelay)
    }

    @Test func indexedSearchScope() {
        let all = MessageSearchService.Scope(nil)
        #expect(all.includes(room: "a", sender: "me"))
        #expect(MessageSearchService.Scope(.init(roomIds: [])).empty)
        #expect(MessageSearchService.Scope(.init(senderIds: [])).empty)
        let scope = MessageSearchService.Scope(.init(roomIds: ["a", "a", "b"], senderIds: ["me"]))
        #expect(scope.rooms?.count == 2)
        #expect(scope.includes(room: "a", sender: "me"))
        #expect(!scope.includes(room: "c", sender: "me"))
        #expect(!scope.includes(room: "b", sender: "other"))
    }

    @MainActor @Test func publishedRoomIndexScansOncePerSnapshot() {
        let rooms = (0..<10_000).map { RelayInterface.RoomSummary(id: "!\($0):example.org", name: "R\($0)") }
        var index = RoomListManager.PublishedIndex()
        #expect(index.lookup(rooms[4].id, in: rooms)?.name == "R4")
        #expect(index.scanned == 5)
        #expect(index.lookup("missing", in: rooms) == nil)
        for room in rooms.reversed() {
            if index.lookup(room.id, in: rooms)?.name != room.name { Issue.record("Wrong room"); break }
        }
        #expect(index.scanned == rooms.count)
        index = RoomListManager.PublishedIndex()
        #expect(index.lookup(rooms[4].id, in: [rooms[9]]) == nil)
    }

    @MainActor @Test func queueTransactionsAreScopedToExactRooms() {
        var items = MatrixService.QueueItems()
        items.insert(room: "!a", id: "b/c")
        items.insert(room: "!a/b", id: "c")
        items.insert(room: "!a/b", id: "second")
        items.insert(room: "!a/b", id: "second")
        #expect(items.count == 3)
        items.remove(room: "!a", id: "b/c")
        #expect(!items.contains(room: "!a"))
        items.remove(room: "!a/b", id: "c")
        #expect(items.contains(room: "!a/b"))
        items.remove(room: "!a/b", id: "second")
        #expect(items.isEmpty && items.count == 0)
    }

    @Test func transientRouteChangesDoNotRestartLiveSync() {
        var routes = SyncManager.RouteChange()
        #expect(routes.observe("wifi") == .cancel)
        #expect(routes.observe("cell") == .wait)
        #expect(routes.observe("cell") == .keep)
        #expect(routes.observe("wifi") == .cancel)
        #expect(routes.commit("cell") == false)
        #expect(routes.observe("cell") == .wait)
        #expect(routes.commit("cell") == true)
        #expect(routes.commit("cell") == false)
        #expect(routes.observe("vpn") == .wait)
        #expect(routes.observe(nil) == .cancel)
        #expect(routes.commit("vpn") == false)
    }

    @Test func conversationReceiptsRespectAccountAndRoom() throws {
        let suite = "receipts-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = ConversationPreferences.key(account: "a", room: "one") + ".receipts"
        func sends(_ account: String?, _ room: String) -> Bool {
            ConversationPreferences.publicReceipts(account: account, room: room, defaults: defaults)
        }
        defaults.set(false, forKey: "safety.sendReadReceipts")
        defaults.set("on", forKey: key)
        #expect(sends("a", "one"))
        #expect(!sends("b", "one"))
        #expect(!sends("a", "two"))
        defaults.set(true, forKey: "safety.sendReadReceipts")
        defaults.set("off", forKey: key)
        #expect(!sends("a", "one"))
        #expect(!sends(nil, "one"))
        defaults.set("default", forKey: key)
        #expect(sends("a", "one"))
    }

    @Test func retryAfterParsing() {
        #expect(SyncManager.retryAfter(header: nil, body: Data("Rust error retry_after_ms: 4500".utf8)) == nil)
        #expect(SyncManager.retryAfter(header: nil, body: Data("HTTP Retry-After: 12".utf8)) == nil)
        #expect(SyncManager.retryAfter(header: nil, body: Data("request 413 failed".utf8)) == nil)
        #expect(SyncManager.retryAfter(header: "45") == 45)
        #expect(SyncManager.retryAfter(header: "12", body: Data()) == 12)
        #expect(SyncManager.retryAfter(header: "12", body: Data("<html>Busy</html>".utf8)) == 12)
        #expect(SyncManager.retryAfter(header: nil, body: Data(#"{"retry_after_ms":5000}"#.utf8)) == nil)
        #expect(SyncManager.retryAfter(header: "900") == 60)
        #expect(SyncManager.retryAfter(header: "-2") == 0)
        #expect(SyncManager.retryAfter(header: "invalid") == nil)
        #expect(SyncManager.retryAfter(header: "2", body: Data(#"{"errcode":"M_LIMIT_EXCEEDED","retry_after_ms":5000}"#.utf8)) == 5)
        #expect(SyncManager.retryAfter(header: "Thu, 01 Jan 1970 00:01:00 GMT", now: Date(timeIntervalSince1970: 0)) == 60)
    }

    @Test func manySpacesWithOverlappingRooms() {
        var graph: [String: Set<String>] = [:]
        for space in 0..<240 {
            graph["s\(space)"] = Set((0..<100).map { "r\(space * 50 + $0)" })
        }
        let start = ContinuousClock.now
        let index = SpaceListManager.parentIndex(for: graph)
        let built = ContinuousClock.now
        #expect(index.count == 12050)
        #expect(index["r50"] == ["s0", "s1"])
        #expect(index["r12049"] == ["s239"])
        graph["s0"] = nil
        let after = SpaceListManager.parentIndex(for: graph)
        #expect(after["r0"] == nil && after["r50"] == ["s1"])
        print("SpaceGraph 240 spaces 24000 memberships index=\(start.duration(to: built))")
    }

    private typealias Phase = SyncManager.LifecyclePhase
    private typealias Input = SyncManager.ConnectivityInput
    private typealias Action = SyncManager.Action

    private func action(_ phase: Phase, _ input: Input) -> Action {
        SyncManager.action(for: input, in: phase)
    }

    @Test("Active: the network or the Mac going away stops sync; the SDK giving up retries")
    func active() {
        #expect(action(.active, .networkOffline) == .tearDownForOffline)
        #expect(action(.active, .systemWillSleep) == .tearDownForSleep)
        #expect(action(.active, .sdkState(.running)) == .publishRunning)
        #expect(action(.active, .sdkState(.idle)) == .ignore)
        #expect(action(.active, .sdkState(.offline)) == .tearDownForOfflineAndReconnect)
        #expect(action(.active, .sdkState(.error)) == .tearDownForOfflineAndReconnect)
        #expect(action(.active, .sdkState(.terminated)) == .tearDownForOfflineAndReconnect)
        #expect(action(.active, .networkOnline) == .ignore)
        #expect(action(.active, .networkChanged) == .restartOnNewNetwork)
        // Asleep, in the background, nothing is started by it.
        #expect(action(.sleeping, .networkChanged) == .ignore)
        #expect(action(.offline, .networkChanged) == .rebuildAfterOnline)
        // Once ignored, which left the sync on the old route for good: the
        // change counts as followed as soon as it is reported.
        #expect(action(.rebuilding, .networkChanged) == .rememberNewNetwork)
        #expect(action(.pendingRestore, .networkChanged) == .ignore)
        #expect(action(.active, .reconnectTimerFired) == .ignore)
    }

    @Test("Sleeping: only waking rebuilds; a network loss is remembered for the banner")
    func sleeping() {
        #expect(action(.sleeping, .systemDidWake) == .rebuildAfterWake)
        #expect(action(.sleeping, .networkOffline) == .goOffline)
        #expect(action(.sleeping, .networkOnline) == .ignore)
        #expect(action(.sleeping, .sdkState(.error)) == .ignore)
        #expect(action(.sleeping, .reconnectTimerFired) == .ignore)
    }

    @Test("Offline: returning to the foreground, connectivity or a timer rebuilds")
    func offline() {
        #expect(action(.offline, .networkOnline) == .rebuildAfterOnline)
        #expect(action(.offline, .reconnectTimerFired) == .rebuildAfterOnline)
        #expect(action(.offline, .networkOffline) == .ignore)
        #expect(action(.offline, .sdkState(.running)) == .ignore)
        #expect(action(.offline, .systemDidWake) == .rebuildAfterOnline)
    }

    @Test("Rebuilding: SDK errors are left to the rebuild; the network and sleep still win")
    func rebuilding() {
        #expect(action(.rebuilding, .sdkState(.running)) == .publishRunning)
        #expect(action(.rebuilding, .sdkState(.error)) == .suppressDuringRebuild)
        #expect(action(.rebuilding, .sdkState(.offline)) == .suppressDuringRebuild)
        #expect(action(.rebuilding, .sdkState(.terminated)) == .publishTerminated(backToActive: true))
        #expect(action(.rebuilding, .networkOffline) == .tearDownForOffline)
        #expect(action(.rebuilding, .systemWillSleep) == .tearDownForSleep)
        #expect(action(.rebuilding, .reconnectTimerFired) == .ignore)
    }

    @Test("Pending restore retries on reconnect, wake and backoff")
    func pendingRestore() {
        #expect(action(.pendingRestore, .networkOnline) == .retryPendingRestore)
        #expect(action(.pendingRestore, .networkOffline) == .ignore)
        #expect(action(.pendingRestore, .sdkState(.running)) == .ignore)
        #expect(action(.pendingRestore, .systemDidWake) == .retryPendingRestore)
        #expect(action(.pendingRestore, .reconnectTimerFired) == .retryPendingRestore)
    }

    @Test("Idle ignores everything")
    func idle() {
        #expect(action(.idle, .networkOnline) == .ignore)
        #expect(action(.idle, .sdkState(.running)) == .ignore)
        #expect(action(.idle, .systemWillSleep) == .ignore)
    }

    @Test("The reconnect window doubles from one slot and stops at the cap")
    func backoff() {
        #expect(SyncManager.reconnectWindow(attempt: 0, maxExponent: 6) == 1)
        #expect(SyncManager.reconnectWindow(attempt: 1, maxExponent: 6) == 2)
        #expect(SyncManager.reconnectWindow(attempt: 3, maxExponent: 6) == 8)
        #expect(SyncManager.reconnectWindow(attempt: 6, maxExponent: 6) == 64)
        #expect(SyncManager.reconnectWindow(attempt: 40, maxExponent: 6) == 64)
        #expect(SyncManager.reconnectWindow(attempt: -1, maxExponent: 6) == 1)
    }
}

extension SyncManagerTests {
    @Test("The first change of network is followed at once, more no sooner than the backoff")
    func networkChangesOffline() {
        #expect(SyncManager.pathWait(sinceLast: nil, offlineWindow: 64) == .seconds(2))
        #expect(SyncManager.pathWait(sinceLast: .seconds(5), offlineWindow: nil) == .seconds(3))
        #expect(SyncManager.pathWait(sinceLast: .seconds(5), offlineWindow: 4) == .seconds(15))
        #expect(SyncManager.pathWait(sinceLast: .seconds(24), offlineWindow: 64) == .seconds(40))
        #expect(SyncManager.pathWait(sinceLast: .seconds(90), offlineWindow: 64) == .seconds(2))
    }

    @Test func boundedReconnects() {
        for attempt in 0...100 {
            let slots = SyncManager.retrySlots(attempt: attempt, pending: false)
            #expect(slots.lowerBound >= 1 && slots.upperBound <= 64)
            #expect(SyncManager.retrySlots(attempt: attempt, pending: true).lowerBound >= 2)
        }
        // Capped near a minute: an overloaded server is not hammered.
        #expect(SyncManager.retrySlots(attempt: 30, pending: true) == 32...64)
    }

    @Test func transientConnectivity() {
        for code: URLError.Code in [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost, .dnsLookupFailed] {
            #expect(NetworkErrorClassifier.isOfflineShaped(URLError(code)))
        }
        for code: URLError.Code in [.cancelled, .userAuthenticationRequired, .serverCertificateUntrusted, .badURL] {
            #expect(!NetworkErrorClassifier.isOfflineShaped(URLError(code)))
        }
    }
}

extension SyncManagerTests {
    @Test func serverAvailability() async {
        for status in [408, 429, 500, 502, 503, 504] {
            #expect(!SyncManager.acceptsResponse(status))
        }
        for status in [401, 403, 404] {
            #expect(SyncManager.acceptsResponse(status))
        }
        #expect(await !SyncManager.responds(at: "invalid server"))
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func repeatedRetryAndStop() async throws {
        let monitor = NetworkMonitor(monitorsPath: false)
        let manager = SyncManager(networkMonitor: monitor, activityLog: ActivityLog())
        var attempts = 0
        let (events, continuation) = AsyncStream<Int>.makeStream()
        var iterator = events.makeAsyncIterator()
        manager.onPendingOnlineRestore = {
            attempts += 1
            continuation.yield(attempts)
        }
        func waitForAttempt(_ target: Int) async throws {
            // Await the consumer rather than racing its MainActor scheduling
            // against a wall-clock polling deadline in the parallel suite.
            let received = await iterator.next(isolation: MainActor.shared)
            #expect(received == target)
            #expect(attempts == target)
        }
        manager.enterPendingOnlineRestore()
        for _ in 0..<10 { manager.retryNow() }
        try await waitForAttempt(1)
        // The serial consumer handles sleep before the queued retry and
        // invalidates it. Only the following wake should start a retry.
        manager.sleep()
        manager.retryNow()
        manager.wake()
        try await waitForAttempt(2)
        await manager.stop()
        manager.retryNow()
        monitor.stop()
        #expect(manager.syncState == .idle && attempts == 2)
    }
}

@MainActor
struct RoomRefreshGateTests {
    @Test func urgentFirstButWaitingRoomsStillGetTurns() async {
        let gate = RoomRefreshGate(capacity: 1)
        await gate.acquire()
        var order: [String] = []
        var tasks: [Task<Void, Never>] = []
        for name in ["n1", "n2"] {
            tasks.append(Task { await gate.acquire(); order.append(name) })
        }
        for name in ["u1", "u2", "u3", "u4"] {
            tasks.append(Task { await gate.acquire(urgent: true); order.append(name) })
        }
        while gate.waiting < 6 { await Task.yield() }
        for _ in 0..<6 {
            let before = order.count
            gate.release()
            while order.count == before { await Task.yield() }
        }
        #expect(order == ["u1", "u2", "u3", "n1", "u4", "n2"])
        for task in tasks { await task.value }
    }
}

extension SyncManagerTests {
    @Test func aNewServiceIsNotTakenDownForEarlierDrops() {
        var health = SyncHealth()
        let start = Date.now
        for second in 0..<3 {
            _ = health.observe(running: false, offline: true, now: start.addingTimeInterval(Double(second * 2)))
            _ = health.observe(running: true, offline: false, now: start.addingTimeInterval(Double(second * 2 + 1)))
        }
        health.serviceReplaced()
        let atStart = health.observe(running: true, offline: false, now: start.addingTimeInterval(10))
        #expect(!atStart && health.hasDropped(at: start.addingTimeInterval(10)))
        #expect(!health.hasDropped(at: start.addingTimeInterval(90)))
        #expect(!health.isStable(at: start.addingTimeInterval(39)))
        #expect(health.isStable(at: start.addingTimeInterval(41)))
        let next = health.observe(running: false, offline: true, now: start.addingTimeInterval(11))
        #expect(next)
    }

    @Test func flapDetectionAndStableRecovery() {
        var health = SyncHealth()
        let start = Date(timeIntervalSince1970: 0)
        for second in [0, 4] {
            let seen1 = health.observe(running: false, offline: true, now: start.addingTimeInterval(Double(second)))
            #expect(!seen1)
            let seen2 = health.observe(running: true, offline: false, now: start.addingTimeInterval(Double(second + 1)))
            #expect(!seen2)
        }
        let seen3 = health.observe(running: false, offline: true, now: start.addingTimeInterval(8))
        #expect(seen3)
        _ = health.observe(running: true, offline: false, now: start.addingTimeInterval(9))
        #expect(!health.isStable(at: start.addingTimeInterval(38)))
        #expect(health.isStable(at: start.addingTimeInterval(39)))
        let seen4 = health.observe(running: false, offline: true, now: start.addingTimeInterval(40))
        #expect(!seen4)
    }

    @Test func versionsRequireBoundedJSON() {
        #expect(!SyncManager.acceptsResponse(200))
        #expect(!SyncManager.acceptsResponse(200, body: Data("<html>Maintenance</html>".utf8)))
        #expect(!SyncManager.acceptsResponse(200, body: Data(#"{"versions":[]}"#.utf8)))
        #expect(SyncManager.acceptsResponse(200, body: Data(#"{"versions":["v1.12"]}"#.utf8)))
        #expect(!SyncManager.acceptsResponse(200, body: Data(repeating: 32, count: 65_536)))
        #expect(SyncManager.retrySlots(attempt: 1000, pending: false) == 32...64)
    }
}
