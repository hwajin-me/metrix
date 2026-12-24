import Foundation
import Testing
import RelayInterface
@testable import RelayKit

@MainActor struct ScheduledMessagesTests {
    private func item(account: String = "@a:example.org", text: String = "hello", date: Date = .distantPast) -> ScheduledMessage {
        ScheduledMessage(accountUserId: account, roomId: "!room:example.org", text: text, inReplyTo: "$reply", sendAt: date)
    }
    @Test func missingPageDefersBeforeSubmissionOnly() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "items.json")
        let store = ScheduledMessages(url: url)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let message = item(date: now)
        try store.add(message)
        try store.add(item(account: "@other:example.org"))
        for pause in [15.0, 30, 60, 120] {
            try store.deferMissingRoom(message.id, now: now)
            #expect(store.due(account: message.accountUserId, now: now).isEmpty)
            now.addTimeInterval(pause)
            #expect(store.nextDue(for: message.accountUserId) == now)
            #expect(ScheduledMessages(url: url).due(account: message.accountUserId, now: now).count == 1)
        }
        try store.deferMissingRoom(message.id, now: now)
        #expect(store.nextDue(for: message.accountUserId) == nil)
        #expect(store.nextDue != nil)
        try store.prepareSendAgain(message.id)
        #expect(store.due(account: message.accountUserId, now: now).count == 1)
    }

    @Test func queuedItemsDoNotScheduleBackgroundWork() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ScheduledMessages(url: directory.appending(path: "items.json"))
        var queued = item()
        queued.queuedAt = .now
        try store.add(queued)
        #expect(store.nextDue == nil)
        #expect(store.due(account: queued.accountUserId).isEmpty)
        try store.prepareSendAgain(queued.id)
        #expect(store.items.first?.queuedAt == nil)
        #expect(store.nextDue != nil)
    }
    @Test func persistenceAndIsolation() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "items.json")
        let store = ScheduledMessages(url: url)
        let first = item()
        try store.add(first)
        try store.add(item(account: "@b:example.org"))
        try store.add(item(date: .distantFuture))
        let restored = ScheduledMessages(url: url)
        #expect(restored.items == store.items)
        #expect(restored.due(account: "@a:example.org") == [first])
        #expect(restored.due(account: "unknown").isEmpty)
        restored.removeAccount("@a:example.org")
        #expect(restored.items.count == 1)
        #expect(ScheduledMessages(url: url).items.first?.accountUserId == "@b:example.org")
    }
    @Test func uncertainAndFailedItemsAreHeld() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "items.json")
        let store = ScheduledMessages(url: url)
        var uncertain = item(); uncertain.deliveryUncertain = true
        var failed = item(); failed.attempts = 5
        var backoff = item(); backoff.retryAt = .distantFuture
        try store.add(uncertain); try store.add(failed); try store.add(backoff)
        #expect(ScheduledMessages(url: url).due(account: "@a:example.org").isEmpty)
    }
    @Test func signOutBlocksUnreadableStorage() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "items.json")
        let store = ScheduledMessages(url: url)
        try store.add(item())
        let data = try Data(contentsOf: url)
        try Data("invalid".utf8).write(to: url)
        ScheduledMessages(url: url).removeAccount("@a:example.org")
        try data.write(to: url)
        #expect(ScheduledMessages(url: url).due(account: "@a:example.org").isEmpty)
    }
    @Test func capsAndCancellation() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ScheduledMessages(url: directory.appending(path: "items.json"))
        #expect(throws: (any Error).self) { try store.add(item(text: String(repeating: "é", count: 32769))) }
        try store.add(item(text: String(repeating: "x", count: 65536)))
        for _ in 1..<100 { try store.add(item()) }
        for _ in 0..<100 { try store.add(item(account: "@b:example.org")) }
        #expect(throws: (any Error).self) { try store.add(item()) }
        try store.cancel(store.items[0].id)
        #expect(store.items.count == 199)
    }
    @Test func quarantineAllowsSchedulingWithoutRestart() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "items.json")
        try Data("invalid".utf8).write(to: url)
        let store = ScheduledMessages(url: url)
        #expect(store.problem != nil)
        try store.add(item())
        #expect(store.items.count == 1)
        #expect(store.problem != nil)
        store.dismissProblem()
        #expect(store.problem == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix("rejected-") })
    }

    @Test func backupExclusionAndInvalidQueue() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "items.json")
        let store = ScheduledMessages(url: url)
        try store.add(item())
        #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let invalid = ScheduledMessage(accountUserId: "@a:example.org", roomId: "invalid", text: "hello", inReplyTo: nil, sendAt: .now)
        try JSONEncoder().encode([invalid]).write(to: url)
        let rejected = ScheduledMessages(url: url)
        #expect(rejected.items.isEmpty)
        #expect(rejected.problem != nil)
        try Data(repeating: 0, count: 16 * 1024 * 1024 + 1).write(to: url)
        #expect(ScheduledMessages(url: url).problem != nil)
    }

    @Test func queueAcceptanceNeedsSentEcho() {
        #expect(ScheduledMessage.deliveryDecision(state: .notSentYet, serverEvent: false) == .waiting)
        #expect(ScheduledMessage.deliveryDecision(state: nil, serverEvent: false) == .waiting)
        #expect(ScheduledMessage.deliveryDecision(state: .sent, serverEvent: true) == .delivered)
        #expect(ScheduledMessage.deliveryDecision(state: nil, serverEvent: true) == .delivered)
        #expect(ScheduledMessage.deliveryDecision(state: .sendingFailed("offline"), serverEvent: false) == .failed("offline"))
    }

    @Test func retryAvailabilityAndPermanentFailures() {
        var message = item()
        #expect(message.canRetry)
        message.queuedAt = .now
        #expect(!message.canRetry)
        message.queuedAt = nil
        message.deliveryUncertain = true
        #expect(!message.canRetry)
        message.deliveryUncertain = false
        message.nonRetryable = true
        #expect(!message.canRetry)
        #expect(ScheduledMessage.isPermanentFailure("M_FORBIDDEN: cannot send"))
        #expect(ScheduledMessage.isPermanentFailure("User is not joined"))
        #expect(!ScheduledMessage.isPermanentFailure("offline"))
    }

    @Test func pendingQueueSurvivesRestartWithoutBecomingRetryable() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "items.json")
        var message = item()
        message.queuedAt = .now
        message.deliveryUncertain = true
        let store = ScheduledMessages(url: url)
        try store.add(message)
        let restored = ScheduledMessages(url: url)
        #expect(restored.items == [message])
        #expect(!restored.items[0].canRetry)
        // It may have been sent: only the user can have it sent again.
        #expect(restored.due(account: message.accountUserId).isEmpty)
        #expect(restored.nextDue == nil)
    }

    @Test func accountIsUnblockedBeforeQueueNotification() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ScheduledMessages(url: directory.appending(path: "items.json"))
        let message = item()
        store.removeAccount(message.accountUserId)
        var visibleDue: [ScheduledMessage] = []
        store.onQueueChange = { visibleDue = store.due(account: message.accountUserId) }
        try store.add(message)
        #expect(visibleDue == [message])
    }

    @Test func terminalFailureIsPersistedAndExcludedFromDue() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "items.json")
        var message = item()
        message.attempts = 5
        message.nonRetryable = true
        message.failureReason = "M_FORBIDDEN: room access denied"
        let store = ScheduledMessages(url: url)
        try store.add(message)
        let restored = ScheduledMessages(url: url)
        #expect(restored.items.first?.failureReason == message.failureReason)
        #expect(restored.nextDue == nil)
        #expect(restored.due(account: message.accountUserId).isEmpty)
    }

}
