import AppKit
import Foundation
import MatrixRustSDK
import RelayInterface
import Testing
@testable import RelayKit

/// SYNC-CONNECTION-001 with the real SDK against a server on this Mac.
@MainActor @Suite(.serialized)
struct SyncRecoveryTests {
    private struct Bench {
        let server: FakeHomeserver
        let monitor = NetworkMonitor(monitorsPath: false)
        let manager: SyncManager
        let client: ClientProxy

        @MainActor init() async throws {
            server = try FakeHomeserver()
            while server.address == nil {
                if let failure = server.failure { throw RelayError.messageSendFailed(failure) }
                try await Task.sleep(for: .milliseconds(20))
            }
            let sdk = try await ClientBuilder().homeserverUrl(url: server.address!).inMemoryStore()
                .slidingSyncVersionBuilder(versionBuilder: .native).build()
            try await sdk.login(username: "tester", password: "test", initialDeviceName: nil, deviceId: "TESTDEVICE")
            client = try ClientProxy(client: sdk)
            manager = SyncManager(networkMonitor: monitor, activityLog: ActivityLog())
            // Real sleep notifications are none of this one's business.
            manager.workspaceCenter = NotificationCenter()
        }

        @MainActor func start() async throws {
            _ = try await manager.startSync(client: client)
            #expect(await SyncRecoveryTests.reaches { manager.syncState == .running } != nil)
        }

        /// Until the app has noticed that the server is gone.
        @MainActor func loseServer(_ reach: FakeHomeserver.Reach = .down) async {
            server.reach = .down
            manager.sleep()
            manager.wake()
            #expect(await SyncRecoveryTests.reaches { manager.syncState == .offline } != nil)
            server.reach = reach
        }

        @MainActor func end() async {
            await manager.stop()
            monitor.stop()
            server.stop()
        }
    }

    fileprivate static func reaches(within limit: Duration = .seconds(20), _ condition: @MainActor () -> Bool) async -> Duration? {
        let start = ContinuousClock.now
        while !condition() {
            guard ContinuousClock.now - start < limit else { return nil }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return ContinuousClock.now - start
    }

    @Test("A server that takes connections but never answers is not called live or synced", .timeLimit(.minutes(2)))
    func silentServer() async throws {
        let bench = try await Bench()
        try await bench.start()
        await bench.loseServer(.silent)
        let synced = bench.manager.lastSyncedAt
        let asked = bench.server.syncRequests.count
        #expect(await Self.reaches { bench.server.syncRequests.count > asked } != nil)
        let claimed = await Self.reaches(within: .seconds(6)) { bench.manager.syncState == .running }
        #expect(claimed == nil)
        #expect(bench.manager.isReconnecting)
        #expect(bench.manager.lastSyncedAt == synced)
        // Its connections end with this, as with a server started again.
        bench.server.reach = .up
        #expect(await Self.reaches { bench.manager.syncState == .running } != nil)
        #expect(bench.manager.lastSyncedAt != synced)
        await bench.end()
    }

    @Test("A first start without an answer is neither live nor synced", .timeLimit(.minutes(1)))
    func silentFirstStart() async throws {
        let bench = try await Bench()
        bench.server.reach = .silent
        _ = try await bench.manager.startSync(client: bench.client)
        #expect(await Self.reaches(within: .seconds(4)) { bench.manager.syncState == .running } == nil)
        #expect(bench.manager.lastSyncedAt == nil)
        await bench.end()
    }

    @Test("Where a proxy blocks the versions route the sync comes back all the same", .timeLimit(.minutes(1)))
    func blockedProbe() async throws {
        let bench = try await Bench()
        try await bench.start()
        bench.server.versionsStatus = 503
        await bench.loseServer(.up)
        #expect(await Self.reaches { bench.manager.syncState == .running } != nil)
        await bench.end()
    }

    @Test("After an outage and after sleep the sync is live again, with a reason and a time", .timeLimit(.minutes(2)))
    func recoveryTimes() async throws {
        let bench = try await Bench()
        let begin = ContinuousClock.now
        try await bench.start()
        var times = ["first start \(ContinuousClock.now - begin)"]

        var answers = bench.server.roomAnswers
        let slept = ContinuousClock.now
        bench.manager.sleep()
        #expect(await Self.reaches { bench.manager.isSleeping } != nil)
        bench.manager.wake()
        #expect(await Self.reaches { !bench.manager.isSleeping && !bench.manager.isRebuilding } != nil)
        times.append("sleep and wake \(ContinuousClock.now - slept)")
        #expect(bench.manager.syncState == .running && bench.server.roomAnswers > answers)
        #expect(bench.manager.diagnostics.reason == .wake && bench.manager.diagnostics.tries == 1)

        await bench.loseServer(.up)
        answers = bench.server.roomAnswers
        let back = await Self.reaches { bench.manager.syncState == .running }
        times.append("outage, from the server's return \(back.map(String.init(describing:)) ?? "never")")
        Attachment.record(times.joined(separator: "\n"), named: "recovery-times.txt")
        // The first retry comes within a slot or two.
        #expect(try #require(back) < .seconds(10))
        #expect(bench.server.roomAnswers > answers)
        #expect(bench.manager.diagnostics.recoveredAt != nil)
        #expect(bench.manager.diagnostics.tries >= 1)
        await bench.end()
    }

    @Test("A new route during a rebuild ends the wait on the old one", .timeLimit(.minutes(1)))
    func routeChangeDuringRebuild() async throws {
        let bench = try await Bench()
        try await bench.start()
        // The rebuild after waking waits on a route that leads nowhere.
        bench.server.reach = .silent
        let asked = bench.server.syncRequests.count
        bench.manager.sleep()
        bench.manager.wake()
        #expect(await Self.reaches { bench.server.syncRequests.count > asked } != nil)
        #expect(bench.manager.isRebuilding)
        let again = bench.server.syncRequests.count
        bench.manager.receive(.networkChanged)
        // Still silent: only a second rebuild asks again.
        #expect(await Self.reaches(within: .seconds(8)) { bench.server.syncRequests.count > again + 1 } != nil)
        await bench.end()
    }

    @Test("A route that changes as a rebuild succeeds restarts it once", .timeLimit(.minutes(1)))
    func routeChangeRestartsOnce() async throws {
        let bench = try await Bench()
        try await bench.start()
        var rebuilds = 0
        bench.manager.onSyncServiceRestarted = { [manager = bench.manager] _ in
            rebuilds += 1
            guard rebuilds == 1 else { return }
            manager.receive(.networkChanged)
            manager.receive(.networkChanged)
            // As long as it takes for the server to answer meanwhile.
            try await Task.sleep(for: .milliseconds(500))
        }
        bench.manager.sleep()
        bench.manager.wake()
        #expect(await Self.reaches { rebuilds == 2 } != nil)
        try await Task.sleep(for: .seconds(2))
        #expect(rebuilds == 2)
        #expect(bench.manager.syncState == .running && !bench.manager.isRebuilding)
        await bench.end()
    }

    @Test("A rebuild that hangs is given up, tried again, and changes nothing when it goes on", .timeLimit(.minutes(1)))
    func hungRebuild() async throws {
        let bench = try await Bench()
        try await bench.start()
        bench.manager.rebuildLimit = .seconds(1)
        let gate = AsyncStream<Void>.makeStream()
        var running = 0, most = 0, calls = 0, late = false
        bench.manager.onSyncServiceRestarted = { _ in
            calls += 1
            guard calls == 1 else {
                running += 1; most = max(most, running)
                try await Task.sleep(for: .milliseconds(50))
                running -= 1
                return
            }
            // Deaf to its cancellation, as a call into the SDK is.
            await Task.detached { for await _ in gate.stream { return } }.value
            late = true
            throw URLError(.timedOut)
        }
        bench.manager.sleep()
        bench.manager.wake()
        #expect(await Self.reaches { calls >= 2 && bench.manager.syncState == .running && !bench.manager.isRebuilding } != nil)
        let restarts = bench.manager.completedRebuildGeneration
        gate.continuation.yield()
        #expect(await Self.reaches { late } != nil)
        try await Task.sleep(for: .seconds(2))
        #expect(bench.manager.syncState == .running && !bench.manager.isReconnecting)
        #expect(bench.manager.completedRebuildGeneration == restarts)
        #expect(most == 1)
        await bench.end()
    }

    @Test("Signing out forgets the failures of the account before", .timeLimit(.minutes(1)))
    func stopForgetsFailures() async throws {
        let bench = try await Bench()
        try await bench.start()
        bench.manager.onSyncServiceRestarted = { _ in throw URLError(.cannotParseResponse) }
        bench.manager.sleep()
        bench.manager.wake()
        #expect(await Self.reaches { bench.manager.isSyncFailing } != nil)
        await bench.manager.stop()
        #expect(!bench.manager.isSyncFailing)
        #expect(bench.manager.diagnostics == SyncDiagnostics())
        await bench.end()
    }

    @Test("The Mac sleeping during the first start begins it again on waking", .timeLimit(.minutes(1)))
    func sleepDuringFirstStart() async throws {
        let monitor = NetworkMonitor(monitorsPath: false)
        let manager = SyncManager(networkMonitor: monitor, activityLog: ActivityLog())
        let center = NotificationCenter()
        manager.workspaceCenter = center
        var isBuilding = false
        let start = Task {
            try await manager.startInitialSync {
                isBuilding = true
                try await Task.sleep(for: .seconds(30))
            }
        }
        #expect(await Self.reaches { isBuilding } != nil)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(manager.suspended)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(!manager.suspended)
        let outcome = try await start.value
        #expect(outcome == .suspended)
        #expect(manager.isEventLoopRunning)
        await manager.stop()
        monitor.stop()
    }

    @Test("Whatever comes in whatever order, waking brings the sync back", .timeLimit(.minutes(3)), arguments: [1, 2, 3] as [UInt64])
    func randomEvents(seed: UInt64) async throws {
        var random = SeededGenerator(state: seed)
        let bench = try await Bench()
        try await bench.start()
        var running = 0, most = 0
        bench.manager.onSyncServiceRestarted = { _ in
            running += 1; most = max(most, running)
            defer { running -= 1 }
            try await Task.sleep(for: .milliseconds(20))
        }
        for _ in 0..<60 {
            switch Int.random(in: 0..<8, using: &random) {
            case 0: bench.manager.sleep()
            case 1: bench.manager.wake()
            case 2: bench.manager.receive(.networkChanged)
            case 3: bench.manager.receive(.networkOffline)
            case 4: bench.manager.receive(.networkOnline)
            case 5: bench.manager.retryNow()
            case 6: bench.server.reach = .down
            default: bench.server.reach = .up
            }
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...120, using: &random)))
        }
        bench.server.reach = .up
        bench.manager.receive(.networkOnline)
        bench.manager.sleep()
        bench.manager.wake()
        // Sixty events may have raised the wait between tries to its longest.
        #expect(await Self.reaches(within: .seconds(80)) {
            bench.manager.syncState == .running && !bench.manager.isRebuilding && !bench.manager.isSleeping
        } != nil, "seed \(seed)")
        #expect(most <= 1, "seed \(seed)")
        await bench.end()
    }
}

private nonisolated struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

extension SyncManagerTests {
    /// What the state machine does with each action, without the waiting.
    private static func next(_ phase: SyncManager.LifecyclePhase, _ action: SyncManager.Action) -> SyncManager.LifecyclePhase {
        switch action {
        case .tearDownForOffline, .tearDownForOfflineAndReconnect, .publishTerminated, .goOffline: .offline
        case .tearDownForSleep: .sleeping
        case .rebuildAfterWake, .rebuildAfterOnline, .restartOnNewNetwork: .rebuilding
        case .retryPendingRestore: .active
        case .ignore, .publishRunning, .suppressDuringRebuild, .rememberNewNetwork: phase
        }
    }

    @Test("Random events never start a second rebuild, and some event leaves every state")
    func randomDecisions() {
        typealias Input = SyncManager.ConnectivityInput
        typealias Phase = SyncManager.LifecyclePhase
        let inputs: [Input] = [.networkOnline, .networkOffline, .networkChanged, .systemWillSleep, .systemDidWake,
                               .reconnectTimerFired, .sdkState(.idle), .sdkState(.running), .sdkState(.terminated),
                               .sdkState(.error), .sdkState(.offline)]
        var random = SeededGenerator(state: 42)
        for phase in [Phase.active, .sleeping, .offline, .rebuilding, .pendingRestore] {
            var now = phase
            for step in 0..<20_000 {
                let input = inputs.randomElement(using: &random)!
                let action = SyncManager.action(for: input, in: now)
                if now == .rebuilding {
                    #expect(![.rebuildAfterWake, .rebuildAfterOnline, .restartOnNewNetwork].contains(action),
                            "step \(step): \(input) starts a second rebuild")
                }
                now = Self.next(now, action)
                // A rebuild ends by itself, one way or the other.
                if now == .rebuilding, Int.random(in: 0..<4, using: &random) == 0 {
                    now = Bool.random(using: &random) ? .active : .offline
                }
            }
            // From wherever it is, waking or the retry timer leads back.
            let wakes = Self.next(phase, SyncManager.action(for: .systemDidWake, in: phase))
            #expect([.rebuilding, .active].contains(wakes), "\(phase)")
            if phase != .sleeping, phase != .active, phase != .rebuilding {
                #expect(SyncManager.action(for: .reconnectTimerFired, in: phase) != .ignore, "\(phase)")
            }
        }
    }

    @Test func onlyTheFirstReasonOfAnOutageCounts() {
        var log = SyncDiagnostics()
        let start = Date(timeIntervalSince1970: 0)
        log.lost(.networkLost, now: start)
        log.tried()
        log.lost(.connectionLost, now: start + 5)
        log.tried()
        log.recovered(now: start + 12)
        #expect(log.reason == .networkLost && log.tries == 2 && log.recoverySeconds == 12)
        log.lost(.connectionLost, now: start + 100)
        log.slept()
        log.lost(.wake, now: start + 900)
        log.recovered(now: start + 901)
        #expect(log.reason == .wake && log.recoverySeconds == 1)
    }

    @Test func onlyStatesAfterAnAnswerCount() {
        #expect(SyncManager.isAnswer(.settingUp) && SyncManager.isAnswer(.running) && SyncManager.isAnswer(.recovering))
        #expect(!SyncManager.isAnswer(.initial) && !SyncManager.isAnswer(.error) && !SyncManager.isAnswer(.terminated))
    }
}
