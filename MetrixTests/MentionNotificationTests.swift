import Testing
import Foundation
@testable import Metrix
import RelayInterface
@testable import RelayKit

struct MentionNotificationTests {
    @MainActor @Test func restoredPillsPreserveExactRecipientsAndOrder() throws {
        let text = "🙂 @a:foo.bar @a:foo @a:foo.bar"
        let first = Mention(offset: "🙂 ".utf16.count, userId: "@a:foo.bar", displayName: "Alice")
        let second = Mention(offset: "🙂 @a:foo.bar ".utf16.count, userId: "@a:foo", displayName: "Bob")
        let third = first.shifted(by: "@a:foo.bar @a:foo ".utf16.count)
        let pills = [first, second, third]
        let html = try #require(Mention.draftHTML(text: text, mentions: pills))
        #expect(Mention.restored(text: text, html: html) == pills)
        #expect(Mention.restored(text: text + "!", html: html).isEmpty)
        let outgoing = ComposeViewModel.outgoingMessage(text: text, mentions: pills)
        #expect(outgoing.recipients == ["@a:foo", "@a:foo.bar"])
        #expect(outgoing.text.components(separatedBy: "[Alice]").count == 3)
        #expect(outgoing.text.contains("[Bob]"))
    }

    @MainActor @Test func deletedPillDoesNotNotifyPlainTextOrSimilarIDs() {
        let typed = "@a:foo @a:foo.bar"
        let pill = Mention(offset: 7, userId: "@a:foo.bar", displayName: "Alice")
        let outgoing = ComposeViewModel.outgoingMessage(text: typed, mentions: [pill])
        #expect(outgoing.recipients == ["@a:foo.bar"])
        #expect(outgoing.text.hasPrefix("@a:foo [Alice]"))
        #expect(ComposeViewModel.outgoingMessage(text: "gone", mentions: [pill]).recipients.isEmpty)
        #expect(ComposeViewModel.outgoingMessage(text: typed, mentions: []).recipients.isEmpty)
    }

    @MainActor @Test func editCannotInheritDraftRecipients() {
        let compose = ComposeViewModel()
        compose.text = "@alice:example.org"
        compose.mentions = [Mention(userId: compose.text, displayName: "Alice")]
        compose.editingMessage = TimelineMessage(id: "$edit", senderID: "@me:example.org",
            body: compose.text, timestamp: .now, isOutgoing: true)
        #expect(compose.outgoingMessage().recipients.isEmpty)
    }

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
    @Test func inlineEmojiSurviveFormattedOnlyNotifications() {
        let html = #"<mx-reply>old</mx-reply>🙌🏽<img data-mx-emoticon src="mxc://example.org/one" alt=":party:"> <img alt=':wave:' data-mx-emoticon="">"#
        #expect(NotificationBodyText.plain("", formatted: html) == "🙌🏽:party: :wave:")
        #expect(NotificationBodyText.plain("👨‍👩‍👧‍👦", formatted: html) == "👨‍👩‍👧‍👦")
        #expect(NotificationBodyText.plain(" ", formatted: #"<img alt="skip" src="https://example.org/one">🎉"#) == "🎉")
        #expect(NotificationBodyText.caption("  ", formatted: html, fallback: "Sent a video") == "🙌🏽:party: :wave:")
        #expect(NotificationBodyText.caption("\n", formatted: nil, fallback: "Sent a video") == "Sent a video")
        #expect(NotificationBodyText.caption("영상 🎬", formatted: nil, fallback: "Sent a video") == "영상 🎬")
    }

    @Test func reactionsRespectTheTargetAndDoNotExposeMediaURLs() {
        func preview(_ key: String, target: String = "$event", type: String = "m.annotation") -> String {
            NotificationBodyText.reaction(["rel_type": type, "key": key, "event_id": target], target: "$event")
        }
        for key in ["👍🏽", "👩‍💻", "🇰🇷", "❤️", "1️⃣", ":party_parrot:"] {
            #expect(preview(key) == "Reacted " + key)
        }
        for key in ["", "mxc://example.org/private", "a\nb", "👍\u{202E}", String(repeating: "😀", count: 50)] {
            #expect(preview(key) == "Reacted to a message")
        }
        #expect(preview("👍", target: "$other") == "Reacted to a message")
        #expect(preview("👍", type: "m.replace") == "Reacted to a message")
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

extension MentionNotificationTests {
    @Test func bridgeDeclarationsAreRoomScoped() {
        let bridge: [String: Any] = ["type": "m.bridge", "content": ["bridgebot": "@bot:example.org"]]
        func check(_ formatting: [String: Any], sender: String = "@bot:example.org") -> RoomMentionSupport? {
            RoomMentionSupport.parse([bridge, ["type": "com.beeper.room_features", "sender": sender,
                "content": ["formatting": formatting]]], server: "example.org")
        }
        #expect(RoomMentionSupport.parse([bridge], server: "example.org") == nil)
        #expect(check(["user_link": 2], sender: "@other:example.org") == nil)
        #expect(check(["user_link": 2])?.userLink == .supported)
        #expect(check(["user_link": 2])?.everyone == .unsupported)
        #expect(check(["at_room_mention": -2])?.everyone == .rejected)
        #expect(check(["at_room_mention": 1])?.everyone == .partial)
        #expect(check(["at_room_mention": true])?.everyone == nil)
    }
}
