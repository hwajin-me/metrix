// Registration.swift (this fork's overlay)
//
// Creating an account on any homeserver. One that signs in on the web gets
// its own sign-up page; an older one is asked step by step, as the
// client-server API describes, with the server's page for steps Plic has no
// screen for (a captcha, an email address).

import Foundation
import MatrixRustSDK
import RelayInterface

/// A registration under way on a server without web sign-in.
public final class Registration {
    public enum Step {
        case token
        case terms([AuthChallenge.Policy])
        /// Done in the browser, then continued here.
        case web(URL)
        case created
    }

    public let homeserver: String
    private let http: MatrixHTTP
    private let username: String
    private let password: String
    private var challenge: AuthChallenge?
    private var stage: String?

    init(homeserver: String, username: String, password: String) throws {
        self.homeserver = homeserver
        self.username = username
        self.password = password
        http = try MatrixHTTP(homeserver: homeserver, token: nil)
    }

    public func start() async throws -> Step { try await attempt(auth: nil) }

    public func submit(token: String) async throws -> Step {
        try await attempt(auth: ["type": stage ?? "m.login.registration_token", "token": token])
    }

    public func acceptTerms() async throws -> Step { try await attempt(auth: ["type": "m.login.terms"]) }

    /// After the server's own page: the server knows whether it was finished.
    public func resume() async throws -> Step { try await attempt(auth: [:]) }

    private func attempt(auth: [String: Any]?) async throws -> Step {
        // The account is created without a session; signing in afterwards goes
        // the way every other sign-in does.
        var body: [String: Any] = ["username": username, "password": password, "inhibit_login": true]
        if var auth {
            auth["session"] = challenge?.session
            body["auth"] = auth
        }
        switch try await http.send("POST", ["v3", "register"], query: [URLQueryItem(name: "kind", value: "user")], body: body) {
        case .ok:
            return .created
        case .challenge(let next):
            let isRefused = auth != nil && auth?.isEmpty == false && next.completed.count <= (challenge?.completed.count ?? 0)
            challenge = AuthChallenge(
                session: next.session ?? challenge?.session, flows: next.flows, completed: next.completed,
                policies: next.policies, message: next.message
            )
            if isRefused {
                throw MatrixHTTPError(status: 401, code: "", message: next.message ?? "The server did not accept that.")
            }
            return try await step()
        }
    }

    private func step() async throws -> Step {
        guard let challenge, let stage = Self.nextStage(challenge) else {
            throw MatrixHTTPError(status: 401, code: "", message: "This server does not take new accounts this way.")
        }
        self.stage = stage
        switch stage {
        case "m.login.dummy": return try await attempt(auth: ["type": stage])
        case "m.login.registration_token", "org.matrix.msc3231.login.registration_token": return .token
        case "m.login.terms" where !challenge.policies.isEmpty: return .terms(challenge.policies)
        default:
            guard let session = challenge.session else { throw RoomToolError.unavailable }
            return .web(try http.url(
                ["v3", "auth", stage, "fallback", "web"], query: [URLQueryItem(name: "session", value: session)]
            ))
        }
    }

    /// The first open step of the flow that needs the browser least.
    nonisolated static func nextStage(_ challenge: AuthChallenge) -> String? {
        let native: Set = [
            "m.login.dummy", "m.login.terms", "m.login.registration_token", "org.matrix.msc3231.login.registration_token"
        ]
        let open = challenge.flows
            .filter { $0.starts(with: challenge.completed) || Set(challenge.completed).isSubset(of: $0) }
            .map { flow in flow.filter { !challenge.completed.contains($0) } }
            .filter { !$0.isEmpty }
        return open.min { one, other in
            let foreign = (one.filter { !native.contains($0) }.count, other.filter { !native.contains($0) }.count)
            return foreign.0 == foreign.1 ? one.count < other.count : foreign.0 < foreign.1
        }?.first
    }
}

extension MatrixService {
    /// Whether a server signs people up on its own web page, and its address.
    public func registrationServer(_ name: String) async throws -> (homeserver: String, usesWeb: Bool) {
        // Asked without stores of any kind: nobody is signed in yet.
        let client = try await ClientBuilder()
            .inMemoryStore()
            .serverNameOrHomeserverUrl(serverNameOrUrl: name)
            .build()
        let homeserver = client.homeserver()
        try AuthenticationService.requireSecureHomeserver(homeserver)
        return (homeserver, await client.homeserverLoginDetails().supportsOauthLogin())
    }

    public func makeRegistration(homeserver: String, username: String, password: String) throws -> Registration {
        try Registration(homeserver: homeserver, username: username, password: password)
    }
}

extension MatrixService {
    /// The web sign-in, opened at its sign-up page.
    public func startOAuthRegistration(
        homeserver: String, openURL: @escaping @concurrent @Sendable (URL) async throws -> URL
    ) async throws {
        try await startOAuthLogin(homeserver: homeserver, prompt: .create, openURL: openURL)
    }
}
