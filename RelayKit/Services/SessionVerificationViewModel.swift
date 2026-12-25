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
import RelayInterface

/// Concrete implementation of ``SessionVerificationViewModelProtocol`` backed by
/// a ``SessionVerificationControllerProxyProtocol``.
///
/// This class observes the proxy's ``SessionVerificationFlowState`` and maps it
/// to the UI-oriented ``VerificationState`` that SwiftUI views bind to. It also
/// reacts to certain proxy states by performing follow-up SDK actions:
///
/// - **Outgoing (Relay initiates):** ``requestVerification()`` sends a request.
///   When the proxy transitions to `.accepted`, this class starts SAS negotiation
///   automatically.
/// - **Incoming (Relay approves):** When the proxy transitions to
///   `.receivedRequest`, this class acknowledges and accepts the request
///   automatically if the flow hasn't progressed past the waiting stage.
///   Once the SDK confirms acceptance via `.accepted`, this class starts
///   SAS negotiation explicitly — the same as the outgoing path.
@Observable
final class SessionVerificationViewModel: SessionVerificationViewModelProtocol {
    /// The current phase of the verification flow.
    private(set) var state: RelayInterface.VerificationState = .idle

    /// The SAS emoji to display for comparison during the `.showingEmojis` state.
    private(set) var emojis: [RelayInterface.VerificationEmoji] = []

    /// Whether other verified devices exist for interactive (SAS) verification.
    private(set) var hasOtherDevices: Bool = true

    private var requestDetails: SessionVerificationRequestDetails?
    var counterpartUserId: String? { requestDetails?.senderProfile.userId ?? otherUserId }
    var counterpartDeviceId: String? { requestDetails?.deviceId }
    var counterpartDisplayName: String? { requestDetails?.senderProfile.displayName }

    @ObservationIgnored private let controller: any SessionVerificationControllerProxyProtocol
    @ObservationIgnored private let service: any MatrixServiceProtocol
    @ObservationIgnored private var observationTask: Task<Void, Never>?
    @ObservationIgnored private let activityLog: ActivityLog?
    private let errorReporter: ErrorReporter

    /// The person to verify, or nil for one of the account's own devices.
    @ObservationIgnored var otherUserId: String?

    /// - Parameters:
    ///   - controller: A proxy wrapping the SDK's verification controller.
    ///     The proxy must outlive any individual verification flow so that state
    ///     updates continue to arrive.
    ///   - service: The Matrix service used for recovery key verification and
    ///     checking whether other verified devices exist.
    ///   - activityLog: Optional activity log for reporting verification events.
    ///   - acceptingIncomingRequest: When `true`, the view model starts in the
    ///     waiting state and immediately accepts the pending incoming request
    ///     from the controller, skipping the idle choice view.
    init(
        controller: any SessionVerificationControllerProxyProtocol,
        service: any MatrixServiceProtocol,
        errorReporter: ErrorReporter,
        activityLog: ActivityLog? = nil,
        acceptingIncomingRequest: Bool = false
    ) {
        self.controller = controller
        self.service = service
        self.errorReporter = errorReporter
        self.activityLog = activityLog

        if acceptingIncomingRequest,
           let details = (controller as? SessionVerificationControllerProxy)?.requestDetails {
            requestDetails = details
        }

        if acceptingIncomingRequest {
            state = .waitingForOtherDevice
        }

        observationTask = Task { [weak self] in
            await self?.checkForOtherDevices()
            if acceptingIncomingRequest {
                await self?.acceptPendingIncomingRequest()
            }
            var lastProcessedState: SessionVerificationFlowState?
            while !Task.isCancelled {
                let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let current = withObservationTracking {
                    controller.flowState
                } onChange: {
                    continuation.yield(())
                    continuation.finish()
                }
                if !current.isEqual(to: lastProcessedState) {
                    lastProcessedState = current
                    await self?.handleFlowState(current)
                } else {
                    for await _ in stream { break }
                }
                guard self != nil else { break }
            }
        }
    }

    deinit {
        observationTask?.cancel()
    }

    // MARK: - Actions

    /// Sends a verification request to another device and transitions to the waiting state.
    ///
    /// If an incoming verification request from another device is already pending
    /// on the controller, this method accepts that request instead of sending a
    /// new outgoing one. This avoids a race where both sides send competing
    /// `m.key.verification.request` messages simultaneously, which the SDK cannot
    /// reconcile and causes immediate failure.
    func requestVerification() async {
        // If an incoming request is already pending, accept it instead of
        // sending a competing outgoing request.
        if case .receivedRequest(let details) = controller.flowState, isExpected(details) {
            activityLog?.log(
                category: .auth, severity: .info, source: "SessionVerification",
                summary: "Accepting pending incoming request",
                metadata: ["deviceId": details.deviceId]
            )
            await handleIncomingRequest(details)
            return
        }

        requestDetails = nil
        state = .requesting
        do {
            if let otherUserId {
                try await controller.requestUserVerification(userId: otherUserId)
            } else {
                try await controller.requestDeviceVerification()
            }
            activityLog?.log(
                category: .auth, severity: .info, source: "SessionVerification",
                summary: "Verification request sent"
            )
            // Answered already, it is further along than waiting.
            if case .requesting = state { state = .waitingForOtherDevice }
        } catch {
            activityLog?.log(
                category: .auth, severity: .error, source: "SessionVerification",
                summary: "Verification request failed",
                detail: error.localizedDescription
            )
            state = .failed(error.readableDescription)
            errorReporter.report(.verificationFailed(error.localizedDescription))
        }
    }

    /// Confirms that the displayed emoji match on both devices, completing verification.
    func approveVerification() async {
        state = .waitingForApproval
        do {
            try await controller.approveVerification()
        } catch {
            activityLog?.log(
                category: .auth, severity: .error, source: "SessionVerification",
                summary: "Verification approval failed",
                detail: error.localizedDescription
            )
            state = .failed(error.readableDescription)
            errorReporter.report(.verificationFailed(error.localizedDescription))
        }
    }

    /// Declines the verification because the emoji do not match.
    func declineVerification() async {
        do {
            try await controller.declineVerification()
            activityLog?.log(
                category: .auth, severity: .info, source: "SessionVerification",
                summary: "Verification declined"
            )
            state = .cancelled
        } catch {
            activityLog?.log(
                category: .auth, severity: .error, source: "SessionVerification",
                summary: "Failed to decline verification",
                detail: error.localizedDescription
            )
            state = .failed(error.readableDescription)
            errorReporter.report(.verificationFailed(error.localizedDescription))
        }
    }

    /// Cancels the verification flow entirely.
    func cancelVerification() async {
        stopObserving()
        do {
            try await controller.cancelVerification()
            activityLog?.log(
                category: .auth, severity: .info, source: "SessionVerification",
                summary: "Verification cancelled"
            )
            state = .cancelled
        } catch {
            activityLog?.log(
                category: .auth, severity: .error, source: "SessionVerification",
                summary: "Failed to cancel verification",
                detail: error.localizedDescription
            )
            state = .failed(error.readableDescription)
            errorReporter.report(.verificationFailed(error.localizedDescription))
        }
    }

    /// Resets the flow back to idle.
    func resetToIdle() {
        requestDetails = nil
        state = .idle
    }

    /// Transitions to the recovery key entry state.
    func startRecoveryKeyEntry() {
        state = .enteringRecoveryKey
    }

    /// Submits a recovery key to verify the session via secret storage.
    func submitRecoveryKey(_ key: String) async {
        state = .recoveringWithKey
        do {
            try await service.recoverWithKey(key)
            activityLog?.log(
                category: .auth, severity: .info, source: "SessionVerification",
                summary: "Session verified via recovery key"
            )
            state = .verified
        } catch {
            activityLog?.log(
                category: .auth, severity: .error, source: "SessionVerification",
                summary: "Recovery key verification failed",
                detail: error.localizedDescription
            )
            // Unreachable, the server has not said a word about the key.
            state = .failed(service.isNetworkConnected
                ? "Invalid recovery key. Check the key and try again."
                : "You're offline. Try again once you're connected.")
            errorReporter.report(.verificationFailed(error.localizedDescription))
        }
    }

    // MARK: - Device Check

    /// Checks whether other verified devices exist for interactive verification.
    private func checkForOtherDevices() async {
        do {
            let result = try await service.hasDevicesToVerifyAgainst()
            hasOtherDevices = result
        } catch {
            activityLog?.log(
                category: .auth, severity: .warning, source: "SessionVerification",
                summary: "Failed to check for other devices",
                detail: error.localizedDescription
            )
            // Default to true so SAS remains available as a fallback.
        }
    }

    // MARK: - Proxy Observation

    /// Continuously observes the proxy's ``SessionVerificationFlowState`` and maps
    /// transitions to ``VerificationState`` updates. Certain transitions trigger
    /// follow-up actions (auto-accepting incoming requests, starting SAS for outgoing).
    func stopObserving() {
        observationTask?.cancel()
        observationTask = nil
    }

    /// Maps a proxy flow state to UI state, performing any required follow-up actions.
    @MainActor
    // swiftlint:disable:next cyclomatic_complexity
    private func handleFlowState(_ flowState: SessionVerificationFlowState) async {
        switch flowState {
        case .idle:
            break

        case .requested:
            // Our own request — already handled in requestVerification()
            break

        case .receivedRequest(let details):
            await handleIncomingRequest(details)

        case .accepted:
            await handleAccepted()

        case .sasStarted:
            state = .sasStarted

        case .receivedData(let data):
            handleVerificationData(data)

        case .finished:
            activityLog?.log(
                category: .auth, severity: .info, source: "SessionVerification",
                summary: "Session verified via SAS"
            )
            state = .verified

        case .cancelled:
            guard !state.isTerminal else { return }
            activityLog?.log(
                category: .auth, severity: .warning, source: "SessionVerification",
                summary: "Verification cancelled by other device"
            )
            state = .cancelled

        case .failed:
            guard !state.isTerminal else { return }
            activityLog?.log(
                category: .auth, severity: .error, source: "SessionVerification",
                summary: "Verification failed"
            )
            state = .failed("Verification failed.")
            errorReporter.report(.verificationFailed("Verification failed."))
        }
    }

    // MARK: - Flow State Handlers

    /// Accepts the pending incoming request currently on the controller.
    ///
    /// Called once during init when `acceptingIncomingRequest` is `true`. The
    /// controller's flow state is expected to be `.receivedRequest` because
    /// `resetFlowState()` was skipped. If the state is something else, this
    /// method falls through silently and lets `observeFlowState()` handle it.
    @MainActor
    private func acceptPendingIncomingRequest() async {
        guard case .receivedRequest(let details) = controller.flowState else { return }
        await handleIncomingRequest(details)
    }

    /// Handles an incoming verification request from another device.
    ///
    /// Accepts the request automatically when the current state is idle
    /// (no outgoing flow in progress). After acceptance, the SDK fires
    /// `didAcceptVerificationRequest`, which transitions to `.accepted`
    /// and triggers ``handleAccepted()`` to start SAS negotiation.
    @MainActor
    private func isExpected(_ details: SessionVerificationRequestDetails) -> Bool {
        otherUserId == nil || otherUserId == details.senderProfile.userId
    }

    @MainActor
    private func handleIncomingRequest(_ details: SessionVerificationRequestDetails) async {
        activityLog?.log(
            category: .auth, severity: .info, source: "SessionVerification",
            summary: "Incoming verification request",
            metadata: ["deviceId": details.deviceId]
        )

        switch state {
        case .idle, .waitingForOtherDevice: break
        default: return
        }
        // While waiting for one person, a request from another must not take
        // their place: the emoji would be someone else's.
        guard isExpected(details) else { return }
        requestDetails = details

        state = .waitingForOtherDevice
        do {
            try await controller.acknowledgeVerificationRequest(
                senderId: details.senderProfile.userId,
                flowId: details.flowId
            )
            try await controller.acceptVerificationRequest()
            activityLog?.log(
                category: .auth, severity: .info, source: "SessionVerification",
                summary: "Accepted incoming verification request"
            )
        } catch {
            activityLog?.log(
                category: .auth, severity: .error, source: "SessionVerification",
                summary: "Failed to accept incoming request",
                detail: error.localizedDescription
            )
            state = .failed(error.readableDescription)
            errorReporter.report(.verificationFailed(error.localizedDescription))
        }
    }

    /// Called when the verification request has been accepted (by either side).
    /// Explicitly starts SAS negotiation — required for both outgoing and incoming paths.
    @MainActor
    private func handleAccepted() async {
        do {
            try await controller.startSasVerification()
        } catch {
            activityLog?.log(
                category: .auth, severity: .error, source: "SessionVerification",
                summary: "Failed to start SAS verification",
                detail: error.localizedDescription
            )
            state = .failed(error.readableDescription)
            errorReporter.report(.verificationFailed(error.localizedDescription))
        }
    }

    /// Maps SDK verification data to UI emoji or reports unsupported formats.
    @MainActor
    private func handleVerificationData(_ data: SessionVerificationData) {
        switch data {
        case .emojis(let sdkEmojis, _):
            emojis = sdkEmojis.enumerated().map { index, emoji in
                RelayInterface.VerificationEmoji(
                    id: index,
                    symbol: emoji.symbol(),
                    label: emoji.description()
                )
            }
            state = .showingEmojis
        case .decimals:
            state = .failed("Decimal verification is not supported.")
            errorReporter.report(.verificationFailed("Decimal verification is not supported."))
        }
    }
}
