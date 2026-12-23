import Foundation
import RelayInterface
import Testing
@testable import Metrix
@testable import RelayKit

@MainActor
struct PendingRoomLeavesTests {
    /// Answers each leave with the next error, or takes it.
    private final class Service: PreviewMatrixService {
        var errors: [any Error] = []
        var left: [String] = []
        var beforeAnswer: (() async -> Void)?
        override func leaveRoom(id: String) async throws {
            await beforeAnswer?()
            if !errors.isEmpty { throw errors.removeFirst() }
            left.append(id)
        }
    }
    private struct Refused: Error { let code = "M_FORBIDDEN" }

    private let account = "@preview:matrix.org"
    private let file = FileManager.default.temporaryDirectory.appending(path: "leaves-\(UUID().uuidString)/leaves.json")
    private var later: Date { .now.addingTimeInterval(PendingRoomLeaves.undoSeconds + 1) }

    private func attached(_ service: Service, failed: @escaping (String) -> Void = { _ in }) -> PendingRoomLeaves {
        let leaves = PendingRoomLeaves(url: file)
        leaves.attach(to: service) { item, _ in failed(item.roomId) }
        return leaves
    }

    @Test func nothingIsSentBeforeTheTimeIsOver() async throws {
        let service = Service(); let leaves = attached(service)
        try leaves.leave(roomId: "!a", name: "A", account: account)
        #expect(leaves.hiddenRooms(account: account) == ["!a"])
        #expect(leaves.hiddenRooms(account: "@other:x").isEmpty)
        await leaves.leaveDue()
        #expect(service.left.isEmpty)
        await leaves.leaveDue(now: later)
        #expect(service.left == ["!a"])
        #expect(leaves.items.isEmpty && !FileManager.default.fileExists(atPath: file.path))
    }

    @Test func undoKeepsTheRoomForGood() async throws {
        let service = Service(); let leaves = attached(service)
        try leaves.leave(roomId: "!a", name: "A", account: account)
        let undone = leaves.undo(roomId: "!a", account: account)
        await leaves.leaveDue(now: later)
        #expect(undone && service.left.isEmpty && leaves.hiddenRooms(account: account).isEmpty)
        #expect(PendingRoomLeaves(url: file).items.isEmpty)
    }

    @Test func theChoiceOutlivesAQuit() async throws {
        try PendingRoomLeaves(url: file).leave(roomId: "!a", name: "A", account: account)
        let service = Service(); let leaves = attached(service)
        #expect(leaves.hiddenRooms(account: account) == ["!a"])
        await leaves.leaveDue(now: later)
        #expect(service.left == ["!a"])
    }

    @Test func waitsForAConnectionAndCanStillBeUndone() async throws {
        let service = Service(); service.syncState = .offline
        let leaves = attached(service)
        try leaves.leave(roomId: "!a", name: "A", account: account)
        await leaves.leaveDue(now: later)
        #expect(service.left.isEmpty && leaves.undoable(account: account).count == 1)
        service.syncState = .running
        await leaves.leaveDue(now: later)
        #expect(service.left == ["!a"])
    }

    @Test func aRefusalBringsTheRoomBack() async throws {
        let service = Service(); service.errors = [Refused()]
        var failed: [String] = []
        let leaves = attached(service) { failed.append($0) }
        try leaves.leave(roomId: "!a", name: "A", account: account)
        await leaves.leaveDue(now: later)
        #expect(failed == ["!a"] && leaves.items.isEmpty)
    }

    @Test func anUnreachableServerIsTriedAgain() async throws {
        let service = Service(); service.errors = [URLError(.timedOut)]
        var failed: [String] = []
        let leaves = attached(service) { failed.append($0) }
        try leaves.leave(roomId: "!a", name: "A", account: account)
        await leaves.leaveDue(now: later)
        #expect(leaves.items.first?.attempts == 1 && failed.isEmpty)
        await leaves.leaveDue(now: later)
        #expect(service.left == ["!a"])
    }

    @Test func givesUpInTheEnd() async throws {
        let service = Service()
        service.errors = (0..<PendingRoomLeaves.maxAttempts).map { _ in URLError(.timedOut) }
        var failed: [String] = []
        let leaves = attached(service) { failed.append($0) }
        try leaves.leave(roomId: "!a", name: "A", account: account)
        for _ in 0..<PendingRoomLeaves.maxAttempts { await leaves.leaveDue(now: .distantFuture) }
        #expect(failed == ["!a"] && leaves.items.isEmpty && service.left.isEmpty)
    }

    @Test func aRoomNotKnownYetIsNotTakenForLeft() async throws {
        let service = Service(); service.errors = [RelayError.roomNotFound("!a")]
        let leaves = attached(service)
        try leaves.leave(roomId: "!a", name: "A", account: account)
        await leaves.leaveDue(now: later)
        #expect(leaves.hiddenRooms(account: account) == ["!a"])
        await leaves.leaveDue(now: later)
        #expect(service.left == ["!a"])
    }

    @Test func nothingIsSentBeforeTheRoomsAreLoaded() async throws {
        let service = Service(); service.hasLoadedRooms = false
        let leaves = attached(service)
        try leaves.leave(roomId: "!a", name: "A", account: account)
        await leaves.leaveDue(now: later)
        #expect(service.left.isEmpty && leaves.items.count == 1)
    }

    @Test func anotherAccountsChoiceIsLeftAlone() async throws {
        let service = Service(); let leaves = attached(service)
        try leaves.leave(roomId: "!a", name: "A", account: "@other:x")
        await leaves.leaveDue(now: later)
        #expect(service.left.isEmpty && leaves.items.count == 1)
    }

    @Test func twoAccountsInOneRoomAreApart() async throws {
        let service = Service(); let leaves = attached(service)
        try leaves.leave(roomId: "!a", name: "A", account: account)
        try leaves.leave(roomId: "!a", name: "A", account: "@other:x")
        leaves.undo(roomId: "!a", account: account)
        #expect(leaves.items.map(\.accountUserId) == ["@other:x"])
        await leaves.finish()
        #expect(leaves.items.count == 1 && service.left.isEmpty)
    }

    @Test func tooLateToUndoOnceSentAndSentOnlyOnce() async throws {
        let service = Service(); let leaves = attached(service)
        try leaves.leave(roomId: "!a", name: "A", account: account)
        var undone = true
        service.beforeAnswer = {
            undone = leaves.undo(roomId: "!a", account: account)
            await leaves.leaveDue(now: .distantFuture)
        }
        await leaves.leaveDue(now: later)
        #expect(!undone && service.left == ["!a"])
    }

    @Test func signingOutLeavesWithoutWaiting() async throws {
        let service = Service(); let leaves = attached(service)
        try leaves.leave(roomId: "!a", name: "A", account: account)
        await leaves.finish()
        #expect(service.left == ["!a"] && leaves.items.isEmpty)
    }

    @Test func aHangingServerDoesNotHoldUpASignOut() async throws {
        let service = Service(); let leaves = attached(service)
        // Check cancellation directly. Other suites can occupy the main actor
        // long after the timeout fires on a shared runner.
        let (responses, response) = AsyncStream<Bool>.makeStream()
        let watchdog = Task.detached {
            try? await Task.sleep(for: .seconds(35))
            response.finish()
        }
        defer { watchdog.cancel() }
        service.beforeAnswer = {
            do {
                try await Task.sleep(for: .seconds(30))
                response.yield(false)
            } catch {
                response.yield(error is CancellationError)
            }
            response.finish()
        }
        try leaves.leave(roomId: "!a", name: "A", account: account)
        await leaves.finish(limit: .milliseconds(100))
        #expect(leaves.items.isEmpty)
        var iterator = responses.makeAsyncIterator()
        let cancelled = await iterator.next()
        #expect(cancelled == true)
    }

    @Test func anUnsavableChoiceChangesNothing() throws {
        let folder = file.deletingLastPathComponent()
        try Data().write(to: folder)
        let leaves = PendingRoomLeaves(url: file)
        #expect(throws: (any Error).self) { try leaves.leave(roomId: "!a", name: "A", account: account) }
        #expect(leaves.items.isEmpty)
    }

    @Test func aChangedClockNeverMakesItWaitLonger() {
        let now = Date.now
        let item = { PendingRoomLeave(accountUserId: "@a:x", roomId: "!a", roomName: "A", leaveAt: $0) }
        #expect(PendingRoomLeaves.restored([item(now.addingTimeInterval(86_400))], now: now).first?.leaveAt == now.addingTimeInterval(10))
        #expect(PendingRoomLeaves.restored([item(now.addingTimeInterval(-8 * 86_400))], now: now).isEmpty)
    }

    @Test func theListHidesTheRoomAndUndoBringsItBack() throws {
        let service = PreviewMatrixService()
        let room = try #require(service.rooms.last)
        let count = service.rooms.count
        try PendingRoomLeaves.shared.leave(roomId: room.id, name: room.name, account: account)
        let hidden = !service.rooms.contains { $0.id == room.id }
        PendingRoomLeaves.shared.undo(roomId: room.id, account: account)
        #expect(hidden && service.rooms.count == count)
    }
}
