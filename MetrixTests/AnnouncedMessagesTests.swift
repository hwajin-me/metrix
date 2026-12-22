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
}
