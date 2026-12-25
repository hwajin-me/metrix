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

import Foundation
#if os(iOS)
import UIKit
#endif

/// Minimal client interface needed to pause and resume encrypted SQLite stores.
protocol StorePausableClient: AnyObject, Sendable {
    func pause() async throws
    func resume() async throws
}

extension ClientProxy: StorePausableClient {}

/// Closes the SDK's databases before iOS suspends the app, and opens them
/// again when it returns.
///
/// They are in the app group's container, which the notification extension
/// shares, and iOS ends an app that is suspended holding a lock on a file
/// there (`0xdead10cc`): the user finds the app started over.
@MainActor
final class StoreSuspension {
    static let invalidTask = -1

    struct Environment {
        var isInBackground: @MainActor () -> Bool
        var backgroundTimeRemaining: @MainActor () -> TimeInterval
        var syncAfterLeaving: @MainActor () -> Int
        var beginBackgroundTask: @MainActor (_ name: String, _ onExpire: @escaping @MainActor () -> Void) -> Int
        var endBackgroundTask: @MainActor (_ id: Int) -> Void
        var closeMargin: TimeInterval = 6.0
        var tickInterval: Duration = .milliseconds(500)
        var retryDelay: Duration = .milliseconds(150)
        var urgentQueueWait: Duration = .milliseconds(350)
        var sendGrace: Duration = .seconds(20)
        var observeNotifications: Bool = true
        var now: @MainActor () -> ContinuousClock.Instant = { .now }

        static var live: Environment {
            #if os(iOS)
            Environment(
                isInBackground: { UIApplication.shared.applicationState == .background },
                backgroundTimeRemaining: { UIApplication.shared.backgroundTimeRemaining },
                syncAfterLeaving: { SyncManager.syncAfterLeaving },
                beginBackgroundTask: { name, onExpire in
                    let identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
                        MainActor.assumeIsolated { onExpire() }
                    }
                    return identifier == .invalid ? StoreSuspension.invalidTask : identifier.rawValue
                },
                endBackgroundTask: { id in
                    guard id != StoreSuspension.invalidTask else { return }
                    UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: id))
                },
                observeNotifications: true
            )
            #else
            Environment(
                isInBackground: { false },
                backgroundTimeRemaining: { .infinity },
                syncAfterLeaving: { 0 },
                beginBackgroundTask: { _, _ in StoreSuspension.invalidTask },
                endBackgroundTask: { _ in },
                observeNotifications: false
            )
            #endif
        }
    }

    /// The signed-in client, whose databases these are.
    var client: () -> (any StorePausableClient)? = { nil }
    /// A call keeps the app running in the background, and its keys arrive
    /// through the databases.
    var keepsRunning: () -> Bool = { false }
    /// Returns true while an active system `BGTask` owns its own expiration handler.
    var hasExternalBackgroundAssertion: () -> Bool = { false }
    var hasPendingSends: () -> Bool = { false }
    /// Called immediately when entering background to cancel foreground-only work.
    var onEnterBackground: () -> Void = {}
    /// Stops `SyncService` and drains foreground store writers before `client.pause()`.
    var prepareToPause: (_ urgent: Bool) async -> Void = { _ in }
    /// Told after the databases open again (or when a pause is aborted on return),
    /// and whether the app is in the foreground.
    var didResume: (_ isForeground: Bool) -> Void = { _ in }

    private let env: Environment
    private var isBackground = false
    /// Work in the background that needs the databases, such as a reply
    /// typed into a notification or a scheduled background fetch.
    private var holds = 0
    var hasBackgroundWork: Bool { holds > 0 }
    var isPaused: Bool {
        guard let current = client() else { return confirmedPausedClient != nil }
        return confirmedPausedClient === current
    }
    var needsResumeOnForeground: Bool { owesResume }
    private var liveUntil: ContinuousClock.Instant?
    private var pausedClient: (any StorePausableClient)?
    /// Set only after `client.pause()` completes, cleared before `client.resume()` starts.
    private var confirmedPausedClient: (any StorePausableClient)?
    /// A pause failed in the background: what it stopped starts again once
    /// the app is in front, not in the background with nothing to run on.
    private var owesResume = false
    private var countdown: Task<Void, Never>?
    private var resuming: Task<Void, Never>?
    /// The last pause or resume, so the next one waits for it.
    private var last: Task<Void, Never>?
    private var pauseGeneration: UInt = 0
    private var urgentPauseInFlight = false
    private var backgroundTask = StoreSuspension.invalidTask

    private var observers: [NSObjectProtocol] = []

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    init(environment: Environment = .live) {
        self.env = environment
        self.isBackground = environment.isInBackground()
        #if os(iOS)
        if environment.observeNotifications {
            let center = NotificationCenter.default
            observers.append(center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleDidEnterBackground() }
            })
            observers.append(center.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleWillEnterForeground() }
            })
        }
        #endif
    }

    func handleDidEnterBackground() {
        enterBackground(fromNotification: true)
    }

    func handleWillEnterForeground() {
        enterForeground()
    }

    func handleBackgroundTaskExpiration() {
        expire()
    }

    /// Whether the databases may be used now, after opening them if need be.
    func ready() async -> Bool {
        guard !isBackground || holds > 0 || keepsRunning() else { return false }
        await resume()
        return pausedClient == nil
    }

    /// Runs `body` with the databases open, from a start in the background too.
    /// Waits for store teardown before returning when the last background hold ends.
    func withStores<Value>(_ body: () async throws -> Value) async rethrows -> Value {
        if env.isInBackground() { isBackground = true }
        holds += 1
        countdown?.cancel()
        countdown = nil
        if isBackground, !hasExternalBackgroundAssertion() {
            _ = beginBackgroundTask()
        }
        let entryGen = pauseGeneration
        await resume()
        // Nothing else tries again in the background, so do it here. Work on
        // databases that stay closed fails with an error of its own.
        for _ in 0..<5 where pausedClient != nil {
            guard !isBackground || pauseGeneration == entryGen else { break }
            try? await Task.sleep(for: .seconds(1))
            guard !isBackground || pauseGeneration == entryGen else { break }
            await resume()
        }
        do {
            let value = try await body()
            await releaseHold()
            return value
        } catch {
            await releaseHold()
            throw error
        }
    }

    private func releaseHold() async {
        holds = max(0, holds - 1)
        if env.isInBackground() { isBackground = true }
        guard holds == 0, isBackground else { return }
        if keepsRunning() {
            enterBackground(fromNotification: false)
        } else if let liveUntil, env.now() < liveUntil, backgroundTask != Self.invalidTask {
            enterBackground(fromNotification: false)
        } else {
            let task = backgroundTask
            await pause(force: false)
            endBackgroundTask(task)
        }
    }

    /// Call when a background keep-open condition (e.g. a CallKit call) ends.
    func noteKeepOpenEnded() {
        if env.isInBackground() { isBackground = true }
        guard isBackground, !keepsRunning(), !isPaused else { return }
        guard holds == 0 else {
            if !hasExternalBackgroundAssertion() {
                _ = beginBackgroundTask()
            }
            return
        }
        liveUntil = nil
        countdown?.cancel()
        countdown = nil
        enterBackground(fromNotification: false)
    }

    /// Forces store closure during OS task expiration even if a hold has not unwound yet.
    /// Returns true if stores are paused (or no client exists) before returning.
    @discardableResult
    func pauseForExpiration(timeout: Duration = .seconds(3.5)) async -> Bool {
        if env.isInBackground() { isBackground = true }
        guard isBackground, !keepsRunning() else { return isPaused || client() == nil }
        pauseGeneration &+= 1
        liveUntil = nil
        countdown?.cancel()
        countdown = nil
        resuming?.cancel()
        resuming = nil
        onEnterBackground()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let work = Task { @MainActor [weak self] in
            await self?.pause(force: true)
            continuation.yield(())
            continuation.finish()
        }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            continuation.finish()
        }
        // Run the wait in an unstructured task so an already-cancelled caller
        // still waits up to `timeout` for store closure.
        await Task { @MainActor in
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
        }.value
        timer.cancel()
        continuation.finish()
        _ = work
        return isPaused || client() == nil
    }

    private func enterBackground(fromNotification: Bool) {
        isBackground = true
        resuming?.cancel()
        resuming = nil
        if fromNotification {
            liveUntil = env.now() + .seconds(max(0, env.syncAfterLeaving()))
            onEnterBackground()
        }
        guard holds == 0 else {
            if !hasExternalBackgroundAssertion() {
                _ = beginBackgroundTask()
            }
            return
        }
        let task = beginBackgroundTask()
        countdown?.cancel()
        countdown = Task { @MainActor [weak self] in
            guard let self else { return }
            let tick = self.env.tickInterval
            let fallbackBase = ContinuousClock.now
            @MainActor func lowTime() -> Bool {
                let remaining = self.env.backgroundTimeRemaining()
                return remaining.isFinite && remaining <= self.env.closeMargin
            }
            while !Task.isCancelled, self.isBackground, self.holds == 0 {
                if self.keepsRunning() {
                    try? await Task.sleep(for: tick)
                    continue
                }
                if lowTime() { break }
                if let liveDeadline = self.liveUntil {
                    if self.env.now() < liveDeadline {
                        try? await Task.sleep(for: tick)
                        continue
                    }
                    let sendDeadline = liveDeadline + self.env.sendGrace
                    if self.hasPendingSends(), ContinuousClock.now < sendDeadline {
                        try? await Task.sleep(for: tick)
                        continue
                    }
                } else if self.hasPendingSends(), ContinuousClock.now < fallbackBase + self.env.sendGrace {
                    try? await Task.sleep(for: tick)
                    continue
                }
                break
            }
            guard !Task.isCancelled else { return }
            self.countdown = nil
            if self.isBackground, self.holds == 0, !self.keepsRunning() {
                await self.pause(force: false)
            }
            if self.holds == 0 {
                self.endBackgroundTask(task)
            }
        }
    }

    private func enterForeground() {
        isBackground = false
        liveUntil = nil
        countdown?.cancel()
        countdown = nil
        endBackgroundTask(backgroundTask)
        // One loop at a time, however often the app comes to the front.
        resuming?.cancel()
        resuming = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.resume()
            // Without its databases the client can do nothing, so keep at it,
            // waiting longer each time up to half a minute.
            var wait = 1.0
            while !Task.isCancelled, (self.pausedClient != nil || self.confirmedPausedClient != nil), !self.isBackground {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                await self.resume()
                wait = min(wait * 2, 30)
            }
        }
    }

    /// iOS is about to suspend the app, sooner than the grace allows.
    private func expire() {
        let task = backgroundTask
        liveUntil = nil
        countdown?.cancel()
        countdown = nil
        guard isBackground, !keepsRunning() else {
            endBackgroundTask(task)
            return
        }
        if holds > 0, hasExternalBackgroundAssertion() {
            // An active BGTask owns its own expiration handler and store closure.
            endBackgroundTask(task)
            return
        }
        onEnterBackground()
        Task { @MainActor [weak self] in
            await self?.pauseForExpiration(timeout: .seconds(3.5))
            self?.endBackgroundTask(task)
        }
    }

    private func pause(force: Bool) async {
        if force, let previous = last {
            let drained = await waitForTask(previous, timeout: env.urgentQueueWait)
            if !drained {
                guard !urgentPauseInFlight else { return }
                urgentPauseInFlight = true
                defer { urgentPauseInFlight = false }
                await performPause(force: true)
                return
            }
        }
        await run {
            await self.performPause(force: force)
        }
    }

    private func waitForTask(_ task: Task<Void, Never>, timeout: Duration) async -> Bool {
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let waiter = Task { @MainActor in
            await task.value
            continuation.yield(true)
            continuation.finish()
        }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            continuation.yield(false)
            continuation.finish()
        }
        let finished = await Task { @MainActor in
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() == true
        }.value
        timer.cancel()
        waiter.cancel()
        continuation.finish()
        return finished
    }

    private func performPause(force: Bool) async {
        guard isBackground, (force || holds == 0), !keepsRunning(),
              let client = client() else { return }
        if confirmedPausedClient === client { return }
        if !force, pausedClient === client { return }
        await prepareToPause(force)
        // Re-check after awaiting sync/writer shutdown: foreground return,
        // a new hold, a call, or sign-out may have happened meanwhile.
        guard let current = self.client(), current === client else { return }
        if confirmedPausedClient === client { return }
        if !force, pausedClient === client { return }
        guard isBackground else {
            owesResume = false
            didResume(true)
            return
        }
        guard (force || holds == 0), !keepsRunning() else {
            didResume(false)
            return
        }
        pausedClient = client
        let maxAttempts = force ? 2 : 3
        let retryDelay = force ? min(env.retryDelay, .milliseconds(50)) : env.retryDelay
        // Left open, the databases may cost the app its life once suspended.
        for attempt in 1...maxAttempts {
            do {
                try await client.pause()
                confirmedPausedClient = client
                owesResume = false
                return
            } catch {
                guard attempt < maxAttempts, isBackground, (force || holds == 0), !keepsRunning() else { break }
                try? await Task.sleep(for: retryDelay)
                guard isBackground, (force || holds == 0), !keepsRunning() else { break }
            }
        }
        // Still open: what was stopped for the pause starts again, in front.
        if pausedClient === client { pausedClient = nil }
        if confirmedPausedClient === client { confirmedPausedClient = nil }
        if isBackground {
            owesResume = true
        } else {
            didResume(true)
        }
    }

    private func resume() async {
        let requestedGen = pauseGeneration
        await run {
            guard self.pauseGeneration == requestedGen || !self.isBackground || self.keepsRunning() else {
                return
            }
            guard let client = self.pausedClient else {
                if self.owesResume, !self.isBackground {
                    self.owesResume = false
                    self.didResume(true)
                }
                if self.isBackground, self.holds == 0, self.keepsRunning(), self.countdown == nil {
                    self.enterBackground(fromNotification: false)
                }
                return
            }
            // Clear confirmed state before resuming so an urgent expiration
            // during resume never mistakes an in-flight resume for paused stores.
            if self.confirmedPausedClient === client {
                self.confirmedPausedClient = nil
            }
            // Signed out meanwhile: this client's databases stay closed.
            if let current = self.client(), current === client {
                do {
                    try await client.resume()
                } catch {
                    if self.pausedClient === client, self.pauseGeneration == requestedGen {
                        self.confirmedPausedClient = client
                    }
                    return
                }
            }
            self.pausedClient = nil
            self.confirmedPausedClient = nil
            self.owesResume = false
            if self.pauseGeneration != requestedGen, self.isBackground, !self.keepsRunning() {
                // An urgent expiration pause occurred while this resume was in flight.
                // Re-pause immediately even if a timed-out worker still holds a store hold.
                Task { @MainActor [weak self] in
                    await self?.pause(force: true)
                }
                return
            }
            self.didResume(!self.isBackground)
            if self.isBackground, self.holds == 0, self.keepsRunning(), self.countdown == nil {
                self.enterBackground(fromNotification: false)
            }
        }
    }

    /// One at a time, in the order asked for.
    private func run(_ body: @escaping @MainActor () async -> Void) async {
        let previous = last
        let task = Task { @MainActor in
            await previous?.value
            await body()
        }
        last = task
        await task.value
    }

    /// Goes on with the one there is, if any.
    private func beginBackgroundTask() -> Int {
        guard backgroundTask == Self.invalidTask else { return backgroundTask }
        backgroundTask = env.beginBackgroundTask("Close databases") { [weak self] in
            self?.expire()
        }
        return backgroundTask
    }

    /// Ends `task` unless it is over. A pause that finishes late, after the
    /// app came back and left again, must not end the one begun since.
    private func endBackgroundTask(_ task: Int) {
        guard task != Self.invalidTask, task == backgroundTask else { return }
        env.endBackgroundTask(task)
        backgroundTask = Self.invalidTask
    }
}
