import AVFoundation
import CryptoKit
import Network
import SwiftUI

@MainActor
protocol InternalRTCMedia: AnyObject {
    func start(send: @escaping @MainActor (Data) -> Void, interrupted: @escaping @MainActor () -> Void) throws
    func play(_ bytes: Data)
    func stop()
}

/// Direct two-party voice on the local network. Each invitation uses a
/// fresh pairing code and expires if the peer never connects.
@MainActor @Observable
final class InternalRTC {
    static let frameBytes = 640 // 20 ms of signed little-endian mono PCM at 16 kHz
    private static let service = "_metrix-rtc._tcp"
    private(set) var isBusy = false
    private(set) var connected = false
    private(set) var awaitingAnswer = false
    private(set) var code = ""
    private(set) var status = "Ready"
    private(set) var muted = false
    private var token = UUID()
    private var listener: NWListener?
    private var link: NWConnection?
    private var audio: (any InternalRTCMedia)?
    private let makeMedia: () -> any InternalRTCMedia

    init(makeMedia: @escaping () -> any InternalRTCMedia = { InternalRTCAudio() }) {
        self.makeMedia = makeMedia
    }
    private var deadline: Task<Void, Never>?
    private var paired = false
    private var remoteReady = false
    private var inFlight = 0
    private var lastFrame = ContinuousClock.now
    var onStop: (() -> Void)?
    var onConnected: (() -> Void)?
    var onMute: ((Bool) -> Void)?

    static func pairingKey(_ code: String) -> Data? {
        guard code.utf8.count == 24, let data = Data(base64Encoded: code), data.count == 16,
              data.base64EncodedString() == code else { return nil }
        return Data("metrix.internal.rtc.v1".utf8) + data
    }

    func begin(joining input: String?, manager: CallManager) async {
        guard !Task.isCancelled, !manager.isBusy, manager.internalRTC === self else { return }
        #if os(iOS)
        guard !CallCenter.shared.hasSystemCall else { status = "Another call is active"; return }
        #endif
        let key = input ?? SymmetricKey(size: .bits128).withUnsafeBytes { Data($0).base64EncodedString() }
        guard let secret = Self.pairingKey(key) else { status = "Invalid pairing code"; return }
        isBusy = true
        let session = token
        status = "Checking microphone access…"
        let allowed = await AVCaptureDevice.requestAccess(for: .audio)
        guard token == session else { return }
        guard !Task.isCancelled else { stop(); return }
        guard allowed else { stop("Microphone access denied"); return }
        let keys = NearbyKeys(secret: secret)
        let name = "rtc-" + keys.proof(for: "rtc-v1")
        let parameters = keys.parameters()
        parameters.includePeerToPeer = false
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.acceptLocalOnly = true
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        if input == nil {
            do {
                let server = try NWListener(using: parameters)
                listener = server
                server.service = .init(name: name, type: Self.service, domain: "local.")
                server.newConnectionHandler = { [weak self] connection in
                    MainActor.assumeIsolated {
                        guard let self, self.token == session, self.link == nil else { connection.cancel(); return }
                        self.adopt(connection, hosting: true)
                    }
                }
                server.stateUpdateHandler = { [weak self] state in
                    MainActor.assumeIsolated {
                        guard let self, self.token == session, self.listener != nil else { return }
                        if case .failed = state { self.stop("Local network unavailable") }
                    }
                }
                code = key
                status = "Waiting for the other Metrix app…"
                server.start(queue: .main)
            } catch { stop("Could not listen on this network"); return }
        } else {
            let endpoint = NWEndpoint.service(name: name, type: Self.service, domain: "local.", interface: nil)
            adopt(NWConnection(to: endpoint, using: parameters), hosting: false)
        }
        deadline = Task { [weak self] in
            let start = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, token == session else { return }
                if connected ? lastFrame.duration(to: .now) > .seconds(8) : start.duration(to: .now) > .seconds(90) {
                    stop("Connection timed out"); return
                }
            }
        }
    }

    #if DEBUG && os(macOS)
    /// Exercise the actual TLS and framing path without discovery or a microphone.
    func startLoopback(_ connection: NWConnection, hosting: Bool) {
        guard !isBusy else { return }
        isBusy = true
        adopt(connection, hosting: hosting)
    }
    #endif

    private func adopt(_ connection: NWConnection, hosting: Bool) {
        link = connection
        code = ""
        status = "Connecting…"
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.link === connection else { return }
                switch state {
                case .ready:
                    guard !self.paired else { return }
                    self.paired = true
                    guard NearbyKeys.isKeyedBySecret(connection) else { self.stop("Pairing failed"); return }
                    self.listener?.cancel()
                    self.listener = nil
                    self.status = "Waiting for answer…"
                    self.awaitingAnswer = hosting
                    self.receive(connection)
                    #if os(iOS)
                    CallCenter.shared.startInternal(self, incoming: hosting)
                    #else
                    if !hosting { self.activate() }
                    #endif
                case .failed, .cancelled: self.stop("Connection ended")
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    #if os(iOS)
    func markAnswering() {
        awaitingAnswer = false
        status = "Connecting audio…"
    }

    func allowAnotherAnswer() {
        guard isBusy, !connected, audio == nil else { return }
        awaitingAnswer = true
        status = "Waiting for answer…"
    }
    #endif

    func activate() {
        guard paired, let link, audio == nil else { return }
        awaitingAnswer = false
        let engine = makeMedia()
        audio = engine
        do {
            try engine.start { [weak self, weak link] bytes in
                guard let self, let link, self.link === link, connected, inFlight < 4 else { return }
                send(muted ? Data(count: Self.frameBytes) : bytes, over: link)
            } interrupted: { [weak self, weak link] in
                guard let self, let link, self.link === link else { return }
                stop("Audio device changed. Start a new test.")
            }
            send(Data([1]), over: link)
            checkReady()
        } catch { stop("Could not start voice audio") }
    }

    private func checkReady() {
        guard remoteReady, audio != nil, !connected else { return }
        lastFrame = .now
        connected = true
        status = "Connected · Local voice"
        onConnected?()
    }

    private func send(_ bytes: Data, over connection: NWConnection) {
        inFlight += 1
        connection.send(content: bytes, completion: .contentProcessed { [weak self, weak connection] error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.link === connection else { return }
                self.inFlight -= 1
                if error != nil { self.stop("Connection ended") }
            }
        })
    }

    private func receive(_ connection: NWConnection) {
        let length = remoteReady ? Self.frameBytes : 1
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self, weak connection] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.link === connection else { return }
                guard !done, error == nil, let data, data.count == length else { self.stop("Peer disconnected"); return }
                if !self.remoteReady {
                    guard data == Data([1]) else { self.stop("Incompatible peer"); return }
                    self.remoteReady = true
                    self.checkReady()
                } else {
                    guard self.connected else { self.stop("Unexpected audio"); return }
                    self.lastFrame = .now
                    self.audio?.play(data)
                }
                self.receive(connection)
            }
        }
    }

    func setMuted(_ value: Bool) {
        muted = value
        onMute?(value)
    }

    func stop(_ message: String = "Ended") {
        guard isBusy else { return }
        token = UUID()
        deadline?.cancel()
        deadline = nil
        listener?.cancel()
        listener = nil
        link?.cancel()
        link = nil
        audio?.stop()
        audio = nil
        inFlight = 0
        paired = false
        remoteReady = false
        awaitingAnswer = false
        connected = false
        muted = false
        code = ""
        status = message
        isBusy = false
        let ended = onStop
        onStop = nil
        onConnected = nil
        onMute = nil
        ended?()
    }
}

struct InternalRTCView: View {
    let manager: CallManager
    @State private var entry = ""
    @State private var startup: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let rtc = manager.internalRTC
        VStack(spacing: 16) {
            Text("Internal RTC").font(.title2.bold())
            Text("Voice test between two Metrix apps on the same LAN. Keep this screen open. Share the one-time code privately.")
                .multilineTextAlignment(.center)
            Text(rtc.status).foregroundStyle(.secondary)
            if rtc.isBusy {
                if !rtc.code.isEmpty {
                    Text(rtc.code).font(.body.monospaced()).textSelection(.enabled).privacySensitive()
                }
                if rtc.awaitingAnswer {
                    Button("Answer") {
                        #if os(iOS)
                        CallCenter.shared.answerNearby()
                        #else
                        rtc.activate()
                        #endif
                    }.buttonStyle(.borderedProminent)
                }
                if rtc.connected {
                    Button(rtc.muted ? "Unmute" : "Mute") { rtc.setMuted(!rtc.muted) }
                }
                Button("End Test", role: .destructive) { rtc.stop() }
            } else {
                Group {
                    Button("Host Voice Test") { startup = Task { await rtc.begin(joining: nil, manager: manager) } }
                    SecureField("Pairing code from host", text: $entry).textFieldStyle(.roundedBorder)
                    Button("Connect") {
                        let value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                        entry = ""
                        startup = Task { await rtc.begin(joining: value, manager: manager) }
                    }.disabled(entry.isEmpty)
                }.disabled(manager.isBusy)
            }
            Button("Close") { rtc.stop(); dismiss() }
        }
        .padding(24)
        .frame(idealWidth: 420, maxWidth: 460)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                startup?.cancel()
                entry = ""
                rtc.stop("Test ended in background")
            }
        }
        .onDisappear { startup?.cancel(); rtc.stop() }
    }
}
