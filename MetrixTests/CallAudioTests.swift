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
        var awaitsPermission = false
        var muted: Bool?
        var report: (@MainActor (Event) -> Void)?

        func perform(_ action: Action, muted: Bool) throws {
            done.append(action)
            self.muted = muted
            if failing.contains(action) { throw CancellationError() }
        }

        func watch(_ report: @escaping @MainActor (Event) -> Void) { self.report = report }
    }

    /// A policy that has been through `events`.
    private func policy(_ events: Event...) -> CallAudioPolicy {
        var policy = CallAudioPolicy()
        for event in events { _ = policy.apply(event) }
        return policy
    }

    /// Every rebuild is looked at afterwards.
    private let rebuilt: [Action] = [.restart(recording: true), .checkEngine]

    nonisolated static let systemCall: [Event] = [.prepared, .began, .activated, .joined]

    // MARK: Interruptions

    @Test(arguments: [[Event.began, .joined], systemCall])
    func anInterruptionPausesAndItsEndResumesOnce(start: [Event]) { // 1, 2
        var policy = CallAudioPolicy()
        for event in start { _ = policy.apply(event) }
        #expect(policy.apply(.interrupted) == [.stop])
        #expect(policy.isPaused)
        #expect(policy.apply(.interrupted) == [])
        #expect(policy.apply(.interruptionEnded(shouldResume: true)) == rebuilt)
        #expect(!policy.isPaused)
        #expect(policy.apply(.foreground) == [])
    }

    @Test func staysPausedWhenNotToldToResume() { // 3, 13
        var policy = policy(.began, .joined, .interrupted)
        #expect(policy.apply(.interruptionEnded(shouldResume: false)) == [])
        #expect(policy.isPaused)
        var other = policy
        #expect(policy.apply(.foreground) == rebuilt)
        #expect(other.apply(.resume) == rebuilt)
        #expect(!policy.isPaused && !other.isPaused)
        #expect(other.apply(.resume) == [])
    }

    @Test func comingToTheFrontEndsAnInterruptionThatNeverEnds() { // 4
        var policy = policy(.prepared, .began, .activated, .joined, .interrupted)
        #expect(policy.apply(.foreground) == rebuilt)
        #expect(policy.apply(.foreground) == [])
        // WebRTC switches the session off at every end, also a late one.
        #expect(policy.apply(.interruptionEnded(shouldResume: true)) == rebuilt)
    }

    @Test func whatCallKitTakesOnlyCallKitGivesBack() { // 5, 6
        var policy = policy(.prepared, .began, .activated, .joined, .interrupted)
        #expect(policy.apply(.deactivated) == [.stop])
        #expect(policy.apply(.interruptionEnded(shouldResume: true)) == [])
        #expect(policy.apply(.foreground) == [])
        #expect(policy.isPaused)
        #expect(policy.apply(.activated) == [.start, .checkEngine])
        #expect(!policy.isPaused)
    }

    @Test func anInterruptionThatEndsAfterCallKitGaveBackIsRepaired() { // 6
        var policy = policy(.prepared, .began, .activated, .joined, .interrupted, .deactivated)
        #expect(policy.apply(.activated) == [.start, .checkEngine])
        #expect(policy.apply(.interruptionEnded(shouldResume: false)) == rebuilt)
        #expect(!policy.isPaused)
    }

    @Test func thePersonMayAskForWhatCallKitTook() { // 5
        var policy = policy(.prepared, .began, .activated, .joined, .deactivated)
        #expect(policy.apply(.resume) == rebuilt)
        #expect(!policy.isPaused)
        // Refused: it is CallKit's again.
        #expect(policy.apply(.failed) == [])
        #expect(policy.isPaused)
        #expect(policy.apply(.foreground) == [])
        #expect(policy.apply(.activated) == [.start, .checkEngine])
    }

    /// WebRTC remembers an interruption until its end or until the app comes to
    /// the front, and then switches the session off, whatever happened between.
    @Test(arguments: [
        [.interrupted, .prepared, .began, .activated, .joined],
        [.prepared, .interrupted, .began, .activated, .joined],
        [.prepared, .began, .activated, .joined, .deactivated, .interrupted, .activated],
        [.began, .joined, .interrupted, .resume],
        [.began, .joined, .interrupted, .servicesReset],
        [.began, .joined, .interrupted, .left, .began, .joined]
    ] as [[Event]])
    func comingToTheFrontRepairsWhatWebRTCStillHoldsInterrupted(events: [Event]) { // 4
        var policy = CallAudioPolicy()
        for event in events { _ = policy.apply(event) }
        #expect(!policy.isPaused)
        #expect(policy.apply(.foreground) == rebuilt)
        #expect(policy.apply(.foreground) == [])
    }

    @Test func anEndIsRememberedWhoeverHoldsTheSession() { // 4
        var held = policy(.prepared, .began, .activated, .joined, .interrupted, .deactivated,
                          .interruptionEnded(shouldResume: true), .activated)
        #expect(held.apply(.foreground) == [])
        var front = policy(.prepared, .interrupted, .foreground, .began, .activated, .joined)
        #expect(front.apply(.foreground) == [])
        var between = policy(.interrupted, .foreground, .began, .joined)
        #expect(between.apply(.foreground) == [])
    }

    // MARK: Media services

    @Test(arguments: [[Event.began, .joined], systemCall])
    func aResetRebuildsOnce(start: [Event]) { // 7, 8
        var policy = CallAudioPolicy()
        for event in start { _ = policy.apply(event) }
        #expect(policy.apply(.servicesLost) == [])
        #expect(policy.isPaused)
        #expect(policy.apply(.servicesReset) == rebuilt)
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
        var policy = policy(.began, .joined)
        #expect(policy.apply(.routeChanged(lostHeadset: true)) == [.useReceiver, .checkEngine])
        #expect(policy.apply(.routeChanged(lostHeadset: true)) == [.checkEngine])
        // Not at the end: voices still come in until the room has let go.
        #expect(policy.apply(.left) == [])
        #expect(policy.apply(.began) == [.useSpeaker, .start])
        var system = self.policy(.began, .routeChanged(lostHeadset: true), .left)
        #expect(system.apply(.prepared) == [.useSpeaker])
    }

    @Test func aHeadsetLostWhilePausedStillAvoidsTheLoudspeaker() { // 9
        var policy = policy(.began, .joined, .interrupted)
        #expect(policy.apply(.routeChanged(lostHeadset: true)) == [.useReceiver])
    }

    @Test func callKitsCategoryNeedsNoReceiver() { // 9
        var policy = policy(.prepared, .began, .activated, .joined)
        #expect(policy.apply(.routeChanged(lostHeadset: true)) == [.checkEngine])
        #expect(policy.apply(.left) == [])
    }

    @Test func anEngineThatStoppedIsRebuiltOnceThenPaused() { // 10
        var policy = policy(.began, .joined)
        #expect(policy.apply(.routeChanged(lostHeadset: false)) == [.checkEngine])
        #expect(policy.apply(.engineChecked(running: true)) == [])
        #expect(policy.apply(.engineChecked(running: false)) == rebuilt)
        #expect(policy.apply(.engineChecked(running: false)) == [.stop])
        #expect(policy.isPaused)
        #expect(policy.apply(.engineChecked(running: false)) == [])
        #expect(policy.apply(.resume) == rebuilt)
    }

    @Test func anEngineThatRanAgainMayBeRebuiltAgain() { // 10
        var policy = policy(.began, .joined)
        #expect(policy.apply(.engineChecked(running: false)) == rebuilt)
        #expect(policy.apply(.engineChecked(running: true)) == [])
        #expect(policy.apply(.engineChecked(running: false)) == rebuilt)
    }

    @Test func soundThatOnlySeemsToResumeIsPausedAgain() { // 2, 10
        var policy = policy(.began, .joined, .interrupted)
        #expect(policy.apply(.interruptionEnded(shouldResume: true)) == rebuilt)
        #expect(policy.apply(.engineChecked(running: false)) == rebuilt)
        #expect(policy.apply(.engineChecked(running: false)) == [.stop])
        #expect(policy.isPaused)
    }

    @Test func nothingRecordsBeforeTheMicrophoneIsPublished() {
        var policy = policy(.prepared, .began, .activated, .interrupted)
        #expect(policy.apply(.interruptionEnded(shouldResume: true)) == [.restart(recording: false)])
    }

    @Test func aRouteBeforeTheMicrophoneStartsIsNotChecked() { // 10
        var policy = policy(.prepared, .activated)
        #expect(policy.apply(.routeChanged(lostHeadset: false)) == [])
    }

    // MARK: The start of the call

    /// LiveKit's engine is the app's: what stopped it for one call must not
    /// silence the next.
    @Test func everyCallStartsWithAnEngineThatMayRun() {
        var dead = policy(.began, .joined, .routeChanged(lostHeadset: false), .engineChecked(running: false))
        #expect(dead.apply(.engineChecked(running: false)) == [.stop])
        #expect(dead.apply(.left) == [])
        #expect(dead.apply(.began) == [.start])
        #expect(!dead.isPaused)
        var interrupted = policy(.began, .joined, .interrupted, .left)
        #expect(interrupted.apply(.began) == [.start])
        // CallKit's call starts when CallKit says so.
        var system = policy(.prepared)
        #expect(system.apply(.began) == [])
    }

    @Test func anInterruptionWhileConnectingIsSeen() {
        var policy = policy(.began)
        #expect(policy.apply(.interrupted) == [.stop])
        #expect(policy.apply(.joined) == [])
        #expect(policy.isPaused)
        #expect(policy.apply(.interruptionEnded(shouldResume: true)) == rebuilt)
    }

    // MARK: The end of the call

    nonisolated static let everything: [Event] = [
        .activated, .deactivated, .interrupted, .interruptionEnded(shouldResume: true), .foreground,
        .servicesLost, .servicesReset, .routeChanged(lostHeadset: true), .engineChecked(running: false),
        .resume, .failed
    ]

    @Test func nothingHappensWithoutACall() {
        var fresh = CallAudioPolicy()
        var left = policy(.began, .joined, .interrupted, .left)
        var released = policy(.prepared, .began, .activated, .joined, .interrupted)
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
        var policy = policy(.prepared, .began, .activated, .joined, .released)
        #expect(policy.apply(.restored) == [])
        #expect(policy.apply(.interrupted) == [.stop])
        var ended = self.policy(.prepared, .began, .activated, .joined, .released, .left)
        #expect(ended.apply(.restored) == [])
        #expect(ended.isIdle)
    }

    @Test func aCallThatOutlivesCallKitWithoutSoundSaysSo() {
        var policy = policy(.prepared, .began, .activated, .joined, .released, .restored)
        #expect(policy.apply(.failed) == [])
        #expect(policy.isPaused)
        #expect(policy.apply(.resume) == rebuilt)
        #expect(!policy.isPaused)
    }

    // MARK: Acting on it

    @Test func aFailedRestoreLeavesTheCallPaused() {
        let device = Device()
        let audio = CallAudio(device: device)
        audio.handle(.prepared)
        let call = audio.begin(isMuted: { false }) {}
        audio.handle(.activated)
        audio.join(call)
        audio.handle(.released)
        #expect(throws: CancellationError.self) { try audio.restore { throw CancellationError() } }
        #expect(audio.isPaused)
        audio.resume()
        #expect(!audio.isPaused && device.done.last == .restart(recording: true))
    }

    @Test func aRebuiltMicrophoneIsMutedAsTheCallIsNow() {
        let device = Device()
        let audio = CallAudio(device: device)
        var muted = false
        audio.join(audio.begin(isMuted: { muted }) {})
        device.report?(.interrupted)
        // Muted while there was no sound.
        muted = true
        device.report?(.interruptionEnded(shouldResume: true))
        #expect(device.muted == true)
        muted = false
        device.report?(.servicesReset)
        #expect(device.muted == false)
    }

    @Test func aCallIsLookedAtOnceItsMicrophoneIsLive() {
        var policy = policy(.began)
        #expect(policy.apply(.joined) == [.checkEngine])
        var paused = self.policy(.began, .interrupted)
        #expect(paused.apply(.joined) == [])
        // CallKit has not given the session yet.
        var waiting = self.policy(.prepared, .began)
        #expect(waiting.apply(.joined) == [])
    }

    @Test func whatDoesNotStartLeavesTheCallPausedAndIsTriedAgain() { // 12
        let device = Device()
        let audio = CallAudio(device: device)
        audio.join(audio.begin(isMuted: { false }) {})
        device.report?(.interrupted)
        device.failing = [.restart(recording: true)]
        device.report?(.interruptionEnded(shouldResume: true))
        #expect(audio.isPaused)
        #expect(device.done == [.start, .stop, .restart(recording: true)])
        device.failing = []
        audio.resume()
        #expect(!audio.isPaused)
        #expect(device.done == [.start, .stop, .restart(recording: true), .restart(recording: true)])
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

    @Test func letsGoOfTheCallWhenItEnds() {
        final class Owner {}
        let device = Device()
        let audio = CallAudio(device: device)
        weak var held: Owner?
        var changes = 0
        do {
            let owner = Owner()
            held = owner
            let call = audio.begin(isMuted: { false }) { _ = owner; changes += 1 }
            #expect(held != nil)
            device.report?(.routeChanged(lostHeadset: false))
            #expect(changes == 1)
            audio.leave(call)
        }
        #expect(held == nil)
        device.report?(.routeChanged(lostHeadset: false))
        device.report?(.servicesReset)
        #expect(changes == 1)
        #expect(device.done == [.start])
    }

    @Test func anOldCallCannotEndTheNext() {
        let device = Device()
        let audio = CallAudio(device: device)
        let first = audio.begin(isMuted: { false }) {}
        audio.leave(first)
        let second = audio.begin(isMuted: { false }) {}
        audio.leave(first)
        audio.join(first)
        device.report?(.interrupted)
        #expect(audio.isPaused)
        audio.leave(second)
        #expect(!audio.isPaused)
    }

    @Test func aWaitingCheckRebuildsADeadEngine() async { // 10
        let device = Device()
        let audio = CallAudio(device: device, checkAfter: .milliseconds(1))
        audio.join(audio.begin(isMuted: { false }) {})
        device.engineRuns = false
        device.report?(.routeChanged(lostHeadset: false))
        for _ in 0..<500 where !audio.isPaused { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(device.done == [.start, .restart(recording: true), .stop])
        #expect(audio.isPaused)
    }

    @Test func theCheckWaitsForTheMicrophonePermission() async {
        let device = Device()
        let audio = CallAudio(device: device, checkAfter: .milliseconds(1))
        device.awaitsPermission = true
        device.engineRuns = false
        audio.join(audio.begin(isMuted: { false }) {})
        try? await Task.sleep(for: .milliseconds(150))
        #expect(device.done == [.start])
        device.awaitsPermission = false
        for _ in 0..<500 where !audio.isPaused { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(device.done == [.start, .restart(recording: true), .stop])
    }

    @Test func aWaitingCheckEndsWithTheCall() async {
        let device = Device()
        let audio = CallAudio(device: device, checkAfter: .milliseconds(30))
        let call = audio.begin(isMuted: { false }) {}
        audio.join(call)
        device.engineRuns = false
        device.report?(.routeChanged(lostHeadset: false))
        audio.leave(call)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(device.done == [.start])
    }

    @Test func aWaitingCheckDoesNotKeepIt() {
        var audio: CallAudio? = CallAudio(device: Device(), checkAfter: .seconds(60))
        weak let kept = audio
        if let id = audio?.begin(isMuted: { false }, onRouteChange: {}) { audio?.join(id) }
        audio?.handle(.routeChanged(lostHeadset: false))
        audio = nil
        #expect(kept == nil)
    }
}
