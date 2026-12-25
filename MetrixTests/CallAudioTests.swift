import Foundation
import Testing
@testable import RelayKit

/// The rules of docs/contracts/CALL-AUDIO-001.md, by number.
@MainActor
struct CallAudioTests {
    typealias Event = CallAudioPolicy.Event
    typealias Action = CallAudioPolicy.Action

    /// Stands in for LiveKit and the audio session.
    private final class Device: CallAudioDevice {
        var done: [Action] = []
        var failing: Set<Action> = []
        var engineRuns = true
        var report: ((Event) -> Void)?

        func perform(_ action: Action) throws {
            done.append(action)
            if failing.contains(action) { throw CancellationError() }
        }

        func watch(_ report: ((Event) -> Void)?) { self.report = report }
    }

    /// A policy that has been through `events`.
    private func policy(_ events: Event...) -> CallAudioPolicy {
        var policy = CallAudioPolicy()
        for event in events { _ = policy.apply(event) }
        return policy
    }

    nonisolated static let systemCall: [Event] = [.prepared, .activated, .joined]

    // MARK: Interruptions

    @Test(arguments: [[Event.joined], systemCall])
    func anInterruptionPausesAndItsEndResumesOnce(start: [Event]) { // 1, 2
        var policy = CallAudioPolicy()
        for event in start { _ = policy.apply(event) }
        #expect(policy.apply(.interrupted) == [.stop])
        #expect(policy.isPaused)
        #expect(policy.apply(.interrupted) == [])
        #expect(policy.apply(.interruptionEnded(shouldResume: true)) == [.restart])
        #expect(!policy.isPaused)
        #expect(policy.apply(.foreground) == [])
    }

    @Test func staysPausedWhenNotToldToResume() { // 3, 13
        var policy = policy(.joined, .interrupted)
        #expect(policy.apply(.interruptionEnded(shouldResume: false)) == [])
        #expect(policy.isPaused)
        var other = policy
        #expect(policy.apply(.foreground) == [.restart])
        #expect(other.apply(.resume) == [.restart])
        #expect(!policy.isPaused && !other.isPaused)
        #expect(other.apply(.resume) == [])
    }

    @Test func comingToTheFrontEndsAnInterruptionThatNeverEnds() { // 4
        var policy = policy(.prepared, .activated, .joined, .interrupted)
        #expect(policy.apply(.foreground) == [.restart])
        #expect(policy.apply(.foreground) == [])
        // WebRTC switches the session off at every end, also a late one.
        #expect(policy.apply(.interruptionEnded(shouldResume: true)) == [.restart])
    }

    @Test func whatCallKitTakesOnlyCallKitGivesBack() { // 5, 6
        var policy = policy(.prepared, .activated, .joined, .interrupted)
        #expect(policy.apply(.deactivated) == [.stop])
        #expect(policy.apply(.interruptionEnded(shouldResume: true)) == [])
        #expect(policy.apply(.foreground) == [])
        #expect(policy.isPaused)
        #expect(policy.apply(.activated) == [.start])
        #expect(!policy.isPaused)
    }

    @Test func anInterruptionThatEndsAfterCallKitGaveBackIsRepaired() { // 6
        var policy = policy(.prepared, .activated, .joined, .interrupted, .deactivated)
        #expect(policy.apply(.activated) == [.start])
        #expect(policy.apply(.interruptionEnded(shouldResume: false)) == [.restart])
        #expect(!policy.isPaused)
    }

    @Test func thePersonMayAskForWhatCallKitTook() { // 5
        var policy = policy(.prepared, .activated, .joined, .deactivated)
        #expect(policy.apply(.resume) == [.restart])
        #expect(!policy.isPaused)
        // Refused: it is CallKit's again.
        #expect(policy.apply(.failed) == [])
        #expect(policy.isPaused)
        #expect(policy.apply(.foreground) == [])
        #expect(policy.apply(.activated) == [.start])
    }

    // MARK: Media services

    @Test(arguments: [[Event.joined], systemCall])
    func aResetRebuildsOnce(start: [Event]) { // 7, 8
        var policy = CallAudioPolicy()
        for event in start { _ = policy.apply(event) }
        #expect(policy.apply(.servicesLost) == [])
        #expect(policy.isPaused)
        #expect(policy.apply(.servicesReset) == [.restart])
        #expect(!policy.isPaused)
        #expect(policy.apply(.foreground) == [])
    }

    @Test func aResetBeforeCallKitActivatesOnlySetsTheCategory() { // 8
        var policy = policy(.prepared)
        #expect(policy.apply(.servicesLost) == [])
        #expect(policy.apply(.servicesReset) == [.configure])
        #expect(policy.apply(.activated) == [.start])
        #expect(policy.apply(.deactivated) == [.stop])
        #expect(policy.apply(.servicesReset) == [.configure])
        #expect(policy.isPaused)
    }

    // MARK: Routes and devices

    @Test func aLostHeadsetGoesToTheReceiverUntilTheCallEnds() { // 9
        var policy = policy(.joined)
        #expect(policy.apply(.routeChanged(lostHeadset: true)) == [.useReceiver, .checkEngine])
        #expect(policy.apply(.routeChanged(lostHeadset: true)) == [.checkEngine])
        #expect(policy.apply(.left) == [.useSpeaker])
        #expect(policy.apply(.left) == [])
    }

    @Test func aHeadsetLostWhilePausedStillAvoidsTheLoudspeaker() { // 9
        var policy = policy(.joined, .interrupted)
        #expect(policy.apply(.routeChanged(lostHeadset: true)) == [.useReceiver])
    }

    @Test func callKitsCategoryNeedsNoReceiver() { // 9
        var policy = policy(.prepared, .activated, .joined)
        #expect(policy.apply(.routeChanged(lostHeadset: true)) == [.checkEngine])
        #expect(policy.apply(.left) == [])
    }

    @Test func anEngineThatStoppedIsRebuiltOnceThenPaused() { // 10
        var policy = policy(.joined)
        #expect(policy.apply(.routeChanged(lostHeadset: false)) == [.checkEngine])
        #expect(policy.apply(.engineChecked(running: true)) == [])
        #expect(policy.apply(.engineChecked(running: false)) == [.restart, .checkEngine])
        #expect(policy.apply(.engineChecked(running: false)) == [.stop])
        #expect(policy.isPaused)
        #expect(policy.apply(.engineChecked(running: false)) == [])
        #expect(policy.apply(.resume) == [.restart])
    }

    @Test func aRouteBeforeTheMicrophoneStartsIsNotChecked() { // 10
        var policy = policy(.prepared, .activated)
        #expect(policy.apply(.routeChanged(lostHeadset: false)) == [])
    }

    // MARK: The end of the call

    nonisolated static let everything: [Event] = [
        .activated, .deactivated, .interrupted, .interruptionEnded(shouldResume: true), .foreground,
        .servicesLost, .servicesReset, .routeChanged(lostHeadset: true), .engineChecked(running: false),
        .resume, .failed
    ]

    @Test func nothingHappensWithoutACall() {
        var fresh = CallAudioPolicy()
        var left = policy(.joined, .interrupted, .left)
        var released = policy(.prepared, .activated, .joined, .interrupted)
        #expect(released.apply(.released) == [.stop])
        #expect(released.apply(.released) == [])
        for event in Self.everything {
            #expect(fresh.apply(event) == [])
            #expect(left.apply(event) == [])
            #expect(released.apply(event) == [])
        }
        #expect(fresh.isIdle && left.isIdle && released.isIdle)
        #expect(!fresh.isPaused && !left.isPaused && !released.isPaused)
    }

    @Test func aCallThatOutlivesCallKitIsLiveKits() {
        var policy = policy(.prepared, .activated, .joined, .released)
        #expect(policy.apply(.restored) == [])
        #expect(policy.apply(.interrupted) == [.stop])
        var ended = self.policy(.prepared, .activated, .joined, .released, .left)
        #expect(ended.apply(.restored) == [])
        #expect(ended.isIdle)
    }

    // MARK: Acting on it

    @Test func whatDoesNotStartLeavesTheCallPausedAndIsTriedAgain() { // 12
        let device = Device()
        let audio = CallAudio(device: device)
        _ = audio.join {}
        device.report?(.interrupted)
        device.failing = [.restart]
        device.report?(.interruptionEnded(shouldResume: true))
        #expect(audio.isPaused)
        #expect(device.done == [.stop, .restart])
        device.failing = []
        audio.resume()
        #expect(!audio.isPaused)
        #expect(device.done == [.stop, .restart, .restart])
    }

    @Test func theFirstActivationReportsItsFailure() {
        let device = Device()
        let audio = CallAudio(device: device)
        audio.handle(.prepared)
        device.failing = [.start]
        #expect(audio.handle(.activated) != nil)
        device.failing = []
        #expect(audio.handle(.activated) == nil)
    }

    @Test func listensOnlyDuringTheCallAndLetsGoOfIt() {
        final class Owner {}
        let device = Device()
        let audio = CallAudio(device: device)
        weak var held: Owner?
        var changes = 0
        do {
            let owner = Owner()
            held = owner
            let call = audio.join { _ = owner; changes += 1 }
            #expect(held != nil && device.report != nil)
            device.report?(.routeChanged(lostHeadset: false))
            #expect(changes == 1)
            audio.leave(call)
        }
        #expect(held == nil)
        #expect(device.report == nil)
        #expect(device.done == [])
    }

    @Test func anOldCallCannotEndTheNext() {
        let device = Device()
        let audio = CallAudio(device: device)
        let first = audio.join {}
        audio.leave(first)
        let second = audio.join {}
        audio.leave(first)
        #expect(device.report != nil)
        audio.leave(second)
        #expect(device.report == nil)
    }

    @Test func aWaitingCheckRebuildsADeadEngine() async { // 10
        let device = Device()
        let audio = CallAudio(device: device, checkAfter: .milliseconds(1))
        _ = audio.join {}
        device.engineRuns = false
        device.report?(.routeChanged(lostHeadset: false))
        for _ in 0..<500 where !audio.isPaused { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(device.done == [.restart, .stop])
        #expect(audio.isPaused)
    }

    @Test func aWaitingCheckEndsWithTheCall() async {
        let device = Device()
        let audio = CallAudio(device: device, checkAfter: .milliseconds(30))
        let call = audio.join {}
        device.engineRuns = false
        device.report?(.routeChanged(lostHeadset: false))
        audio.leave(call)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(device.done == [])
    }

    @Test func aWaitingCheckDoesNotKeepIt() {
        var audio: CallAudio? = CallAudio(device: Device(), checkAfter: .seconds(60))
        weak let kept = audio
        _ = audio?.join {}
        audio?.handle(.routeChanged(lostHeadset: false))
        audio = nil
        #expect(kept == nil)
    }
}
