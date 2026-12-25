import Foundation
import MatrixRustSDK
import Testing
@testable import RelayKit

/// Withdrawing a call membership: docs/contracts/RTC-CONNECTION-001.md.
@MainActor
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
        departures.leave("a", send: server.withdraw)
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
        departures.leave("a", lifetime: .milliseconds(50), send: server.withdraw)
        await departures.finished("a")
        #expect(server.asked > 0)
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
            departures.leave("a", send: server.withdraw)
            await departures.finished("a")
            #expect(server.asked == 1)
        }
        #expect(!CallDepartures.isFinal(ClientError.Generic(msg: "offline", details: nil)))
    }

    @Test func aNewCallStopsIt() async {
        let server = Server()
        server.refusals = .max
        departures.leave("a", send: server.withdraw)
        departures.leave("other", send: {})
        while server.asked < 2 { await Task.yield() }
        await departures.stop("a")
        let asked = server.asked
        try? await Task.sleep(for: .milliseconds(30))
        #expect(server.asked == asked)
    }

    @Test func aNewCallWaitsForARequestOnItsWay() async {
        let server = Server()
        server.stalls = true
        departures.leave("a", send: server.withdraw)
        while server.asked < 1 { await Task.yield() }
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
        departures.leave("a", send: server.withdraw)
        while server.asked < 1 { await Task.yield() }
        departures.leave("a", send: server.withdraw)
        server.stalls = false
        await departures.finished("a")
        #expect(server.asked == 2)
    }

    @Test func signOutStopsAll() async {
        let server = Server()
        server.refusals = .max
        departures.leave("a", send: server.withdraw)
        departures.leave("b", send: server.withdraw)
        while server.asked < 2 { await Task.yield() }
        departures.stopAll()
        try? await Task.sleep(for: .milliseconds(10))
        let asked = server.asked
        try? await Task.sleep(for: .milliseconds(30))
        #expect(server.asked == asked)
    }
}
