import Testing
import RelayInterface
@testable import RelayKit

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
    @Test func notificationTextPrefersPlainBody() {
        #expect(NotificationBodyText.plain("plain", formatted: "<b>other</b>") == "plain")
    }

    @Test func formattedNotificationTextPreservesStructure() {
        let html = "<mx-reply><blockquote>old reply</blockquote></mx-reply><p>one<br>two</p><div>&#123; &#x1F600; &amp; &lt;b&gt;</div><h2>heading</h2><li>item</li>"
        #expect(NotificationBodyText.plain("", formatted: html) == "one\ntwo\n{ 😀 & <b>\nheading\nitem")
        #expect(NotificationBodyText.plain("", formatted: "a<br><br><br><br>b") == "a\n\nb")
    }
    @Test func catchUpRequiresEvaluatedRules() {
        #expect(!MentionNotificationPolicy.isMention(pushResult: nil,
            userIDs: ["@me:test"], currentUserID: "@me:test", body: "urgent",
            keywords: ["urgent"], requiresEvaluation: true))
        #expect(!MentionNotificationPolicy.isMention(pushResult: false,
            userIDs: ["@me:test"], currentUserID: "@me:test", body: "urgent",
            keywords: ["urgent"], requiresEvaluation: true))
        #expect(MentionNotificationPolicy.isMention(pushResult: true,
            currentUserID: nil, body: "", requiresEvaluation: true))
    }
}
