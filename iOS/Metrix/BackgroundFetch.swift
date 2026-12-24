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
    /// The continued task iOS is running now, once it has started it.
    @ObservationIgnored private var running: String?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var backgroundWork: [UUID: Task<Bool, Never>] = [:]
    @ObservationIgnored private var continuedTask: BGContinuedProcessingTask?
    @ObservationIgnored private var continuedCompletion: Completion?
    @ObservationIgnored private var activity: Activity<FetchActivityAttributes>?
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

    /// At launch, before it finishes: iOS asks for every handler by then.
    func register(service: MatrixService) {
        self.service = service
        guard !isRegistered else { return }
        isRegistered = true
        UploadActivity.shared.start()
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
            MainActor.assumeIsolated { BackgroundFetch.shared.schedule() }
        }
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
        guard progress.isComplete else { return false }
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
    @ObservationIgnored private var pushPending = false
    @ObservationIgnored private var pushDeadline: ContinuousClock.Instant?
    var refreshingFromPush: Bool { pushWork != nil }

    func receivePush(_ payload: [AnyHashable: Any], active: Bool) async -> UIBackgroundFetchResult {
        guard isOn, defaults.object(forKey: PushServer.enabledKey) as? Bool != false,
              let service, !service.awaitingSessionConfirmation else { return .noData }
        if let owner = payload["userId"] as? String, let current = service.userId(), owner != current {
            return .noData
        }
        guard PushServer.isMessageAlert(payload) ||
              PushServer.acceptsSyncWake(payload, pushEnabled: true, backgroundEnabled: true)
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
            // its last step and store cleanup before the hard wake deadline.
            let syncDeadline = deadline - .seconds(2)
            let before = service.syncedEventIDs
            var synced = false
            repeat {
                self.pushPending = false
                guard current(), ContinuousClock.now < syncDeadline else { break }
                let success = await BackgroundFetchPolicy.syncBefore(deadline) {
                    await service.withStores {
                        let success = await service.fetchInBackground(until: syncDeadline, history: false)
                        if success, current(), ContinuousClock.now + .seconds(3) < syncDeadline {
                            await ScheduledMessages.shared.sendDue(service: service)
                        }
                        return success
                    }
                }
                if success { synced = true }
            } while self.pushPending && ContinuousClock.now < syncDeadline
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
        let work = Task { @MainActor () -> Bool in
            await service.withStores {
                // Only this task's sync can establish readiness for its scheduled sends.
                let synced = await service.fetchInBackground(until: min(deadline, .now + .seconds(20)), history: false)
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return synced && !history }
                if synced { await ScheduledMessages.shared.sendDue(service: service) }
                guard history else { return synced }
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
                return await service.fetchInBackground(until: deadline, history: true)
            }
        }
        backgroundWork[id] = work
        let done = Completion(task)
        // iOS wants it completed when time is up, not once the work notices.
        task.expirationHandler = {
            work.cancel()
            done.finish(success: false)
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
        private let finished = OSAllocatedUnfairLock(initialState: false)
        init(_ task: BGTask) { self.task = task }
        func finish(success: Bool) {
            guard finished.withLock({ was in defer { was = true }; return !was }) else { return }
            task.setTaskCompleted(success: success)
        }
    }

    private func noteRun() {
        lastRun = .now
        defaults.set(lastRun, forKey: Self.lastRunKey)
    }

    // MARK: - Continued History Fetch

    /// Cancel account-owned work and wait for its activity and BG completion.
    func cancelForAccountChange() async {
        if service?.authState == .loggedOut { cancelScheduled() }
        let wake = pushWork
        wake?.cancel()
        let active = Array(backgroundWork.values)
        active.forEach { $0.cancel() }
        work?.cancel()
        await work?.value
        for task in active { _ = await task.value }
        _ = await wake?.value
    }

    /// Starts fetching every room's history, going on when the person leaves
    /// the app, with its progress on the Lock Screen and in the Dynamic Island.
    func startContinuedFetch() {
        guard !isContinuing else { return }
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
        service.historyFetcher.fetchNow()
        isContinuing = true
        progressText = "Starting…"
        fraction = nil
        let identifier = Self.continuedIdentifier
        running = identifier
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier, title: "Fetching Message History", subtitle: "Starting…")
        request.strategy = .queue
        do { try BGTaskScheduler.shared.submit(request) }
        catch { problem = "Background continuation unavailable: \(error.localizedDescription) Foreground fetch will continue." }
        let initial = FetchActivityAttributes.ContentState(roomsDone: 0, roomsTotal: 0, messages: 0, state: "Starting")
        do { activity = try startActivity("Fetching Message History", initial) }
        catch { problem = "Live Activity could not start: \(error.localizedDescription)" }
        work = Task { @MainActor in
            let accountWatch = Task { @MainActor in
                while !Task.isCancelled {
                    guard service.authState == .loggedIn(userId: account) else {
                        self.work?.cancel()
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            defer { accountWatch.cancel() }
            var lastUpdate = Date.distantPast
            var latest = initial
            var verifiedComplete = false
            var update: Task<Void, Never>?
            let fetched = await service.fetchInBackground(until: ContinuousClock.now + Self.longestContinued, history: true) { state in
                guard service.authState == .loggedIn(userId: account), !Task.isCancelled else { return }
                verifiedComplete = state.isComplete
                if !state.isComplete, state.roomsRemaining == 0 {
                    self.progressText = "Checking rooms and spaces…"
                } else if state.roomsDeferred > 0 {
                    self.progressText = "\(state.roomsComplete) of \(state.rooms) verified · \(state.roomsDeferred) waiting for retry"
                } else {
                    self.progressText = "\(state.roomsComplete) of \(state.rooms) rooms and spaces"
                }
                self.fraction = state.rooms > 0 ? Double(state.roomsComplete) / Double(state.rooms) : nil
                latest = .init(roomsDone: state.roomsComplete, roomsTotal: state.rooms,
                               messages: state.eventsFetched, state: "Fetching")
                if let task = self.continuedTask {
                    task.progress.totalUnitCount = Int64(max(1, state.rooms))
                    task.progress.completedUnitCount = Int64(state.roomsComplete)
                }
                guard Date.now.timeIntervalSince(lastUpdate) >= 1 else { return }
                lastUpdate = .now
                self.continuedTask?.updateTitle("Fetching Message History", subtitle: self.progressText)
                if let activity = self.activity {
                    let content = ActivityContent(state: latest, staleDate: Date.now.addingTimeInterval(60))
                    let previous = update
                    update = Task { await previous?.value; await activity.update(content) }
                }
            }
            await update?.value
            let cancelled = Task.isCancelled || service.authState != .loggedIn(userId: account)
            let complete = fetched && verifiedComplete && service.historyFetcher.progress.isComplete
            latest.state = cancelled ? "Stopped" : complete ? "Complete" : "Paused"
            latest.outcome = complete && !cancelled ? .succeeded : .stopped
            if service.errorReporter.needsSignIn {
                self.problem = "Your session has expired. Sign in again to fetch history."
            } else if !complete && !cancelled, service.historyFetcher.progress.serverInventoryUnavailable {
                self.problem = "Could not verify the server room list. Use Fetch All to retry."
            } else if !complete && !cancelled {
                let remaining = service.historyFetcher.progress.roomsRemaining
                self.problem = remaining > 0
                    ? "\(remaining) rooms or spaces still need verification. Fetch All can continue."
                    : "History verification paused. Use Fetch All to continue."
            }
            if let activity = self.activity {
                await activity.end(ActivityContent(state: latest, staleDate: nil),
                                   dismissalPolicy: .after(.now.addingTimeInterval(60)))
            }
            self.activity = nil
            let succeeded = complete && !cancelled && !Task.isCancelled && service.authState == .loggedIn(userId: account)
            self.continuedCompletion?.finish(success: succeeded)
            self.continuedCompletion = nil
            self.continuedTask = nil
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            self.running = nil
            self.work = nil
            self.isContinuing = false
            if succeeded {
                self.cancelHistoryIfComplete(service)
                self.noteRun()
            }
        }
    }

    /// Ends the fetch the person started; what was fetched stays.
    func stopContinuedFetch() { work?.cancel() }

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

    // MARK: - Sync Now

    /// Runs a sync the person asked for so that it goes on when they leave
    /// the app, shown as a Live Activity like a history fetch.
    func runSync(_ sync: @MainActor (_ step: @MainActor (String) -> Void) async -> Bool) async {
        var state = FetchActivityAttributes.ContentState(roomsDone: 0, roomsTotal: 0, messages: 0, state: "Connecting")
        let activity = try? startActivity("Syncing Messages", state)
        // Held until the sync ends, or iOS takes the time back: the app is
        // suspended then, and nothing would end what the Lock Screen shows.
        let hold = BackgroundHold(name: "Sync Now") { await activity?.end(nil, dismissalPolicy: .immediate) }
        defer { hold.end() }
        var update: Task<Void, Never>?
        let succeeded = await sync { step in
            guard let activity, state.state != step else { return }
            state.state = step
            let (content, previous) = (ActivityContent(state: state, staleDate: .now.addingTimeInterval(60)), update)
            update = Task { await previous?.value; await activity.update(content) }
        }
        await update?.value
        state.state = succeeded ? "Up to Date" : "Not Synced"
        state.outcome = succeeded ? .succeeded : .stopped
        await activity?.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .after(.now.addingTimeInterval(8)))
    }

    /// Time in the background for work that is nearly done.
    private final class BackgroundHold {
        private var id = UIBackgroundTaskIdentifier.invalid
        init(name: String, onExpiry: @escaping @MainActor () async -> Void) {
            id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                Task { @MainActor in
                    await onExpiry()
                    self?.end()
                }
            }
        }
        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }

    private func continueFetch(_ task: BGContinuedProcessingTask) {
        guard isContinuing, running == task.identifier, let work, continuedCompletion == nil else {
            task.setTaskCompleted(success: false)
            return
        }
        continuedTask = task
        task.progress.totalUnitCount = 1
        let done = Completion(task)
        continuedCompletion = done
        task.expirationHandler = { [weak self] in
            work.cancel()
            done.finish(success: false)
            Task { @MainActor in
                guard let self, self.continuedCompletion === done else { return }
                self.problem = "iOS stopped the history fetch. Open Metrix to try again."
                let activity = self.activity
                self.activity = nil
                await activity?.end(nil, dismissalPolicy: .immediate)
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
            Toggle("Show Progress as Live Activity", isOn: $fetch.showLiveActivity)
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
            Text("Sync continues for the selected time after you leave Metrix. Background fetches and silent pushes can sync messages and renew your session when iOS allows. Message alerts and silent pushes can reconnect when iOS delivers them to Metrix. Background delivery requires a compatible gateway and push notifications. If you force quit, open Metrix again to resume. Your server may still require you to sign in.")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.backgroundRefreshStatusDidChangeNotification)) { _ in
            refreshStatus = UIApplication.shared.backgroundRefreshStatus
        }
    }
}
