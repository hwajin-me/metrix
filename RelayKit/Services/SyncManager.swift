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

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import Network
import os
import RelayInterface
/// Manages the Matrix sync service lifecycle using a unified state machine.
///
/// ``SyncManager`` encapsulates starting, stopping, and observing the SDK's
/// `SyncService`. It reports the current sync state using ``syncState`` for
/// reactive UI updates, and notifies ``MatrixService`` via callbacks when the
/// sync service is rebuilt.
///
/// ## Unified Event Loop
///
/// All external signals — network connectivity changes, macOS sleep/wake
/// notifications, SDK sync state transitions, and reconnect timer firings —
/// are funnelled into a single ``ConnectivityInput`` stream and processed
/// sequentially by a `for await` loop. This eliminates races between
/// independent observation loops and makes the internal lifecycle phase
/// explicit via ``LifecyclePhase``.
///
/// ## Offline Handling
///
/// When the network becomes unavailable (debounced by ``NetworkMonitor``),
/// the sync service is stopped and ``syncState`` transitions to `.offline`.
/// Cached data remains accessible. When connectivity is restored, the sync
/// service is rebuilt with offline mode and shared position enabled, allowing
/// the SDK to resume from its last sync position.
///
/// ## Sleep / Wake
///
/// On macOS, `NWPathMonitor` often does not report a path change across a
/// sleep/wake cycle when WiFi stays associated. ``SyncManager`` observes
/// `NSWorkspace.willSleepNotification` and `didWakeNotification` to
/// proactively stop and restart the sync service. The sleep handler tears
/// down sync internals **without** publishing `.offline` so the banner
/// doesn't flash during routine sleep/wake cycles.
@Observable
@MainActor
final class SyncManager {
    private var consecutiveRebuildFailures = 0
    private(set) var retryNotBefore = Date.distantPast

    var reconnectDelay: TimeInterval { max(0, retryNotBefore.timeIntervalSinceNow) }

    func deferReconnect(seconds: TimeInterval) {
        retryNotBefore = max(retryNotBefore, Date.now.addingTimeInterval(min(60, max(0, seconds))))
    }

    nonisolated static func retryAfter(header: String?, body: Data? = nil, now: Date = .now) -> TimeInterval? {
        var delays: [TimeInterval] = []
        if let header {
            if let seconds = Double(header), seconds.isFinite { delays.append(seconds) }
            else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                if let date = formatter.date(from: header) { delays.append(date.timeIntervalSince(now)) }
            }
        }
        if let body, let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           json["errcode"] as? String == "M_LIMIT_EXCEEDED",
           let milliseconds = json["retry_after_ms"] as? Double, milliseconds.isFinite {
            delays.append(milliseconds / 1000)
        }
        return delays.max().map { min(60, max(0, $0)) }
    }

    private var rebuildGeneration: UInt = 0
    @ObservationIgnored private var rebuildTask: Task<Void, Never>?
    @ObservationIgnored private var rebuildWatchdog: Task<Void, Never>?
    @ObservationIgnored private var rebuildInterval: OSSignpostIntervalState?
    /// The longest a rebuild may take, whatever it waits for: a call into the
    /// SDK that never returns would otherwise end the sync for good.
    @ObservationIgnored var rebuildLimit: Duration = .seconds(60)
    /// Rebuilds in a row that took too long. Each gives the next more time, or
    /// a server that is always slower than the limit would never be reached.
    @ObservationIgnored private var overlongRebuilds = 0

    /// Twice as long after each that was not enough, four times at most.
    nonisolated static func rebuildLimit(_ first: Duration, after overlong: Int) -> Duration {
        first * (1 << min(max(overlong, 0), 2))
    }

    /// Services started and not yet stopped. The next is only built once there
    /// is none: two on one client share its position and its databases.
    @ObservationIgnored private(set) var servicesAlive = 0
    @ObservationIgnored private var aliveSince = ContinuousClock.now
    /// The SDK loses a stop that comes right after the start: the service then
    /// syncs on, and `stop()` returns only once a request of it fails. Seen in
    /// 3 of 12 tries without a wait, in none of 84 after 2 ms or more. Nothing
    /// else ends it: not a second stop, a new start, `expireSessions()`, a
    /// paused client or a cancelled call (tried 4 to 10 times each).
    private static let leastAlive: Duration = .milliseconds(250)
    /// A service did not stop in time, and none can follow until it does.
    private(set) var isStopOverdue = false
    /// The SDK's own; others in tests, where it is to hang.
    @ObservationIgnored var startService: @MainActor (SyncService) async -> Void = { await $0.start() }
    @ObservationIgnored var beforeStart: @MainActor () async -> Void = { await ApiLink.shared.ready() }
    @ObservationIgnored var stopService: @MainActor (SyncService) async -> Void = { await $0.stop() }
    /// How long the SDK may take to stop before the event loop goes on.
    @ObservationIgnored var stopLimit: Duration = .seconds(10)

    /// The one place a service is stopped. Waits no longer than `deadline`;
    /// the service counts as alive until it really has stopped.
    private func end(_ service: SyncService, by deadline: ContinuousClock.Instant? = nil) async {
        var hasEnded = false
        await awaitWithDeadline(deadline ?? .now + stopLimit) { [self] in
            let early = Self.leastAlive - (ContinuousClock.now - aliveSince)
            if early > .zero { try? await Task.sleep(for: early) }
            await stopService(service)
            hasEnded = true
            servicesAlive -= 1
            if servicesAlive == 0 { isStopOverdue = false }
        }
        // A shorter wait, as before iOS suspends the app, says nothing yet.
        if !hasEnded, deadline == nil { noteOverdueStop() }
    }

    private func noteOverdueStop() {
        guard !isStopOverdue, servicesAlive > 0 else { return }
        isStopOverdue = true
        activityLog.log(category: .sync, severity: .error, source: "SyncManager",
                        summary: "The last sync service has not stopped — no new one until it has")
    }

    /// Waits for every service to have stopped, or throws after a while: the
    /// caller tries again later, and still never has two.
    func waitUntilNoneAlive(by deadline: ContinuousClock.Instant? = nil) async throws {
        let deadline = deadline ?? .now + stopLimit
        while servicesAlive > 0 {
            guard ContinuousClock.now < deadline else {
                noteOverdueStop()
                throw StillStopping()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Stops, and throws if a service still uses the databases after that:
    /// then they are not to be deleted, nor opened by another client.
    func stopAndWait(by limit: ContinuousClock.Instant? = nil) async throws {
        let most = ContinuousClock.now + stopLimit
        let deadline = min(most, limit ?? most)
        await stop(by: deadline)
        try await waitUntilNoneAlive(by: deadline)
    }

    struct StillStopping: LocalizedError {
        var errorDescription: String? {
            String(localized: "The last connection has not ended yet. If this stays, quit Metrix and open it again.")
        }
    }
    /// The route changed while a rebuild, or the first start, was under way.
    @ObservationIgnored private var routeChangedMeanwhile = false
    /// The server did not answer when asked before the last rebuild.
    @ObservationIgnored private var probeFailed = false
    private var initialStartGeneration: UInt = 0
    @ObservationIgnored private var initialStartTask: Task<Void, Error>?
    @ObservationIgnored private var awaitingStoresReady = false
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var pathDebounce: Task<Void, Never>?
    // Compare the settled route with the one actually serving sync.
    // A brief A → B → A handoff must not tear down a healthy connection.
    nonisolated struct RouteChange {
        private(set) var settled: String?
        private(set) var pending: String?
        enum Decision { case keep, cancel, wait }

        mutating func observe(_ route: String?) -> Decision {
            guard let route else {
                pending = nil
                return .cancel
            }
            if settled == nil { settled = route }
            if settled == route {
                pending = nil
                return .cancel
            }
            if pending == route { return .keep }
            pending = route
            return .wait
        }

        mutating func commit(_ route: String) -> Bool {
            guard pending == route else { return false }
            pending = nil
            settled = route
            return true
        }
    }
    private var routeChange = RouteChange()

    /// The least time between two restarts for a changed network: one that
    /// keeps changing must not keep the sync from running.
    nonisolated static let leastPathRestart: Duration = .seconds(20)
    @ObservationIgnored private var lastPathRestart: ContinuousClock.Instant?

    private var pathWait: Duration {
        Self.pathWait(
            sinceLast: lastPathRestart.map { ContinuousClock.now - $0 },
            offlineWindow: phase == .offline ? Self.reconnectWindow(attempt: reconnectAttempt, maxExponent: maxBackoffExponent) : nil)
    }

    /// How long a changed network waits. The first is followed at once;
    /// further ones while the server is out of reach no sooner than the tries
    /// without a change would come.
    nonisolated static func pathWait(sinceLast: Duration?, offlineWindow: Int?) -> Duration {
        guard let sinceLast else { return .seconds(2) }
        // While online a second Wi-Fi/cellular handoff can strand an
        // outstanding sync on the old route. Keep the longer offline floor.
        let least = offlineWindow.map { max(leastPathRestart, .seconds($0)) } ?? .seconds(8)
        return max(.seconds(2), least - sinceLast)
    }

    /// Watches for another network while there always is one: from Wi-Fi to
    /// cellular, or to another Wi-Fi. A request waiting for the server on the
    /// old one would only end at its time limit, and nothing new come till then.
    private func startPathObservation() {
        guard networkMonitor.monitorsPath, pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            // IPv4 routers where there are any: IPv6 ones come and go on one
            // network.
            let all = path.gateways.map { "\($0)" }.sorted()
            let four = all.filter { $0.contains(".") && !$0.contains("::") }
            let routers = four.isEmpty ? all : four
            let interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.name).sorted()
            let kind = (interfaces + routers).joined(separator: " ")
            let online = path.status == .satisfied
            Task { @MainActor [weak self, weak monitor] in
                guard let self, let monitor, self.pathMonitor === monitor else { return }
                self.routeObserved(online ? kind : nil)
            }
        }
        monitor.start(queue: DispatchQueue(label: "relay.sync.path"))
    }

    /// The route there is, or none, each time the system reports it.
    func routeObserved(_ route: String?) {
        switch routeChange.observe(route) {
        case .keep: return
        case .cancel: pathDebounce?.cancel(); return
        case .wait: break
        }
        guard let route else { return }
        pathDebounce?.cancel()
        let generation = observerGeneration
        pathDebounce = Task { [weak self] in
            guard let wait = self?.pathWait else { return }
            do { try await Task.sleep(for: wait) } catch { return }
            // A service started since is on the new route already.
            guard let self, !Task.isCancelled, self.routeChange.commit(route),
                  self.observerGeneration == generation, !self.suspended,
                  self.networkMonitor.isConnected else { return }
            if let inputContinuation = self.inputContinuation {
                inputContinuation.yield(.networkChanged)
            } else {
                self.routeChangedMeanwhile = true
            }
        }
    }

    private func launchRebuild(wake: Bool) {
        if rebuildTask == nil { activityLog.begin() }
        runRebuildTask { [weak self] in
            guard let self else { return }
            if wake { await self.rebuildAfterWake() }
            else { await self.rebuildAfterOnline() }
        }
    }

    func runRebuildTask(_ body: @escaping @MainActor () async -> Void) {
        guard rebuildTask == nil else { return }
        rebuildGeneration &+= 1
        let generation = rebuildGeneration
        rebuildInterval = PerformanceSignposts.sync.beginInterval(PerformanceSignposts.SyncName.rebuild)
        rebuildTask = Task { @MainActor [weak self] in
            await body()
            guard let self, self.rebuildGeneration == generation else { return }
            self.leaveRebuild()
            // Over without a result, which nothing else would notice.
            if self.phase == .rebuilding, !self.suspended { await self.rebuildFailed() }
        }
        let limit = Self.rebuildLimit(rebuildLimit, after: overlongRebuilds)
        rebuildWatchdog = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            guard let self, !Task.isCancelled, self.rebuildGeneration == generation else { return }
            self.activityLog.log(category: .sync, severity: .warning, source: "SyncManager",
                                 summary: "Rebuild took longer than \(limit) — starting over")
            self.overlongRebuilds += 1
            await self.rebuildFailed()
        }
    }

    /// Lets go of the rebuild under way, if any. One that goes on all the same
    /// finds itself cancelled and changes nothing.
    private func leaveRebuild() {
        rebuildGeneration &+= 1
        rebuildTask?.cancel()
        rebuildTask = nil
        rebuildWatchdog?.cancel()
        rebuildWatchdog = nil
        if let rebuildInterval {
            PerformanceSignposts.sync.endInterval(PerformanceSignposts.SyncName.rebuild, rebuildInterval)
        }
        rebuildInterval = nil
    }

    private func rebuildFailed() async {
        let session = stops
        await tearDownSyncForOffline()
        guard session == stops else { return }
        // It may have failed on the network there was before.
        if routeChangedMeanwhile, networkMonitor.isConnected {
            routeChangedMeanwhile = false
            inputContinuation?.yield(.networkChanged)
            return
        }
        if !networkMonitor.isConnected { consecutiveRebuildFailures = 0 }
        else if !probeFailed { consecutiveRebuildFailures += 1 }
        scheduleReconnect()
    }

    func awaitStoresReadyForRebuild() async -> Bool {
        awaitingStoresReady = true
        defer { awaitingStoresReady = false }
        return await storesReady?() ?? true
    }

    // MARK: - Nested Types

    /// External events that can affect whether the sync service should be
    /// running. All events are funnelled into a single ``AsyncStream`` and
    /// processed sequentially.
    enum ConnectivityInput: CustomStringConvertible {
        case networkOnline
        case networkOffline
        /// Online all along, but through another network.
        case networkChanged
        case systemWillSleep
        case systemDidWake
        case sdkState(SyncServiceState)
        case reconnectTimerFired
        case observedSDK(UInt, SyncServiceState)
        case scheduledRetry(UInt)

        var description: String {
            switch self {
            case .observedSDK(_, let state): "sdkState(\(state))"
            case .scheduledRetry: "scheduledRetry"
            case .networkOnline: "networkOnline"
            case .networkOffline: "networkOffline"
            case .networkChanged: "networkChanged"
            case .systemWillSleep: "systemWillSleep"
            case .systemDidWake: "systemDidWake"
            case .sdkState(let s): "sdkState(\(s))"
            case .reconnectTimerFired: "reconnectTimerFired"
            }
        }
    }

    /// The internal lifecycle phase of the sync service. Replaces the
    /// previous `isRebuilding`, `isPendingOnlineRestore`, and
    /// `hasCompletedInitialSync` boolean flags with an explicit enum that
    /// makes invalid state combinations unrepresentable.
    enum LifecyclePhase: CustomStringConvertible {
        /// No sync service has been started yet.
        case idle
        /// Sync service is running normally.
        case active
        /// System is asleep. Sync service has been torn down but
        /// ``syncState`` was not published as `.offline` to avoid
        /// a visible banner flash.
        case sleeping
        /// Network is unavailable or homeserver is unreachable. Sync
        /// service is stopped. Published state is `.offline`.
        case offline
        /// Actively rebuilding the sync service (post-wake or
        /// post-reconnect). SDK `.error`/`.offline` states are
        /// suppressed during this phase.
        case rebuilding
        /// Session was restored from cache but we haven't successfully
        /// connected to the homeserver yet. The network observer calls
        /// ``onPendingOnlineRestore`` instead of rebuilding sync.
        case pendingRestore

        var description: String {
            switch self {
            case .idle: "idle"
            case .active: "active"
            case .sleeping: "sleeping"
            case .offline: "offline"
            case .rebuilding: "rebuilding"
            case .pendingRestore: "pendingRestore"
            }
        }
    }

    // MARK: - Public Properties

    /// The current synchronization state.
    ///
    /// The setter deduplicates identical assignments so that `@Observable`
    /// does not fire spurious change notifications — `@Observable` does not
    /// perform equality checks on its own, so without this guard every SDK
    /// state emission (even repeated `.running`) would invalidate the
    /// entire view tree.
    private(set) var lastSyncedAt: Date?
    /// ``lastSyncedAt`` as it was before the server answered the latest rebuild.
    private(set) var syncedBeforeRebuild: Date?
    private(set) var diagnostics = SyncDiagnostics()
    @ObservationIgnored private var _syncState: SyncState = .idle
    private(set) var syncState: SyncState {
        get {
            access(keyPath: \.syncState)
            return _syncState
        }
        set {
            guard newValue != _syncState else { return }
            withMutation(keyPath: \.syncState) {
                _syncState = newValue
            }
        }
    }

    /// Whether a reconnect is under way: a deferred session restore running,
    /// or the sync service being rebuilt. ``syncState`` stays `.offline`
    /// meanwhile, which alone reads as a homeserver that is down.
    @ObservationIgnored private var _isReconnecting = false
    private(set) var isReconnecting: Bool {
        get {
            access(keyPath: \.isReconnecting)
            return _isReconnecting
        }
        set {
            guard newValue != _isReconnecting else { return }
            withMutation(keyPath: \.isReconnecting) {
                _isReconnecting = newValue
            }
        }
    }

    private var isRestoring = false {
        didSet { refreshReconnecting() }
    }

    private func refreshReconnecting() {
        isReconnecting = phase == .rebuilding || isRestoring
    }

    /// The underlying SDK sync service, exposed so that sub-services
    /// (e.g. `RoomListManager`) can obtain their own handles from it.
    private(set) var syncService: SyncService?

    /// Built, never started, while sync cannot run: offline, the server out
    /// of reach, or the session turned away. Its room list reads what is
    /// kept on disk, so the rooms and their messages stay in view.
    private var standbyService: SyncService?
    /// The client it reads for: another's kept rooms are never shown.
    private weak var standbyClient: AnyObject?

    /// Whether it is the service in use, or the one that reads from disk.
    func isCurrent(_ service: SyncService) -> Bool {
        service === syncService || service === standbyService
    }

    /// The service whose room list to show: the running one, or else one
    /// that only reads what is kept on disk.
    func roomListSource(client: any ClientProxyProtocol) async -> SyncService? {
        if let syncService { return syncService }
        guard !suspended else { return nil }
        if let standbyService, standbyClient === client { return standbyService }
        if let storesReady {
            guard await storesReady() else { return nil }
        }
        guard !suspended else { return nil }
        let session = stops
        let suspendGen = suspensionGeneration
        guard let service = try? await client.syncService()
            .withRoomListTimelineLimit(limit: Self.messagesPerRoom)
            .withOfflineMode()
            .finish(),
            session == stops, !suspended, suspensionGeneration == suspendGen else { return nil }
        if let syncService { return syncService }
        // Built meanwhile by another caller for the same client: that one.
        if let standbyService, standbyClient === client { return standbyService }
        standbyService = service
        standbyClient = client
        return service
    }

    /// Called when the sync service is rebuilt after a connectivity
    /// restoration. ``MatrixService`` sets this to re-wire
    /// ``RoomListManager`` to the new sync service.
    var onSyncServiceRestarted: ((SyncService) async throws -> Void)?

    /// Called when a saved session was restored offline and connectivity
    /// has returned. ``MatrixService`` sets this to retry the full
    /// `restoreSession` + `startSync` pipeline.
    var onPendingOnlineRestore: (() async -> Void)?

    /// Whether the databases are open, opening them if they may be. Asked
    /// before the sync service is rebuilt.
    var storesReady: (() async -> Bool)?
    #if os(iOS)
    var hasBackgroundWork: () -> Bool = { false }
    /// When true, `StoreSuspension` owns background shutdown timing.
    var managedByStoreSuspension = false
    @ObservationIgnored private var pendingSleep: Task<Void, Never>?
    @ObservationIgnored private var didSleepForBackground = false
    #endif

    /// Called when the sync service encounters an unrecoverable
    /// authentication error (e.g. `M_UNKNOWN_TOKEN` after a refresh
    /// token expires during sleep). ``MatrixService`` sets this to
    /// clear the invalid session and return the user to the login
    /// screen.
    var onAuthenticationFailure: (() async -> Void)?

    // MARK: - Private Properties

    private let networkMonitor: NetworkMonitor
    private let activityLog: AttemptLog

    private var client: (any ClientProxyProtocol)?
    private var syncStateHandle: TaskHandle?
    @ObservationIgnored private var observerGeneration: UInt = 0
    @ObservationIgnored private var firstState: SyncServiceState?
    @ObservationIgnored private var answersHandle: TaskHandle?
    /// The server has answered the service there is now.
    @ObservationIgnored private var answered = false
    @ObservationIgnored let answers = SyncAnswers()
    @ObservationIgnored private var retryGeneration: UInt = 0
    private(set) var suspended = false
    private(set) var suspensionGeneration: UInt = 0
    @ObservationIgnored private var pendingWake = false
    private(set) var completedRebuildGeneration = 0
    private var health = SyncHealth()
    private var healthTask: Task<Void, Never>?
    @ObservationIgnored private var requiresSignIn = false

    private func invalidateObserver() {
        observerGeneration &+= 1
        healthTask?.cancel()
        healthTask = nil
        offlineGraceTask?.cancel()
        // Drops are kept: a new service on the same bad server is not
        // healthy because it is new.
        health.serviceReplaced()
        syncStateHandle = nil
        firstState = nil
        answersHandle = nil
        answered = false
    }

    /// The server ended the session: nothing here can bring sync back.
    func signInRequired() {
        requiresSignIn = true
        cancelRetry()
    }

    /// The server answers, but the sync could not be started several times.
    var isSyncFailing: Bool { consecutiveRebuildFailures >= 2 }

    private func cancelRetry() {
        retryGeneration &+= 1
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    func retryNow() {
        guard reconnectDelay == 0 else { return }
        guard syncState == .offline, !requiresSignIn, !suspended, networkMonitor.isConnected,
              phase == .offline || phase == .pendingRestore else { return }
        cancelRetry()
        inputContinuation?.yield(.scheduledRetry(retryGeneration))
    }
    private var phase: LifecyclePhase = .idle

    /// Counts calls to ``stop()``, so a start that was waiting meanwhile can
    /// tell that the session it was for is over.
    private var stops = 0

    /// The single consumer task that processes all ``ConnectivityInput``
    /// events sequentially.
    private var eventLoopTask: Task<Void, Never>?

    /// The continuation for feeding events into the event loop.
    private var inputContinuation: AsyncStream<ConnectivityInput>.Continuation?

    /// The pending reconnect timer task.
    private var reconnectTask: Task<Void, Never>?
    private var offlineGraceTask: Task<Void, Never>?

    // MARK: - Reconnect backoff (truncated binary exponential)
    //
    // Same shape as Ethernet CSMA/CD's collision backoff: after the *n*th
    // consecutive failure, sleep a uniformly random number of slots in
    // [0, 2^n − 1] before retrying. `maxBackoffExponent` caps the window
    // so the wait saturates instead of growing without bound. A successful
    // sync resets `reconnectAttempt` to 0. Randomization avoids a
    // thundering herd of clients all retrying in lockstep after a shared
    // outage.
    private var reconnectAttempt: Int = 0
    private let baseSlotSeconds: Double = 1
    // Bound repeated server failures to a jittered window of up to 64 seconds.
    nonisolated static let maxBackoffExponent = 6
    private var maxBackoffExponent: Int { Self.maxBackoffExponent }

    // MARK: - Initialization

    init(networkMonitor: NetworkMonitor, activityLog: ActivityLog) {
        self.networkMonitor = networkMonitor
        self.activityLog = AttemptLog(activityLog)
    }

    // MARK: - Public API

    enum InitialSyncOutcome: Equatable {
        case started
        case suspended
    }

    /// Starts the sync service for the given client if not already running.
    ///
    /// Builds the SDK's `SyncService`, observes its state transitions,
    /// and waits for the first `.running` state before returning. Starts
    /// the unified event loop for network, sleep/wake, and SDK state
    /// observation.
    ///
    /// - Parameter client: The authenticated client proxy.
    /// - Returns: `.started` if initial sync reached its normal active/offline
    ///   state, or `.suspended` if paused before post-sync setup may run.
    /// - Throws: If sync fails to start or is cancelled.
    func startSync(client: any ClientProxyProtocol) async throws -> InitialSyncOutcome {
        guard phase == .idle || phase == .pendingRestore else {
            return phase == .sleeping || suspended ? .suspended : .started
        }
        self.client = client
        return try await startInitialSync { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.buildAndStartSyncService(client: client)
        }
    }

    func startInitialSync(
        build: @escaping @MainActor () async throws -> Void
    ) async throws -> InitialSyncOutcome {
        guard phase == .idle || phase == .pendingRestore else {
            return phase == .sleeping || suspended ? .suspended : .started
        }

        let session = stops
        syncState = .syncing
        activityLog.begin()
        activityLog.log(
            category: .sync, severity: .info, source: "SyncManager",
            summary: "Starting sync"
        )

        cancelRetry()
        routeChangedMeanwhile = false
        startPathObservation()
        #if os(macOS)
        let sleepObservers = observeSleepDuringStart()
        defer { sleepObservers.forEach { workspaceCenter.removeObserver($0) } }
        #endif

        func suspendInitialSync() -> InitialSyncOutcome {
            // Transition to sleeping before starting the event loop so
            // any pendingWake is consumed cleanly by startEventLoop().
            transitionPhase(to: .sleeping)
            if inputContinuation == nil { startEventLoop() }
            if pendingWake {
                pendingWake = false
                inputContinuation?.yield(.systemDidWake)
            }
            return .suspended
        }

        if suspended || pendingWake {
            return suspendInitialSync()
        }

        initialStartGeneration &+= 1
        let startGen = initialStartGeneration
        let startTask = Task { @MainActor in
            try await build()
        }
        initialStartTask = startTask

        do {
            try await withTaskCancellationHandler {
                try await startTask.value
            } onCancel: {
                startTask.cancel()
            }
            if initialStartGeneration == startGen { initialStartTask = nil }
            try Task.checkCancellation()
        } catch is CancellationError {
            if initialStartGeneration == startGen { initialStartTask = nil }
            guard session == stops else { throw CancellationError() }
            if suspended || pendingWake {
                return suspendInitialSync()
            }
            throw CancellationError()
        } catch {
            if initialStartGeneration == startGen { initialStartTask = nil }
            guard session == stops, !Task.isCancelled else { throw CancellationError() }
            if suspended || pendingWake {
                return suspendInitialSync()
            }
            guard NetworkErrorClassifier.isOfflineShaped(error) else {
                syncState = .error(error.readableDescription)
                if NetworkErrorClassifier.isAuthenticationError(error) { await onAuthenticationFailure?() }
                throw error
            }
            transitionPhase(to: .offline)
            syncState = .offline
            diagnostics.lost(.startFailed)
            if inputContinuation == nil { startEventLoop() }
            scheduleReconnect()
            return .started
        }

        let reachedRunning = await waitForFirstSync()
        guard session == stops, !Task.isCancelled else { throw CancellationError() }
        if suspended || pendingWake {
            if let previous = syncService {
                syncService = nil
                await end(previous)
            }
            return suspendInitialSync()
        }
        reconnectAttempt = 0
        // Restoring a saved session can run inside the consumer itself.
        // Replacing that loop here would cancel the rest of MatrixService.performSync().
        if inputContinuation == nil { startEventLoop() }
        if reachedRunning && networkMonitor.isConnected {
            transitionPhase(to: .active)
            // Goes on without an answer, to show what is kept on disk: until
            // there is one it is still syncing, not running.
            if answered { publishLive() }
            followRouteChange()
            return .started
        } else {
            diagnostics.lost(.startFailed)
            await tearDownSyncForOffline()
            guard session == stops else { throw CancellationError() }
            if suspended || pendingWake {
                return suspendInitialSync()
            }
            scheduleReconnect()
            return .started
        }
    }

    /// Marks the sync layer as "logged in but not yet able to talk to the
    /// homeserver" — used when ``AuthenticationService`` returned
    /// `.offlineWithSavedSession`. Sets ``syncState`` to `.offline`,
    /// triggering the existing offline banner, and starts the event loop
    /// so we can retry once connectivity returns.
    func enterPendingOnlineRestore() {
        transitionPhase(to: .pendingRestore)
        syncState = .offline
        diagnostics.lost(.startFailed)
        // Start the network monitor so we get a callback when
        // connectivity comes back.
        networkMonitor.start()
        startPathObservation()
        startEventLoop()
        schedulePendingRestoreRetry()
    }

    func finishPendingRestore() {
        guard phase == .pendingRestore else { return }
        cancelRetry()
        onPendingOnlineRestore = nil
        reconnectAttempt = 0
        transitionPhase(to: .idle)
        syncState = .idle
    }

    func schedulePendingRestoreRetry() {
        guard phase == .pendingRestore else { return }
        scheduleReconnect()
    }

    /// Stops the sync service, tears down the event loop, and resets all
    /// state. Called during logout to fully tear down the sync layer.
    func stop(by deadline: ContinuousClock.Instant? = nil) async {
        initialStartGeneration &+= 1
        initialStartTask?.cancel()
        initialStartTask = nil
        leaveRebuild()
        routeChangedMeanwhile = false
        probeFailed = false
        consecutiveRebuildFailures = 0
        pathDebounce?.cancel()
        pathMonitor?.cancel()
        pathMonitor = nil
        routeChange = RouteChange()
        lastPathRestart = nil
        retryNotBefore = .distantPast
        stops += 1
        answers.end()
        eventLoopTask?.cancel()
        eventLoopTask = nil
        inputContinuation?.finish()
        inputContinuation = nil
        cancelRetry()
        invalidateObserver()
        health = SyncHealth()
        suspended = false
        pendingWake = false
        suspensionGeneration &+= 1
        requiresSignIn = false

        overlongRebuilds = 0
        if let previous = syncService {
            syncService = nil
            await end(previous, by: deadline)
        }
        standbyService = nil
        standbyClient = nil
        client = nil
        reconnectAttempt = 0
        onSyncServiceRestarted = nil
        onPendingOnlineRestore = nil
        onAuthenticationFailure = nil
        transitionPhase(to: .idle)
        syncState = .idle
        lastSyncedAt = nil
        syncedBeforeRebuild = nil
        diagnostics = SyncDiagnostics()
    }

    // MARK: - Event Loop

    /// Creates the unified input stream and starts three producers
    /// (network, system lifecycle, SDK state) plus one consumer that
    /// processes events sequentially via ``processInput(_:)``.
    private func startEventLoop() {
        // Tear down any existing loop before starting a new one.
        eventLoopTask?.cancel()
        inputContinuation?.finish()

        let (stream, continuation) = AsyncStream<ConnectivityInput>.makeStream()
        inputContinuation = continuation
        if pendingWake, phase == .sleeping || phase == .offline || phase == .pendingRestore {
            pendingWake = false
            continuation.yield(.systemDidWake)
        }

        // --- Producer 1: Network connectivity ---
        let monitor = networkMonitor
        let initialPath = monitor.isConnected
        let networkTask = Task {
            // Include a path change between starting the loop and subscribing.
            var previous = initialPath
            for await isConnected in Observations({ monitor.isConnected }) {
                guard isConnected != previous else { continue }
                previous = isConnected
                guard !Task.isCancelled else { return }
                continuation.yield(isConnected ? .networkOnline : .networkOffline)
            }
        }

        // --- Producer 2: System sleep/wake ---
        // On iOS the nearest thing is the app leaving and regaining the
        // foreground: the system suspends a background app, so the sync
        // service is torn down as it is for a sleeping Mac.
        #if os(macOS)
        let workspace = workspaceCenter
        let sleepName = NSWorkspace.willSleepNotification
        let wakeName = NSWorkspace.didWakeNotification
        #else
        let workspace = NotificationCenter.default
        let sleepName = UIApplication.didEnterBackgroundNotification
        let wakeName = UIApplication.willEnterForegroundNotification
        #endif

        #if os(iOS)
        // Leaving the app, the sync goes on a while, as long as the person
        // chose and iOS allows, so what arrives just after still comes in.
        // Back before then, nothing was stopped and nothing is woken.
        nonisolated(unsafe) let sleepObserver = workspace.addObserver(
            forName: sleepName, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.managedByStoreSuspension else { return }
                self.pendingSleep?.cancel()
                let delay = Self.syncAfterLeaving
                self.pendingSleep = Task { @MainActor [weak self] in
                    if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                    guard !Task.isCancelled, let self, UIApplication.shared.applicationState == .background else { return }
                    // A push or scheduled refresh already owns the live sync.
                    // Its last store hold will stop it once the work completes.
                    self.didSleepForBackground = true
                    if !self.hasBackgroundWork() { continuation.yield(.systemWillSleep) }
                }
            }
        }

        nonisolated(unsafe) let wakeObserver = workspace.addObserver(
            forName: wakeName, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingSleep?.cancel()
                self.pendingSleep = nil
                guard self.didSleepForBackground || self.suspended || self.phase == .sleeping else { return }
                self.didSleepForBackground = false
                continuation.yield(.systemDidWake)
            }
        }
        #else
        nonisolated(unsafe) let sleepObserver = workspace.addObserver(
            forName: sleepName, object: nil, queue: .main
        ) { _ in continuation.yield(.systemWillSleep) }

        nonisolated(unsafe) let wakeObserver = workspace.addObserver(
            forName: wakeName, object: nil, queue: .main
        ) { _ in continuation.yield(.systemDidWake) }
        #endif

        // --- Consumer ---
        eventLoopTask = Task { [weak self] in
            defer {
                networkTask.cancel()
                #if os(iOS)
                self?.pendingSleep?.cancel()
                self?.pendingSleep = nil
                #endif
                workspace.removeObserver(sleepObserver)
                workspace.removeObserver(wakeObserver)
            }

            for await input in stream {
                guard let self, !Task.isCancelled else { return }
                await self.processInput(input)
            }
        }
    }

    #if os(macOS)
    /// Where the Mac says that it sleeps and wakes; another one in tests.
    @ObservationIgnored var workspaceCenter = NSWorkspace.shared.notificationCenter

    /// Before the event loop runs nothing else would notice the Mac sleeping
    /// in the middle of the first start, which then waits on a dead connection.
    private func observeSleepDuringStart() -> [any NSObjectProtocol] {
        [workspaceCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.inputContinuation == nil else { return }
                self.suspended = true
                self.pendingWake = false
                self.initialStartTask?.cancel()
            }
        }, workspaceCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.inputContinuation == nil, self.suspended else { return }
                self.wake()
            }
        }]
    }
    #endif

    // MARK: - State Machine

    /// What the state machine does for one input in one phase.
    ///
    /// The decision is pure and separate from its execution so the whole
    /// table can be pinned by tests without a network, a sync service or
    /// a sleeping Mac.
    enum Action: Equatable {
        case ignore
        /// Stop the sync service and publish `.offline`.
        case tearDownForOffline
        /// Same, then retry with backoff: the SDK gave up, not the network.
        case tearDownForOfflineAndReconnect
        /// Stop the sync service without publishing `.offline`.
        case tearDownForSleep
        case publishRunning
        /// The SDK will not come back; `backToActive` leaves a rebuild.
        case publishTerminated(backToActive: Bool)
        /// Asleep and the network left: publish `.offline` for when the user returns.
        case goOffline
        case rebuildAfterWake
        case rebuildAfterOnline
        /// Stop and build again at once, without publishing `.offline`.
        case restartOnNewNetwork
        /// The same once the rebuild under way has ended.
        case rememberNewNetwork
        /// An SDK error or offline report while rebuilding; the rebuild handles it.
        case suppressDuringRebuild
        case retryPendingRestore
    }

    /// The transition table: `(phase, input)` to ``Action``.
    nonisolated static func action(for input: ConnectivityInput, in phase: LifecyclePhase) -> Action {
        switch (phase, input) {

        // ── Active ──────────────────────────────────────────────────

        case (.active, .networkOffline): .tearDownForOffline
        case (.active, .systemWillSleep): .tearDownForSleep
        case (.active, .sdkState(.running)): .publishRunning
        case (.active, .sdkState(.idle)): .ignore
        case (.active, .sdkState(.offline)), (.active, .sdkState(.error)): .tearDownForOfflineAndReconnect
        // Ended by itself, not by a stop: torn down and built again after a
        // wait, as for an error. Left as it was, nothing new would arrive
        // until the app was opened again.
        case (.active, .sdkState(.terminated)): .tearDownForOfflineAndReconnect
        case (.active, .networkOnline), (.active, .reconnectTimerFired): .ignore
        case (.active, .networkChanged): .restartOnNewNetwork

        // ── Sleeping ────────────────────────────────────────────────

        case (.sleeping, .systemDidWake): .rebuildAfterWake
        case (.sleeping, .networkOffline): .goOffline
        case (.sleeping, .networkOnline), (.sleeping, .systemWillSleep),
             (.sleeping, .sdkState), (.sleeping, .reconnectTimerFired),
             (.sleeping, .networkChanged): .ignore

        // ── Offline ─────────────────────────────────────────────────

        case (.offline, .networkOnline), (.offline, .systemDidWake), (.offline, .reconnectTimerFired),
             (.offline, .networkChanged): .rebuildAfterOnline
        case (.offline, .networkOffline), (.offline, .sdkState),
             (.offline, .systemWillSleep): .ignore

        // ── Rebuilding ──────────────────────────────────────────────

        case (.rebuilding, .sdkState(.running)): .publishRunning
        case (.rebuilding, .sdkState(.error)), (.rebuilding, .sdkState(.offline)): .suppressDuringRebuild
        case (.rebuilding, .sdkState(.terminated)): .publishTerminated(backToActive: true)
        case (.rebuilding, .networkOffline): .tearDownForOffline
        case (.rebuilding, .systemWillSleep): .tearDownForSleep
        // The route already counts as followed: forgotten here, the sync
        // would stay on the old one.
        case (.rebuilding, .networkChanged): .rememberNewNetwork
        case (.rebuilding, .sdkState(.idle)), (.rebuilding, .networkOnline),
             (.rebuilding, .reconnectTimerFired), (.rebuilding, .systemDidWake): .ignore

        // ── Pending Restore ─────────────────────────────────────────

        case (.pendingRestore, .networkOnline), (.pendingRestore, .systemDidWake),
             (.pendingRestore, .reconnectTimerFired): .retryPendingRestore
        case (.pendingRestore, .networkOffline), (.pendingRestore, .sdkState),
             (.pendingRestore, .systemWillSleep), (.pendingRestore, .networkChanged): .ignore

        // ── Idle (event loop should not be running) ──────────────────

        case (.idle, _): .ignore

        // Every pair above is listed, but the compiler cannot prove it
        // across nested enum payloads in a tuple; and the SDK's state enum
        // may grow a case this build has never heard of.
        default: .ignore
        }
    }

    /// Executes the ``Action`` the table chooses for `input`.
    private func processInput(_ event: ConnectivityInput) async {
        let input: ConnectivityInput
        switch event {
        case .observedSDK(let generation, let state):
            guard generation == observerGeneration else { return }
            input = .sdkState(state)
        case .scheduledRetry(let generation):
            guard generation == retryGeneration else { return }
            input = .reconnectTimerFired
        case .systemWillSleep:
            suspended = true
            cancelRetry()
            input = event
        case .systemDidWake:
            // Slept during a first start: it begins again.
            if suspended, phase == .idle, syncState == .syncing { pendingWake = true }
            suspended = false
            input = event
        case .networkOffline:
            cancelRetry()
            input = event
        case .networkChanged:
            // Offline too: a server out of reach is not asked again at each
            // change, past the wait between tries.
            lastPathRestart = .now
            if phase == .idle { routeChangedMeanwhile = true }
            input = event
        default: input = event
        }
        guard !requiresSignIn else { return }
        switch Self.action(for: input, in: phase) {
        case .ignore:
            break

        case .tearDownForOffline:
            diagnostics.lost(.networkLost)
            await tearDownSyncForOffline()

        case .tearDownForOfflineAndReconnect:
            activityLog.log(
                category: .sync, severity: .warning, source: "SyncManager",
                summary: "SDK reported \(input) — transitioning to offline + backoff retry"
            )
            diagnostics.lost(.connectionLost)
            await tearDownSyncForOffline()
            scheduleReconnect()

        case .tearDownForSleep:
            #if os(iOS)
            // A queued background signal can arrive after foregrounding.
            guard UIApplication.shared.applicationState == .background else { return }
            #endif
            await tearDownSyncForSleep()

        case .publishRunning:
            let observed = observerGeneration
            await client?.enableAllSendQueues(enable: true)
            // Stopped or suspended meanwhile, which ends the observer: the
            // state it left is the true one.
            guard observed == observerGeneration, !suspended, answered else { return }
            syncState = .running
            activityLog.log(
                category: .sync, severity: .info, source: "SyncManager",
                summary: phase == .rebuilding ? "Sync state: running (rebuild complete)" : "Sync state: running"
            )

        case .publishTerminated(let backToActive):
            activityLog.log(
                category: .sync, severity: .error, source: "SyncManager",
                summary: backToActive ? "Sync service terminated during rebuild" : "Sync service terminated"
            )
            await tearDownSyncForOffline()
            scheduleReconnect()

        case .goOffline:
            transitionPhase(to: .offline)
            syncState = .offline

        case .rebuildAfterWake:
            launchRebuild(wake: true)

        case .rebuildAfterOnline:
            launchRebuild(wake: false)

        case .restartOnNewNetwork:
            await tearDownSyncForSleep(reason: "Network changed — restarting sync service")
            guard phase == .sleeping, !suspended else { return }
            diagnostics.lost(.networkChanged)
            launchRebuild(wake: true)

        case .rememberNewNetwork:
            routeChangedMeanwhile = true

        case .suppressDuringRebuild:
            activityLog.log(
                category: .sync, severity: .debug, source: "SyncManager",
                summary: "SDK state suppressed during rebuild",
                detail: "Input: \(input), phase: \(phase)"
            )

        case .retryPendingRestore:
            guard !suspended, networkMonitor.isConnected, onPendingOnlineRestore != nil else { return }
            cancelRetry()
            switch input {
            case .networkOnline, .systemDidWake: reconnectAttempt = 0
            default: break
            }
            activityLog.log(
                category: .sync, severity: .info, source: "SyncManager",
                summary: "Retrying deferred session restore"
            )
            diagnostics.tried()
            isRestoring = true
            defer { isRestoring = false }
            await onPendingOnlineRestore?()
        }
    }

    /// Restarts once for a route that changed while nothing could be restarted.
    private func followRouteChange() {
        guard routeChangedMeanwhile else { return }
        routeChangedMeanwhile = false
        inputContinuation?.yield(.networkChanged)
    }

    /// An input from elsewhere, processed in turn with the others.
    func receive(_ input: ConnectivityInput) {
        inputContinuation?.yield(input)
    }

    /// Whether inputs can reach the sync event loop.
    var isEventLoopRunning: Bool { inputContinuation != nil && eventLoopTask != nil }

    /// Whether the sync service may be running.
    var mayBeSyncing: Bool { phase == .active || phase == .rebuilding }

    /// Builds the sync service again, for one whose databases were closed
    /// under it.
    func rebuildFromSleep() {
        inputContinuation?.yield(.systemWillSleep)
        inputContinuation?.yield(.systemDidWake)
    }

    /// Resume a sleeping service or recheck an offline server on foreground.
    func wake() {
        suspended = false
        #if os(iOS)
        didSleepForBackground = false
        #endif
        if let inputContinuation {
            pendingWake = false
            inputContinuation.yield(.systemDidWake)
        } else {
            pendingWake = true
        }
    }

    #if os(iOS)
    /// Seconds the sync goes on after leaving the app, from the setting.
    nonisolated public static let syncAfterLeavingKey = "background.syncAfterLeaving"
    nonisolated public static let standardSyncAfterLeaving = 20
    /// Never longer: iOS gives an app about half a minute once it leaves,
    /// and the databases must close before then.
    nonisolated public static let longestSyncAfterLeaving = 22
    nonisolated static var syncAfterLeaving: Int {
        let chosen = UserDefaults.standard.object(forKey: syncAfterLeavingKey) as? Int ?? standardSyncAfterLeaving
        return min(max(chosen, 0), longestSyncAfterLeaving)
    }
    #endif

    /// Stops the sync service, for an app started in the background.
    var isSleeping: Bool { phase == .sleeping }
    var isRebuilding: Bool { phase == .rebuilding }

    func sleep() {
        inputContinuation?.yield(.systemWillSleep)
    }

    /// Stops any active or rebuilding `SyncService` before the SDK pauses its
    /// encrypted SQLite stores, and prevents in-flight starts from surviving.
    func stopForSuspension(timeout: Duration = .seconds(1.5)) async {
        let deadline = ContinuousClock.now + timeout
        suspended = true
        pendingWake = false
        suspensionGeneration &+= 1
        #if os(iOS)
        pendingSleep?.cancel()
        pendingSleep = nil
        didSleepForBackground = true
        #endif
        initialStartGeneration &+= 1
        let pendingInitialStart = initialStartTask
        initialStartTask?.cancel()
        initialStartTask = nil
        let rebuildWaitingForStores = awaitingStoresReady
        let pendingRebuild = rebuildTask
        leaveRebuild()
        diagnostics.slept()
        cancelRetry()
        invalidateObserver()
        let previous = syncService
        syncService = nil
        standbyService = nil
        standbyClient = nil
        if phase == .active || phase == .rebuilding || (phase == .idle && syncState == .syncing) {
            transitionPhase(to: .sleeping)
        }
        if let previous {
            await end(previous, by: deadline)
        }
        if let pendingInitialStart {
            await awaitWithDeadline(deadline) {
                _ = try? await pendingInitialStart.value
            }
        }
        // Avoid deadlocking when rebuildTask is blocked inside storesReady?(),
        // which may be waiting on StoreSuspension's pause queue.
        if let pendingRebuild, !rebuildWaitingForStores {
            await awaitWithDeadline(deadline) {
                await pendingRebuild.value
            }
        }
        if let straggler = syncService {
            syncService = nil
            await end(straggler, by: deadline)
        }
    }

    private func awaitWithDeadline(
        _ deadline: ContinuousClock.Instant,
        _ operation: @escaping @MainActor () async -> Void
    ) async {
        guard ContinuousClock.now < deadline else {
            Task { @MainActor in await operation() }
            return
        }
        await Task { @MainActor in
            let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let waiter = Task { @MainActor in
                await operation()
                continuation.yield(())
                continuation.finish()
            }
            let timer = Task {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                continuation.finish()
            }
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
            timer.cancel()
            continuation.finish()
            _ = waiter
        }.value
    }

    // MARK: - Actions

    /// Stops the sync service and publishes `.offline`. Used when the
    /// network becomes unavailable or the SDK reports an error/offline
    /// state.
    private func tearDownSyncForOffline() async {
        leaveRebuild()
        let session = stops
        let generation = rebuildGeneration
        cancelRetry()
        invalidateObserver()

        // Bounded: the event loop waits for this, and a call into the SDK
        // that hangs would keep every later event from being seen.
        // Disable send queues so the SDK stops trying to deliver messages
        if let client {
            var isLate = false
            await awaitWithDeadline(.now + stopLimit) { [self] in
                await client.enableAllSendQueues(enable: false)
                // Overtaken by the recovery, which had turned them on.
                if isLate, phase == .active { await client.enableAllSendQueues(enable: true) }
            }
            isLate = true
        }

        guard session == stops else { return }
        let previous = syncService
        syncService = nil
        if let previous { await end(previous) }
        // Another teardown or a rebuild since: its state is the true one.
        guard session == stops, generation == rebuildGeneration else { return }
        transitionPhase(to: .offline)
        syncState = .offline

        activityLog.log(
            category: .sync, severity: .warning, source: "SyncManager",
            summary: "Sync service stopped — offline"
        )
    }

    /// Tears down the sync service before sleep **without** publishing
    /// `.offline`, so the UI doesn't flash a banner during routine
    /// sleep/wake cycles.
    private func tearDownSyncForSleep(reason: String = "System sleep — tearing down sync service") async {
        suspensionGeneration &+= 1
        leaveRebuild()
        diagnostics.slept()
        cancelRetry()
        invalidateObserver()
        let previous = syncService
        syncService = nil
        transitionPhase(to: .sleeping)
        if let previous { await end(previous) }

        activityLog.log(
            category: .sync, severity: .info, source: "SyncManager",
            summary: reason
        )
    }

    /// Rebuilds the sync service after the system wakes from sleep.
    /// No settling delay is needed because ``NetworkMonitor`` debounces
    /// path changes.
    private func rebuildAfterWake() async {
        guard let client else { return }
        diagnostics.lost(.wake)
        diagnostics.tried()

        activityLog.log(
            category: .sync, severity: .info, source: "SyncManager",
            summary: "System wake — rebuilding sync service"
        )
        reconnectAttempt = 0
        await rebuildSyncService(client: client)
    }

    /// Rebuilds the sync service when connectivity is restored or a
    /// reconnect timer fires.
    private func rebuildAfterOnline() async {
        guard let client else { return }
        // After sleeping through the start of an outage.
        diagnostics.lost(.connectionLost)
        diagnostics.tried()

        activityLog.log(
            category: .sync, severity: .info, source: "SyncManager",
            summary: "Rebuilding sync service",
            detail: "Reconnect attempt #\(reconnectAttempt)"
        )
        await rebuildSyncService(client: client)
    }

    /// Shared rebuild logic for both wake and online recovery.
    ///
    /// Sets ``phase`` to `.rebuilding`, builds the sync service with
    /// offline mode, waits for `.running`, and notifies sub-services
    /// on success. On failure, transitions to `.offline` and schedules
    /// a backoff retry.
    private func rebuildSyncService(client: any ClientProxyProtocol) async {
        guard !suspended, !requiresSignIn else { return }
        if retryNotBefore > .now {
            transitionPhase(to: .offline)
            syncState = .offline
            scheduleReconnect()
            return
        }
        let recovering = syncState == .offline
        cancelRetry()
        guard networkMonitor.isConnected else {
            transitionPhase(to: .offline)
            syncState = .offline
            return
        }
        let session = stops
        // In the background with the databases closed: the wake that follows
        // rebuilds it.
        let ready = await awaitStoresReadyForRebuild()
        guard session == stops, !Task.isCancelled, !suspended else { return }
        if !ready {
            transitionPhase(to: .sleeping)
            return
        }
        transitionPhase(to: .rebuilding)
        routeChangedMeanwhile = false
        probeFailed = false
        syncedBeforeRebuild = lastSyncedAt

        // SDK .running means the sync loop started. In offline mode that
        // can precede the first response, even with a stopped server.
        if recovering {
            let reachable = await Self.responds(at: client.homeserver, quick: true, rateLimited: { [weak self] in self?.deferReconnect(seconds: $0) })
            guard !Task.isCancelled, session == stops else { return }
            // The unauthenticated versions route can fail independently
            // of authenticated sync. Let the SDK try the actual connection.
            if retryNotBefore > .now || !networkMonitor.isConnected {
                transitionPhase(to: .offline)
                scheduleReconnect()
                return
            }
            probeFailed = !reachable
            if !reachable {
                activityLog.log(category: .sync, severity: .debug, source: "SyncManager",
                                summary: "Versions probe failed; attempting authenticated sync")
            }
        }

        do {
            try await buildAndStartSyncService(client: client, offlineMode: true)
            try Task.checkCancellation()

            let reached = await waitForFirstSync()
            // Another event (e.g. networkOffline, systemWillSleep) may
            // have changed the phase while we were waiting. If so, the
            // rebuild is moot — the new phase's handler already ran.
            func isMoot() -> Bool { session != stops || Task.isCancelled || phase != .rebuilding }
            guard !isMoot() else { return }

            guard reached && networkMonitor.isConnected else {
                activityLog.log(
                    category: .sync, severity: .warning, source: "SyncManager",
                    summary: "Rebuild did not reach running state"
                )
                await rebuildFailed()
                return
            }

            guard !suspended else { return }
            // Before the answer: the rooms then follow the new service from
            // its first one on.
            if let syncService {
                try await onSyncServiceRestarted?(syncService)
            }
            guard !isMoot(), !suspended else { return }
            let isLive = await waitForAnswer()
            guard !isMoot(), !suspended else { return }
            guard isLive else {
                activityLog.log(
                    category: .sync, severity: .warning, source: "SyncManager",
                    summary: "The server did not answer the new sync"
                )
                await rebuildFailed()
                return
            }
            await client.enableAllSendQueues(enable: true)
            guard !isMoot(), !suspended else { return }
            guard firstState == .running, networkMonitor.isConnected else {
                await rebuildFailed()
                return
            }
            transitionPhase(to: .active)
            publishLive()
            followRouteChange()
        } catch is CancellationError {
            // Shutdown in progress — don't overwrite state
        } catch {
            // Another event may have changed the phase during the
            // failed build attempt, or the attempt been given up.
            guard session == stops, !Task.isCancelled, phase == .rebuilding else { return }

            if NetworkErrorClassifier.isAuthenticationError(error) {
                activityLog.log(
                    category: .sync, severity: .error, source: "SyncManager",
                    summary: "Rebuild failed — session invalidated",
                    detail: error.localizedDescription
                )
                // The refresh token expired (e.g. during an extended
                // sleep). This is unrecoverable without re-authentication.
                // Keep cached rooms available for explicit recovery.
                requiresSignIn = true
                await tearDownSyncForOffline()
                guard session == stops else { return }
                await onAuthenticationFailure?()
            } else {
                activityLog.log(
                    category: .sync, severity: .warning, source: "SyncManager",
                    summary: "Rebuild failed",
                    detail: error.localizedDescription
                )
                await rebuildFailed()
            }
        }
    }

    // MARK: - Helpers

    /// The messages one answer of the server may bring for each room.
    private static let messagesPerRoom: UInt32 = 50

    /// Builds the SDK `SyncService`, subscribes to its state, and starts
    /// it.
    ///
    /// When the event loop is running (``inputContinuation`` is non-nil),
    /// SDK state changes are routed through the unified input stream.
    /// During the initial sync (before the event loop starts), state
    /// changes are applied directly to ``syncState`` so that
    /// ``waitForFirstSync()`` can observe them.
    ///
    /// - Parameters:
    ///   - client: The authenticated client proxy.
    ///   - offlineMode: Whether to enable offline mode (used on restarts
    ///     to initialize from local cache before syncing with the server).
    private func buildAndStartSyncService(
        client: any ClientProxyProtocol,
        offlineMode: Bool = false
    ) async throws {
        let session = stops
        // Before it is built, which reads the position the last one leaves.
        try await waitUntilNoneAlive()
        // The room list asks for one message per room unless told otherwise,
        // and of several that arrive together only the last would be notified.
        var builder = client.syncService().withRoomListTimelineLimit(limit: Self.messagesPerRoom)
        if offlineMode {
            builder = builder.withOfflineMode()
        }
        let service = try await builder.finish()
        await beforeStart()
        // Given up or stopped during either wait. Nothing is waited for from
        // here to the start, so what holds now holds then.
        try Task.checkCancellation()
        guard session == stops, !suspended else { throw CancellationError() }
        guard servicesAlive == 0 else { throw StillStopping() }

        invalidateObserver()
        wireSdkStateObserver(for: service)
        servicesAlive += 1
        await startService(service)
        aliveSince = .now
        guard session == stops, !Task.isCancelled, !suspended else {
            // Stopped while this was starting, when `stop()` had no service
            // to stop yet.
            await end(service)
            throw CancellationError()
        }
        syncService = service
        standbyService = nil
        standbyClient = nil
    }

    /// Subscribes to the SDK sync service's state changes.
    ///
    /// Startup waits for a signal from this service only. A previous service's
    /// published running state can remain visible across normal sleep.
    private func wireSdkStateObserver(for service: SyncService) {
        let generation = observerGeneration
        let listener = SDKListener<SyncServiceState> { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, generation == self.observerGeneration else { return }
                // Duplicate offline callbacks must not postpone the recovery
                // deadline or get counted as additional disconnects.
                if state == .offline, self.firstState == .offline,
                   self.phase == .active, self.offlineGraceTask?.isCancelled == false { return }
                self.firstState = state
                let now = Date.now
                let flapping = self.health.observe(running: state == .running, offline: state == .offline, now: now)
                if state != .running {
                    self.healthTask?.cancel()
                    self.healthTask = nil
                }
                if state == .running, self.healthTask == nil {
                    self.healthTask = Task { [weak self] in
                        repeat {
                            do { try await Task.sleep(for: .seconds(31), tolerance: .seconds(5)) } catch { return }
                        } while self?.answered == false
                        guard let self, generation == self.observerGeneration,
                              self.firstState == .running, self.health.isStable(at: .now) else { return }
                        self.health.settle()
                        self.reconnectAttempt = 0
                        self.consecutiveRebuildFailures = 0
                    }
                }
                if flapping, self.phase == .active {
                    self.offlineGraceTask?.cancel()
                    self.inputContinuation?.yield(.observedSDK(generation, .offline))
                    return
                }
                self.offlineGraceTask?.cancel()
                // Offline mode retries inside the SDK. Give it a grace period
                // before replacing its service; never block the event consumer.
                if state == .offline, self.phase == .active {
                    self.offlineGraceTask = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(10)) } catch { return }
                        guard let self, generation == self.observerGeneration,
                              self.firstState == .offline, self.phase == .active else { return }
                        self.inputContinuation?.yield(.observedSDK(generation, state))
                    }
                    return
                }
                if self.phase == .active {
                    self.inputContinuation?.yield(.observedSDK(generation, state))
                }
            }
        }
        syncStateHandle = service.state(listener: listener)
        // Set again at every answer, also when it stays the same or has
        // nothing new. Nothing comes for the state there is on attaching.
        let number = answers.begin()
        answersHandle = service.roomListService().state(listener: SDKListener<RoomListServiceState> { [weak self, answers] state in
            guard Self.isAnswer(state) else { return }
            answers.count(from: number, startsOver: state == .recovering)
            Task { @MainActor [weak self] in
                guard let self, generation == self.observerGeneration else { return }
                self.noteAnswer()
            }
        })
    }

    /// The states the room list only enters once the server has answered.
    nonisolated static func isAnswer(_ state: RoomListServiceState) -> Bool {
        switch state {
        case .settingUp, .recovering, .running: true
        default: false
        }
    }

    private func publishLive() {
        syncState = .running
        overlongRebuilds = 0
        diagnostics.recovered()
    }

    private func noteAnswer() {
        let isFirst = !answered
        answered = true
        // A busy account gets several a second: no need to show each.
        if isFirst || lastSyncedAt.map({ Date.now.timeIntervalSince($0) >= 5 }) ?? true { lastSyncedAt = .now }
        guard isFirst else { return }
        PerformanceSignposts.sync.emitEvent(PerformanceSignposts.SyncName.firstAnswer)
        if phase == .active { publishLive() }
    }

    /// Schedules a retry using truncated binary exponential backoff.
    /// Yields `.reconnectTimerFired` into the input stream after the
    /// delay, so the retry is processed sequentially by the event loop.
    private func scheduleReconnect() {
        cancelRetry()
        guard !suspended, networkMonitor.isConnected, !requiresSignIn,
              phase == .offline || phase == .pendingRestore else { return }
        let generation = retryGeneration
        let attempt = min(reconnectAttempt, maxBackoffExponent)
        let upperBound = Self.reconnectWindow(attempt: reconnectAttempt, maxExponent: maxBackoffExponent)
        let slots = Int.random(in: Self.retrySlots(attempt: reconnectAttempt, pending: phase == .pendingRestore))
        let delay = max(Double(slots) * baseSlotSeconds, retryNotBefore.timeIntervalSinceNow)
        reconnectAttempt += 1
        activityLog.log(
            category: .sync, severity: .info, source: "SyncManager",
            summary: "Scheduling reconnect attempt #\(reconnectAttempt)",
            detail: "Delay: \(String(format: "%.1f", delay))s (slot \(slots)/\(upperBound), exponent \(attempt))"
        )
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.inputContinuation?.yield(.scheduledRetry(generation))
        }
    }

    /// How many one-second slots the next reconnect may wait: binary
    /// exponential backoff, one slot on the first attempt, doubling up to
    /// `2^maxExponent` and no further.
    nonisolated static func reconnectWindow(attempt: Int, maxExponent: Int) -> Int {
        max(1, 1 << min(max(attempt, 0), maxExponent))
    }

    /// Transitions ``phase`` and logs the change for diagnostics.
    private func transitionPhase(to newPhase: LifecyclePhase) {
        let oldPhase = phase
        phase = newPhase
        if newPhase == .active { completedRebuildGeneration &+= 1 }
        refreshReconnecting()
        if oldPhase != newPhase {
            activityLog.log(
                category: .sync, severity: .debug, source: "SyncManager",
                summary: "Phase: \(oldPhase) → \(newPhase)"
            )
        }
    }

    // Only check the signed-in homeserver, without cookies, credentials
    // or cached responses. A reverse proxy can block the public endpoint;
    // leave authorization and unsupported routes to the SDK.
    nonisolated static func responds(at homeserver: String, quick: Bool = false, rateLimited: (@MainActor @Sendable (TimeInterval) -> Void)? = nil) async -> Bool {
        guard let url = URL(string: homeserver), url.host != nil,
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = quick ? 2 : 8
        configuration.timeoutIntervalForResource = quick ? 2 : 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        // Twice: the first request after a wake or a network change often
        // fails on a cold connection to a server that is up.
        for attempt in 0..<(quick ? 1 : 2) {
            if attempt > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return false }
            }
            do {
                let (bytes, response) = try await session.bytes(from: url.appending(path: "_matrix/client/versions"))
                var data = Data()
                for try await byte in bytes {
                    guard data.count < 65_536 else { break }
                    data.append(byte)
                }
                if let http = response as? HTTPURLResponse, http.statusCode == 429 {
                    let delay = retryAfter(header: http.value(forHTTPHeaderField: "Retry-After"), body: data)
                    await rateLimited?(max(1, delay ?? 5))
                    return false
                }
                if let http = response as? HTTPURLResponse, acceptsResponse(http.statusCode, body: data) { return true }
            } catch is CancellationError {
                return false
            } catch {}
        }
        return false
    }

    nonisolated static func acceptsResponse(_ status: Int, body: Data = Data()) -> Bool {
        if (200..<300).contains(status) {
            guard body.count < 65_536,
                  let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let versions = object["versions"] as? [String] else { return false }
            return !versions.isEmpty && versions.allSatisfy { !$0.isEmpty }
        }
        return (300..<500).contains(status) && status != 408 && status != 429
    }

    nonisolated static func retrySlots(attempt: Int, pending: Bool) -> ClosedRange<Int> {
        let cap = max(pending ? 2 : 1, reconnectWindow(attempt: attempt, maxExponent: maxBackoffExponent))
        return max(pending ? 2 : 1, cap / 2)...cap
    }

    /// Waits for the server to answer the new service, for as long as that
    /// says it runs and the route stays: the watchdog ends the rest.
    private func waitForAnswer() async -> Bool {
        while !answered {
            guard !Task.isCancelled, !suspended, networkMonitor.isConnected,
                  firstState == .running, !routeChangedMeanwhile else { return false }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return true
    }

    private func waitForFirstSync() async -> Bool {
        let started = ContinuousClock.now
        while ContinuousClock.now - started < .seconds(15) {
            guard !Task.isCancelled, !suspended, !pendingWake, networkMonitor.isConnected else { return false }
            switch firstState {
            case .running: return true
            case .error, .terminated: return false
            case .idle, .offline, nil: break
            }
            // Usually there within a moment: looked at more often at first.
            let pause: Duration = ContinuousClock.now - started < .seconds(1) ? .milliseconds(40) : .milliseconds(250)
            do { try await Task.sleep(for: pause) } catch { return false }
        }
        return firstState == .running
    }
}

/// SDK running is provisional until it survives the flap window.
nonisolated struct SyncHealth {
    nonisolated init() {}
    private var offlineDates: [Date] = []
    private var runningSince: Date?
    private var wasOffline = false
    nonisolated mutating func observe(running: Bool, offline: Bool, now: Date) -> Bool {
        if isStable(at: now) { offlineDates.removeAll() }
        if running {
            if runningSince == nil { runningSince = now }
        } else { runningSince = nil }
        offlineDates.removeAll { now.timeIntervalSince($0) > 60 }
        if offline && !wasOffline { offlineDates.append(now) }
        wasOffline = offline
        return offline && offlineDates.count >= 3
    }
    nonisolated mutating func serviceReplaced() {
        runningSince = nil
        wasOffline = false
    }
    nonisolated func hasDropped(at now: Date) -> Bool {
        offlineDates.contains { now.timeIntervalSince($0) <= 60 }
    }
    nonisolated mutating func settle() { offlineDates.removeAll() }
    nonisolated func isStable(at now: Date) -> Bool {
        runningSince.map { now.timeIntervalSince($0) >= 30 } ?? false
    }
}
