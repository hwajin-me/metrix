import Foundation
import os
import RelayInterface
import Testing
@testable import RelayKit

@MainActor
struct HistoryFetcherTests {
    private func room(_ id: String) -> RelayInterface.RoomSummary {
        RelayInterface.RoomSummary(id: id, name: id)
    }

    @Test("A pass fetches each room until its start, and counts it complete")
    func passCompletesRooms() async throws {
        let account = "@test-\(UUID().uuidString):example.org"
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let fetcher = HistoryFetcher(
            rooms: { [room("!a"), room("!b")] },
            canFetch: { true },
            paginate: { id, _ in asked.withLock { $0.append(id) }; return true }
        )
        fetcher.isForeground = true
        fetcher.begin(account: account)
        defer {
            fetcher.stop()
            HistoryFetcher.forget(account: account)
        }
        for _ in 0..<100 where fetcher.progress.roomsComplete < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(fetcher.progress.roomsComplete == 2)
        #expect(Set(asked.withLock { $0 }) == ["!a", "!b"])
    }

    @Test("A stopped fetcher writes nothing into the next account's progress")
    func stopIsolatesAccounts() async throws {
        let first = "@one-\(UUID().uuidString):example.org"
        let second = "@two-\(UUID().uuidString):example.org"
        let gate = AsyncStream<Void>.makeStream()
        let fetcher = HistoryFetcher(
            rooms: { [room("!slow")] },
            canFetch: { true },
            paginate: { _, _ in
                for await _ in gate.stream { break }
                return true
            }
        )
        fetcher.isForeground = true
        fetcher.begin(account: first)
        try await Task.sleep(for: .milliseconds(100))
        fetcher.begin(account: second)
        gate.continuation.yield()
        gate.continuation.finish()
        try await Task.sleep(for: .milliseconds(200))
        fetcher.stop()
        defer {
            for account in [first, second] {
                HistoryFetcher.forget(account: account)
            }
        }
        // The first account's fetch ended after the switch: not counted for it.
        #expect(HistoryFetcher.stored(for: first).complete.isEmpty)
    }
}
