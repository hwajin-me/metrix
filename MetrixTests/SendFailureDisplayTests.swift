import Testing
import RelayInterface
@testable import Metrix

@MainActor struct SendFailureDisplayTests {
    @Test func permanentFailurePreservesReason() {
        let display = SendStateDisplay.failure(kind: .unknown, recoverable: false, reason: "Verification required")
        #expect(display.label == "Not sent. Verification required")
        #expect(display.retryTitle == "Try Again")
        #expect(display.canCopy)
        let media = SendStateDisplay.failure(kind: .unknown, recoverable: false, reason: "Missing media", isText: false)
        #expect(!media.canCopy)
    }
    @Test func knownFailureKeepsCopy() {
        let display = SendStateDisplay.failure(kind: .forbidden, recoverable: false, reason: "API error")
        #expect(display.label == "You can't send messages here")
        #expect(display.retryTitle == nil)
    }
}
