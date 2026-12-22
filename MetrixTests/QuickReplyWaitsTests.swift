import Foundation
import MatrixRustSDK
import RelayInterface
import Testing
@testable import RelayKit

@MainActor
struct QuickReplyWaitsTests {
    @Test func sentOnlyOnceTheServerHasIt() async {
        let waits = QuickReplyWaits()
        let id = waits.begin(roomId: "!a")
        waits.note(.newLocalEvent(transactionId: "other"), roomId: "!b")
        waits.note(.newLocalEvent(transactionId: "mine"), roomId: "!a")
        waits.note(.newLocalEvent(transactionId: "next"), roomId: "!a")
        waits.note(.sentEvent(transactionId: "next", eventId: "$2"), roomId: "!a")
        let early = await waits.result(of: id, limit: .milliseconds(20))
        #expect(early == .queued)
        waits.note(.sentEvent(transactionId: "mine", eventId: "$1"), roomId: "!a")
        #expect(await waits.result(of: id, limit: .seconds(5)) == .sent)
    }

    @Test func reportedWhileWaiting() async {
        let waits = QuickReplyWaits()
        let id = waits.begin(roomId: "!a")
        Task {
            waits.note(.newLocalEvent(transactionId: "mine"), roomId: "!a")
            waits.note(.sentEvent(transactionId: "mine", eventId: "$1"), roomId: "!a")
        }
        #expect(await waits.result(of: id, limit: .seconds(30)) == .sent)
    }

    @Test func progressIsThinnedButNeverTheLast() {
        let throttle = UploadProgressThrottle(); let start = ContinuousClock.now
        #expect(throttle.admits("a", isLast: false, now: start))
        #expect(!throttle.admits("a", isLast: false, now: start + .milliseconds(100)))
        #expect(throttle.admits("b", isLast: false, now: start + .milliseconds(100)))
        #expect(throttle.admits("a", isLast: true, now: start + .milliseconds(110)))
        #expect(throttle.admits("a", isLast: false, now: start + .milliseconds(120)))
    }
}
