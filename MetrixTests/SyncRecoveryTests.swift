import AppKit
import Foundation
import MatrixRustSDK
import RelayInterface
import Synchronization
import Testing
@testable import RelayKit

/// SYNC-CONNECTION-001 with the real SDK against a server on this Mac.
@MainActor @Suite(.serialized)
struct SyncRecoveryTests {
    /// Something that does not return until it is let go, as a call into the SDK
    /// that hangs: deaf to cancellation.
    private final class Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        var reached = 0
        func pass() async {
            reached += 1
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        }
        func open() { isOpen = true; waiting.forEach { $0.resume() }; waiting = [] }
    }

    /// The services really running, counted where the SDK is called.
    private final class Services { var alive = 0, most = 0, started = 0 }

    /// The answers the SDK tells of for one service.
    private final class Count {
        nonisolated let value = Mutex(0)
        func listen(_ service: SyncService) -> TaskHandle {
            service.roomListService().state(listener: SDKListener<RoomListServiceState> { [self] state in
                if SyncManager.isAnswer(state) { value.withLock { $0 += 1 } }
            })
        }
        var now: Int { value.withLock(\.self) }
    }

    private struct Bench {
        let server: FakeHomeserver
        let monitor = NetworkMonitor(monitorsPath: false)
        let manager: SyncManager
        let client: ClientProxy
        let services = Services()
        let log = ActivityLog()

        @MainActor init(manager given: SyncManager? = nil) async throws {
            server = try FakeHomeserver()
            while server.address == nil {
                if let failure = server.failure { throw RelayError.messageSendFailed(failure) }
                try await Task.sleep(for: .milliseconds(20))
            }
            let sdk = try await ClientBuilder().homeserverUrl(url: server.address!).inMemoryStore()
                .slidingSyncVersionBuilder(versionBuilder: .native).build()
            try await sdk.login(username: "tester", password: "test", initialDeviceName: nil, deviceId: "TESTDEVICE")
            client = try ClientProxy(client: sdk)
            manager = given ?? SyncManager(networkMonitor: monitor, activityLog: log)
            // Real sleep notifications are none of this one's business.
            manager.workspaceCenter = NotificationCenter()
            hang()
        }

        /// Lets the calls into the SDK wait first, if anything is given for that.
        @MainActor func hang(start: ((Int) async -> Void)? = nil, stop: ((Int) async -> Void)? = nil) {
            manager.startService = { [services] service in
                services.started += 1; services.alive += 1; services.most = max(services.most, services.alive)
                await start?(services.started)
                await service.start()
            }
            var stops = 0
            manager.stopService = { [services] service in
                stops += 1
                await stop?(stops)
                await service.stop()
                services.alive -= 1
            }
        }

        /// For the service started last, from before its start.
        @MainActor func counting() -> () -> Int {
            var count = Count(), handles: [TaskHandle] = []
            manager.startService = { count = Count(); handles.append(count.listen($0)); await $0.start() }
            return { withExtendedLifetime(handles) { count.now } }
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
            // What happened, for a test that failed.
            let start = log.events.first?.timestamp ?? .now
            Attachment.record(log.events.map {
                String(format: "%.2f ", $0.timestamp.timeIntervalSince(start)) + $0.summary + ($0.detail.map { " | " + $0 } ?? "")
            }.joined(separator: "\n"), named: "log.txt")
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
        let probes = bench.server.probes
        await bench.loseServer(.up)
        #expect(await Self.reaches { bench.manager.syncState == .running } != nil)
        // Really asked, and really refused, on the way back.
        #expect(bench.server.probes > probes)
        #expect(await !SyncManager.responds(at: bench.client.homeserver, quick: true))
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

    @Test("A new route during a rebuild ends the wait on the old one", .timeLimit(.minutes(1)))
    func routeChangeDuringRebuild() async throws {
        let bench = try await Bench()
        bench.manager.routeObserved("en0 192.0.2.1")
        try await bench.start()
        // The rebuild after waking waits on a route that leads nowhere.
        bench.server.reach = .silent
        let started = bench.services.started
        bench.manager.sleep()
        bench.manager.wake()
        #expect(await Self.reaches { bench.services.started == started + 1 } != nil)
        bench.manager.routeObserved("en1 198.51.100.1")
        // Still silent: only a second rebuild starts another service.
        #expect(await Self.reaches(within: .seconds(8)) { bench.services.started == started + 2 } != nil)
        #expect(bench.services.most == 1)
        await bench.end()
    }

    @Test("The log tells the lines of one try from those of the next", .timeLimit(.minutes(1)))
    func eachTryHasItsOwnID() async throws {
        let bench = try await Bench()
        try await bench.start()
        bench.manager.sleep()
        bench.manager.wake()
        func id(of line: String) -> String? { bench.log.events.last { $0.summary.hasPrefix(line) }?.metadata[AttemptLog.key] }
        #expect(await Self.reaches { id(of: "Phase: rebuilding → active") != nil } != nil)
        let first = try #require(id(of: "Starting sync")), second = try #require(id(of: "System wake"))
        #expect(first != second && id(of: "Phase: rebuilding → active") == second)
        await bench.end()
    }

    @Test("A route that changes as a rebuild succeeds restarts it once", .timeLimit(.minutes(1)))
    func routeChangeRestartsOnce() async throws {
        let bench = try await Bench()
        bench.manager.routeObserved("en0 192.0.2.1")
        try await bench.start()
        var rebuilds = 0
        bench.manager.onSyncServiceRestarted = { [manager = bench.manager] _ in
            rebuilds += 1
            guard rebuilds == 1 else { return }
            manager.routeObserved("en1 198.51.100.1")
            manager.routeObserved("en1 198.51.100.1")
            // Until the change has settled; the server answers meanwhile.
            try await Task.sleep(for: .milliseconds(2_600))
        }
        bench.manager.sleep()
        bench.manager.wake()
        #expect(await Self.reaches { rebuilds == 2 } != nil)
        try await Task.sleep(for: .seconds(3))
        #expect(rebuilds == 2 && bench.services.most == 1)
        #expect(bench.manager.syncState == .running && !bench.manager.isRebuilding)
        await bench.end()
    }

    @Test("A route that changes during the first start restarts it once", .timeLimit(.minutes(1)))
    func routeChangeDuringFirstStart() async throws {
        let bench = try await Bench()
        bench.manager.routeObserved("en0 192.0.2.1")
        var rebuilds = 0
        bench.manager.onSyncServiceRestarted = { _ in rebuilds += 1 }
        bench.hang(start: { [manager = bench.manager] count in
            guard count == 1 else { return }
            manager.routeObserved("en1 198.51.100.1")
            try? await Task.sleep(for: .milliseconds(2_600))
        })
        _ = try await bench.manager.startSync(client: bench.client)
        #expect(await Self.reaches { rebuilds == 1 && bench.manager.syncState == .running && !bench.manager.isRebuilding } != nil)
        try await Task.sleep(for: .seconds(2))
        #expect(rebuilds == 1 && bench.services.started == 2 && bench.services.most == 1)
        await bench.end()
    }

    enum Hang: CaseIterable { case beforeStart, start, callback }

    @Test("A rebuild that hangs is given up, tried again, and changes nothing when it goes on",
          .timeLimit(.minutes(1)), arguments: Hang.allCases)
    func hungRebuild(_ hang: Hang) async throws {
        let bench = try await Bench()
        try await bench.start()
        bench.manager.rebuildLimit = .seconds(1)
        bench.manager.stopLimit = .milliseconds(500)
        let gate = Gate()
        switch hang {
        case .beforeStart:
            var calls = 0
            bench.manager.beforeStart = { calls += 1; if calls == 1 { await gate.pass() } }
        case .start:
            bench.hang(start: { if $0 == 2 { await gate.pass() } })
        case .callback:
            var calls = 0
            bench.manager.onSyncServiceRestarted = { _ in
                calls += 1
                if calls == 1 { await gate.pass(); throw URLError(.timedOut) }
            }
        }
        func isLive() -> Bool { bench.manager.syncState == .running && !bench.manager.isReconnecting && !bench.manager.isSleeping }
        bench.manager.sleep()
        bench.manager.wake()
        #expect(await Self.reaches { gate.reached == 1 } != nil)
        if hang == .start {
            // Whether that one runs is not known: no other may start beside it.
            try await Task.sleep(for: .seconds(4))
            #expect(bench.services.started == 2 && !isLive())
            gate.open()
            #expect(await Self.reaches { isLive() } != nil)
        } else {
            #expect(await Self.reaches { isLive() } != nil)
            let started = bench.services.started, restarts = bench.manager.completedRebuildGeneration
            gate.open()
            try await Task.sleep(for: .seconds(2))
            #expect(isLive() && bench.services.started == started)
            #expect(bench.manager.completedRebuildGeneration == restarts)
        }
        #expect(bench.services.most == 1 && bench.services.alive == 1)
        await bench.end()
    }

    @Test("No service follows one that has not stopped", .timeLimit(.minutes(1)))
    func hungStop() async throws {
        let bench = try await Bench()
        try await bench.start()
        bench.manager.stopLimit = .milliseconds(500)
        let gate = Gate()
        bench.hang(stop: { if $0 == 1 { await gate.pass() } })
        let started = bench.services.started
        bench.manager.sleep()
        bench.manager.wake()
        #expect(await Self.reaches { bench.manager.isStopOverdue } != nil)
        try await Task.sleep(for: .seconds(4))
        #expect(bench.services.started == started)
        #expect(bench.manager.syncState == .offline)
        gate.open()
        #expect(await Self.reaches { bench.manager.syncState == .running && !bench.manager.isRebuilding } != nil)
        #expect(!bench.manager.isStopOverdue && bench.services.most == 1)
        await bench.end()
    }

    @Test("Signing out ends although the service does not, and the next start waits for it", .timeLimit(.minutes(1)))
    func hungStopAtSignOut() async throws {
        let bench = try await Bench()
        try await bench.start()
        bench.manager.stopLimit = .milliseconds(500)
        let gate = Gate()
        bench.hang(stop: { if $0 == 1 { await gate.pass() } })
        let hasStopped = Gate()
        Task { await bench.manager.stop(); await hasStopped.pass() }
        #expect(await Self.reaches(within: .seconds(5)) { hasStopped.reached == 1 } != nil)
        hasStopped.open()
        guard hasStopped.reached == 1 else { gate.open(); return }
        let started = bench.services.started
        await #expect(throws: SyncManager.StillStopping.self) { _ = try await bench.manager.startSync(client: bench.client) }
        #expect(bench.services.started == started)
        gate.open()
        await bench.manager.stop()
        _ = try await bench.manager.startSync(client: bench.client)
        #expect(await Self.reaches { bench.manager.syncState == .running } != nil)
        #expect(bench.services.most == 1)
        await bench.end()
    }

    @Test("The databases are not given free while a service lives, however often it is stopped", .timeLimit(.minutes(1)))
    func storesInUse() async throws {
        let bench = try await Bench()
        try await bench.start()
        bench.manager.stopLimit = .milliseconds(500)
        let gate = Gate()
        bench.hang(stop: { _ in await gate.pass() })
        // The second finds no service to stop, and must not take it for none.
        for _ in 0..<2 {
            let began = ContinuousClock.now
            await #expect(throws: SyncManager.StillStopping.self) { try await bench.manager.stopAndWait() }
            #expect(ContinuousClock.now - began < .seconds(2))
        }
        gate.open()
        #expect(await Self.reaches { bench.services.alive == 0 } != nil)
        try await bench.manager.stopAndWait()
        #expect(!bench.manager.isStopOverdue)
        await bench.end()
    }

    /// With a service whose stop does not return. Asked to sign in again, so
    /// that nothing here starts the whole pipeline, which has the Mac's archive.
    private func signedIn() async throws -> (MatrixService, Bench, Gate) {
        let service = MatrixService()
        // Never the session, nor the files, of whoever runs this.
        service.auth.sessionDelegate = KeychainSessionDelegate(write: { _ in true }, read: { .notFound }, order: SessionSaveOrder())
        service.deleteCaches = {}
        let bench = try await Bench(manager: service.syncManager)
        service.client = bench.client
        service.authState = .loggedIn(userId: bench.client.userID)
        service.errorReporter.report(.sessionExpired)
        try await bench.start()
        bench.manager.stopLimit = .milliseconds(500)
        let gate = Gate()
        bench.hang(stop: { _ in await gate.pass() })
        return (service, bench, gate)
    }

    @Test("Clearing local data deletes nothing while the last sync lives", .timeLimit(.minutes(1)))
    func clearWithHungStop() async throws {
        let (service, bench, gate) = try await signedIn()
        var deleted = 0
        service.deleteCaches = { deleted += 1 }
        // Also once the sync manager no longer has the service.
        for _ in 0..<2 {
            service.errorReporter.report(.syncFailed(""))
            await service.clearLocalData()
            #expect(deleted == 0 && service.client === bench.client)
            #expect(service.authState == .loggedIn(userId: bench.client.userID))
            guard case .localDataInUse = service.errorReporter.currentError else { Issue.record("not told"); break }
        }
        // What a sign-in waits for as well. Not the sign-in itself: that would
        // clear the stores of whoever runs this, if it did not wait.
        await #expect(throws: SyncManager.StillStopping.self) { try await service.auth.waitForStores() }
        gate.open()
        #expect(await Self.reaches { bench.services.alive == 0 } != nil)
        await service.clearLocalData()
        #expect(deleted == 1 && service.client == nil)
        await bench.end()
    }

    @Test("No client is built before the stores are free")
    func builderWaitsForStores() async {
        struct InUse: Error {}
        // No key either, so that nothing is opened if it does not wait.
        let auth = AuthenticationService(networkMonitor: NetworkMonitor(monitorsPath: false), storeKey: { nil })
        auth.waitForStores = { throw InUse() }
        await #expect(throws: InUse.self) { _ = try await auth.makeBuilder() }
    }

    @Test("Newer tokens in the Keychain do not make a second client while the last sync lives", .timeLimit(.minutes(1)))
    func recoverWithHungStop() async throws {
        let (service, bench, gate) = try await signedIn()
        let session = try bench.client.session()
        let newer = try JSONEncoder().encode(StoredSession(
            accessToken: "newer", refreshToken: nil, userId: session.userId, deviceId: session.deviceId,
            homeserverUrl: session.homeserverUrl))
        service.auth.sessionDelegate = KeychainSessionDelegate(write: { _ in true }, read: { .found(newer) }, order: SessionSaveOrder())
        // More than once: it can work as soon as the service has ended.
        for _ in 0..<2 {
            #expect(await service.recoverWithKeychainTokens() == .blocked)
            #expect(service.client === bench.client && service.authState == .loggedIn(userId: session.userId))
        }
        #expect(service.isSyncStopOverdue)
        gate.open()
        #expect(await Self.reaches { bench.services.alive == 0 } != nil)
        await bench.end()
    }

    @Test("Signing out: the session goes at once, the databases only once no sync has them", .timeLimit(.minutes(1)))
    func signOutOrder() async throws {
        for hangs in [true, false] {
            let (service, bench, gate) = try await signedIn()
            var erased: [String] = []
            service.auth.deleteSession = { erased.append("session, \(bench.services.alive) alive") }
            service.auth.deleteFiles = { _ in erased.append("databases, \(bench.services.alive) alive") }
            service.deleteShares = {}
            if !hangs { gate.open() }
            let began = ContinuousClock.now
            await service.eraseAccount(bench.client.userID, by: .now + .milliseconds(400))
            #expect(ContinuousClock.now - began < .seconds(2))
            #expect(erased == ["session, 1 alive"] + (hangs ? [] : ["databases, 0 alive"]))
            #expect(service.client == nil && service.isSyncStopOverdue == hangs)
            // Whoever signs in next waits for it, and deletes them.
            if hangs { await #expect(throws: SyncManager.StillStopping.self) { try await service.auth.clearStores() } }
            gate.open()
            #expect(await Self.reaches { bench.services.alive == 0 } != nil)
            if hangs {
                try await service.auth.clearStores()
                #expect(erased.last == "databases, 0 alive")
            }
            await bench.end()
        }
    }

    @Test("A sign-in begun while local data waits to be cleared is left alone", .timeLimit(.minutes(1)))
    func signInDuringClear() async throws {
        for recovers in [false, true] {
            let (service, bench, gate) = try await signedIn()
            bench.manager.stopLimit = .seconds(10)
            var deleted = 0
            service.deleteCaches = { deleted += 1 }
            service.auth.deleteSession = {}
            service.auth.deleteFiles = { _ in }
            service.deleteShares = {}
            let session = try bench.client.session()
            let newer = try JSONEncoder().encode(StoredSession(
                accessToken: "newer", refreshToken: nil, userId: session.userId, deviceId: session.deviceId,
                homeserverUrl: session.homeserverUrl))
            if recovers {
                service.auth.sessionDelegate = KeychainSessionDelegate(write: { _ in true }, read: { .found(newer) }, order: SessionSaveOrder())
            }
            let hasEnded = Gate()
            Task {
                if recovers { #expect(await service.recoverWithKeychainTokens() == .blocked) } else { await service.clearLocalData() }
                await hasEnded.pass()
            }
            #expect(await Self.reaches { gate.reached == 1 } != nil)
            await service.eraseAccount(session.userId, by: .now + .milliseconds(100))
            service.authState = .loggingIn
            gate.open()
            #expect(await Self.reaches { hasEnded.reached == 1 } != nil)
            hasEnded.open()
            #expect(deleted == 0 && service.authState == .loggingIn)
            await bench.end()
        }
    }

    @Test("A code to sign in with deletes nothing if another sign-in began while it waited")
    func qrDuringSignIn() async {
        let service = MatrixService()
        service.authState = .loggedOut
        var deleted = 0
        service.auth.deleteFiles = { _ in deleted += 1 }
        service.auth.waitForStores = { service.authState = .loggingIn }
        await #expect(throws: RoomToolError.self) {
            try await service.signInShowingQrCode(homeserver: "http://127.0.0.1:1") { _ in }
        }
        #expect(deleted == 0 && service.authState == .loggingIn)
    }

    // MARK: - Has the server answered since?

    @Test("The first answers bring the top of the list, and how many bring it whole", .timeLimit(.minutes(1)), arguments: [1, 20, 21, 100, 101, 250])
    func wholeList(count: Int) async throws {
        let bench = try await Bench()
        bench.server.roomCount = count
        bench.server.syncDelay = 0.2
        _ = try await bench.manager.startSync(client: bench.client)
        let service = try #require(bench.manager.syncService)
        let rooms = RoomListManager()
        try await rooms.start(syncService: service)
        #expect(!rooms.hasWholeList(answers: 0))
        // Again after a pause: it begins with the top once more.
        for round in 0..<2 {
            if round == 1 {
                bench.manager.sleep()
                #expect(await Self.reaches { bench.manager.isSleeping && bench.services.alive == 0 } != nil)
            }
            let before = bench.server.syncRequests.count { $0.last != nil }
            func asked() -> [Int] { Array(bench.server.syncRequests.compactMap(\.last).dropFirst(round == 0 ? 0 : before).prefix(5)) }
            if round == 1 { bench.manager.wake() }
            #expect(await Self.reaches { asked().count == 5 && bench.manager.answers.given >= 5 } != nil)
            for (index, last) in asked().enumerated() {
                #expect(RoomListManager.isWhole(rooms: UInt32(count), answers: index + 1) == (last + 1 >= count),
                        "round \(round), answer \(index + 1) to \(last)")
            }
        }
        #expect(await Self.reaches { rooms.hasWholeList(answers: 5) } != nil)
        #expect(count <= 20 || !rooms.hasWholeList(answers: 1))
        #expect(!RoomListManager.isWhole(rooms: nil, answers: 9))
        rooms.reset()
        #expect(!rooms.hasWholeList(answers: 5))
        await bench.end()
        #expect(bench.manager.answers.given == 0)
    }

    @Test("A mark from before the first start holds at the first answer", .timeLimit(.minutes(1)))
    func markBeforeColdLaunch() async throws {
        let bench = try await Bench()
        let answers = bench.manager.answers
        let mark = answers.mark()
        bench.server.syncDelay = 1
        _ = try await bench.manager.startSync(client: bench.client)
        while bench.server.roomAnswers == 0 {
            #expect(!answers.hasAnswered(since: mark))
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await Self.reaches(within: .milliseconds(500)) { answers.hasAnswered(since: mark) } != nil)
        await bench.end()
        #expect(!answers.hasAnswered(since: mark))
    }

    @Test("An answer already under way does not count, the next one does", .timeLimit(.minutes(1)))
    func markDuringRequest() async throws {
        let bench = try await Bench()
        try await bench.start()
        let answers = bench.manager.answers
        bench.server.syncDelay = 1
        for _ in 0..<3 {
            var count = bench.server.roomAnswers
            #expect(await Self.reaches { bench.server.roomAnswers > count } != nil)
            try await Task.sleep(for: .milliseconds(300))
            count = bench.server.roomAnswers
            let mark = answers.mark()
            #expect(await Self.reaches { bench.server.roomAnswers == count + 1 } != nil)
            try await Task.sleep(for: .milliseconds(300))
            #expect(!answers.hasAnswered(since: mark) && bench.server.roomAnswers == count + 1)
            #expect(await Self.reaches { answers.hasAnswered(since: mark) } != nil)
            #expect(bench.server.roomAnswers == count + 2)
        }
        await bench.end()
    }

    @Test("Marks from before and during a pause hold at the first answer after it", .timeLimit(.minutes(1)))
    func markAcrossPause() async throws {
        let bench = try await Bench()
        try await bench.start()
        let answers = bench.manager.answers
        bench.server.syncDelay = 1
        let before = answers.mark()
        bench.manager.sleep()
        #expect(await Self.reaches { bench.manager.isSleeping && bench.services.alive == 0 } != nil)
        let during = answers.mark()
        let told = bench.counting()
        try await Task.sleep(for: .milliseconds(500))
        #expect(!answers.hasAnswered(since: during))
        bench.manager.wake()
        #expect(await Self.reaches { answers.hasAnswered(since: during) && answers.hasAnswered(since: before) } != nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(told() == 1)
        await bench.end()
    }

    @Test("Silence is no answer, and a mark holds at the first answer after a rebuild", .timeLimit(.minutes(1)))
    func markAcrossRebuild() async throws {
        let bench = try await Bench()
        try await bench.start()
        let answers = bench.manager.answers
        await bench.loseServer(.silent)
        let mark = answers.mark(), told = bench.counting()
        try await Task.sleep(for: .seconds(2))
        #expect(!answers.hasAnswered(since: mark))
        bench.server.syncDelay = 1
        bench.server.reach = .up
        #expect(await Self.reaches(within: .seconds(40)) { answers.hasAnswered(since: mark) } != nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(told() == 1)
        await bench.end()
    }

    @Test("Stopped, nothing holds until the next sync is answered")
    func markAcrossStop() async throws {
        let bench = try await Bench()
        let answers = bench.manager.answers
        let mark = answers.mark()
        try await bench.start()
        #expect(await Self.reaches { answers.hasAnswered(since: mark) } != nil)
        await bench.manager.stop()
        #expect(!answers.hasAnswered(since: mark) && !answers.hasAnswered(since: answers.mark()))
        try await bench.start()
        #expect(await Self.reaches { answers.hasAnswered(since: mark) } != nil)
        await bench.end()
    }

    @Test("The SDK tells of every answer, also one with nothing new, and of none on attaching", .timeLimit(.minutes(1)))
    func everyAnswerIsTold() async throws {
        let bench = try await Bench()
        let early = Count(), middle = Count()
        var service: SyncService?, handles: [TaskHandle] = []
        bench.manager.startService = { handles.append(early.listen($0)); service = $0; await $0.start() }
        try await bench.start()
        // No event comes to this account: all but the first are empty.
        #expect(await Self.reaches { bench.server.roomAnswers >= 4 } != nil)
        bench.server.syncDelay = 1
        var count = bench.server.roomAnswers
        #expect(await Self.reaches { bench.server.roomAnswers > count } != nil)
        try await Task.sleep(for: .milliseconds(200))
        count = bench.server.roomAnswers
        #expect(early.now == count)
        handles.append(middle.listen(try #require(service)))
        try await Task.sleep(for: .milliseconds(400))
        #expect(middle.now == 0 && bench.server.roomAnswers == count)
        #expect(await Self.reaches { bench.server.roomAnswers >= count + 3 } != nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(early.now == bench.server.roomAnswers && middle.now == bench.server.roomAnswers - count)
        await bench.end()
    }

    @Test("Answers are told apart by the service they came to")
    func answersOfServices() {
        let answers = SyncAnswers()
        let cold = answers.mark()
        let first = answers.begin()
        let started = answers.mark()
        #expect(!answers.hasAnswered(since: cold))
        answers.count(from: first)
        #expect(answers.hasAnswered(since: cold) && !answers.hasAnswered(since: started))
        answers.count(from: first)
        #expect(answers.hasAnswered(since: started))
        let mark = answers.mark()
        let second = answers.begin()
        // Late, from the service before.
        answers.count(from: first); answers.count(from: first)
        #expect(!answers.hasAnswered(since: mark) && answers.hasAnswered(since: started))
        answers.count(from: second)
        #expect(answers.hasAnswered(since: mark))
        answers.end()
        answers.count(from: second); answers.count(from: second)
        #expect(!answers.hasAnswered(since: cold))
    }

    @Test("Another account's answers say nothing of this one's")
    func markOfAnotherAccount() {
        let service = MatrixService()
        let unknown = service.syncMark()
        service.authState = .loggedIn(userId: "@one:example.org")
        let one = service.syncMark()
        service.authState = .loggedIn(userId: "@two:example.org")
        service.syncManager.answers.count(from: service.syncManager.answers.begin())
        #expect(service.hasAnswered(since: unknown) && !service.hasAnswered(since: one))
        service.authState = .loggedIn(userId: "@one:example.org")
        #expect(service.hasAnswered(since: one))
    }

    @Test("A server slower than the limit is reached all the same", .timeLimit(.minutes(1)))
    func slowServer() async throws {
        let bench = try await Bench()
        try await bench.start()
        bench.manager.rebuildLimit = .seconds(1)
        bench.server.syncDelay = 2.5
        let synced = bench.manager.lastSyncedAt
        bench.manager.sleep()
        bench.manager.wake()
        #expect(await Self.reaches(within: .seconds(30)) {
            bench.manager.syncState == .running && !bench.manager.isRebuilding && bench.manager.lastSyncedAt != synced
        } != nil)
        // Not at the first try.
        #expect(bench.manager.diagnostics.tries > 1)
        await bench.end()
    }

    @Test("The limit of a rebuild grows, but not for ever")
    func rebuildLimits() {
        let limits = (0...50).map { SyncManager.rebuildLimit(.seconds(60), after: $0) }
        #expect(limits.prefix(3) == [.seconds(60), .seconds(120), .seconds(240)])
        #expect(limits.dropFirst(3).allSatisfy { $0 == .seconds(240) })
    }

    @Test("An answer that comes before the first start is done counts as recovery", .timeLimit(.minutes(1)))
    func earlyAnswerRecovers() async throws {
        let bench = try await Bench()
        // Returns once the server has answered.
        bench.manager.startService = { [manager = bench.manager] service in
            await service.start()
            _ = await Self.reaches { manager.lastSyncedAt != nil }
        }
        bench.manager.onPendingOnlineRestore = { [manager = bench.manager, client = bench.client] in
            _ = try? await manager.startSync(client: client)
        }
        bench.manager.enterPendingOnlineRestore()
        #expect(await Self.reaches { bench.manager.syncState == .running } != nil)
        #expect(bench.manager.diagnostics.reason == .startFailed && bench.manager.diagnostics.recoveredAt != nil)
        await bench.end()
    }

    @Test("The Mac sleeping during the first start begins it again on waking", .timeLimit(.minutes(1)))
    func sleepDuringFirstStart() async throws {
        let bench = try await Bench()
        let center = bench.manager.workspaceCenter
        var wasSuspended = false
        bench.hang(start: { [manager = bench.manager] count in
            guard count == 1 else { return }
            center.post(name: NSWorkspace.willSleepNotification, object: nil)
            wasSuspended = manager.suspended
            center.post(name: NSWorkspace.didWakeNotification, object: nil)
        })
        let outcome = try await bench.manager.startSync(client: bench.client)
        #expect(outcome == .suspended && wasSuspended)
        #expect(await Self.reaches { bench.manager.syncState == .running && !bench.manager.isRebuilding } != nil)
        // The one from before the sleep is gone, a new one is live.
        #expect(bench.services.started == 2 && bench.services.alive == 1 && bench.services.most == 1)
        #expect(bench.server.roomAnswers > 0)
        await bench.end()
    }

    @Test("Whatever comes in whatever order, the sync comes back and is never there twice",
          .timeLimit(.minutes(3)), arguments: [1, 2, 3, 4, 5, 6] as [UInt64])
    func randomEvents(seed: UInt64) async throws {
        var random = SeededGenerator(state: seed)
        let bench = try await Bench()
        try await bench.start()
        // The SDK takes its time, so that events meet a start or a stop under way.
        bench.hang(start: { _ in try? await Task.sleep(for: .milliseconds(40)) },
                   stop: { _ in try? await Task.sleep(for: .milliseconds(40)) })
        for _ in 0..<80 {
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
        // Only what a person's Mac would do: awake, with a network and a server.
        bench.server.reach = .up
        bench.manager.receive(.networkOnline)
        try await Task.sleep(for: .milliseconds(200))
        if bench.manager.isSleeping || bench.manager.suspended { bench.manager.wake() }
        #expect(await Self.reaches(within: .seconds(80)) {
            bench.manager.syncState == .running && !bench.manager.isRebuilding && !bench.manager.isSleeping
        } != nil, "seed \(seed)")
        #expect(bench.services.most == 1 && bench.services.alive == 1, "seed \(seed)")
        await bench.end()
        #expect(bench.services.alive == 0, "seed \(seed)")
    }

    @Test("A room list that was overtaken by a newer one does not replace it", .timeLimit(.minutes(1)))
    func overtakenRoomList() async throws {
        let bench = try await Bench()
        let old = try await bench.client.syncService().finish()
        let new = try await bench.client.syncService().finish()
        let rooms = RoomListManager()
        let first = Task { try await rooms.restart(syncService: old) }
        let second = Task { try await rooms.restart(syncService: new) }
        await #expect(throws: CancellationError.self) { try await first.value }
        try await second.value
        let given = Task { try await rooms.restart(syncService: new) }
        given.cancel()
        await #expect(throws: CancellationError.self) { try await given.value }
        rooms.reset()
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
    @Test("Every decision: no second rebuild beside one, and something leaves every state")
    func everyDecision() {
        typealias Input = SyncManager.ConnectivityInput
        typealias Phase = SyncManager.LifecyclePhase
        let inputs: [Input] = [.networkOnline, .networkOffline, .networkChanged, .systemWillSleep, .systemDidWake,
                               .reconnectTimerFired, .sdkState(.idle), .sdkState(.running), .sdkState(.terminated),
                               .sdkState(.error), .sdkState(.offline)]
        let starts: [SyncManager.Action] = [.rebuildAfterWake, .rebuildAfterOnline, .restartOnNewNetwork, .retryPendingRestore]
        for input in inputs {
            #expect(!starts.contains(SyncManager.action(for: input, in: .rebuilding)), "\(input) starts a second rebuild")
        }
        // What the Mac itself brings when all is well again.
        let returns: [(Phase, [Input])] = [
            (.sleeping, [.systemDidWake]), (.offline, [.networkOnline, .systemDidWake, .reconnectTimerFired, .networkChanged]),
            (.pendingRestore, [.networkOnline, .systemDidWake, .reconnectTimerFired]),
        ]
        for (phase, ways) in returns {
            for input in ways { #expect(starts.contains(SyncManager.action(for: input, in: phase)), "\(input) in \(phase)") }
        }
        // A service that ends is never just left ended.
        for state in [SyncServiceState.offline, .error, .terminated] {
            #expect(SyncManager.action(for: .sdkState(state), in: .active) == .tearDownForOfflineAndReconnect)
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
