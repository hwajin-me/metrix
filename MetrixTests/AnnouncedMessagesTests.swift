import RelayInterface
import Testing

struct AnnouncedMessagesTests {
    @Test func placeholderCanBeUpgradedOnce() {
        var messages = AnnouncedMessages()
        let answer1 = messages.noteUndecrypted(eventID: "event", timestamp: 1, sender: "sender")
        #expect(answer1)
        let answer2 = messages.noteUndecrypted(eventID: "event", timestamp: 1, sender: "sender")
        #expect(!answer2)
        let answer3 = messages.admitDecrypted(timestamp: 1, sender: "other")
        #expect(!answer3)
        let answer4 = messages.admitDecrypted(timestamp: 1, sender: "sender")
        #expect(answer4)
        let answer5 = messages.admitDecrypted(timestamp: 1, sender: "sender")
        #expect(!answer5)
        let answer6 = messages.admitSynced(eventID: "event")
        #expect(!answer6)
    }

    @Test func syncBeforeDecryptionConsumesPlaceholder() {
        var messages = AnnouncedMessages()
        _ = messages.noteUndecrypted(eventID: "event", timestamp: 1, sender: "sender")
        let answer7 = messages.admitSynced(eventID: "event")
        #expect(answer7)
        let answer8 = messages.admitDecrypted(timestamp: 1, sender: "sender")
        #expect(!answer8)
    }

    @Test func theTextOfAnotherMessageAtTheSameTimeLeavesThePlaceholder() {
        var messages = AnnouncedMessages()
        _ = messages.noteUndecrypted(eventID: "locked", timestamp: 1, sender: "sender")
        let other = messages.admitDecrypted(eventID: "open")
        let own = messages.admitDecrypted(eventID: "locked")
        #expect(!other && own)
    }

    @Test func oldPlaceholdersAreEvicted() {
        var messages = AnnouncedMessages()
        for index in 0...2_000 {
            _ = messages.noteUndecrypted(eventID: "event\(index)", timestamp: UInt64(index), sender: "sender")
        }
        let answer9 = messages.admitDecrypted(timestamp: 0, sender: "sender")
        #expect(!answer9)
        let answer10 = messages.admitDecrypted(timestamp: 2_000, sender: "sender")
        #expect(answer10)
    }
    @Test func placeholderRoutingRetainsTheExactSenderAndEvictsOldIDs() {
        var ledger = AnnouncedMessages()
        for i in 0..<17 {
            ledger.noteUndecrypted(eventID: "e\(i)", timestamp: 5, sender: "s")
        }
        let evicted = ledger.admitDecrypted(eventID: "e0")
        #expect(!evicted)
        let wrong = ledger.takeDecryptedID(timestamp: 5, sender: "other")
        #expect(wrong == nil)
        let first = ledger.takeDecryptedID(timestamp: 5, sender: "s")
        #expect(first == "e1")
        let repeated = ledger.admitSynced(eventID: "e1")
        #expect(!repeated)
        let reused = ledger.noteUndecrypted(eventID: "e0", timestamp: 7, sender: "s")
        #expect(reused)
    }

    @Test func seenRingPreservesTheLastTwoThousandDistinctIDs() {
        var ledger = AnnouncedMessages()
        for i in 0..<4_500 { _ = ledger.admitSynced(eventID: "e\(i)") }
        let retained = ledger.admitSynced(eventID: "e2500")
        let expired = ledger.admitSynced(eventID: "e2499")
        #expect(!retained && expired)
    }
}
