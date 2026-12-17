// SingleSignOn.swift
// RelayKit
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import MatrixRustSDK
import RelayInterface

/// The ways a homeserver lets people sign in.
public nonisolated struct LoginOptions: Sendable, Equatable {
    /// One service a server signs people in with, such as a company's login.
    public struct Provider: Sendable, Equatable, Identifiable {
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    public var password: Bool
    /// The Matrix account page in the browser.
    public var oauth: Bool
    /// Single sign-on (`m.login.sso`).
    public var sso: Bool
    /// What to choose from for single sign-on. Empty when the server names
    /// none: then its own page asks.
    public var providers: [Provider]

    public init(password: Bool, oauth: Bool, sso: Bool, providers: [Provider] = []) {
        self.password = password
        self.oauth = oauth
        self.sso = sso
        self.providers = providers
    }

    /// Reads the answer of `GET /login`.
    init(flows reply: [String: Any], oauth: Bool) {
        let flows = reply["flows"] as? [[String: Any]] ?? []
        func flow(_ type: String) -> [String: Any]? { flows.first { $0["type"] as? String == type } }
        let sso = flow("m.login.sso")
        // MSC3824: the server's single sign-on is only a stand-in for its
        // OAuth page, for apps that do not know OAuth.
        let isStandIn = ["oauth_aware_preferred", "delegated_oidc_compatibility",
                         "org.matrix.msc3824.delegated_oidc_compatibility"]
            .contains { sso?[$0] as? Bool == true }
        password = flow("m.login.password") != nil
        self.oauth = oauth
        self.sso = sso != nil && !(oauth && isStandIn)
        providers = !self.sso ? [] : (sso?["identity_providers"] as? [[String: Any]] ?? []).compactMap {
            guard let id = $0["id"] as? String, !id.isEmpty else { return nil }
            let name = ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Provider(id: id, name: name.isEmpty ? id : name)
        }
    }
}

/// How a person confirms something their server asks to have confirmed.
nonisolated enum ServerConfirmation: Equatable {
    case password
    /// On the server's single sign-on page.
    case web

    /// - Parameter prefersWeb: Whether the person signed in with single
    ///   sign-on. They may have no password, even when the server takes one.
    init?(_ challenge: AuthChallenge, prefersWeb: Bool) {
        let password = challenge.flows.contains(["m.login.password"])
        let web = challenge.flows.contains(["m.login.sso"]) && challenge.session != nil
        if web, prefersWeb || !password {
            self = .web
        } else if password {
            self = .password
        } else {
            return nil
        }
    }
}

extension MatrixHTTP {
    /// The server's page that confirms a request with single sign-on. The
    /// request is sent again afterwards, naming the same session.
    func singleSignOnPage(session: String) throws -> URL {
        try url(["v3", "auth", "m.login.sso", "fallback", "web"], query: [URLQueryItem(name: "session", value: session)])
    }
}

extension MatrixService {
    /// Whether a room is encrypted, or nil when that cannot be told now.
    /// ``roomDetails(roomId:)`` takes a room it cannot read for encrypted,
    /// which suits a lock in a header but not a decision to send.
    public func isRoomEncrypted(_ roomId: String) async -> Bool? {
        guard let info = try? await room(id: roomId)?.roomInfo() else { return nil }
        switch info.encryptionState {
        case .encrypted: return true
        case .notEncrypted: return false
        case .unknown: return nil
        }
    }

    /// Asks a server how people sign in to it.
    /// - Parameter server: A server name or a homeserver's URL.
    public func loginOptions(server: String) async throws -> LoginOptions {
        // Asked without stores of any kind: nobody is signed in yet.
        let client = try await ClientBuilder()
            .inMemoryStore()
            .serverNameOrHomeserverUrl(serverNameOrUrl: server)
            .build()
        let http = try MatrixHTTP(homeserver: client.homeserver(), token: nil)
        async let oauth = client.homeserverLoginDetails().supportsOauthLogin()
        let flows = try await http.call("GET", ["v3", "login"])
        return LoginOptions(flows: flows, oauth: await oauth)
    }
}
