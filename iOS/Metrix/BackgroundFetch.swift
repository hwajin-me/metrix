// BackgroundFetch.swift
//
// Messages and history fetched while Metrix is not on screen. iOS wakes the
// app now and then for a short refresh, gives it longer to fetch history
// while the iPhone is idle, and, when the person asks, keeps a history fetch
// going in the background with its progress shown by the system as a live
// activity (a continued processing task).

@preconcurrency import ActivityKit
import BackgroundTasks
import Observation
import RelayInterface
import RelayKit
import SwiftUI
import UIKit
import os

@MainActor
@Observable
final class BackgroundFetch {
    static let shared = BackgroundFetch()
    static let enabledKey = "background.isOn"
    private static let lastRunKey = "background.lastRun"
    private static let logger = Logger(subsystem: "us.myong.metrix", category: "BackgroundFetch")

    private static var bundle: String { Bundle.main.bundleIdentifier ?? "us.myong.metrix" }
    static var refreshIdentifier: String { bundle + ".refresh" }
    static var historyIdentifier: String { bundle + ".history" }
    static var continuedIdentifier: String { bundle + ".continued.history" }

    /// How soon iOS may wake the app again for new messages.
    static var refreshInterval: TimeInterval {
        ProcessInfo.processInfo.isLowPowerModeEnabled ? 30 * 60 : 10 * 60
    }
    /// How long a fetch the person started may go on in the background.
    static let longestContinued: Duration = .seconds(30 * 60)

    var isOn: Bool {
        didSet {
            defaults.set(isOn, forKey: Self.enabledKey)
            if isOn {
                schedule()
            } else {
                cancelScheduled()
                pushWork?.cancel()
                for worker in lingeringPushWorkers.values { worker.cancel() }
                for task in backgroundWork.values { task.cancel() }
            }
        }
    }
    /// When iOS last gave the app time in the background.
    private(set) var lastRun: Date?
    /// A history fetch the person started is under way.
    private(set) var isContinuing = false
    /// Why the last fetch the person asked for could not start.
    private(set) var problem: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private weak var service: MatrixService?
    @ObservationIgnored private var isRegistered = false
    @ObservationIgnored private var observer: (any NSObjectProtocol)?
    @ObservationIgnored private var foregroundObserver: (any NSObjectProtocol)?
    /// The continued task iOS is running now, once it has started it.
    @ObservationIgnored private var running: String?
    @ObservationIgnored private var work: Task<Bool, Never>?
    @ObservationIgnored private var backgroundWork: [UUID: Task<Bool, Never>] = [:]
    @ObservationIgnored private var continuedTask: BGContinuedProcessingTask?
    @ObservationIgnored private var continuedCompletion: Completion?
    @ObservationIgnored private var activity: Activity<FetchActivityAttributes>?
    @ObservationIgnored private var retryID: String?
    @ObservationIgnored private var retryExpiry: Task<Void, Never>?
    private(set) var progressText = "Starting…"
    /// How much of the history is fetched, once the rooms are known.
    private(set) var fraction: Double?
    var showLiveActivity: Bool {
        didSet {
            defaults.set(showLiveActivity, forKey: "background.liveActivity")
            if !showLiveActivity, let activity {
                self.activity = nil
                Task { await activity.end(nil, dismissalPolicy: .immediate) }
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showLiveActivity = defaults.object(forKey: "background.liveActivity") as? Bool ?? true
        isOn = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        lastRun = defaults.object(forKey: Self.lastRunKey) as? Date
    }

    var hasActiveSystemTask: Bool { !backgroundWork.isEmpty || continuedTask != nil }

    /// At launch, before it finishes: iOS asks for every handler by then.
    func register(service: MatrixService) {
        self.service = service
        service.setExternalBackgroundAssertion { [weak self] in self?.hasActiveSystemTask ?? false }
        guard !isRegistered else { return }
        isRegistered = true
        UploadActivity.shared.start()
        HistoryRetryHook.retry = { [weak self] id in
            Task { @MainActor in
                for _ in 0..<50 {
                    guard let self, self.retryID == id else { return }
                    if UIApplication.shared.applicationState == .active {
                        self.startContinuedFetch()
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        endLeftoverActivities()
        let scheduler = BGTaskScheduler.shared
        scheduler.register(forTaskWithIdentifier: Self.refreshIdentifier, using: .main) { task in
            MainActor.assumeIsolated { BackgroundFetch.shared.run(task, history: false, for: .seconds(25)) }
        }
        scheduler.register(forTaskWithIdentifier: Self.historyIdentifier, using: .main) { task in
            MainActor.assumeIsolated { BackgroundFetch.shared.run(task, history: true, for: .seconds(240)) }
        }
        scheduler.register(forTaskWithIdentifier: Self.continuedIdentifier, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
                BackgroundFetch.shared.continueFetch(task)
            }
        }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let fetch = BackgroundFetch.shared
                fetch.schedule()
                fetch.handleDidEnterBackground()
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                BackgroundFetch.shared.handleWillEnterForeground()
            }
        }
    }

    @ObservationIgnored private var continuedRequested = false
    @ObservationIgnored private let continuedBackgroundWatch = ContinuedBackgroundWatch()

    private func handleWillEnterForeground() {
        continuedBackgroundWatch.cancel()
    }

    private func handleDidEnterBackground() {
        guard isContinuing, let work else { return }
        if !continuedRequested {
            // Submission failed; keep this as foreground-only so suspension closes stores.
            continuedBackgroundWatch.cancel()
            work.cancel()
            return
        }
        guard continuedTask == nil, !continuedBackgroundWatch.isArmed else { return }
        // Allow a brief window for iOS to launch the queued continued task;
        // if it never starts, cancel so the hold cannot block store suspension.
        continuedBackgroundWatch.arm(
            delay: .seconds(5),
            shouldCancel: { [weak self] in
                guard let self else { return false }
                return UIApplication.shared.applicationState == .background &&
                    self.isContinuing && self.continuedTask == nil
            },
            onTimeout: { [weak self] in
                self?.work?.cancel()
            }
        )
    }

    // MARK: - Scheduling

    /// Asks iOS for the next wake-ups; it decides when, from how the app is used.
    func schedule() {
        guard isOn, isRegistered else { return }
        guard let service, service.authState != .loggedOut, !service.awaitingSessionConfirmation else {
            cancelScheduled()
            return
        }
        let refresh = BGAppRefreshTaskRequest(identifier: Self.refreshIdentifier)
        refresh.earliestBeginDate = max(.now, min(ScheduledMessages.shared.nextDue(for: service.userId()) ?? .distantFuture, Date(timeIntervalSinceNow: Self.refreshInterval)))
        submit(refresh)
        // Older messages, while the iPhone is idle and online, if any are left.
        if !cancelHistoryIfComplete(service) {
            let history = BGProcessingTaskRequest(identifier: Self.historyIdentifier)
            history.requiresNetworkConnectivity = true
            // Hours of history are for when charging, as iOS expects.
            history.requiresExternalPower = true
            history.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
            submit(history)
        }
    }

    @discardableResult
    private func cancelHistoryIfComplete(_ service: MatrixService) -> Bool {
        let progress = service.historyFetcher.progress
        guard service.historyFetcher.isPaused || (progress.isComplete && !service.historyFetcher.needsFullFetch) else { return false }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.historyIdentifier)
        return true
    }

    private func submit(_ request: BGTaskRequest) {
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // In the simulator, or with Background App Refresh off: nothing runs.
            Self.logger.info("Background task not scheduled: \(error.localizedDescription)")
        }
    }

    private func cancelScheduled() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshIdentifier)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.historyIdentifier)
    }

    // MARK: - Running

    @ObservationIgnored private var pushWork: Task<UIBackgroundFetchResult, Never>?
    @ObservationIgnored private var lingeringPushWorkers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pushPending = false
    @ObservationIgnored private var pushDeadline: ContinuousClock.Instant?
    var refreshingFromPush: Bool { pushWork != nil }
    /// Before a sync in the background, and after it, with the time there is.
    @ObservationIgnored var onSyncing: (() -> Void)?
    @ObservationIgnored var onSynced: ((ContinuousClock.Instant) async -> Void)?

    private func trackLingeringPushWorker(_ worker: Task<Void, Never>) {
        let id = UUID()
        lingeringPushWorkers[id] = worker
        Task { @MainActor [weak self] in
            _ = await worker.value
            self?.lingeringPushWorkers[id] = nil
        }
    }

    func receivePush(_ payload: [AnyHashable: Any], active: Bool) async -> UIBackgroundFetchResult {
        guard isOn, defaults.object(forKey: PushServer.enabledKey) as? Bool != false,
              let service, !service.awaitingSessionConfirmation else { return .noData }
        if let owner = payload["userId"] as? String, let current = service.userId(), owner != current {
            return .noData
        }
        guard PushServer.isMessageAlert(payload) ||
              PushServer.acceptsSyncWake(payload, pushEnabled: true, backgroundEnabled: true) ||
              PushServer.isReadElsewhere(payload)
        else { return .noData }
        // The foreground already has a live sync loop. Don't open a second
        // background window or wait for a settle period for each banner.
        if active {
            guard case .loggedIn = service.authState else { return .noData }
            service.resumeForMessageActivity()
            return .noData
        }
        return await refreshFromPush()
    }

    private func refreshFromPush() async -> UIBackgroundFetchResult {
        guard isOn, let service, service.authState != .loggedOut,
              !service.awaitingSessionConfirmation else { return .noData }
        let deadline = ContinuousClock.now + .seconds(20)
        let session = service.callSessionGeneration
        func current() -> Bool {
            isOn && !Task.isCancelled && service.callSessionGeneration == session &&
                service.authState != .loggedOut && !service.awaitingSessionConfirmation &&
                defaults.object(forKey: PushServer.enabledKey) as? Bool != false
        }
        guard current() else { return .noData }
        // A cancelled or nearly expired pass cannot cover a fresh wake.
        // Leave it in charge of cleanup, and bound our own wait independently.
        while let previous = pushWork,
              previous.isCancelled || (pushDeadline.map { $0 <= .now + .seconds(3) } ?? false) {
            let cleared = await BackgroundFetchPolicy.syncBefore(min(deadline, .now + .seconds(4))) {
                _ = await previous.value
                return true
            }
            guard cleared, current() else { return .noData }
        }
        if let pushWork {
            pushPending = true
            return await pushWork.value
        }
        pushDeadline = deadline
        let task = Task { @MainActor () -> UIBackgroundFetchResult in
            defer {
                self.pushWork = nil
                self.pushDeadline = nil
                self.pushPending = false
            }
            // The SDK settle loop sleeps in one-second steps. Leave time for
            // its last step, worker drain, and store cleanup before the wake deadline.
            let syncDeadline = deadline - .seconds(5)
            let before = service.syncedEventIDs
            var synced = false
            var needsForcedPause = false
            await service.withStores {
                repeat {
                    self.pushPending = false
                    guard current(), ContinuousClock.now < syncDeadline else { break }
                    self.onSyncing?()
                    let outcome = await BackgroundFetchPolicy.runBefore(syncDeadline, drain: .seconds(2)) {
                        await service.withStores {
                            let success = await service.fetchInBackground(until: syncDeadline, history: false, holdStores: false)
                            if success, current(), ContinuousClock.now + .seconds(3) < syncDeadline {
                                await ScheduledMessages.shared.sendDue(service: service)
                            }
                            return success
                        }
                    }
                    if !outcome.workerUnwound {
                        needsForcedPause = true
                        if let lingering = outcome.lingeringWorker {
                            self.trackLingeringPushWorker(lingering)
                        }
                        break
                    }
                    if outcome.succeeded { synced = true }
                } while self.pushPending && ContinuousClock.now < syncDeadline
                // Before the stores close, which ends the sync.
                if synced, current() { await self.onSynced?(syncDeadline) }
            }
            if needsForcedPause || !self.lingeringPushWorkers.isEmpty {
                await service.pauseStoresForExpiration(timeout: .seconds(3.5))
            }
            guard synced, current() else { return .noData }
            self.noteRun()
            return BackgroundFetchPolicy.receivedEvents(before: before, after: service.syncedEventIDs) ? .newData : .noData
        }
        pushWork = task
        return await task.value
    }

    private func run(_ task: BGTask, history: Bool, for duration: Duration) {
        // The next one, whatever this one brings.
        schedule()
        guard isOn, let service else { return task.setTaskCompleted(success: false) }
        let id = UUID()
        let deadline = ContinuousClock.now + duration
        let workDeadline = deadline - .seconds(3)
        let work = Task { @MainActor () -> Bool in
            await service.withStores {
                // Only this task's sync can establish readiness for its scheduled sends.
                self.onSyncing?()
                let synced = await service.fetchInBackground(until: min(workDeadline, .now + .seconds(20)), history: false, holdStores: false)
                guard !Task.isCancelled, ContinuousClock.now < workDeadline else { return synced && !history }
                // Before the banners, which may wait for another answer.
                if synced { await ScheduledMessages.shared.sendDue(service: service) }
                if synced, !Task.isCancelled { await self.onSynced?(min(workDeadline, .now + .seconds(10))) }
                guard history else { return synced }
                guard !Task.isCancelled, ContinuousClock.now < workDeadline else { return false }
                guard !service.historyFetcher.isPaused, !service.historyFetcher.isHeld else { return true }
                if service.historyFetcher.needsFullFetch {
                    return await service.runScheduledHistory(until: workDeadline)
                }
                return await service.fetchInBackground(until: workDeadline, history: true, holdStores: false, unasked: true)
            }
        }
        backgroundWork[id] = work
        let done = Completion(task)
        // Close databases before reporting completion to iOS when time expires.
        task.expirationHandler = {
            guard done.beginExpiration() else { return }
            work.cancel()
            Task { @MainActor in
                await service.pauseStoresForExpiration(timeout: .seconds(3.5))
                done.finish(success: false, expired: true)
            }
        }
        Task { @MainActor in
            let result = await work.value
            self.backgroundWork[id] = nil
            let succeeded = !work.isCancelled && result
            if succeeded {
                if history { self.cancelHistoryIfComplete(service) }
                self.noteRun()
            }
            done.finish(success: succeeded)
        }
    }

    /// Completes a task once, from whichever comes first: its work ending or
    /// iOS taking the time back.
    private final class Completion: @unchecked Sendable {
        private let task: BGTask
        private nonisolated enum Result: Sendable { case pending, expiring, finished, expired }
        private let result = OSAllocatedUnfairLock<Result>(initialState: .pending)
        var didExpire: Bool { result.withLock { $0 == .expiring || $0 == .expired } }
        init(_ task: BGTask) { self.task = task }
        func beginExpiration() -> Bool {
            result.withLock { value in
                guard value == .pending else { return false }
                value = .expiring
                return true
            }
        }
        @discardableResult
        func finish(success: Bool, expired: Bool = false) -> Bool {
            guard result.withLock({ value in
                if expired {
                    guard value == .pending || value == .expiring else { return false }
                    value = .expired
                    return true
                }
                guard value == .pending else { return false }
                value = .finished
                return true
            }) else { return false }
            task.setTaskCompleted(success: success)
            return true
        }
    }

    private func noteRun() {
        lastRun = .now
        defaults.set(lastRun, forKey: Self.lastRunKey)
    }

    // MARK: - Continued History Fetch

    /// Capture work before yielding. A later sign-in must not be cancelled by
    /// the previous account's teardown.
    func captureAccountCleanup(for account: String? = nil) -> Task<Void, Never> {
        if let account, case let .loggedIn(userId: current) = service?.authState, current != account {
            return Task {}
        }
        if service?.authState == .loggedOut { cancelScheduled() }
        continuedBackgroundWatch.cancel()
        clearRetry()
        let wake = pushWork
        let lingeringBefore = Array(lingeringPushWorkers.values)
        let active = Array(backgroundWork.values)
        let continued = work
        let managed = service?.cancelCurrentManagedFetch()
        wake?.cancel()
        lingeringBefore.forEach { $0.cancel() }
        active.forEach { $0.cancel() }
        continued?.cancel()
        return Task { @MainActor [weak self] in
            _ = await managed?.value
            _ = await continued?.value
            for task in active { _ = await task.value }
            _ = await wake?.value
            let lingering = lingeringBefore + Array(self?.lingeringPushWorkers.values ?? [:].values)
            if !lingering.isEmpty {
                lingering.forEach { $0.cancel() }
                await Task { @MainActor in
                    let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
                    let waiter = Task { @MainActor in
                        for task in lingering { _ = await task.value }
                        continuation.yield(())
                        continuation.finish()
                    }
                    let timer = Task {
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        continuation.finish()
                    }
                    var iterator = stream.makeAsyncIterator()
                    _ = await iterator.next()
                    timer.cancel()
                    waiter.cancel()
                    continuation.finish()
                }.value
            }
        }
    }

    func cancelForAccountChange() async {
        await captureAccountCleanup().value
    }

    func syncAllAvailable(_ matrix: MatrixService) async -> Bool {
        guard matrix === service, !Task.isCancelled else { return false }
        if let work { return await work.value }
        if matrix.managedStatus != nil { return await matrix.syncAllAvailable() }
        startContinuedFetch()
        guard let work else { return false }
        return await work.value
    }

    /// Starts fetching every room's history, going on when the person leaves
    /// the app, with its progress on the Lock Screen and in the Dynamic Island.
    func startContinuedFetch(restart: Bool = false) {
        guard !isContinuing, service?.managedStatus == nil else { return }
        problem = nil
        guard isRegistered, let service, case let .loggedIn(userId: account) = service.authState else {
            problem = "History fetch is not ready. Try again after signing in."
            return
        }
        guard !service.errorReporter.needsSignIn else {
            problem = "Your session has expired. Sign in again to fetch history."
            return
        }
        guard UIApplication.shared.applicationState == .active else {
            problem = "Open Metrix to start fetching history."
            return
        }
        clearRetry()
        continuedBackgroundWatch.cancel()
        guard let passID = service.beginHistoryMedia(restart: restart) else { return }
        isContinuing = true
        progressText = "Starting…"
        fraction = nil
        let identifier = Self.continuedIdentifier
        running = identifier
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier, title: "Message History", subtitle: "Starting…")
        request.strategy = .queue
        let initial = FetchActivityAttributes.ContentState(roomsDone: 0, roomsTotal: 0, messages: 0, state: "Starting")
        // The system owns progress. ActivityKit supplies the room portrait and item.
        var submitted = false
        do {
            try BGTaskScheduler.shared.submit(request)
            submitted = true
        }
        catch {
            problem = "Background continuation unavailable: \(error.localizedDescription) Keep Metrix open."
        }
        continuedRequested = submitted
        activity = try? startActivity("Current Item", initial)
        work = Task { @MainActor in
            let accountWatch = Task { @MainActor in
                let states = Observations { service.authState }
                for await state in states {
                    guard !Task.isCancelled else { return }
                    if state != .loggedIn(userId: account) {
                        self.work?.cancel()
                        return
                    }
                }
            }
            defer { accountWatch.cancel() }
            let pass = PassState(latest: initial)
            // Keep one pending snapshot even if ActivityKit is slow.
            let (snapshots, output) = AsyncStream<FetchActivityAttributes.ContentState>.makeStream(
                bufferingPolicy: .bufferingNewest(1))
            let publisher = Task { @MainActor in
                for await state in snapshots {
                    guard let activity = self.activity, service.authState == .loggedIn(userId: account) else { break }
                    await activity.update(ActivityContent(state: state.boundedPreview, staleDate: .now.addingTimeInterval(60)))
                }
            }
            defer { pass.portrait?.cancel(); pass.delayedItem?.cancel() }
            @MainActor func publishItem() {
                guard self.activity != nil, pass.latest != pass.lastPublished || Date.now.timeIntervalSince(pass.lastPublishedAt) >= 30 else { return }
                output.yield(pass.latest)
                pass.lastPublished = pass.latest
                pass.lastPublishedAt = .now
            }
            @MainActor func displayItem(roomID: String?, name: String?, filename: String?) {
                guard self.activity != nil else { return }
                let room = roomID.flatMap { service.publishedRoom($0) }
                let title = room?.name ?? name
                pass.latest.roomName = title == roomID ? nil : title.map(Self.previewLabel)
                pass.latest.itemName = filename.map(Self.previewLabel)
                pass.latest.detailOnly = self.continuedTask != nil
                let url = room?.avatarURL
                if url != pass.portraitURL {
                    pass.portrait?.cancel()
                    pass.portraitURL = url
                    pass.portraitData = nil
                    if let url {
                        pass.portrait = Task { @MainActor in
                            guard let image = await service.avatarThumbnail(mxcURL: url, size: 32),
                                  !Task.isCancelled, pass.portraitURL == url,
                                  service.authState == .loggedIn(userId: account) else { return }
                            pass.portraitData = Self.previewJPEG(image)
                            pass.latest.avatarJPEG = pass.portraitData
                            publishItem()
                        }
                    }
                }
                pass.latest.avatarJPEG = pass.portraitData
                publishItem()
            }
            let deadline = ContinuousClock.now + Self.longestContinued
            let report: @MainActor (HistoryFetcher.Progress) -> Void = { state in
                guard service.authState == .loggedIn(userId: account), !Task.isCancelled else { return }
                pass.verifiedComplete = state.isComplete
                let events = service.historyEventsProcessed
                let rooms = "\(state.roomsComplete)/\(state.rooms) rooms"
                let checking = state.roomsRemaining == 0
                if checking {
                    self.progressText = "Verifying rooms and spaces…"
                } else if state.roomsDeferred > 0 {
                    self.progressText = "\(rooms) · \(state.roomsDeferred) awaiting retry"
                } else {
                    self.progressText = "\(rooms) · \(events.formatted()) events processed"
                }
                pass.latest.roomsDone = state.roomsComplete
                pass.latest.roomsTotal = state.rooms
                pass.latest.messages = events
                pass.latest.state = checking ? "Verifying" : "Fetching"
                self.fraction = pass.latest.fraction
                if let task = self.continuedTask {
                    let units = pass.latest.processingUnits
                    task.progress.totalUnitCount = units.total
                    task.progress.completedUnitCount = units.done
                }
                guard Date.now.timeIntervalSince(pass.lastUpdate) >= 1 else { return }
                pass.lastUpdate = .now
                let title = self.activity == nil && self.showLiveActivity && state.current != state.currentRoomID ? state.current.map(Self.previewLabel) : nil
                self.continuedTask?.updateTitle(title ?? "Message History", subtitle: self.progressText)
                displayItem(roomID: state.currentRoomID, name: state.current, filename: nil)
            }
            var fetched = false
            var directoryComplete = false
            var media = (failed: 0, unreadable: 0, covered: false)
            // Keep the SDK stores available only when a background continuation was queued.
            await service.withStores(hold: submitted) {
                guard !Task.isCancelled, service.authState == .loggedIn(userId: account) else { return }
                fetched = await service.fetchInBackground(until: deadline, history: true, holdStores: false, report: report)
                // One retry for transient sync loss, within the original time budget.
                if !fetched, !Task.isCancelled, !service.errorReporter.needsSignIn,
                   service.authState == .loggedIn(userId: account), ContinuousClock.now + .seconds(10) < deadline {
                    self.progressText = "Reconnecting…"
                    self.continuedTask?.updateTitle("Message History", subtitle: self.progressText)
                    try? await Task.sleep(for: .seconds(5))
                    if !Task.isCancelled, !service.errorReporter.needsSignIn,
                       service.authState == .loggedIn(userId: account) {
                        fetched = await service.fetchInBackground(until: deadline, history: true, holdStores: false, report: report)
                    }
                }
                if fetched, !Task.isCancelled, service.authState == .loggedIn(userId: account) {
                    let historyUnits = pass.latest.processingUnits.done
                    pass.base = historyUnits
                    directoryComplete = await service.fetchHistoryDirectory(until: deadline) { id, name, index, count in
                        guard !Task.isCancelled, service.authState == .loggedIn(userId: account) else { return }
                        pass.base = historyUnits + Int64(count)
                        if let task = self.continuedTask {
                            task.progress.totalUnitCount = pass.base + 1
                            task.progress.completedUnitCount = historyUnits + Int64(index)
                        }
                        guard index == 0 || Date.now.timeIntervalSince(pass.lastUpdate) >= 1 else { return }
                        pass.lastUpdate = .now
                        pass.latest.messages = service.historyEventsProcessed
                        pass.latest.state = "Members"
                        self.progressText = "Members & spaces · \(index + 1)/\(count)"
                        self.fraction = Double(index) / Double(max(1, count))
                        self.continuedTask?.updateTitle("Members & Spaces", subtitle: self.progressText)
                        displayItem(roomID: id, name: name, filename: "Members & space hierarchy")
                    }
                    guard !Task.isCancelled, service.authState == .loggedIn(userId: account) else { return }
                    pass.latest.messages = service.historyEventsProcessed
                    @MainActor func flushFile() {
                        guard let item = pass.pending, service.authState == .loggedIn(userId: account) else { return }
                        pass.pending = nil
                        pass.lastUpdate = .now
                        pass.latest.filesDone = item.done
                        pass.latest.filesTotal = item.total
                        pass.latest.state = "Files"
                        self.fraction = pass.latest.fraction
                        self.progressText = "\(item.done)/\(item.total) files" + (item.failed > 0 ? " · \(item.failed) failed" : "")
                        if let task = self.continuedTask {
                            task.progress.totalUnitCount = pass.base + Int64(item.total) + 1
                            task.progress.completedUnitCount = pass.base + Int64(item.done)
                            let title = self.activity == nil && self.showLiveActivity ? item.file.map(Self.previewLabel) : nil
                            task.updateTitle(title ?? "Media & Files", subtitle: self.progressText)
                        }
                        displayItem(roomID: item.room, name: nil, filename: item.file)
                    }
                    media = await service.downloadHistoryMedia(until: deadline) { done, total, failed, roomID, filename in
                        guard total > 0, !Task.isCancelled, service.authState == .loggedIn(userId: account) else { return }
                        pass.pending = (done, total, failed, roomID, filename)
                        let remaining = 1 - Date.now.timeIntervalSince(pass.lastUpdate)
                        if done + failed == 0 || roomID == nil || remaining <= 0 {
                            pass.delayedItem?.cancel()
                            pass.delayedItem = nil
                            flushFile()
                        } else if pass.delayedItem == nil {
                            pass.delayedItem = Task { @MainActor in
                                try? await Task.sleep(for: .seconds(min(1, remaining)))
                                guard !Task.isCancelled else { return }
                                pass.delayedItem = nil
                                flushFile()
                            }
                        }
                    }
                }
            }
            pass.delayedItem?.cancel()
            pass.portrait?.cancel()
            output.finish()
            if Task.isCancelled { publisher.cancel() }
            await publisher.value
            pass.latest.detailOnly = nil
            pass.latest.avatarJPEG = nil
            pass.latest.roomName = nil
            pass.latest.itemName = nil
            let cancelled = Task.isCancelled || !service.ownsHistoryPass(passID) || service.authState != .loggedIn(userId: account)
            let mediaComplete = media.failed == 0 && media.unreadable == 0 && media.covered
            let complete = fetched && pass.verifiedComplete && service.historyFetcher.progress.isComplete && mediaComplete && directoryComplete
            pass.latest.state = cancelled ? "Stopped" : complete ? "Complete" : "Paused"
            pass.latest.outcome = complete && !cancelled ? .succeeded : .stopped
            if service.errorReporter.needsSignIn {
                self.problem = "Your session has expired. Sign in again to fetch history."
            } else if self.continuedCompletion?.didExpire == true, service.authState == .loggedIn(userId: account) {
                self.problem = "iOS ended the background task. Tap Resume Fetch All to continue."
            } else if !cancelled && !complete && ContinuousClock.now >= deadline {
                self.problem = "History fetch reached its 30-minute limit. Use Fetch All to continue."
            } else if !cancelled && !fetched {
                self.problem = "Message sync could not stay connected. Check your connection and use Fetch All to retry."
            } else if !complete && !cancelled, service.historyFetcher.progress.serverInventoryUnavailable {
                self.problem = "Could not verify the server room list. Use Fetch All to retry."
            } else if !cancelled && pass.verifiedComplete && !directoryComplete {
                self.problem = "Some member lists or space hierarchies are incomplete. Resume to retry."
            } else if !cancelled && pass.verifiedComplete && !mediaComplete {
                self.problem = !media.covered
                    ? "Some rooms still need an attachment scan. Use Fetch All to retry."
                    : "Incomplete history: \(media.failed) files pending, \(media.unreadable) unreadable events. Use Fetch All to retry."
            } else if !complete && !cancelled {
                let remaining = service.historyFetcher.progress.roomsRemaining
                self.problem = remaining > 0
                    ? "\(remaining) rooms or spaces still need verification. Fetch All can continue."
                    : "History verification paused. Use Fetch All to continue."
            }
            let succeeded = complete && !cancelled && !Task.isCancelled && service.authState == .loggedIn(userId: account)
            if self.continuedCompletion?.didExpire == true, service.ownsHistoryPass(passID) {
                // iOS uses expiration for both cancellation and reclaimed time.
                // A user-requested continuation resumes only on explicit retry.
                service.historyFetcher.pauseManualFetch()
            }
            service.finishHistoryMedia(passID, success: succeeded)
            if let task = self.continuedTask, self.continuedCompletion?.didExpire != true {
                if succeeded { task.progress.completedUnitCount = task.progress.totalUnitCount }
                task.updateTitle("Message History", subtitle: pass.latest.state)
            }
            self.running = nil
            self.continuedCompletion?.finish(success: succeeded)
            let expired = self.continuedCompletion?.didExpire == true
            self.continuedCompletion = nil
            self.continuedTask = nil
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            if !succeeded, service.canResumeHistory, !service.errorReporter.needsSignIn, service.authState == .loggedIn(userId: account),
               !cancelled || expired {
                let id = UUID().uuidString
                pass.latest.retryID = id
                self.retryID = id
                if self.activity == nil { self.activity = try? self.startActivity("Message History", pass.latest) }
                await self.updateActivity(ActivityContent(state: pass.latest, staleDate: nil))
                self.retryExpiry = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(600))
                    if !Task.isCancelled, self.retryID == id { self.clearRetry() }
                }
            } else if self.activity != nil {
                await self.endActivity(ActivityContent(state: pass.latest, staleDate: nil), dismissalPolicy: .after(.now.addingTimeInterval(8)))
            }
            self.continuedBackgroundWatch.cancel()
            self.continuedRequested = false
            self.work = nil
            self.isContinuing = false
            if succeeded {
                self.cancelHistoryIfComplete(service)
                self.noteRun()
            }
            return succeeded
        }
    }

    private nonisolated static func previewLabel(_ value: String) -> String {
        let text = String(decoding: value.utf8.prefix(128), as: UTF8.self)
        let clean = text.components(separatedBy: .controlCharacters).joined(separator: " ")
        return clean.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // ActivityKit attributes and state share a 4 KB budget, including base64.
    private static func previewJPEG(_ image: UIImage) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 48, height: 48)
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let width = image.size.width * scale, height = image.size.height * scale
        let icon = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(x: (48 - width) / 2, y: (48 - height) / 2, width: width, height: height))
        }
        for quality: CGFloat in [0.65, 0.4, 0.2] {
            if let data = icon.jpegData(compressionQuality: quality), data.count <= 1450 { return data }
        }
        return nil
    }

    private func clearRetry() {
        guard retryID != nil else { return }
        retryID = nil
        retryExpiry?.cancel()
        retryExpiry = nil
        if let activity {
            self.activity = nil
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// Ends the fetch the person started; what was fetched stays.
    func stopContinuedFetch() {
        continuedBackgroundWatch.cancel()
        work?.cancel()
        if isContinuing { service?.historyFetcher.pauseManualFetch() }
    }

    /// Ends what an earlier run of the app left behind: nothing here updates it.
    private func endLeftoverActivities() {
        for activity in Activity<FetchActivityAttributes>.activities where activity.id != self.activity?.id {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// nil when the person, or iOS, has Live Activities turned off.
    private func startActivity(
        _ title: String, _ state: FetchActivityAttributes.ContentState
    ) throws -> Activity<FetchActivityAttributes>? {
        guard showLiveActivity, ActivityAuthorizationInfo().areActivitiesEnabled else { return nil }
        return try Activity.request(attributes: FetchActivityAttributes(title: title),
                                    content: ActivityContent(state: state, staleDate: .now.addingTimeInterval(60)))
    }

    private func updateActivity(_ content: ActivityContent<FetchActivityAttributes.ContentState>) async {
        guard let activity else { return }
        await activity.update(content)
    }

    private func endActivity(
        _ content: ActivityContent<FetchActivityAttributes.ContentState>,
        dismissalPolicy: ActivityUIDismissalPolicy
    ) async {
        guard let activity else { return }
        self.activity = nil
        await activity.end(content, dismissalPolicy: dismissalPolicy)
    }

    private func continueFetch(_ task: BGContinuedProcessingTask) {
        guard isContinuing, running == task.identifier, let work, continuedCompletion == nil else {
            task.setTaskCompleted(success: false)
            return
        }
        continuedBackgroundWatch.cancel()
        continuedTask = task
        task.progress.totalUnitCount = 1
        let done = Completion(task)
        continuedCompletion = done
        let service = self.service
        task.expirationHandler = {
            guard done.beginExpiration() else { return }
            work.cancel()
            Task { @MainActor in
                if let service {
                    await service.pauseStoresForExpiration(timeout: .seconds(3.5))
                }
                done.finish(success: false, expired: true)
            }
        }
    }
}

/// In the Devices & Sync settings, on iPhone and iPad.
struct BackgroundFetchSection: View {
    @Bindable private var fetch = BackgroundFetch.shared
    @Environment(\.matrixService) private var matrixService
    @Environment(\.openURL) private var openURL
    @State private var refreshStatus = UIApplication.shared.backgroundRefreshStatus
    /// Read by RelayKit's sync when the app leaves the screen.
    @AppStorage("background.syncAfterLeaving") private var syncAfterLeaving = 20

    var body: some View {
        Section {
            Toggle("Fetch in the Background", isOn: $fetch.isOn)
            Toggle("Show Room and File Details in Live Activities", isOn: $fetch.showLiveActivity)
            Picker("Keep Syncing After Leaving", selection: $syncAfterLeaving) {
                Text("Off").tag(0)
                Text("10 Seconds").tag(10)
                Text("20 Seconds").tag(20)
            }
            if fetch.isOn, refreshStatus != .available {
                // iOS never wakes it: said where the switch is.
                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        refreshStatus == .restricted
                            ? "Background App Refresh is restricted on this iPhone."
                            : "Background App Refresh is off for Metrix.",
                        systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    if refreshStatus == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                        Button("Open Settings") { openURL(url) }
                    }
                }
            }
            if let last = fetch.lastRun {
                SwiftUI.TimelineView(.periodic(from: .now, by: 60)) { _ in
                    LabeledContent("Last Background Fetch") {
                        Text(last, format: .relative(presentation: .named))
                    }
                }
            }
        } header: {
            Text("Background Fetch")
        } footer: {
            Text("iOS shows its own progress for continued history fetches. Sync continues for the selected time after you leave Metrix. Background fetches and silent pushes can sync messages and renew your session when iOS allows. Message alerts and silent pushes can reconnect when iOS delivers them to Metrix. Background delivery requires a compatible gateway and push notifications. If you force quit, open Metrix again to resume. Your server may still require you to sign in.")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.backgroundRefreshStatusDidChangeNotification)) { _ in
            refreshStatus = UIApplication.shared.backgroundRefreshStatus
        }
    }
}

/// What one history pass shows and has yet to show. A class, for its closures
/// share it: Xcode 26 lets no two main actor closures capture the same `var`.
@MainActor
private final class PassState {
    var latest: FetchActivityAttributes.ContentState
    var lastUpdate = Date.distantPast
    var verifiedComplete = false
    var lastPublished: FetchActivityAttributes.ContentState?
    var lastPublishedAt = Date.distantPast
    var delayedItem: Task<Void, Never>?
    var portrait: Task<Void, Never>?
    var portraitURL: String?
    var portraitData: Data?
    /// Units of progress done before the files.
    var base: Int64 = 0
    var pending: (done: Int, total: Int, failed: Int, room: String?, file: String?)?

    init(latest: FetchActivityAttributes.ContentState) { self.latest = latest }
}
