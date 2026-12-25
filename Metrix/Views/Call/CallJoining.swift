import Foundation
import RelayInterface

extension CallManager {
    /// Joins the call in a room, or starts one.
    ///
    /// The user may hang up, or a second request arrive, at any point while
    /// this waits for the server. After each wait it checks that this is
    /// still the call that is wanted, so a call that was hung up never goes
    /// on to connect and open the microphone.
    ///
    /// - Parameters:
    ///   - rings: Whether the user starts the call rather than joins one: the
    ///     other person is rung once it connects.
    ///   - onReady: Called when there is a call to show.
    /// - Returns: Whether the call connected.
    @discardableResult
    func join(
        roomId: String,
        video: Bool,
        rings: Bool = false,
        matrixService: any MatrixServiceProtocol,
        errorReporter: ErrorReporter,
        onReady: @escaping @MainActor () -> Void = {}
    ) async -> Bool {
        guard let attempt = begin(roomId: roomId, video: video) else { return false }
        onUnexpectedEnd = { errorReporter.report(.callFailed($0)) }

        let made = await matrixService.makeCallViewModel(roomId: roomId)
        guard isCurrent(attempt) else { return false }
        guard let viewModel = made else {
            await endCall()
            errorReporter.report(.callFailed(
                "Metrix could not tell whether this room is encrypted, so it did not start the call. Try again in a moment."
            ))
            return false
        }

        // Defer the observable state change + window open to the next
        // run-loop iteration. Setting activeCallViewModel invalidates the
        // CallWindowView body across window boundaries; if that fires during
        // an active layout pass the recursive constraint update crash occurs.
        DispatchQueue.main.async { [self] in
            guard isCurrent(attempt) else { return }
            activeCallViewModel = viewModel
            onReady()
        }

        do {
            let creds = try await matrixService.callCredentials(for: roomId)
            guard isCurrent(attempt) else { return false }
            #if os(iOS)
            try await CallCenter.shared.awaitMatrixAudio(room: roomId)
            guard isCurrent(attempt) else { return false }
            #endif
            try await viewModel.connect(
                url: creds.livekitURL,
                token: creds.token,
                sfuServiceURL: creds.sfuServiceURL,
                video: video
            )
            guard isCurrent(attempt) else {
                await viewModel.disconnect()
                return false
            }
            isPreparingCredentials = false
            if rings, viewModel.participants.isEmpty {
                monitorOutgoingRing(roomId: roomId, video: video, attempt: attempt,
                                    service: matrixService, reporter: errorReporter, model: viewModel)
            }
            return true
        } catch {
            // Hung up meanwhile: that is not a failure to report, and the
            // state now belongs to whatever came after.
            guard isCurrent(attempt) else { return false }
            // Surface the failure and fully tear down the call so the call
            // button (disabled while busy) is re-enabled.
            if !(error is CancellationError) {
                errorReporter.report(.callFailed(error.readableDescription))
            }
            await endCall()
            return false
        }
    }

    private func monitorOutgoingRing(roomId: String, video: Bool, attempt: Int,
                                     service: any MatrixServiceProtocol, reporter: ErrorReporter,
                                     model: any CallViewModelProtocol) {
        ringTask = Task { [weak self] in
            let started = Date.now
            do {
                guard !Task.isCancelled, model.participants.isEmpty,
                      try await service.ringForCall(roomId: roomId, isVideo: video),
                      let self, self.isCurrent(attempt), !Task.isCancelled else { return }
                self.isRinging = true
                defer {
                    if self.isCurrent(attempt) { self.isRinging = false }
                }
                let deadline = ContinuousClock.now + .seconds(30)
                let decline = Task { [weak self] in
                    guard await service.awaitRemoteDecline(roomId: roomId, since: started),
                          !Task.isCancelled, let self, self.isCurrent(attempt),
                          model.participants.isEmpty else { return }
                    await self.endCall(ifCurrent: attempt)
                }
                self.declineTask = decline
                defer { decline.cancel() }
                while self.isCurrent(attempt), !Task.isCancelled {
                    if !model.participants.isEmpty { return }
                    if ContinuousClock.now >= deadline {
                        await self.endCall(ifCurrent: attempt)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
            } catch {
                guard !Task.isCancelled, let self, self.isCurrent(attempt), model.participants.isEmpty else { return }
                reporter.report(.callFailed("Could not ring the other person. " + error.readableDescription))
                await self.endCall(ifCurrent: attempt)
            }
        }
    }
}
