/// Decides what a call's sound does when iOS, CallKit or a device gets in the
/// way. It only takes events and returns actions; ``CallAudio`` carries them
/// out. The rules are in docs/contracts/CALL-AUDIO-001.md.
struct CallAudioPolicy {
    enum Event: Equatable, Sendable {
        /// CallKit has the call and will switch the session on.
        case prepared
        /// CallKit switched the session on, or took it back.
        case activated, deactivated
        /// CallKit's call is over; then LiveKit has the session again.
        case released, restored
        /// The microphone is live, and the call has ended.
        case joined, left
        case interrupted
        case interruptionEnded(shouldResume: Bool)
        /// The app came to the front.
        case foreground
        case servicesLost, servicesReset
        case routeChanged(lostHeadset: Bool)
        case engineChecked(running: Bool)
        /// The person asked for the sound back.
        case resume
        /// The last `start` or `restart` did not work.
        case failed
    }

    enum Action: Equatable, Sendable {
        /// Let the engine run in a session that is already on, or stop it.
        case start, stop
        /// Set up category, session and engine anew.
        case restart
        /// Only the category: the session is not ours to switch on.
        case configure
        case useReceiver, useSpeaker
        /// Look, in a moment, whether the engine runs.
        case checkEngine
    }

    private enum Owner { case nobody, liveKit, callKit }

    private(set) var isPaused = false
    private var owner = Owner.nobody
    private var joined = false
    /// Whether the session is on, or ours to switch on again.
    private var granted = false
    private var interrupted = false
    private var onReceiver = false
    /// Rebuilt since the engine last ran.
    private var repaired = false
    /// Tried on the person's word although CallKit holds the session.
    private var borrowed = false

    var isIdle: Bool { owner == .nobody }

    mutating func apply(_ event: Event) -> [Action] {
        switch event {
        case .prepared:
            begin(.callKit)
        case .joined:
            joined = true
            if owner == .nobody { begin(.liveKit) }
        case .restored:
            guard owner != .liveKit else { return [] }
            begin(joined ? .liveKit : .nobody)
        case .released:
            guard owner == .callKit else { return [] }
            begin(.nobody)
            return [.stop]
        case .left:
            joined = false
            if owner == .liveKit { begin(.nobody) }
            guard onReceiver else { return [] }
            onReceiver = false
            return [.useSpeaker]
        default:
            return isIdle ? [] : during(event)
        }
        return []
    }

    private mutating func begin(_ owner: Owner) {
        self.owner = owner
        granted = owner == .liveKit
        isPaused = false
        interrupted = false
        repaired = false
        borrowed = false
    }

    private mutating func during(_ event: Event) -> [Action] {
        switch event {
        case .activated:
            guard owner == .callKit else { return [] }
            granted = true
            borrowed = false
            isPaused = false
            return [.start]
        case .deactivated:
            guard owner == .callKit, granted else { return [] }
            granted = false
            isPaused = true
            return [.stop]
        case .resume:
            guard isPaused else { return [] }
            borrowed = !granted
            granted = true
            return restart()
        case .failed:
            isPaused = true
            if borrowed { granted = false }
            borrowed = false
            return []
        case .servicesReset where !granted:
            return [.configure]
        case .routeChanged(let lostHeadset):
            var actions: [Action] = []
            // LiveKit's own category falls back to the loudspeaker. Someone
            // who listened in private did not choose that.
            if lostHeadset, owner == .liveKit, !onReceiver {
                onReceiver = true
                actions.append(.useReceiver)
            }
            if joined, !isPaused { actions.append(.checkEngine) }
            return actions
        default:
            return granted ? whileGranted(event) : []
        }
    }

    private mutating func whileGranted(_ event: Event) -> [Action] {
        switch event {
        case .interrupted:
            interrupted = true
            guard !isPaused else { return [] }
            isPaused = true
            return [.stop]
        case .interruptionEnded(let shouldResume):
            interrupted = false
            // Sound that already runs again needs it too: WebRTC switches the
            // session off whenever an interruption ends.
            return shouldResume || !isPaused ? restart() : []
        case .foreground:
            guard interrupted || isPaused else { return [] }
            return restart()
        case .servicesLost:
            isPaused = true
            return []
        case .servicesReset:
            return restart()
        case .engineChecked(let running):
            guard joined, !isPaused else { return [] }
            if running { repaired = false; return [] }
            guard !repaired else {
                isPaused = true
                return [.stop]
            }
            let actions = restart()
            repaired = true
            return actions + [.checkEngine]
        default:
            return []
        }
    }

    private mutating func restart() -> [Action] {
        isPaused = false
        interrupted = false
        repaired = false
        return [.restart]
    }
}
