import Foundation
import RelayInterface
import Testing

@testable import Metrix
@testable import RelayKit

@MainActor
struct ComposerInteractionTests {
    private func message(_ id: String, _ body: String) -> TimelineMessage {
        TimelineMessage(id: id, senderID: "@me:example.org", body: body, timestamp: .now, isOutgoing: true)
    }

    @Test func cancellingAnEditBringsBackTheDraftAndReply() {
        let compose = ComposeViewModel()
        compose.text = "half written"
        compose.replyingTo = message("$other", "question")
        compose.beginEdit(message("$a", "first"))
        #expect(compose.text == "first")
        #expect(compose.replyingTo == nil)
        // A second edit keeps the draft from before the first.
        compose.beginEdit(message("$b", "second"))
        compose.cancelEdit()
        #expect(compose.text == "half written")
        #expect(compose.replyingTo?.id == "$other")
        #expect(compose.editingMessage == nil)
    }

    @Test func cancellingAnEditWithNoDraftEmptiesTheField() {
        let compose = ComposeViewModel()
        compose.beginEdit(message("$a", "first"))
        compose.cancelEdit()
        #expect(compose.text.isEmpty)
    }

    @Test func askingToEditTheSameMessageAgainKeepsTheChanges() {
        let compose = ComposeViewModel()
        compose.text = "draft"
        compose.beginEdit(message("$a", "first"))
        compose.text = "first, changed"
        compose.beginEdit(message("$a", "first"))
        #expect(compose.text == "first, changed")
        compose.cancelEdit()
        #expect(compose.text == "draft")
    }

    @Test func replacingTheTextClosesTheMentionList() {
        let compose = ComposeViewModel()
        compose.mentionQuery = "jo"
        compose.beginEdit(message("$a", "first"))
        #expect(compose.mentionQuery == nil)
        compose.mentionQuery = "jo"
        compose.cancelEdit()
        #expect(compose.mentionQuery == nil)
        compose.mentionQuery = "jo"
        compose.replyingTo = message("$b", "question")
        compose.clearDraft()
        #expect(compose.mentionQuery == nil && compose.replyingTo == nil && compose.text.isEmpty)
    }

    @Test func aDraftReadDuringAnEditComesBackAfterIt() async {
        let service = PreviewMatrixService()
        let compose = ComposeViewModel()
        service.draftLoader = {
            compose.beginEdit(self.message("$a", "first"))
            return "saved words"
        }
        await compose.restoreDraftIfNeeded(roomId: "!a:test", matrixService: service)
        #expect(compose.text == "first")
        compose.cancelEdit()
        #expect(compose.text == "saved words")
    }

    @Test func mentionMatchesPutLeadingNamesFirstAndStopAtTheLimit() {
        let members = [
            RoomMemberDetails(userId: "@joanna:x.org", displayName: "Joanna", role: .user),
            RoomMemberDetails(userId: "@ann:x.org", displayName: "Ann", role: .user),
            RoomMemberDetails(userId: "@bob:x.org", displayName: "Bob", role: .user),
        ]
        #expect(ComposeViewModel.mentionMatches(members, query: "an").map(\.userId) == ["@ann:x.org", "@joanna:x.org"])
        #expect(ComposeViewModel.mentionMatches(members, query: "an", limit: 1).map(\.userId) == ["@ann:x.org"])
    }
}
