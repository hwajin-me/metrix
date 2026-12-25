// Standalone macOS host of the app's real Scale demo view, isolated from accounts.
import SwiftUI
import RelayInterface
import Foundation

@main struct DemoLoadApp: App {
    init() {
        Task.detached {
            do { try await LoadClient.run(); exit(0) }
            catch { print("FAILED", error); exit(1) }
        }
    }
    var body: some Scene { WindowGroup { DemoScaleView() } }
}

nonisolated enum LoadClient {
    enum Failure: Error { case invalid, exhausted, mismatch }
    struct State: Codable {
        var pages = 0
        var deltas = 0
        var retries = 0
        var hash: UInt64 = 0
    }

    static func validate(_ bytes: Data, page: Int, delta: Bool) throws -> UInt64 {
        guard bytes.count == 2_400_000 else { throw Failure.invalid }
        return try bytes.withUnsafeBytes { raw in
            var digest: UInt64 = 0
            for index in 0..<100_000 {
                let n = page * 100_000 + index
                let id = delta ? n * 100 + n % 10 : n
                let event = DemoScale.event(id)
                let version = delta ? 1 + event.room % 2 : 0
                let offset = index * 24
                func word(_ field: Int) -> UInt32 {
                    UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset + field, as: UInt32.self))
                }
                guard word(0) == UInt32(id), word(4) == UInt32(event.sender),
                      word(8) == UInt32(truncatingIfNeeded: event.reader ?? -1),
                      word(12) == UInt32(truncatingIfNeeded: event.target ?? -1),
                      word(16) == UInt32(version * 256 + event.kind.rawValue),
                      word(20) == UInt32(truncatingIfNeeded: id * 31 + version)
                else { throw Failure.invalid }
                digest &+= UInt64(word(20)) &* 0x9e3779b97f4a7c15 ^ UInt64(id)
            }
            return digest
        }
    }

    static func sample(_ data: Data, page: Int, archive: ContentArchive, device: String, date: Date) async throws {
        // Materialize a whole room at each checkpoint, including its original
        // four-byte fixture attachments. Other pages stay in the compact store.
        let room = page * 1000
        var rows: [TimelineMessage] = []
        for index in 0..<100 {
            let offset = index * 24
            let id = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
            let e = DemoScale.event(id)
            let kind: TimelineMessage.Kind = switch e.kind {
            case .deleted: .redacted
            case .file: .file
            case .image: .image
            case .video: .video
            case .voice: .audio
            default: .text
            }
            var media: TimelineMessage.MediaInfo?
            if (4...7).contains(e.kind.rawValue) {
                let url = "mxc://demo.invalid/\(id)"
                media = .init(mxcURL: url, mediaSourceJSON: nil, filename: e.detail, size: 4)
                let key = MediaService.mediaKey(url, nil)
                let payload = data.subdata(in: offset+20..<offset+24)
                await archive.save(key, account: "fixture", data: payload)
                guard await archive.read(key, account: "fixture") == payload else { throw Failure.mismatch }
            }
            let row = TimelineMessage(id: "$\(id)", senderID: String(e.sender), body: e.detail, timestamp: date,
                isOutgoing: false, kind: kind, mediaInfo: media,
                reactions: e.kind == .reaction ? [.init(key: "+", count: 1, senderIDs: ["reader"], highlightedByCurrentUser: false)] : [],
                replyDetail: e.kind == .reply ? .init(eventID: "$\(e.target!)", senderID: "parent", senderDisplayName: nil, body: "parent") : nil,
                isEdited: e.kind == .edited, readByUserIds: e.reader.map { [String($0)] } ?? [])
            rows.append(row)
        }
        guard await archive.record(rows, room: String(room), account: "fixture") else { throw Failure.mismatch }
    }

    @concurrent static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, let port = UInt16(args[1]) else { throw Failure.invalid }
        let device = args[2]
        let base = "http://127.0.0.1:\(port)"
        let file = URL(fileURLWithPath: args[3])
        var state = try FileManager.default.fileExists(atPath: file.path)
            ? JSONDecoder().decode(State.self, from: Data(contentsOf: file)) : State()
        // One verified kind/version byte per event. Base content is indexed
        // by the same immutable generator as the demo timeline.
        let path = file.appendingPathExtension("events")
        let fd = open(path.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0, ftruncate(fd, off_t(DemoScale.messages)) == 0,
              let buffer = mmap(nil, DemoScale.messages, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              buffer != MAP_FAILED else { throw Failure.invalid }
        let store = buffer.assumingMemoryBound(to: UInt8.self)
        defer { munmap(buffer, DemoScale.messages); close(fd) }
        let suite = "demo-load-" + file.deletingLastPathComponent().lastPathComponent + device
        guard let settings = UserDefaults(suiteName: suite) else { throw Failure.invalid }
        settings.set(false, forKey: ContentArchive.driveKey)
        settings.set(device, forKey: "archive.writer")
        let archive = ContentArchive(root: file.deletingLastPathComponent().appending(path: "samples"), defaults: settings)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for delta in [false, true] {
            if delta {
                let conflict = TimelineMessage(id: "$overlap", senderID: "fixture", body: "old",
                    timestamp: date, isOutgoing: false, kind: device == "A" ? .redacted : .text)
                guard await archive.record([conflict], room: "overlap", account: "fixture",
                    observed: date.addingTimeInterval(device == "A" ? 0 : 60)) else { throw Failure.mismatch }
                var ready = URLRequest(url: URL(string: base + "/ready?device=" + device)!)
                ready.httpMethod = "POST"
                ready.httpBody = Data(repeating: device == "A" ? 1 : 2, count: DemoScale.rooms / 2)
                let (_, reply) = try await session.data(for: ready)
                guard (reply as? HTTPURLResponse)?.statusCode == 204 else { throw Failure.invalid }
            }
            let total = delta ? 20 : 2000
            let route = delta ? "sync" : "fetch"
            for sequence in (delta ? state.deltas : state.pages)..<total {
                let page = device == "A" ? sequence : total - 1 - sequence
                var accepted = false
                var attempt = 0
                let deadline = ContinuousClock.now + .seconds(90)
                while attempt < 5 && ContinuousClock.now < deadline {
                    try Task.checkCancellation()
                    let url = URL(string: "\(base)/\(route)?page=\(page)&attempt=\(attempt)")!
                    do {
                        var request = URLRequest(url: url)
                        let remaining = ContinuousClock.now.duration(to: deadline).components
                        request.timeoutInterval = max(0.01, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
                        let (bytes, response) = try await session.data(for: request)
                        guard ContinuousClock.now < deadline else { throw Failure.exhausted }
                        let status = (response as? HTTPURLResponse)?.statusCode
                        if status == 425 { try await Task.sleep(for: .milliseconds(100)); continue }
                        guard status == 200 else { throw Failure.invalid }
                        let digest = try validate(bytes, page: page, delta: delta)
                        for index in 0..<100_000 {
                            let n = page * 100_000 + index
                            let id = delta ? n * 100 + n % 10 : n
                            let kind = UInt8(id % 10 + 1)
                            let next = kind + (delta ? UInt8(16 * (1 + n % 2)) : 0)
                            // A crash can persist part of a page before its cursor.
                            if delta && store[id] != kind && store[id] != next { throw Failure.mismatch }
                            store[id] = next
                            if delta && device == "B" && sequence == 7 && index == 49999 && args[3].hasSuffix("B.json") &&
                                !FileManager.default.fileExists(atPath: file.path + ".interrupted") {
                                try Data().write(to: URL(fileURLWithPath: file.path + ".interrupted"))
                                UserDefaults.standard.removePersistentDomain(forName: suite)
                                exit(76)
                            }
                        }
                        if !delta && page % 100 == (device == "A" ? 0 : 99) {
                            try await sample(bytes, page: page, archive: archive, device: device, date: date)
                        }
                        state.hash &+= digest
                        accepted = true
                        break
                    } catch {
                        try Task.checkCancellation()
                        state.retries += 1
                        attempt += 1
                        try await Task.sleep(for: .milliseconds(10 * attempt))
                    }
                }
                guard accepted else { throw Failure.exhausted }
                if delta {
                    state.deltas += 1
                    guard msync(buffer, DemoScale.messages, MS_SYNC) == 0 else { throw Failure.invalid }
                    try JSONEncoder().encode(state).write(to: file, options: .atomic)
                } else {
                    state.pages += 1
                    if state.pages % 100 == 0 {
                        guard msync(buffer, DemoScale.messages, MS_SYNC) == 0 else { throw Failure.invalid }
                        try JSONEncoder().encode(state).write(to: file, options: .atomic)
                        if device == "A" && state.pages == 500 {
                            UserDefaults.standard.removePersistentDomain(forName: suite)
                            exit(75)
                        }
                    }
                }
            }
        }
        for id in 0..<DemoScale.messages {
            let room = id / 100
            let expected = id % 10 + 1 + (id % 100 == room % 10 ? 16 * (1 + room % 2) : 0)
            guard store[id] == UInt8(expected) else { throw Failure.mismatch }
        }
        let history = try await archive.history(account: "fixture", day: date)
        guard !history.incomplete, history.rows.count == 3600, history.deleted.count == 401,
              history.deleted.allSatisfy({ $0.body.isEmpty }),
              history.rows.filter({ $0.attachment != nil }).count == 1600,
              history.rows.filter({ $0.replyTo != nil }).count == 400,
              history.rows.filter({ $0.edited }).count == 400,
              history.rows.filter({ $0.reactionSenders?["+"] == ["reader"] }).count == 400,
              history.rows.filter({ $0.readers == [] }).count == 400 else { throw Failure.mismatch }
        print("verified", device, "archive", history.rows.count + history.deleted.count, "media", 1600, "fetch", state.pages * 100000, "sync", 2000000, "retries", state.retries, "digest", state.hash)
    }
}
