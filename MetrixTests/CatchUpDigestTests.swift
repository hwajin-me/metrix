import Foundation
import RelayInterface
import Testing
@testable import Metrix

@MainActor
struct CatchUpDigestTests {
    @Test func undecryptedEvictsOldestKeysAndBoundsSameTimestamp() {
        var announced = AnnouncedMessages()
        for timestamp in 0...2_000 {
            announced.noteUndecrypted(eventID: "$event\(timestamp)", timestamp: UInt64(timestamp), sender: "@sender")
        }
        let oldest = announced.admitDecrypted(timestamp: 0, sender: "@sender")
        #expect(!oldest)
        let newest = announced.admitDecrypted(timestamp: 2_000, sender: "@sender")
        #expect(newest)
        for index in 0..<20 {
            announced.noteUndecrypted(eventID: "$same\(index)", timestamp: 3_000, sender: "@sender")
        }
        for _ in 0..<16 {
            let admitted = announced.admitDecrypted(timestamp: 3_000, sender: "@sender")
            #expect(admitted)
        }
        let extra = announced.admitDecrypted(timestamp: 3_000, sender: "@sender")
        #expect(!extra)
    }

    @Test func pendingSpacesSurviveRestartAndKeepTieBreak() {
        let account = "test-" + UUID().uuidString
        let defaults = UserDefaults.standard
        defer {
            for prefix in ["combinedSpaces.", "combinedSpaces.at.", "combinedSpaces.pending."] {
                defaults.removeObject(forKey: prefix + account)
            }
        }
        let time = Date.now.timeIntervalSince1970 - 1
        let first = CombinedSpaces()
        first.account = account
        first.updateSpaces([RoomSummary(id: "!b", name: "B")], account: account)
        first.adopt(["!b", "!c"], chosenAt: time, account: account)
        #expect(first.spaceIDs == ["!b"])

        let restarted = CombinedSpaces()
        restarted.account = account
        // This wins against the complete choice, but loses against its subset.
        restarted.adopt(["!b", "!bb"], chosenAt: time, account: account)
        restarted.updateSpaces(["!b", "!bb", "!c"].map { RoomSummary(id: $0, name: $0) }, account: account)
        #expect(restarted.spaceIDs == ["!b", "!bb"])
    }

    @Test func pendingSpacesReplayAfterRestart() {
        let account = "test-" + UUID().uuidString
        defer {
            for prefix in ["combinedSpaces.", "combinedSpaces.at.", "combinedSpaces.pending."] {
                UserDefaults.standard.removeObject(forKey: prefix + account)
            }
        }
        let first = CombinedSpaces()
        first.account = account
        first.updateSpaces([RoomSummary(id: "!a", name: "A")], account: account)
        first.adopt(["!a", "!b"], chosenAt: Date.now.timeIntervalSince1970 - 1, account: account)
        let restarted = CombinedSpaces()
        restarted.account = account
        restarted.updateSpaces(["!a", "!b"].map { RoomSummary(id: $0, name: $0) }, account: account)
        #expect(restarted.spaceIDs == ["!a", "!b"])
    }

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
    @Test func catchUpMentionUsesOnlyEvaluatedSyncAnnouncement() {
        var room = AnnouncedMessages()
        let inferred = MentionNotificationPolicy.isMention(pushResult: nil,
            userIDs: ["@me:x"], currentUserID: "@me:x", body: "urgent",
            keywords: ["urgent"], requiresEvaluation: true)
        #expect(!inferred)
        let evaluated = MentionNotificationPolicy.isMention(pushResult: true,
            currentUserID: "@me:x", body: "urgent", requiresEvaluation: true)
        let first = room.admitSynced(eventID: "$catch-up")
        #expect(evaluated && first)
        let duplicate = room.admitSynced(eventID: "$catch-up")
        #expect(!duplicate)
    }
    @Test func encryptedEventsAtSameTimeRemainDistinct() {
        var room = AnnouncedMessages()
        room.noteUndecrypted(eventID: "$one", timestamp: 300, sender: "@a:x")
        room.noteUndecrypted(eventID: "$two", timestamp: 300, sender: "@a:x")
        let first = room.admitDecrypted(timestamp: 300, sender: "@a:x")
        let second = room.admitDecrypted(timestamp: 300, sender: "@a:x")
        let third = room.admitDecrypted(timestamp: 300, sender: "@a:x")
        #expect(first && second && !third)
    }

    @Test func futureEventCannotSuppressLaterArrival() {
        var room = AnnouncedMessages()
        room.noteUndecrypted(eventID: "$future", timestamp: UInt64.max, sender: "@a:x")
        room.noteUndecrypted(eventID: "$now", timestamp: 300, sender: "@a:x")
        let future = room.admitDecrypted(timestamp: UInt64.max, sender: "@a:x")
        let now = room.admitDecrypted(timestamp: 300, sender: "@a:x")
        #expect(future && now)
    }

    @Test func trimmingRetainsRecentDeduplication() {
        var room = AnnouncedMessages()
        for index in 0..<2_005 { _ = room.admitSynced(eventID: "$\(index)") }
        let repeated = room.admitSynced(eventID: "$2000")
        #expect(!repeated)
    }
}
