import AVFoundation
import CallKit
import RelayInterface
import RelayKit

/// Only calls delivered to the running app are handled here. No VoIP push route exists.
@MainActor
final class CallCenter: NSObject, @preconcurrency CXProviderDelegate, SystemCallReporting {
    static let shared = CallCenter()
    private let provider: CXProvider
    private let controller = CXCallController()
    private let state = SystemCallState()
    private weak var manager: CallManager?
    private weak var service: MatrixService?
    private var roomId: String?
    private var incoming = false
    private var connected = false
    private var monitor: Task<Void, Never>?
    private var fallback: (() -> Void)?
    private var missed: (() -> Void)?
    private var changingMute = false
    private var queuedMute: (id: UUID, muted: Bool)?
    private var pendingReports: Set<UUID> = []
    private var deferredEnd: [UUID: CXCallEndedReason] = [:]
    private var audioOwned = false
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
        manager.onBeginCall = { [weak self] room in self?.outgoing(room) }
        manager.onEndCall = { [weak self] in self?.finish() }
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

    func receive(room: RoomSummary, missed: @escaping () -> Void, busy: () -> Void, fallback: @escaping () -> Void) {
        guard let id = state.begin(busy: manager?.isBusy != false) else { busy(); return }
        self.missed = missed
        startMonitor()
        roomId = room.id
        incoming = true
        connected = false
        self.fallback = fallback
        let update = update(name: NotificationPreview.current.callName(roomName: room.name))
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
                    self.finish(reason: .failed)
                    ring?()
                } else {
                    self.fallback = nil
                    CallRinger.shared.stop()
                }
            }
        }
    }

    private func update(name: String) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.localizedCallerName = name
        update.remoteHandle = CXHandle(type: .generic, value: name)
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        return update
    }

    private func outgoing(_ room: String) {
        if state.id != nil {
            if roomId == room {
                if incoming, !state.answered, let id = state.id {
                    state.joinedInApp()
                    do { try prepareAudio() } catch { finish(reason: .failed, continueInApp: true); return }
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
        incoming = false
        connected = false
        startMonitor()
        let name = NotificationPreview.current.callName(
            roomName: service?.rooms.first(where: { $0.id == room })?.name ?? "Metrix Call")
        do { try prepareAudio() }
        catch { finish(reason: .failed, continueInApp: true); return }
        let action = CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: name))
        controller.request(CXTransaction(action: action)) { [weak self] error in
            Task { @MainActor in
                guard let self, self.state.id == id else { return }
                if error != nil { self.finish(reason: .failed, continueInApp: true) }
                else { self.provider.reportCall(with: id, updated: self.update(name: name)) }
            }
        }
    }

    private func refresh() {
        guard let id = state.id else { return }
        guard service?.authState != .loggedOut else {
            finish(); return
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
        // Room summaries cannot identify answers on another device; those rings time out.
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

    private func finish(reason: CXCallEndedReason = .remoteEnded, continueInApp: Bool = false, report: Bool = true) {
        guard state.id != nil else { return }
        let attempt = manager?.callAttempt
        endReason = reason
        state.end(report: report)
        monitor?.cancel()
        fallback = nil
        missed = nil
        roomId = nil
        CallRinger.shared.stop()
        if audioOwned {
            audioOwned = false
            try? SystemCallAudio.activate(false)
        }
        if continueInApp { try? SystemCallAudio.restore(); return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let attempt { await manager?.endCall(ifCurrent: attempt) }
            if state.id == nil, manager?.isBusy != true { try? SystemCallAudio.restore() }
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
        provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: .now)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard state.answer(action.callUUID), let roomId, let manager, let service else {
            action.fail(); return
        }
        do { try prepareAudio() }
        catch { action.fail(); finish(reason: .failed); return }
        action.fulfill()
        if manager.isBusy, manager.callRoomId == roomId { return }
        Task {
            guard state.id == action.callUUID else { return }
            let joined = await manager.join(roomId: roomId, video: false, matrixService: service,
                                            errorReporter: service.errorReporter)
            if !joined, state.id == action.callUUID { finish(reason: .failed) }
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard state.id == action.callUUID else { action.fail(); return }
        finish()
        action.fulfill()
        CallRinger.shared.stop()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard state.systemMute(action.callUUID, muted: action.isMuted) else {
            action.fail(); return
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
        guard let vm = manager?.activeCallViewModel else { return }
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
                action?.fulfill()
            } catch {
                if state.id == id, queuedMute == nil { state.muteApplied(); state.appMute(!vm.isLocalMicrophoneEnabled) }
                action?.fail()
            }
        }
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        guard state.id != nil else { return }
        do { try SystemCallAudio.activate(true) }
        catch { finish(reason: .failed) }
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        if audioOwned { try? SystemCallAudio.activate(false) }
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        guard let callAction = action as? CXCallAction, state.id == callAction.callUUID else { return }
        finish(reason: .failed)
    }
}
