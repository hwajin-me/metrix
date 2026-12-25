import Foundation
import Testing
@testable import Metrix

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
}

@MainActor
struct CallNameTests {
    @Test func callerNameHonorsPreview() {
        #expect(NotificationPreview.nameAndMessage.callName(roomName: "Room") == "Room")
        #expect(NotificationPreview.nameOnly.callName(roomName: "Room") == "Room")
        #expect(NotificationPreview.nothing.callName(roomName: "Room") == "Metrix Call")
    }
}
