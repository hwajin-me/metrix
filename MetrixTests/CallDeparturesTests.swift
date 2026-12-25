import Foundation
import MatrixRustSDK
import Testing
@testable import RelayKit

/// Withdrawing a call membership: docs/contracts/RTC-CONNECTION-001.md.
@MainActor @Suite(.timeLimit(.minutes(2)))
struct CallDeparturesTests {
    private final class Server {
        var asked = 0
        var refusals = 0
        var error: any Error = URLError(.notConnectedToInternet)
        /// Holds each request until told otherwise.
        var stalls = false

        func withdraw() async throws {
            asked += 1
            while stalls { try? await Task.sleep(for: .milliseconds(1)) }
            if asked <= refusals { throw error }
        }
    }

    private let departures = CallDepartures { _ in .milliseconds(1) }

    @Test func aLostWithdrawalIsTriedAgain() async {
        let server = Server()
        server.refusals = 3
        departures.leave("a", claim: departures.claim("a"), send: server.withdraw)
        await departures.finished("a")
        #expect(server.asked == 4)
    }

    @Test func waitsGrow() {
        #expect((0..<9).map(CallDepartures.wait(after:)) == [2, 4, 8, 16, 32, 64, 128, 256, 300].map { .seconds($0) })
        #expect(CallDepartures.wait(after: 1000) == .seconds(300))
    }

    @Test func stopsWhenLapsed() async {
        let server = Server()
        server.refusals = .max
        departures.leave("a", claim: departures.claim("a"), lifetime: .milliseconds(50), send: server.withdraw)
        await departures.finished("a")
        #expect(server.asked > 0)
        // Late, but not never.
        let late = Server()
        late.refusals = .max
        departures.leave("a", claim: departures.claim("a"), lifetime: .zero, send: late.withdraw)
        await departures.finished("a")
        #expect(late.asked == 1)
    }

    @Test func stopsWhenRefused() async {
        for error: any Error in [
            ClientError.MatrixApi(kind: .forbidden, code: "M_FORBIDDEN", msg: "", details: nil),
            ClientError.MatrixApi(kind: .unknownToken(softLogout: false), code: "M_UNKNOWN_TOKEN", msg: "", details: nil),
            CallEncryptionError.notInRoom
        ] {
            let server = Server()
            server.refusals = .max
            server.error = error
            departures.leave("a", claim: departures.claim("a"), send: server.withdraw)
            await departures.finished("a")
            #expect(server.asked == 1)
        }
        #expect(!CallDepartures.isFinal(ClientError.Generic(msg: "offline", details: nil)))
    }

    @Test func aNewCallStopsIt() async {
        let server = Server()
        server.refusals = .max
        departures.leave("a", claim: departures.claim("a"), send: server.withdraw)
        departures.leave("other", claim: departures.claim("other"), send: {})
        while server.asked < 2 { try? await Task.sleep(for: .milliseconds(1)) }
        await departures.stop("a")
        let asked = server.asked
        try? await Task.sleep(for: .milliseconds(30))
        #expect(server.asked == asked)
    }

    @Test func aNewCallWaitsForARequestOnItsWay() async {
        let server = Server()
        server.stalls = true
        departures.leave("a", claim: departures.claim("a"), send: server.withdraw)
        while server.asked < 1 { try? await Task.sleep(for: .milliseconds(1)) }
        var stopped = false
        let stop = Task { await departures.stop("a"); stopped = true }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(!stopped)
        server.stalls = false
        await stop.value
        #expect(stopped && server.asked == 1)
    }

    @Test func hangingUpTwiceWithdrawsAfterTheFirst() async {
        let server = Server()
        server.stalls = true
        let claim = departures.claim("a")
        departures.leave("a", claim: claim, send: server.withdraw)
        while server.asked < 1 { try? await Task.sleep(for: .milliseconds(1)) }
        departures.leave("a", claim: claim, send: server.withdraw)
        server.stalls = false
        await departures.finished("a")
        #expect(server.asked == 2)
    }

    @Test func signOutStopsAll() async {
        let server = Server()
        server.refusals = .max
        departures.leave("a", claim: departures.claim("a"), send: server.withdraw)
        departures.leave("b", claim: departures.claim("b"), send: server.withdraw)
        while server.asked < 2 { try? await Task.sleep(for: .milliseconds(1)) }
        departures.stopAll()
        try? await Task.sleep(for: .milliseconds(10))
        let asked = server.asked
        try? await Task.sleep(for: .milliseconds(30))
        #expect(server.asked == asked)
    }

    // MARK: Two calls in one room

    /// One state event of the room. What arrives last stays.
    private final class RoomState {
        var content = "nothing"
        var arrivals = 0
        private var stalled: [String: CheckedContinuation<Void, Never>] = [:]
        private var stalling: Set<String> = []

        func stall(_ value: String) { stalling.insert(value) }

        func deliver(_ value: String) async {
            await sending(value)
            stalled.removeValue(forKey: value)?.resume()
        }

        func send(_ value: String) async {
            if stalling.remove(value) != nil { await withCheckedContinuation { stalled[value] = $0 } }
            content = value
            arrivals += 1
        }

        /// Until the request for `value` is on its way.
        func sending(_ value: String) async {
            while stalled[value] == nil { try? await Task.sleep(for: .milliseconds(1)) }
        }

        /// Until `value` has arrived, and a little longer.
        func settle(at value: String? = nil) async {
            // However long it takes: with the whole suite running, one turn of
            // the main actor can take seconds. The suite has a time limit.
            while let value, content != value { try? await Task.sleep(for: .milliseconds(5)) }
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    private func call(_ name: String, in room: RoomState) -> (claim: Int, announce: Task<Void, any Error>) {
        let claim = departures.claim("a")
        return (claim, Task {
            await departures.stop("a", within: .milliseconds(20))
            try await departures.announce("a", claim: claim) { await room.send(name) }
        })
    }

    private func hangUp(_ claim: Int, in room: RoomState) {
        departures.leave("a", claim: claim) { await room.send("left") }
    }

    @Test func anAbandonedCallCannotWithdrawTheNext() async throws {
        let room = RoomState()
        room.stall("first")
        let first = call("first", in: room)
        await room.sending("first")
        hangUp(first.claim, in: room)
        await departures.finished("a")
        let second = call("second", in: room)
        try await second.announce.value
        #expect(room.content == "second")
        // The first one's announcement arrives after all, and it hangs up again.
        await room.deliver("first")
        try await first.announce.value
        hangUp(first.claim, in: room)
        await room.settle(at: "second")
        #expect(room.content == "second")
    }

    @Test func anAnnouncementAfterBothCallsHaveEndedIsWithdrawn() async throws {
        let room = RoomState()
        room.stall("first")
        let first = call("first", in: room)
        await room.sending("first")
        hangUp(first.claim, in: room)
        let second = call("second", in: room)
        try await second.announce.value
        hangUp(second.claim, in: room)
        await departures.finished("a")
        await room.deliver("first")
        try await first.announce.value
        await room.settle(at: "left")
        #expect(room.content == "left")
    }

    @Test func hangingUpWhileAnnouncingWithdrawsAfterwards() async throws {
        let room = RoomState()
        room.stall("first")
        let first = call("first", in: room)
        await room.sending("first")
        hangUp(first.claim, in: room)
        await departures.finished("a")
        await room.deliver("first")
        try await first.announce.value
        await room.settle(at: "left")
        #expect(room.content == "left")
    }

    @Test func aWithdrawalThatArrivesTooLateIsMadeGood() async throws {
        let room = RoomState()
        let first = call("first", in: room)
        try await first.announce.value
        room.stall("left")
        hangUp(first.claim, in: room)
        await room.sending("left")
        let second = call("second", in: room)
        // Does not wait for ever.
        try await second.announce.value
        await room.deliver("left")
        // First, second, the late withdrawal, second again.
        while room.arrivals < 4 { try await Task.sleep(for: .milliseconds(5)) }
        await room.settle()
        #expect(room.content == "second")
        #expect(room.arrivals == 4)
    }

    @Test func aCallHungUpBeforeItAnnouncedStillWithdrawsTheLast() async throws {
        let room = RoomState()
        room.content = "first"
        let claim = departures.claim("a")
        await departures.stop("a")
        hangUp(claim, in: room)
        await departures.finished("a")
        #expect(room.content == "left")
    }

    @Test func nothingIsSentAfterSignOut() async throws {
        let room = RoomState()
        room.stall("first")
        let first = call("first", in: room)
        await room.sending("first")
        departures.stopAll()
        await room.deliver("first")
        try await first.announce.value
        hangUp(first.claim, in: room)
        await room.settle()
        #expect(room.arrivals == 1)
    }
}
