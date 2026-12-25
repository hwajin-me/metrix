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
        /// The call starts to connect, its microphone is live, and it has
        /// ended.
        case began, joined, left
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

    enum Action: Hashable, Sendable {
        /// Let the engine run in a session that is already on, or stop it.
        case start, stop
        /// Set up category, session and engine anew, and with a live
        /// microphone the recording: a rebuild that failed has ended it.
        case restart(recording: Bool)
        /// Only the category: the session is not ours to switch on.
        case configure
        case useReceiver, useSpeaker
        /// Look, in a moment, whether the engine runs.
        case checkEngine

        var startsSound: Bool {
            switch self {
            case .start, .restart: true
            default: false
            }
        }
    }

    private enum Owner { case nobody, liveKit, callKit }

    private(set) var isPaused = false
    private var owner = Owner.nobody
    private var present = false
    private var joined = false
    /// Whether the session is on, or ours to switch on again.
    private var granted = false
    /// Mirrors what WebRTC remembers, which outlasts a call: at the end of an
    /// interruption, or when the app comes to the front during one, it switches
    /// the session off, even if the sound has long been back.
    private var interrupted = false
    private var onReceiver = false
    /// Rebuilt since the engine last ran.
    private var repaired = false
    /// Tried on the person's word although CallKit holds the session.
    private var borrowed = false

    var isIdle: Bool { owner == .nobody }

    mutating func apply(_ event: Event) -> [Action] {
        defer {
            switch event {
            case .interrupted: interrupted = true
            case .interruptionEnded, .foreground: interrupted = false
            default: break
            }
        }
        switch event {
        case .prepared:
            begin(.callKit)
            return forgetReceiver()
        case .began:
            present = true
            guard owner == .nobody else { return [] }
            begin(.liveKit)
            // The engine is the app's, not the call's: the last call may have
            // left it stopped.
            return forgetReceiver() + [.start]
        case .joined:
            joined = true
            return granted && !isPaused ? [.checkEngine] : []
        case .restored:
            guard owner != .liveKit else { return [] }
            begin(present ? .liveKit : .nobody)
        case .released:
            guard owner == .callKit else { return [] }
            begin(.nobody)
            return [.stop]
        case .left:
            present = false
            joined = false
            if owner == .liveKit { begin(.nobody) }
        default:
            return isIdle ? [] : during(event)
        }
        return []
    }

    /// Not when the call ends: voices still come in until the room has let go,
    /// and would come from the loudspeaker.
    private mutating func forgetReceiver() -> [Action] {
        guard onReceiver else { return [] }
        onReceiver = false
        return [.useSpeaker]
    }

    private mutating func begin(_ owner: Owner) {
        self.owner = owner
        granted = owner == .liveKit
        isPaused = false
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
            return joined ? [.start, .checkEngine] : [.start]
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
            guard !isPaused else { return [] }
            isPaused = true
            return [.stop]
        case .interruptionEnded(let shouldResume):
            // Also sound that already runs again: see `interrupted`.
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
            return actions
        default:
            return []
        }
    }

    private mutating func restart() -> [Action] {
        isPaused = false
        repaired = false
        return joined ? [.restart(recording: true), .checkEngine] : [.restart(recording: false)]
    }
}
