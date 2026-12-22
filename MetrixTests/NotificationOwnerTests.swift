import Testing
import RelayInterface

struct NotificationOwnerTests {
    @Test func requiresExplicitMatchingOwner() {
        #expect(!NotificationOwnerPolicy.matches(nil, currentUser: "@a:x"))
        #expect(!NotificationOwnerPolicy.matches("", currentUser: "@a:x"))
        #expect(!NotificationOwnerPolicy.matches("@a:x", currentUser: nil))
        #expect(!NotificationOwnerPolicy.matches("@a:x", currentUser: "@b:x"))
        #expect(NotificationOwnerPolicy.matches("@a:x", currentUser: "@a:x"))
    }
}
