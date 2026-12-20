import Foundation
import RelayInterface
import RelayKit
import Testing
@testable import Metrix

@MainActor
struct DemoServiceTests {
    private let trip = "!trip:demo.metrix"

    @Test func opensSignedInWithConversationsAndSpaces() async throws {
        let demo = DemoMatrixService()
        #expect(demo.authState == .loggedIn(userId: DemoMatrixService.accountId))
        #expect(Set(demo.rooms.map(\.id)).count == demo.rooms.count)
        for room in demo.rooms where !room.isInvited {
            let timeline = try #require(demo.makeTimelineViewModel(roomId: room.id))
            #expect(!timeline.messages.isEmpty)
            #expect(timeline.messages.map(\.timestamp) == timeline.messages.map(\.timestamp).sorted())
            #expect(room.lastMessageTimestamp == timeline.messages.last?.timestamp)
        }
        for space in demo.spaces {
            let model = try #require(demo.makeSpaceHierarchyViewModel(spaceId: space.id))
            #expect(!model.children.isEmpty)
        }
    }

    @Test func sendingUpdatesTheListAndGetsAnAnswer() async throws {
        let demo = DemoMatrixService()
        let timeline = try #require(demo.makeTimelineViewModel(roomId: trip))
        let count = timeline.messages.count
        #expect(await timeline.send(text: "Local echo 608", inReplyTo: nil, mentionedUserIds: []))
        #expect(timeline.messages.count == count + 1)
        let room = try #require(demo.rooms.first { $0.id == trip })
        #expect(room.lastMessage.map { String($0.characters) } == "Local echo 608")
        for _ in 0..<100 where timeline.messages.count < count + 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(timeline.messages.last?.isOutgoing == false)
        #expect(timeline.typingUsers.isEmpty)
        // A new demo starts over.
        #expect(DemoMatrixService().makeTimelineViewModel(roomId: trip)?.messages.count == count)
    }

    @Test func searchesMessagesOfEveryLanguage() async throws {
        let demo = DemoMatrixService()
        let search = try #require(demo.makeMessageSearchService())
        for (term, room) in [("coffee", trip), ("성수동", "!seoul:demo.metrix"), ("コーヒー", "!cafe:demo.metrix")] {
            try await search.search(term: term, filter: nil)
            #expect(search.results.contains { $0.roomId == room }, "\(term)")
        }
        try await search.search(term: "not-present-404", filter: nil)
        #expect(search.results.isEmpty)
    }

    @Test func listsMediaAndThreads() async throws {
        let demo = DemoMatrixService()
        let media = try #require(demo.roomMedia(trip))
        #expect(media.messages.count == 2 && media.messages.allSatisfy { $0.mediaInfo != nil })
        let url = try #require(media.messages.first?.mediaInfo?.mxcURL)
        #expect(await demo.mediaContent(mxcURL: url, mediaSourceJSON: nil)?.isEmpty == false)
        let threads = try await demo.roomThreads("!seoul:demo.metrix")
        let thread = try #require(threads.first)
        #expect(thread.replies == 2)
        let timeline = try #require(demo.makeThreadTimelineViewModel(roomId: "!seoul:demo.metrix"))
        await timeline.loadThreadTimeline(rootEventId: thread.id)
        #expect(timeline.messages.count == 3)
    }

    @Test func signingOutLeavesTheDemo() async {
        let actions = AppActions()
        actions.startDemo()
        #expect(actions.demo != nil)
        await actions.demo?.logout()
        #expect(actions.demo == nil)
    }

    @Test func shortNamesKeepDisplayNames() {
        #expect(MatrixName.short("@mina:demo.metrix") == "mina")
        #expect(MatrixName.short("Mina Park") == "Mina Park")
        #expect(MatrixName.short("@:x") == "@:x")
    }
}
