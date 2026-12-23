@preconcurrency import ActivityKit
import RelayKit
import UIKit

/// One activity for uploads, with no attachment or room details.
@MainActor
final class UploadActivity {
    static let shared = UploadActivity()
    private var activity: Activity<UploadActivityAttributes>?
    private var pausedActivity: Activity<UploadActivityAttributes>?
    private var hold = UIBackgroundTaskIdentifier.invalid
    private var worker: Task<Void, Never>?
    private var foreground: NSObjectProtocol?
    private var started = false
    private var expired = false
    private var lastContent: UploadActivityAttributes.ContentState?
    private var lastUpdate = Date.distantPast
    private var lastCount = 0

    func start() {
        guard !started else { return }
        started = true
        UploadTracker.shared.onChange = { [weak self] in self?.schedule() }
        foreground = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if let paused = self.pausedActivity {
                    self.pausedActivity = nil
                    await paused.end(nil, dismissalPolicy: .immediate)
                }
                self.expired = false
                self.schedule()
            }
        }
        worker = Task {
            for leftover in Activity<UploadActivityAttributes>.activities {
                await leftover.end(nil, dismissalPolicy: .immediate)
            }
            worker = nil
            schedule()
        }
    }

    private func schedule() {
        guard worker == nil else { return }
        worker = Task {
            repeat {
                let snapshot = UploadTracker.shared.snapshot()
                await tick(snapshot)
                // A completion during an ActivityKit await still needs a final cleanup tick.
                if snapshot.count == 0 { break }
                if UploadTracker.shared.snapshot().count == 0 { continue }
                try? await Task.sleep(for: .seconds(1))
            } while !Task.isCancelled
            worker = nil
            if !Task.isCancelled, UploadTracker.shared.snapshot().count > 0 { schedule() }
        }
    }

    private func tick(_ snapshot: UploadTracker.Snapshot) async {
        if snapshot.count == 0 {
            expired = false
            releaseHold()
            if let paused = pausedActivity {
                pausedActivity = nil
                await paused.end(nil, dismissalPolicy: .immediate)
            }
            await endActivity(state: snapshot.state.rawValue)
            if snapshot.state == .cancelled {
                for retained in Activity<UploadActivityAttributes>.activities {
                    await retained.end(nil, dismissalPolicy: .immediate)
                }
            }
            return
        }
        lastCount = snapshot.count
        guard !expired else { return }
        if hold == .invalid {
            hold = UIApplication.shared.beginBackgroundTask(withName: "Attachment uploads") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.expired = true
                    let expiringHold = self.hold
                    let timeout = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled, self.hold == expiringHold else { return }
                        self.releaseHold()
                    }
                    Task { @MainActor in
                        await self.endActivity(state: "paused")
                        timeout.cancel()
                        if self.hold == expiringHold { self.releaseHold() }
                    }
                }
            }
        }
        let enabled = UserDefaults.standard.object(forKey: "background.liveActivity") as? Bool ?? true
        guard enabled, ActivityAuthorizationInfo().areActivitiesEnabled else {
            await endActivity(state: "cancelled")
            return
        }
        let state = UploadActivityAttributes.ContentState(
            count: snapshot.count, fraction: snapshot.fraction, state: UploadTracker.shared.cancelling.isEmpty ? snapshot.state.rawValue : "cancelling",
            canCancel: !UploadTracker.shared.running.isEmpty && UploadTracker.shared.cancelling.isEmpty)
        let now = Date.now
        guard now.timeIntervalSince(lastUpdate) >= 1,
              state != lastContent || now.timeIntervalSince(lastUpdate) >= 10 else { return }
        let content = ActivityContent(state: state, staleDate: now.addingTimeInterval(15))
        if let activity {
            lastContent = state
            lastUpdate = now
            await activity.update(content)
        } else if snapshot.eligible {
            activity = try? Activity.request(attributes: UploadActivityAttributes(), content: content)
            if activity != nil { lastContent = state; lastUpdate = now }
        }
    }

    private func endActivity(state: String) async {
        guard let activity else { return }
        self.activity = nil
        if state == "paused" { pausedActivity = activity }
        lastContent = nil
        lastUpdate = .distantPast
        let content = ActivityContent(state: UploadActivityAttributes.ContentState(
            count: lastCount, fraction: state == "done" ? 1 : nil, state: state), staleDate: nil)
        let delay: TimeInterval = state == "done" ? 8 : state == "failed" ? 60 : state == "paused" ? 180 : 0
        await activity.end(content, dismissalPolicy: delay == 0 ? .immediate : .after(.now.addingTimeInterval(delay)))
    }

    private func releaseHold() {
        if hold != .invalid {
            UIApplication.shared.endBackgroundTask(hold)
            hold = .invalid
        }
    }
}
