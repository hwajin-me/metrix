import Foundation
import Testing
@testable import RelayKit

@MainActor struct ScheduledMessagesTests {
    private func item(account: String = "a", text: String = "hello", date: Date = .distantPast) -> ScheduledMessage {
        ScheduledMessage(accountUserId: account, roomId: "room", text: text, inReplyTo: "reply", sendAt: date)
    }
    @Test func persistenceAndIsolation() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "items.json")
        let store = ScheduledMessages(url: url)
        let first = item()
        try store.add(first)
        try store.add(item(account: "b"))
        try store.add(item(date: .distantFuture))
        let restored = ScheduledMessages(url: url)
        #expect(restored.items == store.items)
        #expect(restored.due(account: "a") == [first])
        #expect(restored.due(account: "unknown").isEmpty)
        restored.removeAccount("a")
        #expect(restored.items.count == 1)
        #expect(ScheduledMessages(url: url).items.first?.accountUserId == "b")
    }
    @Test func capsAndCancellation() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ScheduledMessages(url: directory.appending(path: "items.json"))
        #expect(throws: (any Error).self) { try store.add(item(text: String(repeating: "é", count: 32769))) }
        try store.add(item(text: String(repeating: "x", count: 65536)))
        for _ in 1..<200 { try store.add(item()) }
        #expect(throws: (any Error).self) { try store.add(item()) }
        try store.cancel(store.items[0].id)
        #expect(store.items.count == 199)
    }
}
