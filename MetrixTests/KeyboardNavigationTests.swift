import Foundation
import RelayInterface
import Testing

@testable import Metrix

@MainActor
struct KeyboardNavigationTests {
    private func room(_ id: String, unread: Bool = false) -> RoomSummary {
        let room = RoomSummary(id: id, name: id)
        room.isMarkedUnread = unread
        return room
    }

    @Test func nextUnreadWrapsAndSkipsTheOpenOne() {
        let rooms = [room("a", unread: true), room("b", unread: true), room("c")]
        #expect(RoomListSections.nextUnread(after: "a", in: rooms) == "b")
        #expect(RoomListSections.nextUnread(after: "b", in: rooms) == "a")
        #expect(RoomListSections.nextUnread(after: nil, in: rooms) == "a")
        #expect(RoomListSections.nextUnread(after: "a", in: [rooms[0], rooms[2]]) == nil)
    }

    @Test func eventSourceIsIndentedAndOtherTextKept() {
        #expect(MessageSource.pretty(#"{"b":1,"a":"x/y"}"#) == "{\n  \"a\" : \"x/y\",\n  \"b\" : 1\n}")
        #expect(MessageSource.pretty("not json") == "not json")
    }

    private func message(_ id: String, kind: TimelineMessage.Kind = .text) -> TimelineMessage {
        TimelineMessage(id: id, eventID: id, senderID: "@a:x", body: id,
                        timestamp: Date(timeIntervalSince1970: 0), isOutgoing: false, kind: kind)
    }

    @Test func replySteppingSkipsWhatCannotBeAnswered() {
        let messages = [message("$1"), message("$2", kind: .redacted), message("$3"), message("echo")]
        func target(_ from: String?, _ step: Int) -> String? {
            TimelineView.replyTarget(from: from, step: step, in: messages)?.eventID
        }
        #expect(target(nil, -1) == "$3")
        #expect(target("$3", -1) == "$1")
        #expect(target("$1", -1) == "$1")
        #expect(target("$1", 1) == "$3")
        #expect(target("$3", 1) == nil)
        #expect(target(nil, 1) == nil)
    }
}
