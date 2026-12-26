import AVFoundation
import CallKit
import RelayInterface
import RelayKit
import UserNotifications

/// Serializes system calls from sync and extension-forwarded pushes.
@MainActor
final class CallCenter: NSObject, @preconcurrency CXProviderDelegate, SystemCallReporting {
    static let shared = CallCenter()
    private let provider: CXProvider
    private let controller = CXCallController()
    private let state = SystemCallState()
    private weak var manager: CallManager?
    private weak var service: MatrixService?
    private var roomId: String?
    private var cancelDeclines: (() -> Void)?
    private var pushCall: CallPush?
    private var callGeneration: UUID?
    private var callAccount: String?
    private var lastSyncFailure: String?
    var postMissed: ((String) -> Void)?
    private var preparing: Task<Void, Never>?
    private var ringHistory = CallRingHistory()
    private var restoringAnswer: Task<Void, Never>?
    var hasSystemCall: Bool { state.id != nil }
    func noteRing(in roomId: String) { ringHistory.noteRoom(roomId) }
    /// Whether a ring of this conversation was taken a moment ago.
    func rangLately(in roomId: String) -> Bool { ringHistory.rangLately(in: roomId) }
    private var incoming = false
    private var connected = false
    private var monitor: Task<Void, Never>?
    private var fallback: (() -> Void)?
    private var missed: (() -> Void)?
    private var changingMute = false
    private var queuedMute: (id: UUID, muted: Bool)?
    private var pendingReports: Set<UUID> = []
    private var deferredEnd: [UUID: CXCallEndedReason] = [:]
    private weak var localTest: InternalRTC?
    private var nearbyAnswer: UUID?
    private var audioOwned = false
    private var activatedCall: UUID?

    /// Credentials can arrive before the system grants the audio session.
    /// Never connect a stale room or silently switch to unmanaged audio.
    func awaitMatrixAudio(room: String) async throws {
        try Task.checkCancellation()
        guard let id = state.id, roomId == room, localTest == nil else { throw AudioFailure.unavailable }
        let limit = ContinuousClock.now + .seconds(15)
        while activatedCall != id {
            try Task.checkCancellation()
            guard state.id == id, roomId == room, ContinuousClock.now < limit else { throw AudioFailure.unavailable }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private enum AudioFailure: LocalizedError {
        case unavailable
        var errorDescription: String? { "CallKit could not activate audio for this call." }
    }
    private var endReason: CXCallEndedReason = .remoteEnded

    private override init() {
        let config = CXProviderConfiguration()
        config.supportedHandleTypes = [.generic]
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.includesCallsInRecents = false
        config.supportsVideo = true
        provider = CXProvider(configuration: config)
        super.init()
        state.reporter = self
        provider.setDelegate(self, queue: .main)
    }

    func start(manager: CallManager, service: MatrixService) {
        self.manager = manager
        self.service = service
        if localTest == nil, incoming, let id = state.id, callGeneration == nil {
            callGeneration = service.callSessionGeneration
            callAccount = service.userId()
            prepareIncoming(id)
        }
        manager.onBeginCall = { [weak self] room, video in self?.outgoing(room, video: video) }
        manager.onEndCall = { [weak self] in self?.finish() }
        manager.onDidEndCall = { [weak self] in self?.service?.noteKeepStoresOpenEnded() }
    }

    /// Attach only after the one-time LAN pairing has completed. No room,
    /// Matrix ring or call credentials are created by a local test.
    func startInternal(_ test: InternalRTC, incoming: Bool) {
        guard manager?.internalRTC === test, test.isBusy,
              let id = state.begin(incoming: incoming) else { test.stop("CallKit is busy"); return }
        localTest = test
        callAccount = service?.userId()
        self.incoming = incoming
        connected = false
        test.onStop = { [weak self] in
            guard let self, state.id == id else { return }
            finish()
        }
        test.onMute = { [weak self] muted in
            guard let self, state.id == id else { return }
            state.appMute(muted)
        }
        test.onConnected = { [weak self] in
            guard let self, state.id == id else { return }
            connected = true
            if !incoming { provider.reportOutgoingCall(with: id, connectedAt: .now) }
        }
        startMonitor()
        let name = "Metrix Nearby Call"
        if incoming {
            pendingReports.insert(id)
            provider.reportNewIncomingCall(with: id, update: update(name: name)) { [weak self] error in
                Task { @MainActor in
                    guard let self else { return }
                    self.pendingReports.remove(id)
                    if let reason = self.deferredEnd.removeValue(forKey: id) {
                        if error == nil { self.provider.reportCall(with: id, endedAt: .now, reason: reason) }
                    } else if error != nil, self.state.id == id {
                        self.finish(reason: .failed)
                    } else if self.nearbyAnswer == id {
                        self.requestNearbyAnswer(id)
                    }
                }
            }
        } else {
            let action = CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: name))
            controller.request(CXTransaction(action: action)) { [weak self] error in
                Task { @MainActor in
                    guard let self, self.state.id == id, error != nil else { return }
                    self.finish(reason: .failed)
                }
            }
        }
    }

    func answerNearby() {
        guard let id = state.id, localTest?.awaitingAnswer == true, incoming,
              !state.answered, nearbyAnswer == nil else { return }
        nearbyAnswer = id
        localTest?.markAnswering()
        if !pendingReports.contains(id) { requestNearbyAnswer(id) }
    }

    private func requestNearbyAnswer(_ id: UUID) {
        guard state.id == id, nearbyAnswer == id, !state.answered else { return }
        controller.request(CXTransaction(action: CXAnswerCallAction(call: id))) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self, self.state.id == id, self.nearbyAnswer == id, !self.state.answered else { return }
                self.nearbyAnswer = nil
                self.localTest?.allowAnotherAnswer()
            }
        }
    }

    private func startMonitor() {
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled, self?.state.id != nil {
                self?.refresh()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    /// - Parameter ring: The event that rings; nil for a call only seen to have begun.
    func receive(room: RoomSummary, ring: CallPush?, missed: @escaping () -> Void, busy: () -> Void, fallback: @escaping () -> Void) {
        if let ring {
            guard !ringHistory.contains(ring.eventId), ring.expiresAt > .now else { return }
            ringHistory.remember(ring)
        }
        ringHistory.noteRoom(room.id)
        if roomId == room.id, let id = state.id {
            // Room state may arrive before the encrypted ring. Attach its
            // expiry and event ID so answering and declining use this call.
            if incoming, !state.answered, pushCall == nil, let ring {
                pushCall = ring
                provider.reportCall(with: id, updated: update(name: NotificationPreview.current == .nothing ? "Metrix Call" : ring.callerName, video: ring.isVideo))
            }
            return
        }
        guard let id = state.begin(busy: manager?.isBusy != false, id: ring?.callUUID ?? UUID()) else { busy(); return }
        pushCall = ring
        callGeneration = service?.callSessionGeneration
        callAccount = service?.userId()
        self.missed = missed
        startMonitor()
        roomId = room.id
        lastSyncFailure = nil
        incoming = true
        connected = false
        self.fallback = fallback
        let update = update(
            name: ring.map { NotificationPreview.current == .nothing ? "Metrix Call" : $0.callerName }
                ?? NotificationPreview.current.callName(roomName: room.name, contactName: NotificationContacts.caller(in: room, service: service)),
            video: ring?.isVideo ?? false
        )
        pendingReports.insert(id)
        provider.reportNewIncomingCall(with: id, update: update) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.pendingReports.remove(id)
                if let reason = self.deferredEnd.removeValue(forKey: id) {
                    if error == nil { self.provider.reportCall(with: id, endedAt: .now, reason: reason) }
                    return
                }
                guard self.state.id == id else { return }
                if error != nil {
                    let ring = self.fallback
                    self.fallback = nil
                    self.finish(reason: .failed, record: ring == nil)
                    ring?()
                } else {
                    self.fallback = nil
                    CallRinger.shared.stop()
                }
            }
        }
    }

    func receivePush(_ dictionary: [AnyHashable: Any], mustReport: Bool, completion: @escaping () -> Void) {
        // PushKit calls on the main queue, and its handler is called there.
        nonisolated(unsafe) let completion = completion
        let payload = CallPush(dictionary: dictionary, allowExpired: true)
        let usable = payload.map { $0.expiresAt > .now && !ringHistory.contains($0.eventId) && state.id == nil && manager?.isBusy != true } ?? false
        guard usable, let payload, let id = state.begin(id: payload.callUUID) else {
            // One that comes during another call leaves its trace, once.
            if let payload, payload.expiresAt > .now, !ringHistory.contains(payload.eventId) {
                ringHistory.remember(payload)
                ringHistory.noteRoom(payload.roomId)
                if payload.roomId != roomId, payload.roomId != manager?.callRoomId { postMissed?(payload.roomId) }
            }
            guard mustReport else { completion(); return }
            // A mandatory duplicate report must never end the active UUID.
            let id = CallPush.reportID(proposed: payload?.callUUID, active: state.id)
            provider.reportNewIncomingCall(with: id, update: update(name: "Metrix")) { [weak self] error in
                Task { @MainActor in
                    if error == nil { self?.provider.reportCall(with: id, endedAt: .now, reason: .failed) }
                    completion()
                }
            }
            return
        }
        ringHistory.remember(payload)
        ringHistory.noteRoom(payload.roomId)
        pushCall = payload
        callGeneration = service?.callSessionGeneration
        callAccount = service?.userId()
        prepareIncoming(id)
        missed = { [weak self] in self?.postMissed?(payload.roomId) }
        roomId = payload.roomId
        lastSyncFailure = nil
        incoming = true
        connected = false
        startMonitor()
        let update = update(name: NotificationPreview.current == .nothing ? "Metrix Call" : payload.callerName, video: payload.isVideo)
        pendingReports.insert(id)
        provider.reportNewIncomingCall(with: id, update: update) { [weak self] error in
            Task { @MainActor in
                if let self {
                    self.pendingReports.remove(id)
                    if let reason = self.deferredEnd.removeValue(forKey: id), error == nil {
                        self.provider.reportCall(with: id, endedAt: .now, reason: reason)
                    } else if error != nil, self.state.id == id {
                        // Refused, by a Focus for one: the extension has already
                        // given its banner up for this ring.
                        self.missed?()
                        self.finish(reason: .failed)
                    }
                }
                completion()
            }
        }
    }

    private func prepareIncoming(_ id: UUID) {
        preparing?.cancel()
        preparing = Task { [weak self] in
            await self?.service?.prepareIncomingCall()
            guard !Task.isCancelled, let self, self.state.id == id else { return }
            if self.callAccount == nil { self.callAccount = self.service?.userId() }
        }
    }

    private func update(name: String, video: Bool = false) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.localizedCallerName = name
        update.remoteHandle = CXHandle(type: .generic, value: name)
        update.hasVideo = video
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        return update
    }

    private func outgoing(_ room: String, video: Bool) {
        if state.id != nil {
            if roomId == room {
                if incoming, !state.answered, let id = state.id {
                    state.joinedInApp()
                    controller.request(CXTransaction(action: CXAnswerCallAction(call: id))) { [weak self] error in
                        Task { @MainActor in
                            if error != nil, self?.state.id == id { self?.finish(reason: .failed, continueInApp: true) }
                        }
                    }
                }
                return
            }
            finish(reason: .answeredElsewhere, continueInApp: true)
        }
        guard let id = state.begin(incoming: false) else { return }
        roomId = room
        callGeneration = service?.callSessionGeneration
        callAccount = service?.userId()
        incoming = false
        connected = false
        startMonitor()
        let name = NotificationPreview.current.callName(
            roomName: service?.rooms.first(where: { $0.id == room })?.name ?? "Metrix Call")
        let action = CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: name))
        action.isVideo = video
        controller.request(CXTransaction(action: action)) { [weak self] error in
            Task { @MainActor in
                guard let self, self.state.id == id else { return }
                if error != nil { self.finish(reason: .failed, continueInApp: true) }
                else { self.provider.reportCall(with: id, updated: self.update(name: name, video: video)) }
            }
        }
    }

    private func refresh() {
        guard let id = state.id else { return }
        guard callGeneration == nil || callGeneration == service?.callSessionGeneration else { finish(); return }
        guard callAccount == nil || (service?.authState != .loggedOut && service?.userId() == callAccount) else {
            finish(); return
        }
        if let pushCall, !state.answered, pushCall.expiresAt <= .now {
            missed?()
            finish(reason: .unanswered)
            return
        }
        if let roomId, let room = service?.rooms.first(where: { $0.id == roomId }) {
            if incoming, state.answeredElsewhere(ownUserPresent: room.ownUserInRoomCall,
                joinedHere: manager?.callRoomId == roomId) {
                finish(reason: .answeredElsewhere); return
            }
        }
        if let pushCall {
            if case .error(let failure) = service?.syncState, lastSyncFailure != failure {
                lastSyncFailure = failure
                service?.startSyncIfNeeded()
            } else if service?.syncState == .running { lastSyncFailure = nil }
            if cancelDeclines == nil {
                cancelDeclines = service?.observeCallDeclines(roomId: pushCall.roomId, eventId: pushCall.eventId) { [weak self] in
                    guard self?.state.id == id, self?.state.answered == false else { return }
                    self?.finish(reason: .declinedElsewhere)
                }
            }
        }
        if state.timedOut(connected: connected) {
            if incoming, state.shouldPostMissed { missed?() }
            finish(reason: state.answered ? .failed : .unanswered)
            return
        }
        if let vm = manager?.activeCallViewModel {
            switch vm.state {
            case .connected:
                let direct = service?.rooms.first(where: { $0.id == roomId })?.isDirect == true
                if !connected, incoming || !direct || !vm.participants.isEmpty {
                    connected = true
                    if !incoming { provider.reportOutgoingCall(with: id, connectedAt: .now) }
                }
            case .failed:
                finish(reason: .failed); return
            case .disconnected:
                finish(); return
            default: break
            }
            if connected, service?.rooms.first(where: { $0.id == roomId })?.isDirect == true {
                if state.remoteDeparted(present: !vm.participants.isEmpty) {
                    finish(); return
                }
            }
            if connected, !changingMute {
                if state.pendingMute { applyMute(id: id, muted: state.muted) }
                else { state.appMute(!vm.isLocalMicrophoneEnabled) }
            }
        } else if incoming, let roomId,
                  let room = service?.rooms.first(where: { $0.id == roomId }),
                  state.roomEnded(hasCall: room.hasRoomCall) {
            if state.shouldPostMissed { missed?() }
            finish()
        }
    }

    private func prepareAudio() throws {
        audioOwned = true
        try SystemCallAudio.prepare()
    }

    private func finish(reason: CXCallEndedReason = .remoteEnded, continueInApp: Bool = false,
                        report: Bool = true, record: Bool = true) {
        guard let id = state.id else { return }
        nearbyAnswer = nil
        if record, !continueInApp, let account = callAccount, service?.authState == .loggedIn(userId: account) {
            let room = roomId
            let title = room.flatMap { id in service?.rooms.first { $0.id == id }?.name }
                ?? (localTest == nil ? String(localized: "Metrix Call") : String(localized: "Nearby Voice"))
            CallRecents.shared.save(.init(id: id, roomID: room, title: title, date: .now,
                                          incoming: incoming, connected: connected), account: account)
        }
        let attempt = manager?.callAttempt
        activatedCall = nil
        endReason = reason
        state.end(report: report)
        service?.noteKeepStoresOpenEnded()
        monitor?.cancel()
        restoringAnswer?.cancel()
        restoringAnswer = nil
        preparing?.cancel()
        preparing = nil
        callGeneration = nil
        callAccount = nil
        pushCall = nil
        cancelDeclines?()
        cancelDeclines = nil
        fallback = nil
        missed = nil
        roomId = nil
        CallRinger.shared.stop()
        if let test = localTest {
            localTest = nil
            test.stop(reason == .failed ? "CallKit failed" : "Ended")
            if audioOwned {
                audioOwned = false
                SystemCallAudio.release()
                try? SystemCallAudio.restore()
            }
            return
        }
        if audioOwned {
            audioOwned = false
            SystemCallAudio.release()
        }
        if continueInApp { try? SystemCallAudio.restore(); return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let attempt { await manager?.endCall(ifCurrent: attempt) }
            if state.id == nil, manager?.isBusy != true { try? SystemCallAudio.restore() }
            service?.noteKeepStoresOpenEnded()
        }
    }

    func ended(_ id: UUID) {
        if pendingReports.contains(id) { deferredEnd[id] = endReason }
        else { provider.reportCall(with: id, endedAt: .now, reason: endReason) }
    }

    func requestMute(_ id: UUID, muted: Bool) {
        controller.request(CXTransaction(action: CXSetMutedCallAction(call: id, muted: muted))) { _ in }
    }

    func providerDidReset(_ provider: CXProvider) {
        deferredEnd.removeAll()
        finish(reason: .failed, report: false)
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard state.id == action.callUUID else { action.fail(); return }
        guard !incoming else { action.fail(); return }
        do { try prepareAudio() }
        catch { action.fail(); finish(reason: .failed); return }
        provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: .now)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard state.id == action.callUUID else { action.fail(); return }
        if let pushCall, pushCall.expiresAt <= .now {
            action.fail()
            finish(reason: .unanswered)
            return
        }
        guard incoming else { action.fail(); return }
        if let localTest {
            guard state.answer(action.callUUID) else { action.fail(); return }
            nearbyAnswer = nil
            localTest.markAnswering()
            do { try prepareAudio(); action.fulfill() }
            catch { action.fail(); finish(reason: .failed) }
            return
        }
        guard state.answer(action.callUUID), let roomId else { action.fail(); return }
        do { try prepareAudio() }
        catch { action.fail(); missed?(); finish(reason: .failed); return }
        action.fulfill()
        let video = pushCall?.isVideo ?? false
        restoringAnswer = Task { [weak self] in
            guard let self else { return }
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while !Task.isCancelled, state.id == action.callUUID,
                  (service?.isCallSessionReady(roomId: roomId) != true || manager == nil), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, state.id == action.callUUID else { return }
            guard let manager, let service, service.isCallSessionReady(roomId: roomId) else {
                 missed?(); finish(reason: .failed); return
            }
            if manager.isBusy, manager.callRoomId == roomId { return }
            let joined = await manager.join(roomId: roomId, video: video, matrixService: service,
                                            errorReporter: service.errorReporter)
            if !joined, state.id == action.callUUID { missed?(); finish(reason: .failed) }
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard state.id == action.callUUID else { action.fail(); return }
        if incoming, !state.answered, let payload = pushCall {
            let generation = callGeneration
            let account = callAccount
            Task { [weak self] in
                guard let service = self?.service, service.callSessionGeneration == generation else { return }
                // The end of the call, below, lets iOS suspend Metrix.
                await service.withStores {
                    let deadline = min(payload.expiresAt, Date.now.addingTimeInterval(20))
                    if !service.isCallSessionReady(roomId: payload.roomId) {
                        await service.prepareIncomingCall()
                    }
                    var attempts = 0
                    while !Task.isCancelled, Date.now < deadline, service.callSessionGeneration == generation {
                        guard account == nil || service.userId() == account else { return }
                        if service.isCallSessionReady(roomId: payload.roomId) {
                            do {
                                try await service.declineIncomingCall(roomId: payload.roomId, eventId: payload.eventId)
                                return
                            } catch {
                                attempts += 1
                                if attempts >= 3 { break }
                            }
                        }
                        try? await Task.sleep(for: .milliseconds(attempts == 0 ? 200 : 800))
                    }
                }
            }
        }
        finish()
        action.fulfill()
        CallRinger.shared.stop()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard state.systemMute(action.callUUID, muted: action.isMuted) else {
            action.fail(); return
        }
        if let localTest {
            localTest.setMuted(action.isMuted)
            state.muteApplied()
            action.fulfill()
            return
        }
        if changingMute {
            queuedMute = (action.callUUID, action.isMuted)
            action.fulfill()
            return
        }
        guard manager?.activeCallViewModel?.state == .connected else { action.fulfill(); return }
        applyMute(id: action.callUUID, muted: action.isMuted, action: action)
    }

    private func applyMute(id: UUID, muted: Bool, action: CXSetMutedCallAction? = nil) {
        guard let vm = manager?.activeCallViewModel else { action?.fail(); return }
        changingMute = true
        Task {
            defer {
                changingMute = false
                if let next = queuedMute {
                    queuedMute = nil
                    if state.id == next.id {
                        state.systemMute(next.id, muted: next.muted)
                        applyMute(id: next.id, muted: next.muted)
                    }
                }
            }
            do {
                if vm.isLocalMicrophoneEnabled == muted { try await vm.toggleMicrophone() }
                if state.id == id, queuedMute == nil { state.muteApplied(); state.appMute(!vm.isLocalMicrophoneEnabled) }
                guard let action, !action.isComplete else { return }
                if state.id == id, vm.isLocalMicrophoneEnabled != muted { action.fulfill() }
                else { action.fail() }
            } catch {
                if state.id == id, queuedMute == nil { state.muteApplied(); state.appMute(!vm.isLocalMicrophoneEnabled) }
                if let action, !action.isComplete { action.fail() }
            }
        }
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        guard state.id != nil else { return }
        if let localTest {
            guard audioOwned, !incoming || state.answered else { return }
            localTest.activate()
            return
        }
        guard audioOwned else { return }
        do {
            try SystemCallAudio.activated()
            activatedCall = state.id
        } catch {
            // A call that had sound goes on without it and says so.
            if manager?.activeCallViewModel?.state != .connected { finish(reason: .failed) }
        }
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        activatedCall = nil
        if localTest != nil, audioOwned { finish(reason: .failed); return }
        if audioOwned { SystemCallAudio.deactivated() }
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        guard let callAction = action as? CXCallAction, state.id == callAction.callUUID else { return }
        finish(reason: .failed)
    }
}
