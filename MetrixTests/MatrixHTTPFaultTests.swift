import Foundation
import Testing
@testable import RelayKit

@MainActor
struct MatrixHTTPFaultTests {
    private func withHTTP(_ rules: [FaultURLProtocol.Rule], run: (MatrixHTTP) async throws -> Void) async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        FaultURLProtocol.install(rules, host: host)
        defer { FaultURLProtocol.remove(host: host) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FaultURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        try await run(MatrixHTTP(homeserver: "https://" + host, token: "test", session: session))
    }
    @Test func rapidUnreadReversalBeforeEcho() async throws {
        let path = "/_matrix/client/v3/user/@me:test/rooms/!one:test/account_data/m.marked_unread"
        try await withHTTP([.init(method: "PUT", path: path),
                            .init(method: "PUT", path: path, occurrence: 2),
                            .init(method: "PUT", path: path, occurrence: 3, status: 403)]) { http in
            try await http.putUnread(owner: "@me:test", room: "!one:test", value: true)
            try await http.putUnread(owner: "@me:test", room: "!one:test", value: false)
            await #expect(throws: MatrixHTTPError.self) {
                try await http.putUnread(owner: "@me:test", room: "!one:test", value: true)
            }
        }
    }
    private func invoke(_ http: MatrixHTTP, _ kind: String) async throws {
        switch kind {
        case "send": _ = try await http.send("GET", ["v3", "fault"])
        case "list": _ = try await http.list(["v3", "fault"])
        default: _ = try await http.call("GET", ["v3", "fault"])
        }
    }
    @Test(arguments: ["send", "call", "list"])
    func serverErrors(kind: String) async throws {
        for (status, code) in [(429, "M_LIMIT_EXCEEDED"), (500, "M_UNKNOWN"), (502, ""), (503, ""), (504, ""), (403, "M_FORBIDDEN"), (413, "M_TOO_LARGE"), (401, "M_UNKNOWN_TOKEN")] {
            let body = try JSONSerialization.data(withJSONObject: ["errcode": code, "error": "fault", "soft_logout": true, "retry_after_ms": 2000])
            try await withHTTP([.init(status: status, headers: ["Retry-After": "2"], body: body)]) { http in
                do { try await invoke(http, kind); Issue.record("Expected server error") }
                catch let error as MatrixHTTPError { #expect(error.status == status); #expect(error.code == code) }
            }
        }
    }
    @Test(arguments: ["send", "call", "list"])
    func transportErrors(kind: String) async throws {
        for code: URLError.Code in [.networkConnectionLost, .timedOut, .cannotFindHost, .serverCertificateUntrusted] {
            try await withHTTP([.init(error: code)]) { http in
                do { try await invoke(http, kind); Issue.record("Expected transport error") }
                catch let error as URLError { #expect(error.code == code) }
            }
        }
    }
    @Test(arguments: ["send", "call", "list"])
    func malformedSuccess(kind: String) async throws {
        for body in ["<html>Sign in</html>", "{\"partial\":", "invalid", "null"] {
            try await withHTTP([.init(body: Data(body.utf8))]) { http in
                await #expect(throws: MatrixHTTP.Failure.self) { try await invoke(http, kind) }
            }
        }
    }
    @Test func emptySuccessfulResponses() async throws {
        for status in [200, 201, 202, 204, 205] {
            try await withHTTP([.init(method: "POST", status: status, body: Data())]) { http in
                let result = try await http.call("POST", ["v3", "fault"])
                #expect(result.isEmpty)
            }
        }
    }
    @Test func capsAndCancellation() async throws {
        try await withHTTP([.init(body: Data(repeating: 32, count: 4 * 1024 * 1024 + 1))]) { http in
            do { _ = try await http.call("GET", ["v3", "fault"]); Issue.record("Expected cap") }
            catch let error as URLError { #expect(error.code == .dataLengthExceedsMaximum) }
        }
        for hang in [true, false] {
            try await withHTTP([.init(delay: 60, hang: hang)]) { http in
                let task = Task { _ = try await http.call("GET", ["v3", "fault"]) }
                try await Task.sleep(for: .milliseconds(30))
                task.cancel()
                do { _ = try await task.value; Issue.record("Expected cancellation") }
                catch { #expect(error is CancellationError || (error as? URLError)?.code == .cancelled) }
            }
        }
    }
    @Test func latencyOccurrenceAndEmptyResponse() async throws {
        try await withHTTP([.init(delay: 0.02), .init(occurrence: 2, status: 204, body: Data())]) { http in
            let start = ContinuousClock.now
            _ = try await http.call("GET", ["v3", "fault"])
            #expect(start.duration(to: .now) >= .milliseconds(15))
            #expect(try await http.call("GET", ["v3", "fault"]).isEmpty)
        }
    }
    @Test func listAndConfigurationSeam() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        FaultURLProtocol.install([.init(body: Data("[{\"name\":\"ok\"}]".utf8))], host: host)
        defer { FaultURLProtocol.remove(host: host) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FaultURLProtocol.self]
        let http = try MatrixHTTP(homeserver: "https://" + host, token: nil, configuration: configuration)
        let result = try await http.list(["v3", "fault"])
        #expect(result.count == 1)
        #expect(result.first?["name"] as? String == "ok")
    }
    @Test func challengeContract() async throws {
        let body = Data("{\"flows\":[{\"stages\":[\"m.login.password\"]}],\"session\":\"test\"}".utf8)
        try await withHTTP([.init(status: 401, body: body), .init(occurrence: 2, status: 401, body: body)]) { http in
            guard case .challenge = try await http.send("GET", ["v3", "fault"]) else { Issue.record("Expected challenge"); return }
            do { _ = try await http.call("GET", ["v3", "fault"]); Issue.record("Expected unauthorized") }
            catch let error as MatrixHTTPError { #expect(error.code == "M_UNAUTHORIZED") }
        }
    }
}
