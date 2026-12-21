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

    @Test func everyMessageIsAnnouncedOnceByEventID() {
        var room = AnnouncedMessages()
        // Five in one sync, even in one millisecond from one sender: all show.
        let burst = (0..<5).map { room.admitSynced(eventID: "$\($0)") }
        #expect(burst == Array(repeating: true, count: 5))
        let r1 = room.admitSynced(eventID: "$4")
        #expect(!r1)
        // A latest event the sync announced, or never brought, adds none.
        let r2 = room.admitDecrypted(timestamp: 100, sender: "@a:x")
        #expect(!r2)
    }

    @Test func anEventReadLaterIsAnnouncedOnce() {
        var room = AnnouncedMessages()
        room.noteUndecrypted(eventID: "$e", timestamp: 300, sender: "@a:x")
        // Another sender or time is not that event.
        let r3 = room.admitDecrypted(timestamp: 300, sender: "@b:x")
        #expect(!r3)
        let r4 = room.admitDecrypted(timestamp: 300, sender: "@a:x")
        #expect(r4)
        let r5 = room.admitDecrypted(timestamp: 300, sender: "@a:x")
        #expect(!r5)
        let r6 = room.admitSynced(eventID: "$e")
        #expect(!r6)
    }

    @Test func aDecryptedSyncEventIsNotAnnouncedAgain() {
        var room = AnnouncedMessages()
        room.noteUndecrypted(eventID: "$e", timestamp: 300, sender: "@a:x")
        let r7 = room.admitSynced(eventID: "$e")
        #expect(r7)
        let r8 = room.admitDecrypted(timestamp: 300, sender: "@a:x")
        #expect(!r8)
    }
}
