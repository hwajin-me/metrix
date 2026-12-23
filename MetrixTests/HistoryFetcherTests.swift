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

    @Test("Boosted history continues past the first page and retries deferred rooms")
    func boostedRetry() async {
        let account = "@test-\(UUID().uuidString):example.org"
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let fetcher = HistoryFetcher(
            rooms: { [room("!retry")] }, canFetch: { true },
            paginate: { _, _ in
                let count = calls.withLock { $0 += 1; return $0 }
                return count <= HistoryFetcher.mostFailures ? nil : count == HistoryFetcher.mostFailures + 2
            }
        )
        fetcher.begin(account: account)
        defer {
            fetcher.stop()
            HistoryFetcher.forget(account: account)
        }
        await fetcher.fetchBoosted(until: .now + .seconds(45))
        #expect(fetcher.progress.roomsDeferred == 1)
        #expect(fetcher.progress.roomsRemaining == 1)
        #expect(fetcher.progress.roomsComplete == 0)
        await fetcher.fetchBoosted(until: .now + .seconds(30))
        #expect(fetcher.progress.roomsDeferred == 0)
        #expect(fetcher.progress.roomsComplete == 1)
        #expect(calls.withLock { $0 } == HistoryFetcher.mostFailures + 2)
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

    @Test("A room that keeps failing is set aside after a few tries")
    func failuresAreCounted() async throws {
        let account = "@fail-\(UUID().uuidString):example.org"
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let fetcher = HistoryFetcher(
            rooms: { [room("!bad")] }, canFetch: { true },
            paginate: { _, _ in asked.withLock { $0 += 1 }; return nil }
        )
        fetcher.isForeground = true
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        for _ in 0..<200 where fetcher.progress.roomsDeferred < 1 {
            fetcher.requestPass()
            try await Task.sleep(for: .milliseconds(50))
        }
        // Its history is still missing, so it does not count as complete.
        #expect(fetcher.progress.roomsDeferred == 1)
        #expect(fetcher.progress.roomsComplete == 0)
        #expect(asked.withLock { $0 } == HistoryFetcher.mostFailures)
        // Asked for by hand, it is tried again.
        fetcher.fetchNow()
        for _ in 0..<100 where asked.withLock({ $0 }) == HistoryFetcher.mostFailures { try await Task.sleep(for: .milliseconds(50)) }
        #expect(asked.withLock { $0 } > HistoryFetcher.mostFailures)
    }

    @Test("Rooms not loaded yet at a launch keep their progress")
    func partialListKeepsProgress() async throws {
        let account = "@part-\(UUID().uuidString):example.org"
        let fetcher = HistoryFetcher(
            rooms: { [room("!a"), room("!b")] }, canFetch: { true }, paginate: { _, _ in true })
        fetcher.isForeground = true
        fetcher.begin(account: account)
        defer { HistoryFetcher.forget(account: account) }
        for _ in 0..<200 where fetcher.progress.lastPass == nil { try await Task.sleep(for: .milliseconds(50)) }
        fetcher.stop()
        #expect(Set(HistoryFetcher.stored(for: account).complete) == ["!a", "!b"])
        let next = HistoryFetcher(rooms: { [room("!a")] }, canFetch: { true }, paginate: { _, _ in true })
        next.isForeground = true
        next.begin(account: account)
        for _ in 0..<200 where next.progress.lastPass == nil { try await Task.sleep(for: .milliseconds(50)) }
        next.stop()
        #expect(Set(HistoryFetcher.stored(for: account).complete) == ["!a", "!b"])
    }
}
