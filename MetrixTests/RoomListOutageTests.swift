import RelayInterface
import Testing

struct RoomListOutageTests {
    @Test func liveCallNeedsBaselineAndGracePeriod() {
        #expect(RoomOutagePolicy.shouldAnnounceCall(hasCall: true, hadCall: false, hasReceivedLiveInfo: true, isInitialFetch: false, sessionAge: 15))
        #expect(!RoomOutagePolicy.shouldAnnounceCall(hasCall: true, hadCall: false, hasReceivedLiveInfo: false, isInitialFetch: false, sessionAge: 20))
        #expect(!RoomOutagePolicy.shouldAnnounceCall(hasCall: true, hadCall: false, hasReceivedLiveInfo: true, isInitialFetch: true, sessionAge: 20))
        #expect(!RoomOutagePolicy.shouldAnnounceCall(hasCall: true, hadCall: true, hasReceivedLiveInfo: true, isInitialFetch: false, sessionAge: 20))
        #expect(!RoomOutagePolicy.shouldAnnounceCall(hasCall: true, hadCall: false, hasReceivedLiveInfo: true, isInitialFetch: false, sessionAge: 14.9))
    }

    @Test func stickerAndPollDescriptions() {
        #expect(RoomOutagePolicy.notificationDescription(eventType: "m.sticker") == "Sent a sticker")
        #expect(RoomOutagePolicy.notificationDescription(eventType: "org.matrix.msc3381.poll.start") == "Started a poll")
        #expect(RoomOutagePolicy.notificationDescription(eventType: "m.poll.start") == "Started a poll")
        #expect(RoomOutagePolicy.notificationDescription(eventType: "m.reaction") == nil)
    }
}
