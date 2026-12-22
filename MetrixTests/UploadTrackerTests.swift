import Foundation
import Testing
@testable import RelayKit

@MainActor
struct UploadTrackerTests {
    @Test func retryDropsUnknownFailure() {
        let tracker = UploadTracker()
        tracker.begin("a", bytes: 100)
        tracker.begin("b", bytes: 100)
        tracker.progress("b", current: 20, total: 100)
        tracker.setState("a", .failed)
        #expect(tracker.snapshot().fraction == nil)
        tracker.begin("a", bytes: 100)
        tracker.progress("a", current: 40, total: 100)
        #expect(tracker.snapshot().fraction == 0.3)
    }
    @Test func abortOutcomes() async {
        let tracker = UploadTracker()
        tracker.begin("sent", bytes: 100)
        await tracker.cancel("sent") { false }
        #expect(tracker.snapshot().state == .done)
        tracker.reset()
        tracker.begin("cancelled", bytes: 100)
        await tracker.cancel("cancelled") { true }
        #expect(tracker.snapshot().state == .cancelled)
        tracker.begin("error", bytes: 100)
        await tracker.cancel("error") { throw CancellationError() }
        #expect(tracker.contains("error"))
        #expect(tracker.errors["error"] != nil)
        #expect(tracker.cancelling.isEmpty)
    }
    @Test func duplicateFinishAndSignOut() async {
        let tracker = UploadTracker()
        tracker.begin("a", bytes: 100)
        await tracker.cancel("a") {
            await tracker.cancel("a") { Issue.record("Duplicate abort"); return true }
            tracker.setState("a", .done)
            return true
        }
        #expect(tracker.snapshot().state == .done)
        tracker.reset()
        tracker.begin("a", bytes: 100)
        await tracker.cancel("a") {
            tracker.reset()
            tracker.begin("a", bytes: 100)
            return true
        }
        #expect(tracker.contains("a"))
        #expect(tracker.cancelling.isEmpty)
    }
    @Test func unknownUploadsNeverAbort() async {
        let tracker = UploadTracker()
        await tracker.cancel("missing") { Issue.record("Unknown upload aborted"); return true }
        #expect(tracker.running.isEmpty)
        #expect(tracker.cancelling.isEmpty)
    }
    @Test func batchProgressIncludesCompletedBytes() {
        let tracker = UploadTracker()
        tracker.begin("a", bytes: 100)
        tracker.begin("b", bytes: 300)
        tracker.progress("a", current: 90, total: 100)
        tracker.progress("b", current: 30, total: 300)
        #expect(tracker.snapshot().fraction == 0.3)
        tracker.setState("a", .done)
        #expect(tracker.snapshot().fraction == 0.325)
        tracker.setState("a", .cancelled)
        #expect(tracker.snapshot().fraction == 0.325)
        tracker.begin("c", bytes: 600)
        tracker.progress("c", current: 0, total: 600)
        #expect(tracker.snapshot().fraction == 0.325)
    }

    @Test func concurrentUploadsAndUnknownProgress() {
        let tracker = UploadTracker()
        tracker.begin("a", bytes: 6_000_000)
        tracker.begin("b", bytes: 10)
        tracker.progress("a", current: 50, total: 100)
        #expect(tracker.snapshot().count == 2)
        #expect(tracker.snapshot().fraction == nil)
        tracker.progress("b", current: 20, total: 100)
        #expect(tracker.snapshot().fraction == 0.35)
    }
    @Test func aFinishedUploadIgnoresLateEvents() {
        let tracker = UploadTracker()
        tracker.begin("a", bytes: 10)
        tracker.progress("a", current: 80, total: 100)
        tracker.setState("a", .done)
        tracker.begin("a", bytes: 10)
        tracker.progress("a", current: 10, total: 100)
        #expect(tracker.snapshot().count == 0)
        tracker.setState("a", .cancelled)
        #expect(tracker.snapshot().state == .done)
    }
    @Test func thresholdsAndThrottling() {
        let tracker = UploadTracker()
        let now = Date(timeIntervalSince1970: 100)
        tracker.begin("a", bytes: 1, now: now)
        #expect(!tracker.snapshot(now: now.addingTimeInterval(2.9)).eligible)
        #expect(tracker.snapshot(now: now.addingTimeInterval(3)).eligible)
        #expect(tracker.emission(now: now) != nil)
        #expect(tracker.emission(now: now.addingTimeInterval(0.9)) == nil)
        #expect(tracker.emission(now: now.addingTimeInterval(1)) == nil)
        tracker.reset()
        tracker.begin("large", bytes: 5_000_000, now: now)
        #expect(tracker.snapshot(now: now).eligible)
    }
    @Test func lifetimeAndSignOut() {
        let tracker = UploadTracker()
        tracker.begin("a", bytes: 1)
        // No room or timeline owns the entry.
        #expect(tracker.snapshot().count == 1)
        tracker.setState("a", .waiting)
        #expect(tracker.snapshot().state == .waiting)
        tracker.setState("a", .done)
        #expect(tracker.snapshot().state == .done)
        tracker.reset()
        #expect(tracker.snapshot().count == 0)
    }
    @Test func sdkSequencesAndReset() {
        let tracker = UploadTracker()
        let now = Date(timeIntervalSince1970: 100)
        // Queue notifications alone cannot identify media; text is ignored.
        tracker.setState("room/text", .done)
        #expect(tracker.snapshot().count == 0)
        tracker.media(room: "one", transaction: "a", current: 20, total: 100, now: now)
        tracker.setState("one/a", .waiting)
        #expect(tracker.snapshot(now: now).state == .waiting)
        tracker.media(room: "one", transaction: "a", current: 10, total: 100, now: now)
        #expect(tracker.snapshot(now: now).fraction == 0.2)
        #expect(tracker.snapshot(now: now).state == .sending)
        tracker.media(room: "one", transaction: "b", current: 1, total: 100, now: now)
        tracker.media(room: "two", transaction: "a", current: 1, total: 6_000_000, now: now)
        #expect(tracker.snapshot(now: now).count == 3)
        #expect(tracker.snapshot(now: now).eligible)
        tracker.setState("one/a", .done)
        tracker.setState("one/b", .cancelled)
        tracker.setState("two/a", .failed)
        #expect(tracker.snapshot(now: now).state == .failed)
        tracker.reset()
        #expect(tracker.snapshot(now: now).state == .cancelled)
        #expect(tracker.snapshot(now: now).fraction == nil)
        #expect(!tracker.snapshot(now: now).eligible)
        tracker.media(room: "one", transaction: "quick", current: 1, total: 10, now: now)
        tracker.setState("one/quick", .done)
        #expect(!tracker.snapshot(now: now.addingTimeInterval(4)).eligible)
        tracker.reset()
        #expect(tracker.emission(now: now) != nil)
        #expect(tracker.emission(now: now.addingTimeInterval(1)) == nil)
        #expect(tracker.emission(now: now.addingTimeInterval(10)) != nil)
    }
}

@MainActor
struct UploadBatchOutcomeTests {
    @Test func doneWinsOverCancelledAndFailureWinsOverDone() {
        let tracker = UploadTracker()
        tracker.begin("done", bytes: 10)
        tracker.begin("cancelled", bytes: 10)
        tracker.setState("done", .done)
        tracker.setState("cancelled", .cancelled)
        #expect(tracker.snapshot().state == .done)
        tracker.begin("failed", bytes: 10)
        tracker.setState("failed", .failed)
        #expect(tracker.snapshot().state == .failed)
    }
}

@MainActor struct UploadRegressionTests {
    @Test func joiningPreservesProgressAndFinishedEventsAreIgnored() {
        let tracker = UploadTracker()
        tracker.begin("a", bytes: 100)
        tracker.progress("a", current: 80, total: 100)
        #expect(tracker.snapshot().fraction == 0.8)
        tracker.begin("b", bytes: 1000)
        tracker.progress("b", current: 1, total: 1000)
        #expect(tracker.snapshot().fraction == 0.8)
        tracker.setState("a", .done)
        #expect(!tracker.contains("a"))
        tracker.media(room: "", transaction: "late", current: 1, total: 10)
        tracker.setState("/late", .cancelled)
        tracker.media(room: "", transaction: "late", current: 2, total: 10)
        tracker.setState("b", .done)
        #expect(tracker.snapshot().count == 0)
        #expect(tracker.snapshot().state == .done)
    }

    @Test func aFailedUploadSentAgainCounts() {
        let tracker = UploadTracker()
        tracker.media(room: "r", transaction: "other", current: 1, total: 100)
        tracker.media(room: "r", transaction: "a", current: 50, total: 100)
        tracker.setState("r/a", .failed)
        #expect(tracker.snapshot().count == 1)
        tracker.media(room: "r", transaction: "a", current: 60, total: 100)
        #expect(tracker.snapshot().count == 2)
        tracker.setState("r/a", .done)
        tracker.setState("r/other", .done)
        #expect(tracker.snapshot().state == .done)
    }
}

#if UPLOAD_TRACKER_STANDALONE
@main
struct UploadTrackerTestRunner {
    static func main() async {
        let result: CInt = await Testing.__swiftPMEntryPoint()
        exit(result)
    }
}
#endif
