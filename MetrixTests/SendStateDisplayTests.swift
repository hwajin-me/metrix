import RelayInterface
import Testing
@testable import Metrix

struct SendStateDisplayTests {
    @Test func recoverableTransientOffersManualRetry() {
        let display = SendStateDisplay.failure(kind: .transient, recoverable: true)
        #expect(display.label == "Not sent — try again")
        #expect(display.retryTitle == "Try Again Now")
        #expect(!display.canCopy)
    }

    @Test func terminalFailuresOfferAppropriateRecovery() {
        let forbidden = SendStateDisplay.failure(kind: .forbidden, recoverable: false)
        #expect(forbidden.label == "You can't send messages here")
        #expect(forbidden.retryTitle == nil)
        #expect(forbidden.canCopy)
        let large = SendStateDisplay.failure(kind: .tooLarge, recoverable: true)
        #expect(large.label == "Too large to send")
        #expect(large.retryTitle == nil)
        #expect(!large.canCopy)
        let auth = SendStateDisplay.failure(kind: .auth, recoverable: true)
        #expect(auth.label == "Checking sign-in…")
        #expect(auth.retryTitle == nil)
        #expect(!auth.canCopy)
    }

    @Test func unknownAndUnconfirmedFailuresDoNotPromiseAutomaticRetry() {
        let kinds: [TimelineMessage.SendFailureKind?] = [nil, .unknown, .transient]
        let recoveryStates: [Bool?] = [nil, false]
        for kind in kinds {
            for recoverable in recoveryStates {
                let display = SendStateDisplay.failure(kind: kind, recoverable: recoverable)
                #expect(display.label == "Not sent")
                #expect(display.retryTitle == "Try Again")
                #expect(display.canCopy == (recoverable == false))
            }
        }
    }
}
