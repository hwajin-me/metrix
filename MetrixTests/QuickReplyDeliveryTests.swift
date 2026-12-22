import Testing
@testable import RelayKit

struct QuickReplyDeliveryTests {
    @Test func ownerMustStillMatch() {
        #expect(MatrixService.replyOwnerMatches(expected: "account-a", current: "account-a"))
        #expect(!MatrixService.replyOwnerMatches(expected: "account-a", current: "account-b"))
        #expect(!MatrixService.replyOwnerMatches(expected: "account-a", current: nil))
        #expect(!MatrixService.replyOwnerMatches(expected: "", current: ""))
        #expect(MatrixService.replyOwnerMatches(expected: nil, current: "account-a"))
    }
}
