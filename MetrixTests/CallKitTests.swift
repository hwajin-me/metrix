import Foundation
import Testing
@testable import Metrix
@testable import RelayKit

@MainActor
struct CallKitTests {
    @Test(arguments: [false, true])
    func beginReportsRequestedCallMode(video: Bool) {
        let manager = CallManager()
        var reportedRoom: String?
        var reportedVideo: Bool?
        manager.onBeginCall = { roomId, video in
            reportedRoom = roomId
            reportedVideo = video
        }

        #expect(manager.begin(roomId: "room", video: video) != nil)
        #expect(reportedRoom == "room")
        #expect(reportedVideo == video)
    }

    @Test func hangupCancelsRingingAndDeclineObserver() async {
        let manager = CallManager()
        let attempt = manager.begin(roomId: "first")
        manager.isRinging = true
        let ring = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        let decline = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        manager.ringTask = ring
        manager.declineTask = decline
        await manager.endCall()
        #expect(!manager.isRinging)
        #expect(ring.isCancelled && decline.isCancelled)
        #expect(manager.ringTask == nil && manager.declineTask == nil)
        #expect(manager.begin(roomId: "second") != nil)
        if let attempt { await manager.endCall(ifCurrent: attempt) }
        #expect(manager.callRoomId == "second")
        await manager.endCall()
    }

    @Test func whyACallEndedIsToldOnce() async {
        let manager = CallManager()
        var told: [String] = []
        manager.onUnexpectedEnd = { told.append($0) }
        _ = manager.begin(roomId: "room")
        let model = PreviewCallViewModel()
        manager.activeCallViewModel = model
        await manager.endCall()
        #expect(told.isEmpty)

        _ = manager.begin(roomId: "room")
        model.endReason = "You are no longer in this room."
        manager.activeCallViewModel = model
        // The view and CallKit both end it.
        async let first: Void = manager.endCall()
        async let second: Void = manager.endCall()
        _ = await (first, second)
        #expect(told == ["You are no longer in this room."])
    }

    @Test func teardownCallbackWaitsForEndingCall() async {
        let manager = CallManager()
        _ = manager.begin(roomId: "room")
        var restoration: Task<Void, Never>?
        manager.onEndCall = {
            let attempt = manager.callAttempt
            restoration = Task { @MainActor in
                await manager.endCall(ifCurrent: attempt)
                #expect(!manager.isBusy)
                #expect(manager.callRoomId == nil)
            }
        }
        await manager.endCall()
        await restoration?.value
        #expect(manager.begin(roomId: "next") != nil)
        await manager.endCall(ifCurrent: manager.callAttempt - 2)
        #expect(manager.isBusy)
    }

    @Test func ownMembershipMustDisappearBeforeAnsweringElsewhere() {
        let state = SystemCallState()
        _ = state.begin()
        #expect(!state.answeredElsewhere(ownUserPresent: true, joinedHere: false))
        #expect(!state.answeredElsewhere(ownUserPresent: false, joinedHere: false))
        #expect(!state.answeredElsewhere(ownUserPresent: true, joinedHere: true))
        #expect(state.answeredElsewhere(ownUserPresent: true, joinedHere: false))
    }

    @Test func busyRingPolicy() {
        #expect(SystemCallState.ringNotice(room: "a", currentRoom: "a", busy: true) == .none)
        #expect(SystemCallState.ringNotice(room: "b", currentRoom: "a", busy: true) == .silent)
        #expect(SystemCallState.ringNotice(room: "a", currentRoom: nil, busy: false) == .ring)
    }

    @Test func appAnswerSuppressesMissedBeforeSystemAction() {
        let state = SystemCallState()
        let id = state.begin()!
        state.joinedInApp()
        #expect(!state.shouldPostMissed)
        #expect(state.answer(id))
    }

    private final class Reporter: SystemCallReporting {
        var ends: [UUID] = []
        var mutes: [Bool] = []
        func ended(_ id: UUID) { ends.append(id) }
        func requestMute(_ id: UUID, muted: Bool) { mutes.append(muted) }
    }

    @Test func ringSummaryMustHaveBeenPresent() {
        let state = SystemCallState()
        _ = state.begin()
        #expect(!state.roomEnded(hasCall: false))
        #expect(!state.roomEnded(hasCall: true))
        #expect(state.roomEnded(hasCall: false))
    }

    @Test func answerGetsFreshConnectionDeadline() {
        var time = Date(timeIntervalSince1970: 0)
        let state = SystemCallState(now: { time })
        let id = state.begin()!
        time += 28
        #expect(state.answer(id))
        time += 3
        #expect(!state.timedOut(connected: false))
        time += 57
        #expect(state.timedOut(connected: false))
        #expect(!state.timedOut(connected: true))
    }

    @Test func departureGraceResetsOnReturn() {
        var time = Date(timeIntervalSince1970: 0)
        let state = SystemCallState(now: { time })
        _ = state.begin()
        #expect(!state.remoteDeparted(present: false))
        #expect(!state.remoteDeparted(present: true))
        #expect(!state.remoteDeparted(present: false))
        time += 14
        #expect(!state.remoteDeparted(present: false))
        #expect(!state.remoteDeparted(present: true))
        #expect(!state.remoteDeparted(present: false))
        time += 15
        #expect(state.remoteDeparted(present: false))
    }

    @Test func missedAndReset() {
        let state = SystemCallState()
        let reporter = Reporter()
        state.reporter = reporter
        let id = state.begin()!
        #expect(state.shouldPostMissed)
        #expect(state.begin() == nil)
        #expect(state.answer(id))
        #expect(!state.shouldPostMissed)
        state.end(report: false)
        #expect(reporter.ends.isEmpty)
        #expect(!state.shouldPostMissed)
    }

    @Test func queuedMuteAndRollback() {
        let state = SystemCallState()
        let reporter = Reporter()
        state.reporter = reporter
        let id = state.begin()!
        #expect(state.systemMute(id, muted: true))
        #expect(state.pendingMute)
        state.muteApplied()
        state.appMute(false)
        #expect(!state.pendingMute)
        #expect(!state.muted)
        #expect(reporter.mutes == [false])
    }

    @Test func busyAndStaleTeardown() {
        let state = SystemCallState()
        #expect(state.begin(busy: true) == nil)
        #expect(state.id == nil)
        #expect(SystemCallState.mayTearDown(expected: 4, current: 4))
        #expect(!SystemCallState.mayTearDown(expected: 4, current: 6))
    }

    @Test func endExactlyOnce() {
        let state = SystemCallState()
        let reporter = Reporter()
        state.reporter = reporter
        let id = state.begin()!
        // Remote end followed by app teardown and provider reset.
        state.end(); state.end(); state.end()
        #expect(reporter.ends == [id])
    }

    @Test func answerDeclineAndSecondCall() {
        let state = SystemCallState()
        let id = state.begin()!
        #expect(state.begin() == nil)
        #expect(!state.answer(UUID()))
        #expect(state.answer(id))
        #expect(!state.answer(id))
        state.end()
        #expect(!state.answer(id))
        #expect(state.begin() != nil)
        state.end()
        #expect(state.id == nil)
    }

    @Test func timeoutAndResetDoNotEndNextCall() {
        let state = SystemCallState()
        let reporter = Reporter()
        state.reporter = reporter
        let expired = state.begin()!
        #expect(state.expire(expired))
        #expect(!state.expire(expired))
        let next = state.begin()!
        #expect(!state.expire(expired))
        #expect(state.id == next)
        state.end()
        state.end()
        #expect(reporter.ends == [expired, next])
    }

    @Test func muteDoesNotEcho() {
        let state = SystemCallState()
        let reporter = Reporter()
        state.reporter = reporter
        let id = state.begin()!
        #expect(state.systemMute(id, muted: true))
        state.appMute(true)
        #expect(reporter.mutes.isEmpty)
        state.appMute(false)
        state.appMute(false)
        #expect(reporter.mutes == [false])
        state.end()
        #expect(!state.systemMute(id, muted: true))
    }

    private final class CallStoreClient: StorePausableClient, @unchecked Sendable {
        var pauseCount = 0
        func pause() async throws { pauseCount += 1 }
        func resume() async throws {}
    }

    @Test(.timeLimit(.minutes(1)))
    func endingBackgroundedCallReevaluatesStoreClosureAfterManagerClearsCall() async {
        var inBackground = true
        var nextTaskID = 1
        var activeTasks: Set<Int> = []
        let suspension = StoreSuspension(environment: StoreSuspension.Environment(
            isInBackground: { inBackground },
            backgroundTimeRemaining: { 30 },
            syncAfterLeaving: { 0 },
            beginBackgroundTask: { _, _ in
                let id = nextTaskID
                nextTaskID += 1
                activeTasks.insert(id)
                return id
            },
            endBackgroundTask: { id in activeTasks.remove(id) },
            tickInterval: .milliseconds(10),
            retryDelay: .milliseconds(10),
            urgentQueueWait: .milliseconds(100),
            sendGrace: .zero,
            observeNotifications: false
        ))
        let client = CallStoreClient()
        let manager = CallManager()
        var systemCallActive = true
        suspension.client = { client }
        suspension.keepsRunning = { manager.hasActiveCall || systemCallActive }

        let service = PreviewMatrixService()
        let vm = await service.makeCallViewModel(roomId: "!call:example.org")
        let firstAttempt = try! #require(manager.begin(roomId: "!call:example.org"))
        manager.activeCallViewModel = vm
        manager.onDidEndCall = { suspension.noteKeepOpenEnded() }

        // Backgrounded call runs past initial expiration: stores remain open while active.
        suspension.handleDidEnterBackground()
        suspension.handleBackgroundTaskExpiration()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(!suspension.isPaused)
        #expect(client.pauseCount == 0)

        // System call ends before CallManager clears activeCallViewModel (matching CallCenter.finish).
        systemCallActive = false
        suspension.noteKeepOpenEnded()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(!suspension.isPaused)

        // Once CallManager clears the matching call, onDidEndCall triggers store closure.
        await manager.endCall(ifCurrent: firstAttempt)
        let deadline = ContinuousClock.now + .seconds(2)
        while !(suspension.isPaused && activeTasks.isEmpty), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(suspension.isPaused)
        #expect(client.pauseCount == 1)
        #expect(activeTasks.isEmpty)
        inBackground = false
    }

    @Test(.timeLimit(.minutes(1)))
    func staleEndCallDoesNotCloseStoresForNewCall() async {
        let manager = CallManager()
        let client = CallStoreClient()
        let suspension = StoreSuspension(environment: StoreSuspension.Environment(
            isInBackground: { true },
            backgroundTimeRemaining: { 30 },
            syncAfterLeaving: { 0 },
            beginBackgroundTask: { _, _ in 1 },
            endBackgroundTask: { _ in },
            tickInterval: .milliseconds(10),
            retryDelay: .milliseconds(10),
            urgentQueueWait: .milliseconds(100),
            sendGrace: .zero,
            observeNotifications: false
        ))
        suspension.client = { client }
        suspension.keepsRunning = { manager.hasActiveCall }
        manager.onDidEndCall = { suspension.noteKeepOpenEnded() }

        let service = PreviewMatrixService()
        let firstAttempt = try! #require(manager.begin(roomId: "!one:example.org"))
        manager.activeCallViewModel = await service.makeCallViewModel(roomId: "!one:example.org")
        await manager.endCall(ifCurrent: firstAttempt)

        // Start a newer call and verify a stale endCall(ifCurrent:) leaves it and its stores open.
        suspension.handleWillEnterForeground()
        let secondAttempt = try! #require(manager.begin(roomId: "!two:example.org"))
        manager.activeCallViewModel = await service.makeCallViewModel(roomId: "!two:example.org")
        suspension.handleDidEnterBackground()

        await manager.endCall(ifCurrent: firstAttempt)
        try? await Task.sleep(for: .milliseconds(40))
        #expect(manager.hasActiveCall)
        #expect(manager.callRoomId == "!two:example.org")
        #expect(!suspension.isPaused)

        await manager.endCall(ifCurrent: secondAttempt)
        let deadline = ContinuousClock.now + .seconds(2)
        while !suspension.isPaused, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(suspension.isPaused)
    }
}

@MainActor
struct CallNameTests {
    @Test func callerNameHonorsPreview() {
        #expect(NotificationPreview.nameAndMessage.callName(roomName: "Room") == "Room")
        #expect(NotificationPreview.nameOnly.callName(roomName: "Room") == "Room")
        #expect(NotificationPreview.nothing.callName(roomName: "Room") == "Metrix Call")
    }
}
