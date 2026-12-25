import Foundation
import RelayInterface
import Testing
@testable import Metrix

/// Pins that what could not be sent comes back to the compose bar.
@MainActor
struct FailedSendTests {
    @Test func previewServiceDefaultsToNoFailedRooms() {
        let service: any MatrixServiceProtocol = PreviewMatrixService()
        #expect(service.roomsWithFailedSends.isEmpty)
    }

    private func send(_ compose: ComposeViewModel, accepted: Bool) async {
        let timeline = PreviewTimelineViewModel()
        timeline.acceptsSends = accepted
        compose.send(
            using: timeline, matrixService: PreviewMatrixService(),
            roomId: "!room:example.org"
        )
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    @Test func typingBurstStopsWhenClearedOrDisabled() {
        let compose = ComposeViewModel()
        var events: [Bool] = []
        compose.setTypingSink { events.append($0) }
        compose.text = "stored draft"
        compose.userEditedText(compose.text)
        #expect(events.isEmpty)
        for i in 0..<200 { compose.userEditedText("작성 중 \(i)") }
        #expect(events == [true])
        compose.userEditedText("  ")
        compose.userEditedText("テスト")
        compose.setTypingSink(nil)
        compose.userEditedText("private")
        compose.stopTyping()
        #expect(events == [true, false, true, false])
    }

    @Test func typingRenewsThenExpiresWithoutClearingDraft() async throws {
        let compose = ComposeViewModel()
        var events: [Bool] = []
        compose.setTypingSink { events.append($0) }
        compose.userEditedText("ㅇ")
        try await Task.sleep(for: .milliseconds(1100))
        compose.userEditedText("안녕")
        #expect(events == [true, true])
        try await Task.sleep(for: .milliseconds(2100))
        #expect(compose.isUserTyping)
        #expect(await eventually { !compose.isUserTyping })
        #expect(events == [true, true, false])
        #expect(compose.text == "안녕")
        compose.userEditedText("안녕하세요")
        compose.send(using: PreviewTimelineViewModel(), matrixService: PreviewMatrixService(), roomId: "!a:test")
        #expect(events.suffix(2) == [true, false])
    }

    @Test func slowFirstSubmissionKeepsOrderWithoutBlockingInput() async {
        let service = PreviewMatrixService()
        let timeline = PreviewTimelineViewModel()
        let compose = ComposeViewModel()
        var delivered: [String] = []
        var saved: [String] = []
        timeline.submit = { text in
            if text == "첫째" { try? await Task.sleep(for: .milliseconds(80)) }
            delivered.append(text)
            return true
        }
        service.draftSaver = { draft in
            if draft.isEmpty { try? await Task.sleep(for: .milliseconds(120)) }
            saved.append(draft)
        }
        for text in ["첫째", "第二", "third"] {
            compose.userEditedText(text)
            compose.send(using: timeline, matrixService: service, roomId: "!a:test")
            #expect(compose.text.isEmpty)
        }
        compose.userEditedText("계속 작성 중")
        compose.persistDraft(roomId: "!a:test", matrixService: service)
        #expect(await eventually { delivered.count == 3 })
        #expect(delivered == ["첫째", "第二", "third"])
        #expect(await eventually { saved.count == 4 })
        #expect(saved.last == "계속 작성 중")
        #expect(compose.text == "계속 작성 중")
    }

    @Test func consecutiveFailuresPreserveOrderAndNewDraft() async {
        let compose = ComposeViewModel()
        let timeline = PreviewTimelineViewModel()
        timeline.acceptsSends = false
        let service = PreviewMatrixService()
        for text in ["first", "second", "third"] {
            compose.text = text
            compose.send(using: timeline, matrixService: service, roomId: "!a:test")
        }
        compose.userEditedText("still typing")
        #expect(await eventually { compose.text == "first\nsecond\nthird\nstill typing" })
    }

    @Test func lateDraftAfterTypingAndClearingIsIgnored() async {
        let service = PreviewMatrixService()
        let compose = ComposeViewModel()
        service.draftLoader = {
            compose.userEditedText("new")
            compose.userEditedText("")
            return "obsolete"
        }
        await compose.restoreDraftIfNeeded(roomId: "!a:test", matrixService: service)
        #expect(compose.text.isEmpty)
    }

    @Test func sharedTextKeepsTheSavedDraft() async {
        let service = PreviewMatrixService()
        let compose = ComposeViewModel()
        let share = UUID()
        compose.appendShared("https://example.org", shareId: share)
        compose.appendShared("https://example.org", shareId: share)
        service.draftLoader = { "unsent words" }
        await compose.restoreDraftIfNeeded(roomId: "!a:test", matrixService: service)
        #expect(compose.text == "unsent words\nhttps://example.org")
    }

    @Test("An edit emptied beside a staged file does not blank the message")
    func emptiedEditIsNotSent() {
        let compose = ComposeViewModel()
        let message = TimelineMessage(id: "$edit", senderID: "@me:example.org", body: "original",
                                      timestamp: .now, isOutgoing: true)
        compose.beginEdit(message)
        compose.attachments = [StagedAttachment(url: URL(fileURLWithPath: "/tmp/none.txt"), filename: "none.txt", thumbnail: nil)]
        compose.text = "  "
        compose.send(using: PreviewTimelineViewModel(), matrixService: PreviewMatrixService(), roomId: "!a:test")
        #expect(compose.editingMessage?.id == message.id, "still being edited")
        #expect(compose.attachments.count == 1)
    }

    @Test func signOutDropsQueuedSubmissions() async {
        let service = PreviewMatrixService()
        let timeline = PreviewTimelineViewModel()
        let compose = ComposeViewModel()
        var delivered: [String] = []
        timeline.submit = { text in
            delivered.append(text)
            compose.discardAttachments()
            return true
        }
        for text in ["first", "second"] {
            compose.text = text
            compose.send(using: timeline, matrixService: service, roomId: "!a:test")
        }
        #expect(await eventually { !delivered.isEmpty })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(delivered == ["first"])
    }

    @Test func failedTextAndFilesComeBack() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString + "-FailedSendTests.txt")
        try Data("a".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let compose = ComposeViewModel()
        compose.text = "hello"
        compose.attachments = [StagedAttachment(url: file, filename: "a.txt", thumbnail: nil)]
        await send(compose, accepted: false)
        #expect(compose.text.isEmpty)
        compose.text = "next"
        #expect(await eventually { !compose.attachments.isEmpty })
        #expect(compose.text == "hello\nnext")
    }

    @Test func failedEditWaitsForTheComposeBar() async throws {
        let compose = ComposeViewModel()
        let message = try #require(PreviewTimelineViewModel().messages.first)
        compose.editingMessage = message
        compose.text = "corrected"
        await send(compose, accepted: false)
        compose.text = "next"
        try? await Task.sleep(for: .milliseconds(200))
        #expect(compose.text == "next")
        #expect(compose.editingMessage == nil)
        await send(compose, accepted: true)
        #expect(await eventually { compose.editingMessage?.id == message.id })
        #expect(compose.text == "corrected")
    }

    @Test func acceptedTextStaysGone() async {
        let compose = ComposeViewModel()
        compose.text = "hello"
        await send(compose, accepted: true)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!compose.hasContent)
    }

    @Test func nothingComesBackAfterSignOut() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString + "-FailedSendTests.txt")
        try Data("a".utf8).write(to: file)
        let compose = ComposeViewModel()
        compose.text = "hello"
        compose.attachments = [StagedAttachment(url: file, filename: "a.txt", thumbnail: nil)]
        await send(compose, accepted: false)
        compose.discardAttachments()
        #expect(await eventually { !FileManager.default.fileExists(atPath: file.path) })
        #expect(!compose.hasContent)
    }
}

/// Pins that there is one call at a time, and that a hung-up one stays so.
@MainActor
struct CallManagerTests {
    @Test func onlyOneCallCanBegin() async throws {
        let manager = CallManager()
        let first = try #require(manager.begin(roomId: "!a:example.org"))
        #expect(manager.begin(roomId: "!b:example.org") == nil)
        #expect(manager.isCurrent(first))
        #expect(manager.callRoomId == "!a:example.org")
    }

    @Test func hangingUpEndsTheAttempt() async throws {
        let manager = CallManager()
        let first = try #require(manager.begin(roomId: "!a:example.org"))
        await manager.endCall()
        #expect(!manager.isCurrent(first))
        for _ in 0..<200 where manager.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        let second = try #require(manager.begin(roomId: "!b:example.org"))
        #expect(second != first)
        #expect(manager.isCurrent(second))
    }

    /// The preview service takes half a second to hand out credentials.
    @Test func hangingUpWhileJoiningNeverConnects() async throws {
        let manager = CallManager()
        let joining = Task {
            await manager.join(
                roomId: "!a:example.org", video: false,
                matrixService: PreviewMatrixService(), errorReporter: ErrorReporter()
            )
        }
        for _ in 0..<40 where !manager.hasActiveCall { try await Task.sleep(for: .milliseconds(5)) }
        let call = try #require(manager.activeCallViewModel)
        await manager.endCall()
        #expect(await joining.value == false)
        #expect(call.state != .connected)
        #expect(!manager.isBusy)
    }
}
