import Foundation
import RelayInterface
import Testing
@testable import Metrix
@testable import RelayKit

struct DemoScaleTests {
    @Test func boundaryAndResume() async throws {
        let last = DemoScale.event(DemoScale.messages - 1)
        #expect(last.space == 199_999 && last.room == 1_999_999)
        #expect(last.reader == nil)
        let part = try await DemoScale.scan(reverse: false, until: 911)
        let resumed = try await DemoScale.scan(from: part, reverse: false, until: 200_001)
        let direct = try await DemoScale.scan(reverse: false, until: 200_001)
        #expect(resumed == direct)
        #expect(!resumed.valid)
    }

    @MainActor @Test func fetchAcrossDuplicateInventoryAndInterruptedPage() async throws {
        let account = UUID().uuidString
        let root = URL.temporaryDirectory.appending(path: account)
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: account)
        }
        guard let settings = UserDefaults(suiteName: account) else { throw CocoaError(.fileReadUnknown) }
        settings.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: settings)
        let date = Date.now
        let ids = [0, 1_999_999, 0]
        var attempts = [String: Int]()
        let fetcher = HistoryFetcher(rooms: {
            ids.map { HistoryFetcher.Room(id: String($0), name: String($0)) }
        }, canFetch: { true }, paginate: { id, _ in
            attempts[id, default: 0] += 1
            let room = Int(id)!
            let partial = room == 0 && attempts[id] == 1
            let rows = (0..<(partial ? 40 : 100)).map { index in
                let e = DemoScale.event(room * 100 + index)
                return TimelineMessage(id: "$\(e.id)", senderID: String(e.sender), body: e.detail,
                    timestamp: date, isOutgoing: false, kind: e.kind == .deleted ? .redacted : .text,
                    isEdited: e.kind == .edited, readByUserIds: e.reader.map { [String($0)] } ?? [])
            }
            guard await archive.record(rows, room: id, account: account) else { return nil }
            return partial ? nil : true
        })
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        await fetcher.fetchBoosted(until: .now + .seconds(20))
        #expect(fetcher.progress.isComplete && fetcher.progress.roomsComplete == 2)
        #expect(attempts["0"] == 2 && attempts["1999999"] == 1)
        let result = try await archive.history(account: account, day: date)
        #expect(!result.incomplete && result.rows.count == 180 && result.deleted.count == 20)
        #expect(result.rows.filter { $0.edited }.count == 20)
        #expect(result.rows.filter { $0.readers == [] }.count == 20)
        #expect(result.deleted.allSatisfy { $0.body.isEmpty })
    }
}
