import Foundation
import os
import Testing
@testable import RelayKit

@MainActor
struct HistoryFetcherTests {
    private func room(_ id: String) -> HistoryFetcher.Room {
        HistoryFetcher.Room(id: id, name: id)
    }

    /// A pass that can never complete must not run every few minutes for good.
    @Test func historyRetriesWaitLongerEachTime() {
        #expect(MatrixService.historyRetryDelay(failures: 1, changed: true) == .seconds(5))
        #expect(MatrixService.historyRetryDelay(failures: 2, changed: true) == .seconds(600))
        #expect(MatrixService.historyRetryDelay(failures: 0, changed: false) == .seconds(300))
        #expect(MatrixService.historyRetryDelay(failures: 1, changed: false) == .seconds(300))
        #expect(MatrixService.historyRetryDelay(failures: 3, changed: false) == .seconds(1200))
        #expect(MatrixService.historyRetryDelay(failures: 500, changed: false) == .seconds(21600))
    }

    @Test("A previously archived left room requires refresh on rejoin after restart")
    func rejoiningArchivedRoom() async throws {
        let account = "@rejoin-\(UUID().uuidString):example.org"
        let fetcher = HistoryFetcher(rooms: { [room("!left")] }, canFetch: { true }, paginate: { _, _ in true })
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        fetcher.begin(account: account)
        fetcher.fetchNow()
        for _ in 0..<100 where !fetcher.progress.isComplete {
            try await Task.sleep(for: .milliseconds(40))
        }
        fetcher.recordFullFetch(success: true, joined: [])
        fetcher.stop()
        fetcher.begin(account: account)
        #expect(!fetcher.needsFullFetch)
        fetcher.noteJoinedInventory(["!left"])
        #expect(fetcher.needsFullFetch)
    }

    @Test("A server-only room left during pagination cannot strand the pass")
    func leaveBeforeSDKDiscovery() async throws {
        let account = "@churn-\(UUID().uuidString):example.org"
        var joined: Set<String> = ["!gone"]
        var visited = Set<String>()
        let fetcher = HistoryFetcher(rooms: { [] }, joinedRoomIDs: { joined }, canFetch: { true },
            paginate: { id, _ in
                visited.insert(id)
                if id == "!gone" { joined = ["!new-space"]; return nil }
                return true
            })
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        fetcher.fetchNow()
        for _ in 0..<150 where !fetcher.progress.isComplete {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(visited == ["!gone", "!new-space"])
        #expect(fetcher.verifiedRooms == ["!new-space"])
        #expect(fetcher.progress.isComplete)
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

    @Test("Old capped rooms resume past 5,000 until the server reports their start")
    func resumesLegacyCappedRoom() async throws {
        let account = "@legacy-\(UUID().uuidString):example.org"
        let file = try #require(HistoryFetcher.file(for: account))
        let legacy = HistoryFetcher.Stored(complete: ["!import"], depth: ["!import": 5_000])
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(legacy).write(to: file, options: .atomic)
        var targets: [Int] = []
        let fetcher = HistoryFetcher(
            rooms: { [room("!import")] }, canFetch: { true },
            paginate: { _, target in
                targets.append(target)
                return targets.count == 2
            }
        )
        fetcher.isForeground = true
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }

        for _ in 0..<100 where targets.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(targets.count == 1)
        #expect(targets.first.map { $0 > 5_000 } == true)
        #expect(fetcher.progress.roomsComplete == 0)

        for _ in 0..<200 where fetcher.progress.roomsComplete < 1 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(targets.count == 2)
        if targets.count == 2 { #expect(targets[1] > targets[0]) }
        #expect(fetcher.progress.roomsComplete == 1)
    }

    @Test("Fetch All rechecks a room previously marked complete")
    func manualFetchRechecksCompletedRoom() async throws {
        let account = "@recheck-\(UUID().uuidString):example.org"
        let file = try #require(HistoryFetcher.file(for: account))
        let completed = HistoryFetcher.Stored(complete: ["!import"], depth: ["!import": 900],
                                              checkedRoomStart: true)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(completed).write(to: file, options: .atomic)
        var targets: [Int] = []
        let fetcher = HistoryFetcher(
            rooms: { [room("!import")] }, canFetch: { true },
            paginate: { _, target in
                targets.append(target)
                return true
            }
        )
        fetcher.isForeground = true
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }

        fetcher.fetchNow()
        for _ in 0..<100 where targets.isEmpty || fetcher.progress.roomsComplete != 1 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(targets.count == 1)
        #expect(targets.first.map { $0 < 900 } == true)
        #expect(fetcher.progress.roomsComplete == 1)
    }

    @Test("Fetch All checks newly discovered rooms before confirming completion")
    func fetchAllVerifiesUpdatedInventory() async throws {
        let account = "@verify-\(UUID().uuidString):example.org"
        var inventory = [room("!first")]
        var visits: [String] = []
        let fetcher = HistoryFetcher(
            rooms: { inventory }, canFetch: { true },
            paginate: { id, _ in
                visits.append(id)
                if visits == ["!first", "!first"] {
                    inventory.append(room("!new-space"))
                }
                return true
            }
        )
        fetcher.isForeground = true
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }

        for _ in 0..<150 where !fetcher.progress.isComplete {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(fetcher.progress.isComplete)

        fetcher.fetchNow()
        #expect(!fetcher.progress.isComplete)
        #expect(fetcher.progress.roomsComplete == 0)
        for _ in 0..<150 where !fetcher.progress.isComplete {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(visits == ["!first", "!first", "!new-space"])
        #expect(fetcher.progress.isComplete)
        #expect(fetcher.progress.roomsComplete == 2)
    }

    @Test("Fetch All checks the server and includes rooms missing from the SDK list")
    func fetchAllIncludesServerOnlyRooms() async throws {
        let account = "@server-\(UUID().uuidString):example.org"
        var requested: Set<String> = []
        var serverChecks = 0
        let fetcher = HistoryFetcher(
            rooms: { [room("!local-left-room")] },
            joinedRoomIDs: {
                serverChecks += 1
                return serverChecks == 1 ? ["!server-only-space"] : ["!server-only-space", "!joined-during-fetch"]
            },
            canFetch: { true }, paginate: { id, _ in requested.insert(id); return true }
        )
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        fetcher.fetchNow()
        for _ in 0..<150 where !fetcher.progress.isComplete {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(requested == ["!local-left-room", "!server-only-space", "!joined-during-fetch"])
        #expect(serverChecks == 3)
        #expect(fetcher.progress.isComplete)
        #expect(fetcher.progress.roomsComplete == 3)
    }

    @Test("Fetch All cannot verify completion if the server room list fails")
    func fetchAllRequiresServerInventory() async throws {
        let account = "@server-unavailable-\(UUID().uuidString):example.org"
        let fetcher = HistoryFetcher(
            rooms: { [room("!cached")] }, joinedRoomIDs: { nil }, canFetch: { true }, paginate: { _, _ in true }
        )
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        fetcher.fetchNow()
        for _ in 0..<100 where fetcher.progress.roomsComplete == 0 {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(fetcher.progress.roomsComplete == 1)
        #expect(fetcher.progress.serverInventoryUnavailable)
        #expect(!fetcher.progress.isComplete)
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

    @Test("The full inventory is counted across pages, including spaces and left rooms")
    func countsWholeInventory() {
        let account = "@inventory-\(UUID().uuidString):example.org"
        let rooms = (0..<225).map { room("!room-\($0)") }
        let space = room("!space")
        let left = room("!left")
        let fetcher = HistoryFetcher(
            rooms: { rooms + [space, left, space] }, canFetch: { false }, paginate: { _, _ in nil }
        )
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        fetcher.fetchNow()
        #expect(fetcher.progress.rooms == 227)
    }

    @Test("Deferred history is retried without restarting or requesting another fetch")
    func retriesAfterCooldown() async throws {
        let account = "@cooldown-\(UUID().uuidString):example.org"
        var attempts = 0
        let fetcher = HistoryFetcher(
            rooms: { [room("!retry")] }, retryInterval: .milliseconds(150), canFetch: { true },
            paginate: { _, _ in
                attempts += 1
                return attempts > HistoryFetcher.mostFailures ? true : nil
            }
        )
        fetcher.isForeground = true
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        for _ in 0..<120 where fetcher.progress.roomsDeferred == 0 {
            fetcher.requestPass()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(fetcher.progress.roomsDeferred == 1)
        for _ in 0..<120 where fetcher.progress.roomsComplete == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(attempts == HistoryFetcher.mostFailures + 1)
        #expect(fetcher.progress.roomsComplete == 1)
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

    @Test("Media coverage requires verified room IDs, not an equal count")
    func mediaCoverage() async throws {
        let account = "@coverage-\(UUID()):example.org"
        let fetcher = HistoryFetcher(rooms: { [room("!a")] }, canFetch: { true }, paginate: { _, _ in true })
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        for _ in 0..<100 where !fetcher.progress.isComplete { try await Task.sleep(for: .milliseconds(20)) }
        #expect(fetcher.coversVerifiedRooms(["!a"]))
        #expect(!fetcher.coversVerifiedRooms(["!b"]))
        fetcher.fetchNow()
        #expect(!fetcher.coversVerifiedRooms(["!a"]))
    }

    @Test("An outstanding visit cannot block the same room in a new account")
    func outstandingVisitIsAccountScoped() async throws {
        let first = "@old-\(UUID()):example.org", second = "@new-\(UUID()):example.org"
        var release: CheckedContinuation<Void, Never>?
        var calls = 0
        let fetcher = HistoryFetcher(rooms: { [room("!shared")] }, canFetch: { true }, paginate: { _, _ in
            calls += 1
            if calls == 1 { await withCheckedContinuation { release = $0 } }
            return true
        })
        defer {
            release?.resume()
            fetcher.stop()
            HistoryFetcher.forget(account: first)
            HistoryFetcher.forget(account: second)
        }
        fetcher.begin(account: first)
        for _ in 0..<100 where calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(calls == 1)
        fetcher.begin(account: second)
        for _ in 0..<75 where !fetcher.progress.isComplete { try await Task.sleep(for: .milliseconds(10)) }
        #expect(fetcher.progress.isComplete)
        #expect(calls == 2)
        release?.resume()
        release = nil
        await Task.yield()
        #expect(fetcher.progress.roomsComplete == 1)
    }

    @Test("Boosted pagination reuses retained timelines beyond four visits")
    func boostedPageReuse() async throws {
        // Power-saving mode intentionally limits each visit to a single page.
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let account = "@pages-\(UUID()):example.org"
        var retained: [(id: String, depth: Int)] = []
        var pages = 0
        let fetcher = HistoryFetcher(
            rooms: { (1...6).map { room("!room-\($0)") } },
            canFetch: { true },
            paginate: { id, depth in
                // Mirror the two SDK timelines kept between visits.
                let previous = retained.firstIndex { $0.id == id }.map { retained.remove(at: $0).depth } ?? 0
                pages += (depth - previous) / 100
                if depth >= 5_000 { return true }
                retained.append((id, depth))
                if retained.count > 2 { retained.removeFirst() }
                return false
            }
        )
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        await fetcher.fetchBoosted(until: .now + .seconds(20))
        #expect(fetcher.progress.isComplete)
        #expect(pages == 300)
    }

    @Test("Manual stop persists across restart and ignores a late SDK result")
    func persistentPauseAndLateResult() async throws {
        let account = "@paused-\(UUID()):example.org"
        var release: CheckedContinuation<Void, Never>?
        var calls = 0
        let f = HistoryFetcher(rooms: { [room("!a")] }, canFetch: { true }, paginate: { _, _ in
            calls += 1
            if calls == 1 { await withCheckedContinuation { release = $0 } }
            return true
        })
        defer { release?.resume(); f.stop(); HistoryFetcher.forget(account: account) }
        f.begin(account: account)
        for _ in 0..<100 where release == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(release != nil)
        f.pauseManualFetch()
        release?.resume()
        release = nil
        try await Task.sleep(for: .milliseconds(30))
        #expect(f.progress.roomsComplete == 0)
        f.stop()
        f.begin(account: account)
        #expect(f.isPaused && f.needsFullFetch)
        await f.fetchBoosted(until: .now + .seconds(1))
        #expect(calls == 1)
        f.fetchNow()
        for _ in 0..<100 where !f.progress.isComplete { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.progress.isComplete && !f.isPaused)
        #expect(calls == 2)
    }

    @Test("Only a verified full pass satisfies setup, and a new room reopens it")
    func initialInventoryInvalidation() async throws {
        let account = "@setup-\(UUID()):example.org"
        let f = HistoryFetcher(rooms: { [room("!a")] }, canFetch: { true }, paginate: { _, _ in true })
        defer { f.stop(); HistoryFetcher.forget(account: account) }
        f.begin(account: account)
        #expect(f.needsFullFetch)
        for _ in 0..<100 where !f.progress.isComplete { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.needsFullFetch)
        f.recordFullFetch(success: true)
        f.stop()
        f.begin(account: account)
        #expect(!f.needsFullFetch)
        f.noteJoinedInventory(["!a"])
        #expect(!f.needsFullFetch)
        f.noteJoinedInventory(["!b"])
        #expect(f.needsFullFetch)
        #expect(HistoryFetcher.stored(for: account).fullFetchComplete == false)
    }
}
