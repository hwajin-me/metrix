// BackgroundFetch.swift
//
// Messages and history fetched while Metrix is not on screen. iOS wakes the
// app now and then for a short refresh, gives it longer to fetch history
// while the iPhone is idle, and, when the person asks, keeps a history fetch
// going in the background with its progress shown by the system as a live
// activity (a continued processing task).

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
    static var continuedPattern: String { bundle + ".continued.*" }

    /// How soon iOS may wake the app again for new messages.
    static let refreshInterval: TimeInterval = 15 * 60
    /// How long a fetch the person started may go on in the background.
    static let longestContinued: Duration = .seconds(30 * 60)

    var isOn: Bool {
        didSet {
            defaults.set(isOn, forKey: Self.enabledKey)
            if isOn { schedule() } else { cancelScheduled() }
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

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isOn = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        lastRun = defaults.object(forKey: Self.lastRunKey) as? Date
    }

    /// At launch, before it finishes: iOS asks for every handler by then.
    func register(service: MatrixService) {
        self.service = service
        guard !isRegistered else { return }
        isRegistered = true
        let scheduler = BGTaskScheduler.shared
        scheduler.register(forTaskWithIdentifier: Self.refreshIdentifier, using: .main) { task in
            MainActor.assumeIsolated { BackgroundFetch.shared.run(task, history: false, for: .seconds(25)) }
        }
        scheduler.register(forTaskWithIdentifier: Self.historyIdentifier, using: .main) { task in
            MainActor.assumeIsolated { BackgroundFetch.shared.run(task, history: true, for: .seconds(240)) }
        }
        scheduler.register(forTaskWithIdentifier: Self.continuedPattern, using: .main) { task in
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
        let refresh = BGAppRefreshTaskRequest(identifier: Self.refreshIdentifier)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: Self.refreshInterval)
        submit(refresh)
        // Older messages, while the iPhone is idle and online, if any are left.
        if let service, service.historyFetcher.progress.roomsRemaining > 0 || service.historyFetcher.progress.rooms == 0 {
            let history = BGProcessingTaskRequest(identifier: Self.historyIdentifier)
            history.requiresNetworkConnectivity = true
            // Hours of history are for when charging, as iOS expects.
            history.requiresExternalPower = true
            history.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
            submit(history)
        }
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

    private func run(_ task: BGTask, history: Bool, for duration: Duration) {
        // The next one, whatever this one brings.
        schedule()
        guard isOn, let service else { return task.setTaskCompleted(success: false) }
        let deadline = ContinuousClock.now + duration
        let work = Task { @MainActor in await service.fetchInBackground(until: deadline, history: history) }
        let done = Completion(task)
        // iOS wants it completed when time is up, not once the work notices.
        task.expirationHandler = {
            work.cancel()
            done.finish(success: false)
        }
        Task { @MainActor in
            await work.value
            self.noteRun()
            done.finish(success: !work.isCancelled)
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

    /// Starts fetching every room's history, going on when the person leaves
    /// the app, with its progress on the Lock Screen and in the Dynamic Island.
    func startContinuedFetch() {
        guard !isContinuing, isRegistered else { return }
        problem = nil
        let id = String(UUID().uuidString.prefix(8))
        let request = BGContinuedProcessingTaskRequest(
            identifier: String(Self.continuedPattern.dropLast(1)) + id,
            title: String(localized: "Fetching Message History"),
            subtitle: String(localized: "Starting\u{2026}"))
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            isContinuing = true
            // Accepted, but iOS may still not run it (the person dismissed it,
            // or it was refused later): the button comes back.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard let self, self.isContinuing, self.running == nil else { return }
                self.isContinuing = false
            }
        } catch {
            Self.logger.error("Continued fetch refused: \(error.localizedDescription)")
            problem = String(localized: "iOS cannot start it now. Try again in a moment.")
        }
    }

    private func continueFetch(_ task: BGContinuedProcessingTask) {
        guard let service else {
            isContinuing = false
            return task.setTaskCompleted(success: false)
        }
        isContinuing = true
        running = task.identifier
        let progress = task.progress
        progress.totalUnitCount = 1
        let deadline = ContinuousClock.now + Self.longestContinued
        var shown: (Int, Int, Int)?
        let work = Task { @MainActor in
            await service.fetchInBackground(until: deadline, history: true) { state in
                // Only what changed reaches the system.
                let now = (state.rooms, state.roomsComplete, state.eventsFetched)
                guard shown.map({ $0 != now }) ?? true else { return }
                shown = now
                progress.totalUnitCount = Int64(max(state.rooms, 1))
                progress.completedUnitCount = Int64(min(state.roomsComplete, max(state.rooms, 1)))
                let left = state.roomsRemaining
                task.updateTitle(
                    String(localized: "Fetching Message History"),
                    subtitle: left == 0
                        ? String(localized: "Finishing\u{2026}")
                        : String(localized: "\(left) rooms left, \(state.eventsFetched) messages so far"))
            }
        }
        let done = Completion(task)
        task.expirationHandler = {
            work.cancel()
            done.finish(success: false)
        }
        Task { @MainActor in
            await work.value
            self.isContinuing = false
            self.running = nil
            self.noteRun()
            done.finish(success: !work.isCancelled)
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
            Button {
                fetch.startContinuedFetch()
            } label: {
                if fetch.isContinuing {
                    Label("Fetching History\u{2026}", systemImage: "arrow.down.circle.dotted")
                } else {
                    Label("Fetch All History Now", systemImage: "arrow.down.circle")
                }
            }
            .disabled(fetch.isContinuing || matrixService.syncState != .running)
            if let problem = fetch.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Background Fetch")
        } footer: {
            Text("After you leave Metrix, messages keep arriving for the time chosen, so a reply that comes right after shows at once. iOS also wakes Metrix from time to time to bring new messages and older history, more often the more you use it. Fetch All History Now goes on after you leave Metrix, with its progress on the Lock Screen; iOS may stop it to save power.")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.backgroundRefreshStatusDidChangeNotification)) { _ in
            refreshStatus = UIApplication.shared.backgroundRefreshStatus
        }
    }
}
