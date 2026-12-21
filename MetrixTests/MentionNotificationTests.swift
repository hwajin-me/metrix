import Testing
import RelayInterface

struct MentionNotificationTests {
    @Test func evaluatedRulesOverrideFallbacks() {
        #expect(!MentionNotificationPolicy.isMention(pushResult: false,
            userIDs: ["@me:test"], currentUserID: "@me:test", body: "urgent", keywords: ["urgent"]))
        #expect(MentionNotificationPolicy.isMention(pushResult: nil, highlight: true,
            currentUserID: nil, body: ""))
        #expect(!MentionNotificationPolicy.isMention(pushResult: true, highlight: false,
            currentUserID: nil, body: ""))
    }

    @Test func intentionalMentionsAndKeywords() {
        #expect(MentionNotificationPolicy.isMention(pushResult: nil,
            userIDs: ["@me:test"], currentUserID: "@me:test", body: "hello"))
        #expect(MentionNotificationPolicy.isMention(pushResult: nil,
            currentUserID: nil, body: "URGENT update", keywords: ["urgent"]))
        #expect(!MentionNotificationPolicy.isMention(pushResult: nil,
            currentUserID: "@me:test", body: "@room @me:test", keywords: [""]))
    }
}
