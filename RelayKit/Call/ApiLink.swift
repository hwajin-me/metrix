import Foundation
import LiveKit
import RelayInterface
import Synchronization

/// Keeps a tunnel to the homeserver up while the app runs, so that Matrix
/// requests travel over MatrixRTC. Off by default. Without a tunnel, or on a
/// server that offers none, every request goes straight to the homeserver.
@Observable
@MainActor
public final class ApiLink {
    public static let shared = ApiLink()
    public nonisolated static let key = "network.apiOverRTC"

    /// What the server answers to a request for a session.
    nonisolated struct Session: Decodable, Equatable {
        let url: String
        let jwt: String
        let gateway: String
        let host: String
        let port: UInt16
        let version: Int

        /// The tunnel may only stand in for the homeserver itself.
        func isAcceptable(for homeserver: String, secure: Bool = true) -> Bool {
            guard version == 1, !jwt.isEmpty, !gateway.isEmpty, let home = URL(string: homeserver), let name = home.host()?.lowercased(),
                  host.lowercased() == name, Int(port) == home.port ?? 443 else { return false }
            return !secure || (home.scheme == "https" && url.hasPrefix("wss://") && LiveKitCredentialService.isAcceptableMediaURL(url))
        }
    }

    enum Failure: Error { case notOffered, refused, held }

    /// Which way requests go now.
    public private(set) var route = ApiRoute()

    @ObservationIgnored let proxy = ApiProxy()
    @ObservationIgnored private var isPrepared = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var log = AttemptLog(nil)
    /// Starts again what Low Data Mode held back.
    @ObservationIgnored private var held: (() -> Void)?
    @ObservationIgnored var mayStart: () -> Bool = { SystemConditions.shared.now.mayStartTunnel }
    /// For tests, which use plain connections on this computer.
    @ObservationIgnored var requiresTLS = true
    /// For tests: `URLSession` uses no proxy for this computer's own address.
    @ObservationIgnored var sessionHome: String?
    var isUp: Bool { tunnel != nil }
    @ObservationIgnored private var tunnel: ApiTunnel?
    /// The app was away: the tunnel may have died unnoticed.
    @ObservationIgnored private var isDoubtful = false
    var carried: Int { get async { await tunnel?.opened ?? 0 } }

    /// Starts the proxy if this is turned on. Nil means that clients connect
    /// directly, as they do when it cannot start.
    func prepare(isEnabled: Bool = UserDefaults.standard.bool(forKey: ApiLink.key)) async -> String? {
        guard isEnabled || isPrepared else { return nil }
        if !proxy.isListening {
            do { try await proxy.start() } catch { return isPrepared ? proxy.url : nil }
        }
        if !isPrepared, let configuration = proxy.configuration { URLSession.route(through: configuration) }
        isPrepared = true
        return proxy.url
    }

    /// Before a sync starts. iOS closes the proxy's port while the app is
    /// suspended, and the SDK has no other way out.
    func ready() async {
        guard isPrepared else { return }
        isDoubtful = true
        try? await proxy.ensure()
    }

    func wake() { if isPrepared { Task { await ready() } } }

    /// `credentials` are read each time: the access token can be refreshed.
    func connect(log activityLog: ActivityLog? = nil, _ credentials: @escaping () -> LiveKitCredentialService?) {
        task?.cancel()
        held = nil
        guard isPrepared else { return }
        log = AttemptLog(activityLog)
        route.remains(for: .notYet)
        task = Task { [weak self] in
            var delay = 5
            while !Task.isCancelled {
                guard let self else { return }
                let started = ContinuousClock.now
                let again = { [weak self] () -> Void in self?.connect(log: activityLog, credentials) }
                guard mayStart() else { return hold(until: again) }
                do { if let service = credentials() { try await run(service) } }
                catch Failure.held { return hold(until: again) }
                catch Failure.notOffered { delay = 3600; fail(.notOffered) }
                catch let later as RetryLater { delay = max(delay, Int(later.seconds.rounded(.up))); fail(.unreachable) }
                catch { fail(.unreachable) }
                if started.duration(to: .now) > .seconds(120) { delay = 5 }
                try? await Task.sleep(for: .seconds(Double(delay) * .random(in: 1...1.25)))
                delay = min(delay * 2, 3600)
            }
        }
    }

    /// The network has changed its mind about Low Data Mode, perhaps.
    func resume() { if mayStart() { held?() } }

    func disconnect() {
        task?.cancel()
        held = nil
        task = nil
        tunnel = nil
        proxy.use(nil)
        route = ApiRoute()
        log = AttemptLog(nil)
    }

    /// No address, and no error that could hold one.
    private func note(_ severity: ActivityEvent.Severity, _ summary: String) {
        log.log(category: .network, severity: severity, source: "ApiLink", summary: summary)
    }

    private func fail(_ reason: ApiRoute.Reason) {
        guard !Task.isCancelled else { return }
        route.remains(for: reason)
        note(.info, "No tunnel: \(reason.rawValue)")
    }

    /// No timer asks again, ``resume()`` does.
    private func hold(until again: @escaping () -> Void) {
        guard !Task.isCancelled else { return }
        held = again
        fail(.held)
    }

    private func follow(_ tunnel: ApiTunnel) {
        guard self.tunnel === tunnel else { return }
        let isAvoiding = proxy.isAvoiding
        route.change(to: isAvoiding ? .https : .tunnel, for: isAvoiding ? .avoided : .connected)
    }

    /// Returns or throws when the tunnel is gone.
    private func run(_ service: LiveKitCredentialService) async throws {
        log.begin()
        note(.debug, "Asking for a tunnel")
        let session = try await self.session(service, home: sessionHome ?? service.homeserver)
        guard session.isAcceptable(for: service.homeserver, secure: requiresTLS) else { throw Failure.refused }
        // The network says so a moment after the app starts.
        guard mayStart() else { throw Failure.held }
        let room = makeLiveKitRoom(), gateway = Participant.Identity(from: session.gateway)
        let lane = PacketLane()
        let tunnel = ApiTunnel { data in
            try await lane.run {
                try await room.localParticipant.publish(data: data, options: DataPublishOptions(
                    destinationIdentities: [gateway], topic: TunnelFrame.topic, reliable: true))
            }
        }
        let (packets, feed) = AsyncStream.makeStream(of: Data.self)
        let receiver = Receiver(gateway: session.gateway, feed: feed)
        room.add(delegate: receiver)
        // One at a time: the order of the packets is the order of the bytes.
        let pump = Task { for await data in packets { await tunnel.receive(data) } }
        // Requests go straight to the homeserver from here on. Only this
        // session is ended: another may have taken its place.
        defer {
            proxy.drop(tunnel)
            if self.tunnel === tunnel {
                self.tunnel = nil
                route.change(to: .https, for: .lost)
                note(.warning, "Tunnel lost: requests go straight to the homeserver")
            }
            feed.finish()
            pump.cancel()
            lane.close()
            Task {
                await tunnel.close()
                await room.disconnect()
            }
        }
        try await room.connect(url: session.url, token: session.jwt, connectOptions: ConnectOptions(autoSubscribe: false))
        let end = ContinuousClock.now + .seconds(12)
        while room.remoteParticipants[gateway] == nil {
            guard ContinuousClock.now < end else { throw Failure.refused }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard await tunnel.isAlive() else { throw Failure.refused }
        try Task.checkCancellation()
        self.tunnel = tunnel
        isDoubtful = false
        proxy.use(tunnel, host: session.host, port: session.port)
        follow(tunnel)
        note(.info, "Tunnel connected")
        await Self.watch(tunnel, isLost: {
            self.follow(tunnel)
            return receiver.isLost || self.proxy.isUseless(tunnel)
        }, isDoubtful: {
            defer { self.isDoubtful = false }
            return self.isDoubtful
        })
    }

    /// Returns when the tunnel is no longer good, or when cancelled. Never
    /// waits for anything that LiveKit does.
    static func watch(_ tunnel: ApiTunnel, every period: Duration = .seconds(15), limit: Duration = .seconds(10),
                      isLost: () -> Bool, isDoubtful: () -> Bool = { false }) async {
        var checked = ContinuousClock.now
        var check: Task<Void, Never>?
        let answer = Answer()
        var isUrgent = false
        defer { check?.cancel() }
        while !isLost(), !Task.isCancelled, !answer.isMissing {
            if await tunnel.isStuck() { return }
            let doubt = !isUrgent && isDoubtful()
            if doubt || (check == nil && checked.duration(to: .now) > period) {
                check?.cancel()
                checked = .now
                isUrgent = doubt
                answer.isAwaited = true
                check = Task {
                    let isAlive = await tunnel.isAlive(within: doubt ? .seconds(3) : limit, orSends: true)
                    guard !Task.isCancelled else { return }
                    answer.isAwaited = false
                    answer.isMissing = !isAlive
                }
            }
            if !answer.isAwaited {
                check = nil
                isUrgent = false
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private final class Answer { var isAwaited = false; var isMissing = false }

    /// Always asked for straight from the homeserver.
    private func session(_ service: LiveKitCredentialService, home: String) async throws -> Session {
        guard let base = URL(string: home), base.scheme == "https" || !requiresTLS else { throw Failure.refused }
        var request = URLRequest(url: base.appendingPathComponent("_matrix/client/unstable/us.myong.metrix.rtc_api/session"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer " + service.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        let (data, response) = try await URLSession.direct.boundedData(for: request, maximumBytes: 65536)
        if let later = RetryLater(response, data) { throw later }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return try JSONDecoder().decode(Session.self, from: data)
        case 404, 405: throw Failure.notOffered
        default: throw Failure.refused
        }
    }

    /// Hands on what the gateway sends, and nobody else.
    private nonisolated final class Receiver: NSObject, RoomDelegate, @unchecked Sendable {
        private let gateway: String
        private let feed: AsyncStream<Data>.Continuation
        private let lost = Mutex(false)
        var isLost: Bool { lost.withLock { $0 } }

        init(gateway: String, feed: AsyncStream<Data>.Continuation) {
            self.gateway = gateway
            self.feed = feed
        }

        func room(_ room: LiveKit.Room, participant: RemoteParticipant?, didReceiveData data: Data,
                  forTopic topic: String, encryptionType: LiveKit.EncryptionType) {
            guard topic == TunnelFrame.topic, participant?.identity?.stringValue == gateway else { return }
            feed.yield(data)
        }

        func room(_ room: LiveKit.Room, participantDidDisconnect participant: RemoteParticipant) {
            if participant.identity?.stringValue == gateway { lose() }
        }

        /// Nothing says which packets a break lost, so it ends the session.
        func room(_ room: LiveKit.Room, didUpdateConnectionState state: ConnectionState, from old: ConnectionState) {
            if state == .reconnecting || state == .disconnected { lose() }
        }

        /// A quick reconnect is told only here.
        func room(_ room: LiveKit.Room, didStartReconnectWithMode mode: ReconnectMode) { lose() }

        private func lose() {
            lost.withLock { $0 = true }
            feed.finish()
        }
    }
}
