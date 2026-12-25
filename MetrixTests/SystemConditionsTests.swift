import Foundation
import MatrixRustSDK
import Synchronization
import Testing
@testable import Metrix
@testable import RelayKit

/// Low Data Mode and a hot device: docs/contracts/SYNC-CONNECTION-001.md.
@MainActor
struct SystemConditionsTests {
    @Test func lowDataModeLoadsNothingByItself() {
        let conditions = Conditions(isDataLow: true)
        #expect(!conditions.mayPrefetch && !conditions.mayDownloadMedia && !conditions.mayStartTunnel)
        // It asks for less data, not for less work.
        #expect(conditions.mayMakeThumbnails && conditions.mayTidy)
    }

    @Test func aHotDeviceWorksLess() {
        let conditions = Conditions(isHot: true)
        #expect(!conditions.mayPrefetch && !conditions.mayMakeThumbnails && !conditions.mayTidy)
        #expect(conditions.mayDownloadMedia && conditions.mayStartTunnel)
        #expect(Conditions().mayPrefetch)
    }

    @Test func onlySeriousHeatCounts() async {
        let state = Mutex(ProcessInfo.ThermalState.nominal), center = NotificationCenter()
        let system = SystemConditions(center: center, thermalState: { state.withLock { $0 } })
        for (heat, isHot) in [(ProcessInfo.ThermalState.fair, false), (.serious, true), (.critical, true), (.nominal, false)] {
            state.withLock { $0 = heat }
            center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
            #expect(system.now.isHot == isHot)
        }
    }

    @Test func theNetworkSaysWhetherDataIsLow() {
        let system = SystemConditions(center: NotificationCenter(), thermalState: { .nominal })
        system.network(isSatisfied: true, isConstrained: true)
        #expect(system.now.isDataLow)
        // Between two networks nothing is known yet.
        system.network(isSatisfied: false, isConstrained: false)
        #expect(system.now.isDataLow)
        system.network(isSatisfied: true, isConstrained: false)
        #expect(!system.now.isDataLow)
    }

    @Test func heldBackHistoryIsNotFetchedUnlessAskedFor() async throws {
        var asked = 0
        let fetcher = HistoryFetcher(rooms: { [.init(id: "!a:x", name: "A")] }, canFetch: { true }, paginate: { _, _ in asked += 1; return true })
        fetcher.isHeld = true
        let account = "@held:x/" + UUID().uuidString
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(asked == 0 && !fetcher.isRunning)
        // By hand.
        await fetcher.fetchBoosted(until: .now + .seconds(60))
        #expect(asked == 1 && fetcher.progress.roomsComplete == 1)
        #expect(!fetcher.isRunning)
        fetcher.resetProgress()
        fetcher.begin(account: account)
        try await Task.sleep(for: .milliseconds(200))
        #expect(asked == 1)
        fetcher.isHeld = false
        for _ in 0..<3000 where asked < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(asked == 2)
    }

    @Test func filesThatComeInWaitAndAreFetchedLater() async throws {
        var fetched = 0, may = false
        let queue = IncomingMediaQueue { _ in fetched += 1 }
        defer { queue.stop() }
        queue.mayDownload = { may }
        for name in ["a", "b", "c"] { queue.enqueue(try MediaSource.fromUrl(url: "mxc://example.org/" + name)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(fetched == 0)
        may = true
        queue.goOn()
        for _ in 0..<3000 where fetched < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(fetched == 3)
    }

    @Test(.timeLimit(.minutes(2))) func historyFetchedInTheBackgroundIsHeldBackToo() async throws {
        var asked = 0
        // A history without an end.
        let fetcher = HistoryFetcher(rooms: { [.init(id: "!a:x", name: "A")] }, canFetch: { true }, paginate: { _, _ in
            asked += 1
            try? await Task.sleep(for: .milliseconds(50))
            return false
        })
        let account = "@held:x/" + UUID().uuidString
        fetcher.isHeld = true
        fetcher.begin(account: account)
        defer { fetcher.stop(); HistoryFetcher.forget(account: account) }
        await fetcher.fetchBoosted(until: .now + .seconds(60), unasked: true)
        #expect(asked == 0)
        // Data becomes low, or the device hot, in the middle of it.
        fetcher.isHeld = false
        let started = ContinuousClock.now
        let work = Task { await fetcher.fetchBoosted(until: .now + .seconds(60), unasked: true) }
        for _ in 0..<1000 where asked == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(asked > 0)
        fetcher.isHeld = true
        await work.value
        #expect(ContinuousClock.now - started < .seconds(50))
        #expect(!fetcher.isRunning)
    }

    @Test func nothingWakesForFilesWhileTheyAreHeld() async throws {
        struct Broken: Error {}
        var tries = 0, may = true
        let queue = IncomingMediaQueue { _ in tries += 1; throw Broken() }
        defer { queue.stop() }
        queue.mayDownload = { may }
        queue.enqueue(try MediaSource.fromUrl(url: "mxc://example.org/a"))
        for _ in 0..<1000 where !queue.isRecovering { try await Task.sleep(for: .milliseconds(10)) }
        #expect(tries > 0 && queue.isRecovering)
        may = false
        queue.goOn()
        #expect(!queue.isRecovering)
        may = true
        queue.goOn()
        #expect(queue.isRecovering)
    }
}
