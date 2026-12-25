import AVFoundation
import LiveKit
import Observation
import os
#if os(iOS)
import UIKit
#endif

/// The audio session and LiveKit's engine, or a test's stand-in.
@MainActor
protocol CallAudioDevice: AnyObject {
    var engineRuns: Bool { get }
    /// Whether the person has yet to say if the microphone may be used. The
    /// engine cannot record then, and trying blocks until they have.
    var awaitsPermission: Bool { get }
    /// - Parameter muted: What a microphone started by this begins with.
    func perform(_ action: CallAudioPolicy.Action, muted: Bool) throws
    /// Tells of interruptions, resets and routes from now on.
    func watch(_ report: @escaping @MainActor (CallAudioPolicy.Event) -> Void)
}

/// Keeps a call's sound alive. LiveKit and CallKit do most of it; this does
/// what they leave undone, as ``CallAudioPolicy`` decides.
@MainActor
@Observable
final class CallAudio {
    static let shared = CallAudio(device: LiveKitAudioDevice())

    /// Whether the call goes on without sound.
    private(set) var isPaused = false

    @ObservationIgnored private let device: any CallAudioDevice
    @ObservationIgnored private let checkAfter: Duration
    @ObservationIgnored private var policy = CallAudioPolicy()
    @ObservationIgnored private var watching = false
    @ObservationIgnored private var check: Task<Void, Never>?
    @ObservationIgnored private var call: (id: UUID, isMuted: () -> Bool, onRouteChange: () -> Void)?
    @ObservationIgnored private let log = Logger(subsystem: "RelayKit", category: "CallAudio")

    /// - Parameter checkAfter: Time for WebRTC to begin a rebuild of its own;
    ///   the check then waits for the thread that does it.
    init(device: any CallAudioDevice, checkAfter: Duration = .seconds(2)) {
        self.device = device
        self.checkAfter = checkAfter
    }

    /// A call starts to connect.
    ///
    /// - Returns: What to end it with, so that a call that ends late does not
    ///   end the next one's sound.
    func begin(isMuted: @escaping () -> Bool, onRouteChange: @escaping () -> Void) -> UUID {
        let id = UUID()
        call = (id, isMuted, onRouteChange)
        handle(.began)
        return id
    }

    /// The call's microphone is live.
    func join(_ id: UUID) {
        guard call?.id == id else { return }
        handle(.joined)
    }

    func leave(_ id: UUID) {
        guard call?.id == id else { return }
        call = nil
        handle(.left)
    }

    func resume() { handle(.resume) }

    /// CallKit's call is over, and `work` gives the session back to LiveKit.
    func restore(_ work: () throws -> Void) throws {
        do {
            try work()
        } catch {
            // A call that goes on without CallKit has no sound now: said, and
            // tried again when the person asks.
            handle(.restored)
            handle(.failed)
            throw error
        }
        handle(.restored)
    }

    /// - Returns: Why the sound could not be started, if so.
    @discardableResult
    func handle(_ event: CallAudioPolicy.Event) -> (any Error)? {
        if !watching {
            // Kept up between calls: WebRTC does not forget an interruption
            // when a call ends either.
            watching = true
            device.watch { [weak self] in self?.handle($0) }
        }
        var failure: (any Error)?
        for action in policy.apply(event) {
            guard failure == nil else { break }
            log.info("\(String(describing: event), privacy: .public): \(String(describing: action), privacy: .public)")
            if action == .checkEngine { checkSoon(); continue }
            do {
                try device.perform(action, muted: call?.isMuted() ?? false)
            } catch {
                log.error("\(String(describing: action), privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                guard action.startsSound else { continue }
                failure = error
                _ = policy.apply(.failed)
            }
        }
        if isPaused != policy.isPaused { isPaused = policy.isPaused }
        if policy.isIdle || policy.isPaused { check?.cancel(); check = nil }
        if case .routeChanged = event { call?.onRouteChange() }
        return failure
    }

    private func checkSoon() {
        check?.cancel()
        check = Task { [weak self, checkAfter] in
            repeat {
                try? await Task.sleep(for: checkAfter)
                guard !Task.isCancelled, self != nil else { return }
            } while self?.device.awaitsPermission == true
            guard let self else { return }
            handle(.engineChecked(running: device.engineRuns))
        }
    }
}

private final class LiveKitAudioDevice: CallAudioDevice {
    var engineRuns: Bool { AudioManager.shared.isEngineRunning }
    var awaitsPermission: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined }

    func perform(_ action: CallAudioPolicy.Action, muted: Bool) throws {
        let audio = AudioManager.shared
        switch action {
        case .start:
            try audio.setEngineAvailability(.default)
        case .stop:
            try audio.setEngineAvailability(.none)
        case .restart(let recording):
            // Without availability WebRTC lets go of its engine, so the next
            // one is new. LiveKit sets up its own session with it.
            try? audio.setEngineAvailability(.none)
            #if os(iOS)
            if !audio.audioSession.isAutomaticConfigurationEnabled {
                try SystemCallAudio.configure()
                try AVAudioSession.sharedInstance().setActive(true)
            }
            #endif
            // A rebuild that failed inside WebRTC has forgotten that anyone
            // recorded. Asking for it unmutes, so only while nothing can run,
            // and with the call's own mute set before it can.
            if recording, !awaitsPermission, !audio.engineAvailability.isInputAvailable {
                defer { audio.isMicrophoneMuted = muted }
                try audio.startLocalRecording()
            }
            try audio.setEngineAvailability(.default)
        #if os(iOS)
        case .configure:
            try SystemCallAudio.configure()
        case .useReceiver:
            audio.isSpeakerOutputPreferred = false
        case .useSpeaker:
            audio.isSpeakerOutputPreferred = true
        #endif
        default:
            break
        }
    }

    /// Called once: this lives as long as the app.
    func watch(_ report: @escaping @MainActor (CallAudioPolicy.Event) -> Void) {
        let report = Report(send: report)
        // WebRTC listens from here on at the latest, so it hears each
        // notification before this does and has reacted by then.
        AudioManager.prepare()
        #if os(macOS)
        AudioManager.shared.onDeviceUpdate = { _ in report(.routeChanged(lostHeadset: false)) }
        #else
        func observe(_ name: Notification.Name, _ read: @escaping @Sendable (Notification) -> CallAudioPolicy.Event?) {
            _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
                read(note).map(report.callAsFunction)
            }
        }
        observe(AVAudioSession.interruptionNotification, Self.interruption)
        observe(AVAudioSession.routeChangeNotification, Self.route)
        observe(AVAudioSession.mediaServicesWereLostNotification) { _ in .servicesLost }
        observe(AVAudioSession.mediaServicesWereResetNotification) { _ in .servicesReset }
        observe(UIApplication.didBecomeActiveNotification) { _ in .foreground }
        #endif
    }

    /// Reports from callbacks on any thread, in order. It never waits for the
    /// main thread, which may itself be waiting for the thread that calls.
    private nonisolated struct Report: Sendable {
        let send: @MainActor (CallAudioPolicy.Event) -> Void

        func callAsFunction(_ event: CallAudioPolicy.Event) {
            DispatchQueue.main.async { MainActor.assumeIsolated { send(event) } }
        }
    }

    #if os(iOS)
    private nonisolated static func interruption(_ note: Notification) -> CallAudioPolicy.Event? {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
        guard type == .ended else { return .interrupted }
        let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        return .interruptionEnded(shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
    }

    private nonisolated static func route(_ note: Notification) -> CallAudioPolicy.Event? {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return nil }
        switch AVAudioSession.RouteChangeReason(rawValue: raw) {
        case .oldDeviceUnavailable:
            let old = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let headsets: Set<AVAudioSession.Port> = [.headphones, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .usbAudio]
            return .routeChanged(lostHeadset: old?.outputs.contains { headsets.contains($0.portType) } == true)
        case .newDeviceAvailable, .noSuitableRouteForCategory:
            return .routeChanged(lostHeadset: false)
        default:
            // A new category or an override: this code or the person did that.
            return nil
        }
    }
    #endif
}

#if os(iOS)
/// CallKit owns activation; LiveKit retains ownership of the media engine.
@MainActor
public enum SystemCallAudio {
    public static func prepare() throws {
        AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = false
        try AudioManager.shared.setEngineAvailability(.none)
        try configure()
        CallAudio.shared.handle(.prepared)
    }

    static func configure() throws {
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat,
                                                       options: [.allowBluetoothHFP])
    }

    /// CallKit switched the session on.
    public static func activated() throws {
        if let error = CallAudio.shared.handle(.activated) { throw error }
    }

    /// CallKit took the session; the call may go on without sound.
    public static func deactivated() { CallAudio.shared.handle(.deactivated) }

    /// The system call is over.
    public static func release() { CallAudio.shared.handle(.released) }

    public static func restore() throws {
        AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = true
        try CallAudio.shared.restore { try AudioManager.shared.setEngineAvailability(.default) }
    }
}
#endif
