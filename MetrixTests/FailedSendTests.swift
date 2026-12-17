import Foundation
import RelayInterface
import Testing
@testable import Metrix

/// Pins that what could not be sent comes back to the compose bar.
@MainActor
struct FailedSendTests {
    private func send(_ compose: ComposeViewModel, accepted: Bool) async {
        let timeline = PreviewTimelineViewModel()
        timeline.acceptsSends = accepted
        compose.send(
            using: timeline, matrixService: PreviewMatrixService(),
            roomId: "!room:example.org", sendTypingNotifications: false
        )
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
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
