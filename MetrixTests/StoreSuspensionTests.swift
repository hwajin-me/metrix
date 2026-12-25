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

import Foundation
import Testing

@testable import RelayKit

private final class FakeStoreClient: StorePausableClient, @unchecked Sendable {
    let lock = NSLock()
    var pauseFailuresRemaining = 0
    var resumeFailuresRemaining = 0
    var pauseEvents: [String] = []
    var onPause: (@MainActor () async -> Void)?
    var onResume: (@MainActor () async -> Void)?
    var eventSink: (@MainActor (String) -> Void)?

    func pause() async throws {
        await eventSink?("client.pause")
        if let onPause { await onPause() }
        let shouldFail = lock.withLock { () -> Bool in
            pauseEvents.append("pause")
            guard pauseFailuresRemaining > 0 else { return false }
            pauseFailuresRemaining -= 1
            return true
        }
        if shouldFail { throw FakeError.pauseFailed }
    }

    func resume() async throws {
        await eventSink?("client.resume")
        if let onResume { await onResume() }
        let shouldFail = lock.withLock { () -> Bool in
            pauseEvents.append("resume")
            guard resumeFailuresRemaining > 0 else { return false }
            resumeFailuresRemaining -= 1
            return true
        }
        if shouldFail { throw FakeError.resumeFailed }
    }

    var pauseCount: Int { lock.withLock { pauseEvents.filter { $0 == "pause" }.count } }
    var resumeCount: Int { lock.withLock { pauseEvents.filter { $0 == "resume" }.count } }

    enum FakeError: Error { case pauseFailed, resumeFailed, bodyFailed }
}

@MainActor
private final class FakeSuspendEnv {
    var inBackground = false
    var remaining: TimeInterval = 30
    var syncAfterLeaving = 20
    var nextTaskID = 1
    var activeTasks: Set<Int> = []
    var onExpire: (@MainActor () -> Void)?
    /// Stands still when set, however long the test takes.
    var time: ContinuousClock.Instant?

    func makeEnvironment(
        closeMargin: TimeInterval = 6.0,
        tickInterval: Duration = .milliseconds(15),
        retryDelay: Duration = .milliseconds(10),
        urgentQueueWait: Duration = .milliseconds(350),
        sendGrace: Duration = .seconds(5)
    ) -> StoreSuspension.Environment {
        StoreSuspension.Environment(
            isInBackground: { [self] in self.inBackground },
            backgroundTimeRemaining: { [self] in self.remaining },
            syncAfterLeaving: { [self] in self.syncAfterLeaving },
            beginBackgroundTask: { [self] _, expire in
                let id = self.nextTaskID
                self.nextTaskID += 1
                self.activeTasks.insert(id)
                self.onExpire = expire
                return id
            },
            endBackgroundTask: { [self] id in
                self.activeTasks.remove(id)
            },
            closeMargin: closeMargin,
            tickInterval: tickInterval,
            retryDelay: retryDelay,
            urgentQueueWait: urgentQueueWait,
            sendGrace: sendGrace,
            observeNotifications: false,
            now: { [self] in self.time ?? .now }
        )
    }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
struct StoreSuspensionTests {
    @Test(.timeLimit(.minutes(1)))
    func countdownPausesEarlyWhenBackgroundTimeIsLow() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 20
        env.remaining = 5.0
        let client = FakeStoreClient()
        let suspension = StoreSuspension(environment: env.makeEnvironment(sendGrace: .seconds(20)))
        suspension.client = { client }
        suspension.hasPendingSends = { true }

        env.inBackground = true
        suspension.handleDidEnterBackground()

        #expect(await waitUntil { suspension.isPaused })
        #expect(client.pauseCount == 1)
        #expect(await waitUntil { env.activeTasks.isEmpty })
    }

    @Test(.timeLimit(.minutes(1)))
    func prepareToPauseCompletesStrictlyBeforeClientPause() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 0
        env.remaining = 2.0
        let client = FakeStoreClient()
        var events: [String] = []
        client.eventSink = { events.append($0) }

        let suspension = StoreSuspension(environment: env.makeEnvironment(sendGrace: .zero))
        suspension.client = { client }
        suspension.prepareToPause = { _ in
            events.append("prepare.start")
            try? await Task.sleep(for: .milliseconds(25))
            events.append("prepare.end")
        }

        env.inBackground = true
        suspension.handleDidEnterBackground()

        #expect(await waitUntil { suspension.isPaused })
        #expect(events == ["prepare.start", "prepare.end", "client.pause"])
    }

    @Test(.timeLimit(.minutes(1)))
    func coldLaunchInBackgroundPausesBeforeWithStoresReturns() async {
        let env = FakeSuspendEnv()
        env.inBackground = true
        let client = FakeStoreClient()
        let suspension = StoreSuspension(environment: env.makeEnvironment())
        suspension.client = { client }

        let result = await suspension.withStores { 42 }
        #expect(result == 42)
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 1)

        // Foreground resume, then test throwing body also pauses before rethrowing.
        env.inBackground = false
        suspension.handleWillEnterForeground()
        #expect(await waitUntil { !suspension.isPaused })

        env.inBackground = true
        do {
            try await suspension.withStores { throw FakeStoreClient.FakeError.bodyFailed }
            Issue.record("Expected bodyFailed to be rethrown")
        } catch FakeStoreClient.FakeError.bodyFailed {
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func pauseForExpirationBypassesHoldAndResumesOnForeground() async {
        let env = FakeSuspendEnv()
        env.inBackground = true
        let client = FakeStoreClient()
        var resumedForeground = 0
        let suspension = StoreSuspension(environment: env.makeEnvironment())
        suspension.client = { client }
        suspension.didResume = { isForeground in
            if isForeground { resumedForeground += 1 }
        }

        let holdReady = AsyncStream<Void>.makeStream()
        var holdIter = holdReady.stream.makeAsyncIterator()
        let releaseHold = AsyncStream<Void>.makeStream()

        let holder = Task { @MainActor in
            await suspension.withStores {
                holdReady.continuation.yield(())
                for await _ in releaseHold.stream { break }
            }
        }
        _ = await holdIter.next()
        #expect(suspension.hasBackgroundWork)

        await suspension.pauseForExpiration(timeout: .seconds(2))
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 1)

        releaseHold.continuation.finish()
        await holder.value
        #expect(client.pauseCount == 1)

        env.inBackground = false
        suspension.handleWillEnterForeground()
        #expect(await waitUntil { !suspension.isPaused && resumedForeground == 1 })
        #expect(client.resumeCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func returningToForegroundDuringPrepareAbortsPauseAndResumes() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 0
        env.remaining = 2.0
        let client = FakeStoreClient()
        var resumedForeground = 0

        let prepareStarted = AsyncStream<Void>.makeStream()
        var startedIter = prepareStarted.stream.makeAsyncIterator()
        let prepareGate = AsyncStream<Void>.makeStream()

        let suspension = StoreSuspension(environment: env.makeEnvironment(sendGrace: .zero))
        suspension.client = { client }
        suspension.prepareToPause = { _ in
            prepareStarted.continuation.yield(())
            for await _ in prepareGate.stream { break }
        }
        suspension.didResume = { isForeground in
            if isForeground { resumedForeground += 1 }
        }

        env.inBackground = true
        suspension.handleDidEnterBackground()
        _ = await startedIter.next()

        env.inBackground = false
        suspension.handleWillEnterForeground()
        prepareGate.continuation.finish()

        #expect(await waitUntil { resumedForeground >= 1 })
        #expect(!suspension.isPaused)
        #expect(client.pauseCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func pauseRetriesTransientFailureAndTracksPersistentFailure() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 0
        env.remaining = 2.0
        let client = FakeStoreClient()
        client.pauseFailuresRemaining = 2

        let suspension = StoreSuspension(environment: env.makeEnvironment(sendGrace: .zero))
        suspension.client = { client }
        env.inBackground = true
        suspension.handleDidEnterBackground()

        #expect(await waitUntil { suspension.isPaused })
        #expect(client.pauseCount == 3)
        #expect(!suspension.needsResumeOnForeground)

        // Foreground, then force persistent failure (all 3 attempts fail).
        env.inBackground = false
        suspension.handleWillEnterForeground()
        #expect(await waitUntil { !suspension.isPaused })

        var resumedForeground = 0
        suspension.didResume = { if $0 { resumedForeground += 1 } }
        client.pauseFailuresRemaining = 3
        env.inBackground = true
        suspension.handleDidEnterBackground()

        #expect(await waitUntil { suspension.needsResumeOnForeground })
        #expect(!suspension.isPaused)

        env.inBackground = false
        suspension.handleWillEnterForeground()
        #expect(await waitUntil { !suspension.needsResumeOnForeground && resumedForeground == 1 })
    }

    @Test(.timeLimit(.minutes(1)))
    func keepsRunningHoldsOpenUntilNoteKeepOpenEnded() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 0
        env.remaining = 2.0
        let client = FakeStoreClient()
        var callActive = true

        let suspension = StoreSuspension(environment: env.makeEnvironment(sendGrace: .zero))
        suspension.client = { client }
        suspension.keepsRunning = { callActive }

        env.inBackground = true
        suspension.handleDidEnterBackground()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(!suspension.isPaused)
        #expect(client.pauseCount == 0)

        callActive = false
        suspension.noteKeepOpenEnded()
        #expect(await waitUntil { suspension.isPaused })
        #expect(client.pauseCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func withStoresDefersInsideActiveLiveWindowAndPausesAfterExpiry() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 20
        env.remaining = 30
        let start = ContinuousClock.now
        env.time = start
        let client = FakeStoreClient()
        let suspension = StoreSuspension(environment: env.makeEnvironment(sendGrace: .zero))
        suspension.client = { client }

        env.inBackground = true
        suspension.handleDidEnterBackground()
        // Inside liveUntil window with active backgroundTask: should NOT pause yet.
        await suspension.withStores {}
        #expect(!suspension.isPaused)
        #expect(client.pauseCount == 0)

        // liveUntil passes, and the countdown pauses by itself.
        env.time = start + .seconds(21)
        #expect(await waitUntil(timeout: .seconds(30)) { suspension.isPaused })
        #expect(client.pauseCount == 1)

        // After liveUntil has expired, a background hold pauses immediately on exit.
        await suspension.withStores {}
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func syncManagerStopForSuspensionSuppressesRetries() async {
        let monitor = NetworkMonitor(monitorsPath: false)
        let manager = SyncManager(networkMonitor: monitor, activityLog: ActivityLog())
        var restoreAttempts = 0
        manager.onPendingOnlineRestore = { restoreAttempts += 1 }

        manager.enterPendingOnlineRestore()
        await manager.stopForSuspension(timeout: .milliseconds(200))
        #expect(manager.suspended)

        manager.retryNow()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(restoreAttempts == 0)

        await manager.stop()
        monitor.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func expireWithStalledUnbackedHoldForcesPauseBeforeEndingTask() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 10
        env.remaining = 30
        let client = FakeStoreClient()
        let suspension = StoreSuspension(environment: env.makeEnvironment())
        suspension.client = { client }
        suspension.hasExternalBackgroundAssertion = { false }

        env.inBackground = true
        suspension.handleDidEnterBackground()
        #expect(env.activeTasks.count == 1)

        let holdReady = AsyncStream<Void>.makeStream()
        var holdIter = holdReady.stream.makeAsyncIterator()
        let release = AsyncStream<Void>.makeStream()

        let holder = Task { @MainActor in
            await suspension.withStores {
                holdReady.continuation.yield(())
                for await _ in release.stream { break }
            }
        }
        _ = await holdIter.next()
        #expect(suspension.hasBackgroundWork)

        // Note: handleDidEnterBackground started a task; re-enter countdown state after hold releases or simulate expire directly.
        suspension.handleBackgroundTaskExpiration()
        #expect(await waitUntil { suspension.isPaused })
        #expect(client.pauseCount == 1)
        #expect(await waitUntil { env.activeTasks.isEmpty })

        release.continuation.finish()
        await holder.value
    }

    @Test(.timeLimit(.minutes(1)))
    func expireWithActiveExternalBGTaskLeavesStoresOpen() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 10
        env.remaining = 30
        let client = FakeStoreClient()
        let suspension = StoreSuspension(environment: env.makeEnvironment())
        suspension.client = { client }
        suspension.hasExternalBackgroundAssertion = { true }

        env.inBackground = true
        suspension.handleDidEnterBackground()
        #expect(env.activeTasks.count == 1)

        let holdReady = AsyncStream<Void>.makeStream()
        var holdIter = holdReady.stream.makeAsyncIterator()
        let release = AsyncStream<Void>.makeStream()

        let holder = Task { @MainActor in
            await suspension.withStores {
                holdReady.continuation.yield(())
                for await _ in release.stream { break }
            }
        }
        _ = await holdIter.next()

        suspension.handleBackgroundTaskExpiration()
        #expect(await waitUntil { env.activeTasks.isEmpty })
        #expect(!suspension.isPaused)
        #expect(client.pauseCount == 0)

        release.continuation.finish()
        await holder.value
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func syncBeforeWithDrainWaitsForWorkerCleanupOnTimeout() async {
        var cleanedUp = false
        let success = await BackgroundFetchPolicy.syncBefore(.now + .milliseconds(30), drain: .milliseconds(500)) {
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                try? await Task.sleep(for: .milliseconds(40))
                cleanedUp = true
                return false
            }
            return true
        }
        #expect(!success)
        #expect(cleanedUp)
    }

    @Test(.timeLimit(.minutes(1)))
    func syncManagerWakeBeforeEventLoopIsPreserved() async {
        let monitor = NetworkMonitor(monitorsPath: false)
        let manager = SyncManager(networkMonitor: monitor, activityLog: ActivityLog())
        var restoreAttempts = 0
        let (events, continuation) = AsyncStream<Int>.makeStream()
        var iterator = events.makeAsyncIterator()
        manager.onPendingOnlineRestore = {
            restoreAttempts += 1
            continuation.yield(restoreAttempts)
        }

        await manager.stopForSuspension(timeout: .milliseconds(200))
        #expect(manager.suspended)

        // No event loop exists yet: wake intent must survive until loop starts.
        manager.wake()
        #expect(!manager.suspended)

        manager.enterPendingOnlineRestore()
        let received = await iterator.next(isolation: MainActor.shared)
        #expect(received == 1)
        #expect(restoreAttempts == 1)

        await manager.stop()
        monitor.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func syncManagerStopForSuspensionSetsSuspendedAndBumpsGeneration() async {
        let monitor = NetworkMonitor(monitorsPath: false)
        let manager = SyncManager(networkMonitor: monitor, activityLog: ActivityLog())
        let before = manager.suspensionGeneration
        await manager.stopForSuspension(timeout: .milliseconds(150))
        #expect(manager.suspended)
        #expect(manager.suspensionGeneration == before &+ 1)

        await manager.stop()
        #expect(manager.suspensionGeneration == before &+ 2)
        monitor.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func pauseForExpirationPreemptsStalledResumeTask() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 0
        env.remaining = 2.0
        let client = FakeStoreClient()
        let resumeStarted = AsyncStream<Void>.makeStream()
        var startedIter = resumeStarted.stream.makeAsyncIterator()
        let resumeGate = AsyncStream<Void>.makeStream()
        client.onResume = {
            resumeStarted.continuation.yield(())
            for await _ in resumeGate.stream { break }
        }

        let suspension = StoreSuspension(environment: env.makeEnvironment(urgentQueueWait: .milliseconds(30), sendGrace: .zero))
        suspension.client = { client }

        // Pause first so there is a paused client to resume.
        env.inBackground = true
        suspension.handleDidEnterBackground()
        #expect(await waitUntil { suspension.isPaused })

        // Start a foreground resume that stalls inside client.resume().
        env.inBackground = false
        suspension.handleWillEnterForeground()
        _ = await startedIter.next()

        // Re-enter background and trigger urgent expiration while resume is still stalled.
        env.inBackground = true
        let closed = await suspension.pauseForExpiration(timeout: .seconds(1))
        #expect(closed)
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 2)

        // When the stalled resume finally returns in background, stores must re-pause.
        resumeGate.continuation.finish()
        #expect(await waitUntil { suspension.isPaused && client.pauseCount >= 3 })
    }

    @Test(.timeLimit(.minutes(1)))
    func lateResumeWithActiveHoldAfterExpirationRepauses() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 0
        env.remaining = 2.0
        let client = FakeStoreClient()
        let resumeStarted = AsyncStream<Void>.makeStream()
        var startedIter = resumeStarted.stream.makeAsyncIterator()
        let resumeGate = AsyncStream<Void>.makeStream()
        client.onResume = {
            resumeStarted.continuation.yield(())
            for await _ in resumeGate.stream { break }
        }

        let holdRelease = AsyncStream<Void>.makeStream()
        let suspension = StoreSuspension(environment: env.makeEnvironment(urgentQueueWait: .milliseconds(30), sendGrace: .zero))
        suspension.client = { client }

        // Pause first so the subsequent withStores call must resume.
        env.inBackground = true
        suspension.handleDidEnterBackground()
        #expect(await waitUntil { suspension.isPaused })

        let holder = Task { @MainActor in
            await suspension.withStores {
                for await _ in holdRelease.stream { break }
            }
        }
        _ = await startedIter.next()
        #expect(suspension.hasBackgroundWork)

        // Fire urgent expiration while the hold's resume is stalled.
        let closed = await suspension.pauseForExpiration(timeout: .seconds(1))
        #expect(closed)
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 2)

        // Unblock resume while the hold is STILL active in background: must re-pause immediately.
        resumeGate.continuation.finish()
        #expect(await waitUntil { suspension.isPaused && client.pauseCount >= 3 })
        #expect(suspension.hasBackgroundWork)

        holdRelease.continuation.finish()
        await holder.value
        #expect(suspension.isPaused)
    }

    @Test(.timeLimit(.minutes(1)))
    func lateWorkerInsideNestedWithStoresPausesOnDelayedExit() async {
        let env = FakeSuspendEnv()
        env.inBackground = true
        let firstClient = FakeStoreClient()
        let secondClient = FakeStoreClient()
        var currentClient: FakeStoreClient = firstClient

        let suspension = StoreSuspension(environment: env.makeEnvironment(sendGrace: .zero))
        suspension.client = { currentClient }

        let innerStarted = AsyncStream<Void>.makeStream()
        let innerRelease = AsyncStream<Void>.makeStream()
        var innerTask: Task<Void, Never>?

        // Simulate refreshFromPush: outer withStores starts inner worker with its own withStores.
        await suspension.withStores {
            innerTask = Task { @MainActor in
                await suspension.withStores {
                    innerStarted.continuation.yield(())
                    for await _ in innerRelease.stream { break }
                    // Late worker replaces client after outer exited and paused firstClient.
                    currentClient = secondClient
                }
            }
            for await _ in innerStarted.stream { break }
        }

        // Outer exited while inner still held; forced expiration pauses firstClient.
        let pausedFirst = await suspension.pauseForExpiration(timeout: .seconds(1))
        #expect(pausedFirst)
        #expect(firstClient.pauseCount == 1)

        // Now inner replaces client and exits; its releaseHold must pause secondClient.
        innerRelease.continuation.finish()
        await innerTask?.value
        #expect(suspension.isPaused)
        #expect(secondClient.pauseCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func queuedResumeBeforeExpirationDoesNotReopenStores() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 0
        env.remaining = 2.0
        let client = FakeStoreClient()

        let prepareStarted = AsyncStream<Void>.makeStream()
        let prepareGate = AsyncStream<Void>.makeStream()
        let suspension = StoreSuspension(environment: env.makeEnvironment(urgentQueueWait: .milliseconds(30), sendGrace: .zero))
        suspension.client = { client }
        suspension.prepareToPause = { urgent in
            guard !urgent else { return }
            prepareStarted.continuation.yield(())
            for await _ in prepareGate.stream { break }
        }

        // Start a normal background pause and stall it inside prepareToPause.
        env.inBackground = true
        suspension.handleDidEnterBackground()
        for await _ in prepareStarted.stream { break }

        // Queue a withStores resume behind the stalled normal pause.
        let holdRelease = AsyncStream<Void>.makeStream()
        let holder = Task { @MainActor in
            await suspension.withStores {
                for await _ in holdRelease.stream { break }
            }
        }
        #expect(await waitUntil { suspension.hasBackgroundWork })

        // Trigger urgent expiration while normal pause is stalled and resume is queued.
        let closed = await suspension.pauseForExpiration(timeout: .seconds(1))
        #expect(closed)
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 1)

        // Unblock the stalled normal pause: the queued resume must NOT reopen stores.
        prepareGate.continuation.finish()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(client.resumeCount == 0)
        #expect(suspension.isPaused)

        holdRelease.continuation.finish()
        await holder.value
        #expect(client.resumeCount == 0)
        #expect(suspension.isPaused)
    }

    @Test(.timeLimit(.minutes(1)))
    func syncManagerStartInitialSyncSuspendsDrainsAndPreservesWake() async {
        let monitor = NetworkMonitor(monitorsPath: false)
        let manager = SyncManager(networkMonitor: monitor, activityLog: ActivityLog())
        let buildStarted = AsyncStream<Void>.makeStream()
        var startedIter = buildStarted.stream.makeAsyncIterator()
        var buildCleanedUp = false

        let startTask = Task { @MainActor in
            try await manager.startInitialSync {
                buildStarted.continuation.yield(())
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    try? await Task.sleep(for: .milliseconds(40))
                    buildCleanedUp = true
                    throw error
                }
            }
        }
        _ = await startedIter.next()

        // Suspension cancels and drains the in-flight initial build before returning.
        await manager.stopForSuspension(timeout: .seconds(1))
        #expect(buildCleanedUp)
        #expect(manager.suspended)

        // A wake arriving before the event loop finishes starting must be preserved.
        manager.wake()
        #expect(!manager.suspended)

        let outcome = try? await startTask.value
        #expect(outcome == .suspended)
        #expect(manager.isSleeping)
        #expect(manager.isEventLoopRunning)

        await manager.stop()
        monitor.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func unbackedHoldActiveAtBackgroundEntryAcquiresAssertionAndPausesOnExpire() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 10
        env.remaining = 30
        let client = FakeStoreClient()
        let suspension = StoreSuspension(environment: env.makeEnvironment())
        suspension.client = { client }
        suspension.hasExternalBackgroundAssertion = { false }

        let holdReady = AsyncStream<Void>.makeStream()
        var holdIter = holdReady.stream.makeAsyncIterator()
        let release = AsyncStream<Void>.makeStream()

        // Hold starts in foreground (no OS assertion yet).
        let holder = Task { @MainActor in
            await suspension.withStores {
                holdReady.continuation.yield(())
                for await _ in release.stream { break }
            }
        }
        _ = await holdIter.next()
        #expect(await waitUntil { env.activeTasks.isEmpty })

        // Entering background with an unbacked hold must begin a background task.
        env.inBackground = true
        suspension.handleDidEnterBackground()
        #expect(env.activeTasks.count == 1)

        // Expiring that task forces store closure before ending the assertion.
        suspension.handleBackgroundTaskExpiration()
        #expect(await waitUntil { suspension.isPaused && env.activeTasks.isEmpty })
        #expect(client.pauseCount == 1)

        release.continuation.finish()
        await holder.value
        #expect(client.pauseCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func externalBGTaskHoldDefersPauseUntilHoldExits() async {
        let env = FakeSuspendEnv()
        env.syncAfterLeaving = 10
        env.remaining = 30
        let client = FakeStoreClient()
        let suspension = StoreSuspension(environment: env.makeEnvironment())
        suspension.client = { client }
        suspension.hasExternalBackgroundAssertion = { true }

        let holdReady = AsyncStream<Void>.makeStream()
        var holdIter = holdReady.stream.makeAsyncIterator()
        let release = AsyncStream<Void>.makeStream()

        let holder = Task { @MainActor in
            await suspension.withStores {
                holdReady.continuation.yield(())
                for await _ in release.stream { break }
            }
        }
        _ = await holdIter.next()

        env.inBackground = true
        suspension.handleDidEnterBackground()
        #expect(await waitUntil { env.activeTasks.isEmpty })

        suspension.handleBackgroundTaskExpiration()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!suspension.isPaused)
        #expect(client.pauseCount == 0)

        release.continuation.finish()
        await holder.value
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func continuedBackgroundWatchClearsOnForegroundAndRespectsGeneration() async {
        let watch = ContinuedBackgroundWatch()
        var fired = 0
        var inBackground = false

        watch.arm(
            delay: .milliseconds(25),
            shouldCancel: { inBackground },
            onTimeout: { fired += 1 }
        )
        #expect(watch.isArmed)

        // Waking in foreground must clear the armed task without firing.
        #expect(await waitUntil { !watch.isArmed })
        #expect(fired == 0)

        // Re-arm for a second background entry; cancel before timeout (foreground return).
        inBackground = true
        watch.arm(
            delay: .milliseconds(40),
            shouldCancel: { inBackground },
            onTimeout: { fired += 1 }
        )
        #expect(watch.isArmed)
        watch.cancel()
        #expect(!watch.isArmed)

        // Arm a third generation and confirm the old cancelled one never clears or fires it.
        watch.arm(
            delay: .milliseconds(50),
            shouldCancel: { inBackground },
            onTimeout: { fired += 1 }
        )
        #expect(await waitUntil { !watch.isArmed })
        #expect(fired == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func runBeforeDrainsEvenWhenParentTaskIsCancelled() async {
        let started = AsyncStream<Void>.makeStream()
        var startedIter = started.stream.makeAsyncIterator()
        var cleanedUp = false

        var outcome: BackgroundFetchPolicy.SyncOutcome?
        let parent = Task { @MainActor in
            outcome = await BackgroundFetchPolicy.runBefore(.now + .seconds(5), drain: .milliseconds(500)) {
                started.continuation.yield(())
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    try? await Task.sleep(for: .milliseconds(50))
                    cleanedUp = true
                    return false
                }
                return true
            }
        }
        _ = await startedIter.next()
        parent.cancel()
        await parent.value

        #expect(cleanedUp)
        #expect(outcome?.succeeded == false)
        #expect(outcome?.workerUnwound == true)
        #expect(outcome?.lingeringWorker == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func runBeforeReportsLingeringWorkerWhenDrainExpires() async {
        let release = AsyncStream<Void>.makeStream()
        let outcome = await BackgroundFetchPolicy.runBefore(.now + .milliseconds(25), drain: .milliseconds(40)) {
            // An AsyncStream ends on cancellation; the unstructured task does
            // not, so this worker really does outlast the drain.
            await Task { for await _ in release.stream { break } }.value
            return false
        }
        #expect(!outcome.succeeded)
        #expect(!outcome.workerUnwound)
        #expect(outcome.lingeringWorker != nil)

        release.continuation.finish()
        await outcome.lingeringWorker?.value
    }

    @Test(.timeLimit(.minutes(1)))
    func pauseForExpirationStillClosesStoresWhenCallerIsCancelled() async {
        let env = FakeSuspendEnv()
        env.inBackground = true
        let client = FakeStoreClient()
        let suspension = StoreSuspension(environment: env.makeEnvironment(sendGrace: .zero))
        suspension.client = { client }

        let parent = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await suspension.pauseForExpiration(timeout: .seconds(1))
        }
        let closed = await parent.value
        #expect(closed)
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFetchStoppedByTheSystemIsNoFailure() async {
        let slot = MatrixService.ManagedFetchSlot()
        var retry = MatrixService.HistoryRetry()
        func run(unasked: Bool) async {
            slot.begin(status: "", background: false, unasked: unasked, operation: { _ in
                while !Task.isCancelled { try? await Task.sleep(for: .seconds(60)) }
                return false
            }, onComplete: { success in
                retry.ended(success: success, interrupted: slot.takeInterruption(), took: .seconds(5), changed: false)
                return success
            })
        }
        // Low Data Mode, or heat: it goes on as soon as it may.
        await run(unasked: true)
        let held = slot.task
        slot.interrupt(onlyUnasked: true)
        _ = await held?.value
        #expect(retry.after == nil && retry.failures == 0)
        // Stopped otherwise, it counts.
        await run(unasked: true)
        let stopped = slot.task
        slot.cancel()
        _ = await stopped?.value
        #expect(retry.after != nil && retry.failures == 1)
    }

    @Test
    func aFetchSomebodyJoinsIsTheirs() async {
        let slot = MatrixService.ManagedFetchSlot()
        slot.begin(status: "", background: false, unasked: true, operation: { _ in !Task.isCancelled }, onComplete: { $0 })
        slot.ask(orStart: {})
        // Low Data Mode begins.
        slot.interrupt(onlyUnasked: true)
        #expect(await slot.task?.value == true)
    }

    /// Low Data Mode began, or Stop was pressed, and then "Fetch All".
    @Test
    func aFetchAskedForWhileAStoppedOneEndsBeginsAfterIt() async {
        let slot = MatrixService.ManagedFetchSlot()
        var started = 0
        func run(unasked: Bool) {
            slot.begin(status: "", background: false, unasked: unasked, operation: { _ in
                started += 1
                while !Task.isCancelled { try? await Task.sleep(for: .seconds(60)) }
                return false
            }, onComplete: { $0 })
        }
        run(unasked: true)
        let first = slot.task
        slot.interrupt(onlyUnasked: true)
        slot.ask { run(unasked: false) }
        _ = await first?.value
        let second = slot.task
        #expect(second != nil && second != first)
        // Stopped by hand, it does not come back.
        slot.ask { run(unasked: false) }
        slot.cancel()
        slot.ask { run(unasked: false) }
        slot.cancel()
        _ = await second?.value
        #expect(slot.task == nil && started <= 2)
    }

    /// Nothing asked for in the app begins while its stores are paused.
    @Test(arguments: [true, false], [true, false])
    func whatWasAskedForIsForgottenInTheBackground(isBackground: Bool, isSuspending: Bool) async {
        let slot = MatrixService.ManagedFetchSlot()
        var started = 0
        slot.begin(status: "", background: isBackground, operation: { _ in
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(60)) }
            return false
        }, onComplete: { $0 })
        let work = slot.task
        slot.cancel()
        slot.ask { started += 1 }
        if isSuspending { slot.stopForSuspension() } else { slot.enterBackground() }
        _ = await work?.value
        #expect(started == 0 && slot.task == nil)
    }

    @Test
    func managedFetchSlotIgnoresStaleCompletionAndStatusUpdates() async {
        let slot = MatrixService.ManagedFetchSlot()
        let firstGate = AsyncStream<Void>.makeStream()
        let secondGate = AsyncStream<Void>.makeStream()
        var firstCompleted = false
        var secondCompleted = false

        let firstGen = slot.begin(
            status: "First",
            background: true,
            operation: { _ in
                for await _ in firstGate.stream { break }
                return true
            },
            onComplete: { _ in
                firstCompleted = true
                return true
            }
        )
        let firstTask = slot.task

        // Session change resets the slot and starts a second fetch before the first unwinds.
        slot.reset()
        let secondGen = slot.begin(
            status: "Second",
            background: false,
            operation: { _ in
                for await _ in secondGate.stream { break }
                return true
            },
            onComplete: { _ in
                secondCompleted = true
                return true
            }
        )
        let secondTask = slot.task
        #expect(secondGen != firstGen)

        // Stale updates and completion from fetch #1 must not clobber fetch #2.
        slot.updateStatus("Stale", for: firstGen)
        #expect(slot.status == "Second")
        #expect(!slot.isCurrent(firstGen))
        #expect(slot.isCurrent(secondGen))

        firstGate.continuation.finish()
        let firstResult = await firstTask?.value
        #expect(firstResult == false)
        #expect(!firstCompleted)
        #expect(slot.task != nil)
        #expect(slot.status == "Second")
        #expect(slot.isBackground == false)

        secondGate.continuation.finish()
        let secondResult = await secondTask?.value
        #expect(secondResult == true)
        #expect(secondCompleted)
        #expect(slot.task == nil)
        #expect(slot.status == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func drainBeforePauseWaitsForTasksAndBoundsHungWork() async {
        var prepDone = false
        var managedDone = false
        let prep = Task<Void, Never> {
            try? await Task.sleep(for: .milliseconds(30))
            prepDone = true
        }
        let managed = Task<Bool, Never> {
            try? await Task.sleep(for: .milliseconds(40))
            managedDone = true
            return false
        }
        await MatrixService.drainBeforePause(tasks: [prep], managed: managed, timeout: .milliseconds(500))
        #expect(prepDone)
        #expect(managedDone)

        let release = AsyncStream<Void>.makeStream()
        let hung = Task<Bool, Never> {
            for await _ in release.stream { break }
            return false
        }
        let started = ContinuousClock.now
        await MatrixService.drainBeforePause(tasks: [], managed: hung, timeout: .milliseconds(60))
        #expect(ContinuousClock.now - started < .milliseconds(500))
        release.continuation.finish()
        _ = await hung.value
    }

    @Test(.timeLimit(.minutes(1)))
    func stopForSuspensionDoesNotDeadlockWhenRebuildAwaitsStoresReady() async {
        let monitor = NetworkMonitor(monitorsPath: false)
        let manager = SyncManager(networkMonitor: monitor, activityLog: ActivityLog())
        let storesReadyStarted = AsyncStream<Void>.makeStream()
        var startedIter = storesReadyStarted.stream.makeAsyncIterator()
        let storesReadyGate = AsyncStream<Bool>.makeStream()

        manager.storesReady = {
            storesReadyStarted.continuation.yield(())
            for await ready in storesReadyGate.stream { return ready }
            return false
        }
        manager.runRebuildTask {
            _ = await manager.awaitStoresReadyForRebuild()
        }
        _ = await startedIter.next()

        let started = ContinuousClock.now
        await manager.stopForSuspension(timeout: .seconds(1))
        let elapsed = ContinuousClock.now - started
        #expect(manager.suspended)
        // Must skip awaiting rebuildTask while it is blocked in storesReady?().
        #expect(elapsed < .milliseconds(400))

        storesReadyGate.continuation.yield(false)
        storesReadyGate.continuation.finish()
        await manager.stop()
        monitor.stop()
    }
}
