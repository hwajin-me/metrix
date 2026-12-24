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

#if os(iOS)
import UIKit

/// Closes the SDK's databases before iOS suspends the app, and opens them
/// again when it returns.
///
/// They are in the app group's container, which the notification extension
/// shares, and iOS ends an app that is suspended holding a lock on a file
/// there (`0xdead10cc`): the user finds the app started over.
@MainActor
final class StoreSuspension {
    /// The signed-in client, whose databases these are.
    var client: () -> (any ClientProxyProtocol)? = { nil }
    /// A call keeps the app running in the background, and its keys arrive
    /// through the databases.
    var keepsRunning: () -> Bool = { false }
    var hasPendingSends: () -> Bool = { false }
    /// Stops the sync that such work started.
    var stopSync: () -> Void = {}
    /// Told before the databases close.
    var willPause: () -> Void = {}
    /// Told after they open again, and whether the app is in the foreground.
    var didResume: (_ isForeground: Bool) -> Void = { _ in }

    /// How long messages on their way out may still go, and the sync that
    /// goes on after leaving: closed only once it has stopped.
    private static var grace: Duration { .seconds(max(15, SyncManager.syncAfterLeaving + 3)) }

    private var isBackground = false
    /// Work in the background that needs the databases, such as a reply
    /// typed into a notification.
    private var holds = 0
    var hasBackgroundWork: Bool { holds > 0 }
    private var liveUntil: ContinuousClock.Instant?
    private var pausedClient: (any ClientProxyProtocol)?
    /// A pause failed in the background: what it stopped starts again once
    /// the app is in front, not in the background with nothing to run on.
    private var owesResume = false
    private var countdown: Task<Void, Never>?
    private var resuming: Task<Void, Never>?
    /// The last pause or resume, so the next one waits for it.
    private var last: Task<Void, Never>?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private var observers: [NSObjectProtocol] = []

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.liveUntil = ContinuousClock.now + .seconds(SyncManager.syncAfterLeaving)
                self?.enterBackground()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.enterForeground() } })
    }

    /// Whether the databases may be used now, after opening them if need be.
    func ready() async -> Bool {
        guard !isBackground || holds > 0 || keepsRunning() else { return false }
        await resume()
        return pausedClient == nil
    }

    /// Runs `body` with the databases open, from a start in the background too.
    func withStores<Value>(_ body: () async throws -> Value) async rethrows -> Value {
        holds += 1
        countdown?.cancel()
        defer {
            holds -= 1
            if holds == 0, UIApplication.shared.applicationState == .background {
                // A short push refresh can finish inside the normal live
                // window. Keep the existing session until its original end.
                if liveUntil.map({ $0 <= .now }) ?? true { stopSync() }
                enterBackground()
            }
        }
        await resume()
        // Nothing else tries again in the background, so do it here. Work on
        // databases that stay closed fails with an error of its own.
        for _ in 0..<5 where pausedClient != nil {
            try? await Task.sleep(for: .seconds(1))
            await resume()
        }
        return try await body()
    }

    private func enterBackground() {
        isBackground = true
        resuming?.cancel()
        guard holds == 0 else { return }
        let task = beginBackgroundTask()
        countdown?.cancel()
        countdown = Task {
            try? await Task.sleep(for: Self.grace)
            // Let uploads drain within the background allowance. Expiration
            // still closes the databases when the OS withdraws that allowance.
            let sendDeadline = ContinuousClock.now + .seconds(20)
            while !Task.isCancelled, hasPendingSends(), ContinuousClock.now < sendDeadline {
                try? await Task.sleep(for: .seconds(1))
            }
            while !Task.isCancelled, keepsRunning() { try? await Task.sleep(for: .seconds(1)) }
            guard !Task.isCancelled else { return }
            await pause()
            endBackgroundTask(task)
        }
    }

    private func enterForeground() {
        isBackground = false
        liveUntil = nil
        countdown?.cancel()
        endBackgroundTask(backgroundTask)
        // One loop at a time, however often the app comes to the front.
        resuming?.cancel()
        resuming = Task {
            await resume()
            // Without its databases the client can do nothing, so keep at it,
            // waiting longer each time up to half a minute.
            var wait = 1.0
            while !Task.isCancelled, pausedClient != nil, !isBackground {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                await resume()
                wait = min(wait * 2, 30)
            }
        }
    }

    /// iOS is about to suspend the app, sooner than the grace allows.
    private func expire() {
        let task = backgroundTask
        guard !keepsRunning(), isBackground, holds == 0 else { return endBackgroundTask(task) }
        countdown?.cancel()
        Task {
            await pause()
            endBackgroundTask(task)
        }
    }

    private func pause() async {
        await run {
            guard self.isBackground, self.holds == 0, self.pausedClient == nil, let client = self.client() else { return }
            self.willPause()
            self.pausedClient = client
            // Tried twice: left open, the databases may cost the app its
            // life once it is suspended.
            for attempt in 1...2 {
                do {
                    try await client.pause()
                    self.owesResume = false
                    return
                } catch {
                    guard attempt == 1, self.isBackground, self.holds == 0 else { break }
                }
            }
            // Still open: what was stopped for the pause starts again, in front.
            self.pausedClient = nil
            if self.isBackground {
                self.owesResume = true
            } else {
                self.didResume(true)
            }
        }
    }

    private func resume() async {
        await run {
            guard let client = self.pausedClient else {
                if self.owesResume, !self.isBackground {
                    self.owesResume = false
                    self.didResume(true)
                }
                return
            }
            // Signed out meanwhile: this client's databases stay closed.
            if let current = self.client(), current === client {
                do { try await client.resume() } catch { return }
            }
            self.pausedClient = nil
            self.didResume(!self.isBackground)
        }
    }

    /// One at a time, in the order asked for.
    private func run(_ body: @escaping @MainActor () async -> Void) async {
        let previous = last
        let task = Task {
            await previous?.value
            await body()
        }
        last = task
        await task.value
    }

    /// Goes on with the one there is, if any.
    private func beginBackgroundTask() -> UIBackgroundTaskIdentifier {
        guard backgroundTask == .invalid else { return backgroundTask }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Close databases") { [weak self] in
            MainActor.assumeIsolated { self?.expire() }
        }
        return backgroundTask
    }

    /// Ends `task` unless it is over. A pause that finishes late, after the
    /// app came back and left again, must not end the one begun since.
    private func endBackgroundTask(_ task: UIBackgroundTaskIdentifier) {
        guard task != .invalid, task == backgroundTask else { return }
        UIApplication.shared.endBackgroundTask(task)
        backgroundTask = .invalid
    }
}
#endif
