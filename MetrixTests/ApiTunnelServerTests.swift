import Foundation
import MatrixRustSDK
import RelayInterface
import Testing
@testable import RelayKit

/// The Matrix SDK on a real homeserver, only through the tunnel.
/// `METRIX_API_HOME` is the homeserver's plain address on this computer, for
/// making accounts and asking for a session. `METRIX_API_TLS` is
/// `https://mx.invalid:PORT`: only the gateway can reach that name, so nothing
/// can go around it. `METRIX_API_CA` is the file of its certificate (DER).
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["METRIX_API_TLS"] != nil))
struct ApiTunnelServerTests {
    private struct Login: Decodable { let access_token: String; let user_id: String; let device_id: String }

    private static func value(_ name: String) throws -> String {
        try #require(ProcessInfo.processInfo.environment[name])
    }

    private static func post(_ path: String, _ body: [String: Any], token: String? = nil) async throws -> (Data, Int) {
        var request = URLRequest(url: try #require(URL(string: try value("METRIX_API_HOME") + "/_matrix/client/v3/" + path)))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private final class Person {
        let link = ApiLink()
        let client: Client
        let sync: SyncService
        let user: String
        /// Of the device whose session the tunnel is.
        let token: String
        private let service: LiveKitCredentialService

        init(_ name: String, direct: Bool = false) async throws {
            let password = UUID().uuidString, home = try value("METRIX_API_TLS")
            var body: [String: Any] = ["username": name, "password": password, "inhibit_login": true], status = 0
            for _ in 0..<2 where status != 200 {
                let (data, code) = try await post("register", body)
                status = code
                let answer = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                body["auth"] = ["type": "m.login.registration_token", "token": try value("METRIX_REGISTRATION_TOKEN"),
                                "session": answer?["session"] as? String ?? ""]
            }
            try #require(status == 200)
            let (data, _) = try await post("login", ["type": "m.login.password", "password": password,
                                                     "identifier": ["type": "m.id.user", "user": name]])
            let login = try JSONDecoder().decode(Login.self, from: data)
            token = login.access_token
            link.requiresTLS = false
            link.sessionHome = try value("METRIX_API_HOME")
            let proxy = try #require(await link.prepare(isEnabled: true))
            service = LiveKitCredentialService(homeserver: home, accessToken: login.access_token, userID: login.user_id,
                                                   deviceID: login.device_id, serverName: "localhost", activityLog: nil)
            link.connect { [service] in service }
            for _ in 0..<300 where !link.isUp { try await Task.sleep(for: .milliseconds(50)) }
            try #require(link.isUp)
            client = direct
                ? try await ClientBuilder().homeserverUrl(url: value("METRIX_API_HOME")).sqliteStore(config: Self.store())
                    .slidingSyncVersionBuilder(versionBuilder: .native).autoEnableCrossSigning(autoEnableCrossSigning: true).build()
                : try await ClientBuilder().homeserverUrl(url: home).sqliteStore(config: Self.store()).proxy(url: proxy)
                .addRootCertificates(certificates: [try Data(contentsOf: URL(fileURLWithPath: value("METRIX_API_CA")))])
                .slidingSyncVersionBuilder(versionBuilder: .native).autoEnableCrossSigning(autoEnableCrossSigning: true).build()
            try await client.login(username: name, password: password, initialDeviceName: "sdk", deviceId: nil)
            await client.encryption().waitForE2eeInitializationTasks()
            user = try client.session().userId
            sync = try await client.syncService().finish()
            await sync.start()
        }

        func timeline(_ id: String) async throws -> TimelineViewModel {
            for _ in 0..<200 {
                if let room = try client.getRoom(roomId: id), room.membership() == .joined {
                    let model = TimelineViewModel(room: room, currentUserId: user, errorReporter: ErrorReporter(),
                                                  encryption: client.encryption())
                    await model.loadTimeline()
                    return model
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw CancellationError()
        }

        /// The homeserver cannot be reached until the tunnel is back.
        func reconnect() async throws {
            link.disconnect()
            link.connect { [service] in service }
            for _ in 0..<300 where !link.isUp { try await Task.sleep(for: .milliseconds(50)) }
            try #require(link.isUp)
            await sync.start()
        }

        /// As in the app.
        static func store() throws -> SqliteStoreBuilder {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("metrix-api-" + UUID().uuidString)
            let data = base.appendingPathComponent("data"), cache = base.appendingPathComponent("cache")
            for folder in [data, cache] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            return SqliteStoreBuilder(dataPath: data.path, cachePath: cache.path).key(key: Data(repeating: 7, count: 32))
        }

        /// What the app does once its connection is back.
        func resume() async {
            await sync.start()
            await client.enableAllSendQueues(enable: true)
        }

        func close() async {
            await sync.stop()
            link.disconnect()
        }
    }

    private func wait(_ seconds: Double, until done: () async -> Bool) async throws -> Bool {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while await !done() {
            if ContinuousClock.now > end { return false }
            try await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func matrixThroughTheTunnel(encrypted: Bool) async throws {
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        async let first = Person("t" + suffix)
        async let second = Person("u" + suffix)
        let (a, b) = try await (first, second)
        let id = try await a.client.createRoom(request: CreateRoomParameters(
            name: "tunnel", isEncrypted: encrypted, visibility: .private, preset: .privateChat, invite: [b.user]))
        try #require(await wait(10) { (try? await b.client.joinRoomById(roomId: id)) != nil })
        let mine = try await a.timeline(id), theirs = try await b.timeline(id)
        // The sender must know of the other's devices before it encrypts.
        try #require(await wait(15) { (try? await a.client.getRoom(roomId: id)?.member(userId: b.user))?.membership == .join })

        func arrives(_ text: String, _ model: TimelineViewModel) async throws -> Bool {
            try await wait(15) { model.messages.contains { $0.body == text } }
        }
        let clock = ContinuousClock()
        var times: [Duration] = []
        for index in 0..<10 {
            let (from, to) = index.isMultiple(of: 2) ? (mine, theirs) : (theirs, mine)
            let start = clock.now
            #expect(await from.send(text: "text \(index)"))
            #expect(try await arrives("text \(index)", to), "text \(index)")
            times.append(start.duration(to: clock.now))
        }
        print("LIVE sdk encrypted=\(encrypted) median=\(times.sorted()[5]) slowest=\(times.max()!)")

        let picture = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 / 251 ^ $0) })
        let url = try await a.client.uploadMedia(mimeType: "application/octet-stream", data: picture, progressWatcher: nil)
        #expect(try await b.client.getMediaContent(mediaSource: MediaSource.fromUrl(url: url)) == picture)
        try await a.client.setDisplayName(name: "Ä \(suffix)")
        #expect(try await b.client.getProfile(userId: a.user).displayName == "Ä \(suffix)")

        // The tunnel is lost under a running sync, and comes back.
        let carried = await a.link.carried
        #expect(carried > 0)
        try await a.reconnect()
        #expect(await theirs.send(text: "after"))
        #expect(try await arrives("after", mine))
        #expect(await mine.send(text: "back"))
        #expect(try await arrives("back", theirs))

        // Signing out takes the tunnel away.
        #expect(try await Self.post("logout", [:], token: b.token).1 == 200)
        #expect(try await wait(25) { !b.link.isUp })
        await a.close()
        await b.close()
    }

    /// The media server goes away under the gateway, with messages being sent.
    /// `METRIX_API_LIVEKIT_CONTROL` is a program that takes `start` and `stop`.
    @Test(.timeLimit(.minutes(4)), .enabled(if: ProcessInfo.processInfo.environment["METRIX_API_LIVEKIT_CONTROL"] != nil),
          arguments: [false, true])
    func messagesSurviveARestartOfTheMediaServer(encrypted: Bool) async throws {
        func server(_ word: String) async throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: try Self.value("METRIX_API_LIVEKIT_CONTROL"))
            process.arguments = [word]
            try process.run()
            while process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            #expect(process.terminationStatus == 0)
        }
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        async let first = Person("v" + suffix)
        async let second = Person("w" + suffix)
        let (a, b) = try await (first, second)
        let id = try await a.client.createRoom(request: CreateRoomParameters(
            name: "restart", isEncrypted: encrypted, visibility: .private, preset: .privateChat, invite: [b.user]))
        try #require(await wait(10) { (try? await b.client.joinRoomById(roomId: id)) != nil })
        let mine = try await a.timeline(id), theirs = try await b.timeline(id)
        #expect(await mine.send(text: "before"))
        #expect(try await wait(15) { theirs.messages.contains { $0.body == "before" } })

        #expect(await mine.send(text: "going"))
        try await server("stop")
        for index in 0..<3 { _ = await mine.send(text: "down \(index)") }
        #expect(try await wait(60) { !a.link.isUp && !b.link.isUp })
        try await server("start")
        let clock = ContinuousClock(), start = clock.now
        #expect(try await wait(90) { a.link.isUp && b.link.isUp })
        let back = start.duration(to: clock.now)
        await a.resume()
        await b.resume()
        #expect(await mine.send(text: "after"))
        let sent = ["before", "going", "down 0", "down 1", "down 2", "after"]
        func seen(_ model: TimelineViewModel) -> [String] { model.messages.map(\.body).filter(sent.contains) }
        #expect(try await wait(60) { seen(theirs).count >= sent.count }, "\(seen(theirs))")
        // After a break the list may begin anew; the app loads what is before
        // it when the view is not full.
        for model in [mine, theirs] {
            for _ in 0..<5 where !seen(model).contains("before") {
                await model.prefetchMoreHistory()
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        _ = try await wait(20) { seen(mine) == sent }
        try await Task.sleep(for: .seconds(3))
        // Each once, and in order.
        #expect(seen(theirs) == sent)
        // Matrix SDK 26.6.6 at times loses one of one's own messages from its
        // list here; 26.12.21 does not. See TIMELINE-REPEATS-001.
        withKnownIssue("Matrix SDK 26.6.6", isIntermittent: true) { #expect(seen(mine) == sent) }
        print("LIVE tunnel back after \(back) all after \(start.duration(to: clock.now)) encrypted=\(encrypted)")
        await a.close()
        await b.close()
    }

    /// Several messages sent at once, on a direct connection and with the
    /// app's kind of store: one's own list shows each once and in order. The
    /// SDK's own list does not always; see `RepeatedEvents`.
    /// `METRIX_API_ROUNDS` repeats it more often.
    @Test(.timeLimit(.minutes(5)), arguments: [false, true]) func messagesSentAtOnceAreListedOnce(afterAPause: Bool) async throws {
        let a = try await Person("x" + String(UUID().uuidString.prefix(8)).lowercased(), direct: true)
        let rounds = Int(ProcessInfo.processInfo.environment["METRIX_API_ROUNDS"] ?? "") ?? 6
        var repeats = 0
        for round in 0..<rounds {
            let id = try await a.client.createRoom(request: CreateRoomParameters(
                name: "at once", isEncrypted: false, visibility: .private, preset: .privateChat, invite: []))
            try #require(await wait(10) { (try? a.client.getRoom(roomId: id)) != nil })
            let mine = try await a.timeline(id)
            try #require(await mine.send(text: "before"))
            #expect(try await wait(10) { mine.messages.contains { $0.body == "before" && $0.eventID.hasPrefix("$") } })
            let sent = ["before"] + (0..<6).map { "m\($0)" }
            if afterAPause { await a.sync.stop(); await a.client.enableAllSendQueues(enable: false) }
            for text in sent.dropFirst() { #expect(await mine.send(text: text)) }
            if afterAPause {
                await a.sync.start()
                try await Task.sleep(for: .seconds(1))
                await a.client.enableAllSendQueues(enable: true)
            }
            func seen() -> [String] { mine.messages.map(\.body).filter(sent.contains) }
            var worst: [String] = []
            // Right, and still right a while later.
            var since: ContinuousClock.Instant?
            let end = ContinuousClock.now + .seconds(25)
            while ContinuousClock.now < end {
                let now = seen(), isRight = now == sent && mine.messages.allSatisfy { !sent.contains($0.body) || $0.eventID.hasPrefix("$") }
                let ids = mine.messages.map(\.eventID)
                #expect(Set(ids).count == ids.count)
                if !isRight { since = nil; if now.count >= sent.count - 1 { worst = now } }
                else if since == nil { since = .now }
                if let since, ContinuousClock.now - since > .seconds(1.5) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(seen() == sent, "round \(round)")
            if mine.hasRepeats { repeats += 1; print("LIVE at once: round", round, "repeats", worst) }
        }
        print("LIVE at once: afterAPause=\(afterAPause) rounds=\(rounds) repeats=\(repeats)")
        await a.close()
    }

    // MARK: Budgets, docs/performance-budgets.md

    private static func percentile(_ times: [Duration], _ part: Double) -> Duration {
        times.sorted()[min(times.count - 1, Int(Double(times.count) * part))]
    }

    private static func used() -> (memory: UInt64, processor: Duration) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let micro = Int64(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000_000 + Int64(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
        return (info.phys_footprint, .microseconds(micro))
    }

    /// Run by itself: other tests in the process would be measured as well.
    @Test(.timeLimit(.minutes(5)), .enabled(if: ProcessInfo.processInfo.environment["METRIX_API_BUDGETS"] != nil))
    func budgets() async throws {
        let suffix = String(UUID().uuidString.prefix(8)).lowercased(), clock = ContinuousClock()
        async let first = Person("p" + suffix, direct: true)
        async let second = Person("q" + suffix, direct: true)
        let (a, b) = try await (first, second)
        var rooms: [String] = []
        for encrypted in [false, true] {
            let id = try await a.client.createRoom(request: CreateRoomParameters(
                name: "budget", isEncrypted: encrypted, visibility: .private, preset: .privateChat, invite: [b.user]))
            try #require(await wait(10) { (try? await b.client.joinRoomById(roomId: id)) != nil })
            rooms.append(id)
            let mine = try await a.timeline(id), theirs = try await b.timeline(id)
            #expect(await mine.send(text: "warm up"))
            #expect(try await wait(15) { theirs.messages.contains { $0.body == "warm up" } })
            var arrived: [Duration] = [], confirmed: [Duration] = []
            for index in 0..<50 {
                let start = clock.now
                #expect(await mine.send(text: "n\(index)"))
                var there: Duration?, kept: Duration?
                while (there == nil || kept == nil), clock.now - start < .seconds(10) {
                    if there == nil, theirs.messages.contains(where: { $0.body == "n\(index)" }) { there = clock.now - start }
                    if kept == nil, mine.messages.contains(where: { $0.body == "n\(index)" && $0.eventID.hasPrefix("$") }) { kept = clock.now - start }
                    try await Task.sleep(for: .milliseconds(2))
                }
                arrived.append(try #require(there)); confirmed.append(try #require(kept))
            }
            print("LIVE budget message encrypted=\(encrypted) p50=\(Self.percentile(arrived, 0.5)) p95=\(Self.percentile(arrived, 0.95))")
            print("LIVE budget kept by the server encrypted=\(encrypted) p50=\(Self.percentile(confirmed, 0.5)) p95=\(Self.percentile(confirmed, 0.95))")
            #expect(Self.percentile(arrived, 0.95) < .milliseconds(500))
            #expect(Self.percentile(confirmed, 0.95) < .milliseconds(500))
        }

        // Going back and forth between rooms.
        for id in rooms { _ = try await a.timeline(id) }
        let before = Self.used().memory
        var opened: [Duration] = []
        for index in 0..<200 {
            let start = clock.now
            let model = try await a.timeline(rooms[index % 2])
            try #require(await wait(10) { !model.messages.isEmpty })
            opened.append(clock.now - start)
        }
        print("LIVE budget room opening p50=\(Self.percentile(opened, 0.5)) p95=\(Self.percentile(opened, 0.95))")
        try await Task.sleep(for: .seconds(2))
        let growth = (Double(Self.used().memory) - Double(before)) / 1_048_576
        print("LIVE budget memory after 200 room openings: \(growth) MB")
        #expect(growth < 50)

        // Two accounts connected and nothing happening.
        let idle = Self.used().processor, start = clock.now
        try await Task.sleep(for: .seconds(45))
        let share = (Self.used().processor - idle) / (clock.now - start) * 100
        print("LIVE budget idle processor: \(share) % of one core")
        #expect(share < 1)
        await a.close()
        await b.close()
    }
}
