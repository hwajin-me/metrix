import Foundation
import RelayInterface
import Testing
@testable import RelayKit

/// The section "Calls" of docs/contracts/RTC-CONNECTION-001.md, from where
/// LiveKit's callbacks have reached the call.
@MainActor
struct CallReconnectTests {
    private func connected() -> CallViewModel {
        let call = CallViewModel()
        call.state = .connected
        return call
    }

    /// Nothing listens there: a call that gets as far fails with another error.
    private let nowhere = "ws://127.0.0.1:9"

    @Test func aCallWithoutTheMicrophoneSaysSoBeforeConnecting() async {
        let call = CallViewModel()
        call.askForMicrophone = { false }
        await #expect(throws: CallViewModelError.microphoneDenied) {
            try await call.connect(url: nowhere, token: "", video: false)
        }
        guard case .failed(let message) = call.state else { Issue.record("\(call.state)"); return }
        #expect(message.contains("Microphone access was denied"))
    }

    @Test func hangingUpWhileAskedForTheMicrophoneEndsTheCall() async {
        let call = CallViewModel()
        call.askForMicrophone = { [weak call] in await call?.disconnect(); return true }
        await #expect(throws: CancellationError.self) {
            try await call.connect(url: nowhere, token: "", video: false)
        }
        #expect(call.state == .disconnected)
    }

    @Test func aHollowReconnectEndsTheCall() {
        let call = connected()
        call.connectionUp(hollow: true)
        #expect(call.state == .disconnected)
    }

    @Test func aReconnectReadsTheParticipantsAgain() {
        let call = connected()
        let before = call.videoTrackRevision
        call.connectionUp(hollow: false)
        #expect(call.state == .connected)
        #expect(call.videoTrackRevision > before)
    }

    @Test func aConnectionLostMeanwhileIsNotACall() {
        // Its LiveKit room has never connected.
        #expect(throws: CallViewModelError.self) { try CallViewModel().requireConnection() }
    }

    @Test func aLostConnectionEndsOnlyAConnectedCall() {
        let call = connected()
        call.connectionLost()
        #expect(call.state == .disconnected)
        // While connecting, connect() finds out itself and reports it.
        let connecting = CallViewModel()
        connecting.state = .connecting
        connecting.connectionLost()
        connecting.connectionUp(hollow: true)
        #expect(connecting.state == .connecting)
    }

    @Test func reconnectingEndsWithTheCall() async {
        let call = connected()
        call.isReconnecting = true
        await call.disconnect()
        #expect(!call.isReconnecting)
    }

    @Test(arguments: [CallState.connecting, .connected])
    func removalEndsTheCall(during state: CallState) {
        let call = CallViewModel()
        call.state = state
        call.roomMembershipChanged(joined: true)
        #expect(call.state == state)
        #expect(call.endReason == nil)
        call.roomMembershipChanged(joined: false)
        #expect(call.state == .disconnected)
        #expect(call.endReason == "You are no longer in this room.")
    }

    @Test func removalChangesNothingAfterTheCall() {
        let call = CallViewModel()
        call.roomMembershipChanged(joined: false)
        #expect(call.state == .idle)
    }
}
