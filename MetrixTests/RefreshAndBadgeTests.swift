import Foundation
import RelayInterface
import Testing
@testable import Metrix

@MainActor
struct RefreshAndBadgeTests {
    private final class RefusingService: PreviewMatrixService {
        override func requestRefresh() async -> Bool { false }
    }

    @Test func offlineRefreshFailsImmediatelyAndCanBeRetried() async throws {
        let service = PreviewMatrixService()
        service.isNetworkConnected = false
        let sync = SyncNow(limit: .seconds(20))
        sync.start(service) { false }
        guard case .failed = sync.phase else {
            Issue.record("Offline refresh should not wait for the timeout")
            return
        }
        service.isNetworkConnected = true
        sync.start(service) { false }
        for _ in 0..<400 where sync.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        guard case .done = sync.phase else {
            Issue.record("A new request after reconnect should replace the failure")
            return
        }
    }

    @Test func rejectedRefreshCannotReportSuccessWhileRunning() async throws {
        let service = RefusingService()
        service.syncState = .running
        let sync = SyncNow(limit: .seconds(2))
        sync.start(service) { false }
        for _ in 0..<50 where sync.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        guard case .failed = sync.phase else {
            Issue.record("A rejected request must end in failure")
            return
        }
    }

    @Test func overlappingSpacesCanChangeWithoutChangingIndividualTotals() {
        let total = SpaceUnread(roomCount: 2, messages: 3)
        func snapshot(_ shared: Int) -> SpaceUnread.Snapshot {
            .init(bySpace: ["a": total, "b": total], rooms: [
                ("one", ["a"], false, 3 - shared, 0),
                ("two", ["b"], false, 3 - shared, 0),
                ("both", ["a", "b"], false, shared, 0)
            ])
        }
        let before = snapshot(1)
        let after = snapshot(2)
        #expect(before != after)
        #expect(before.together(["a", "b"]).messages == 5)
        #expect(after.together(["a", "b"]).messages == 4)
    }
}
