import Foundation
import RelayInterface
import Testing
@testable import Metrix

@MainActor
struct CatchUpDigestTests {
    @Test func oldMessagesBecomeOneNotification() async throws {
        var posted: [Int] = []
        let digest = CatchUpDigest { posted.append($0) }
        for number in 0..<40 { digest.add(roomID: "\(number % 8)") }
        for _ in 0..<60 where posted.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(posted == [8])
    }

    /// Whatever is sent once the session runs is live, so none of it is
    /// folded into the digest.
    @Test func messagesOfTheSessionAreLive() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        for offset in 0..<500 {
            let stamp = UInt64((start.timeIntervalSince1970 + Double(offset) / 100) * 1000)
            #expect(RoomNotificationTiming.classify(
                timestampMilliseconds: stamp, sessionStarted: start, hasEarlierEvent: offset > 0
            ) == .live)
        }
    }

    @Test func everyMessageIsAnnouncedOnce() {
        var room = AnnouncedMessages()
        // Five in one sync: all show, and the latest event adds none.
        let burst = (0..<5).map {
            room.admitSynced(eventID: "$\($0)", timestamp: 100, sender: "@a:x", body: "\($0)")
        }
        #expect(burst == Array(repeating: true, count: 5))
        let latestOfBurst = room.admitLatest(timestamp: 100, sender: "@a:x", body: "4")
        let repeated = room.admitSynced(eventID: "$4", timestamp: 100, sender: "@a:x", body: "4")
        #expect(!latestOfBurst && !repeated)
        // The latest event first: the sync adds none.
        let latest = room.admitLatest(timestamp: 200, sender: "@a:x", body: "hi")
        let same = room.admitSynced(eventID: "$5", timestamp: 200, sender: "@a:x", body: "hi")
        let next = room.admitSynced(eventID: "$6", timestamp: 201, sender: "@a:x", body: "hi")
        #expect(latest && !same && next)
    }
}
