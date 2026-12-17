import RelayInterface
import Testing
@testable import Metrix

@MainActor
struct EffectiveNotificationModeTests {
    @Test func aRoomWithoutASettingFollowsTheAccount() {
        let service = PreviewMatrixService()
        #expect(service.effectiveNotificationMode(nil, isDirect: true) == service.defaultDirectNotificationMode)
        #expect(service.effectiveNotificationMode(nil, isDirect: false) == service.defaultGroupNotificationMode)
    }

    @Test func aRoomsOwnSettingWins() {
        let service = PreviewMatrixService()
        for isDirect in [true, false] {
            #expect(service.effectiveNotificationMode(.mute, isDirect: isDirect) == .mute)
            #expect(service.effectiveNotificationMode(.allMessages, isDirect: isDirect) == .allMessages)
            #expect(service.effectiveNotificationMode(.mentionsAndKeywordsOnly, isDirect: isDirect) == .mentionsAndKeywordsOnly)
        }
    }
}
