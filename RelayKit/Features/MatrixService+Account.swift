// MatrixService+Account.swift
//
// The account's password, presence and deletion, which the SDK does not cover.

import Foundation
import MatrixRustSDK
import RelayInterface

public enum PasswordChange: Sendable {
    /// Changed here, with the current password.
    case available
    /// The account signs in through a web page, which has it.
    case onAccountPage
    case unavailable
}

/// Whether someone is around, as their homeserver reports it.
public nonisolated struct Presence: Sendable, Equatable {
    public nonisolated enum State: String, CaseIterable, Sendable {
        case online
        case away = "unavailable"
        case offline
    }

    public var state: State
    public var message: String
    public var lastActive: Date?

    public init(state: State, message: String = "", lastActive: Date? = nil) {
        self.state = state
        self.message = message
        self.lastActive = lastActive
    }
}

extension MatrixService {
    // MARK: Password

    public func passwordChange() async -> PasswordChange {
        guard let session = try? currentClient?.session() else { return .unavailable }
        if session.oauthData != nil { return .onAccountPage }
        guard let reply = try? await http({ try await $0.call("GET", ["v3", "capabilities"]) }) else {
            return .unavailable
        }
        let capabilities = reply["capabilities"] as? [String: Any]
        let change = capabilities?["m.change_password"] as? [String: Any]
        // Absent means allowed, by the specification.
        return change?["enabled"] as? Bool ?? true ? .available : .unavailable
    }

    public func changePassword(current: String, new: String, signOutOthers: Bool) async throws {
        guard let userId = userId() else { throw RoomToolError.unavailable }
        let path = ["v3", "account", "password"]
        try await http { http in
            var body: [String: Any] = ["new_password": new, "logout_devices": signOutOthers]
            guard case .challenge(let challenge) = try await http.send("POST", path, body: body) else { return }
            guard challenge.flows.contains(["m.login.password"]) else {
                throw MatrixHTTPError(
                    status: 401, code: "", message: "This server wants a confirmation Metrix cannot give. Change the password on its website."
                )
            }
            var auth: [String: Any] = [
                "type": "m.login.password", "password": current,
                "identifier": ["type": "m.id.user", "user": userId]
            ]
            auth["session"] = challenge.session
            body["auth"] = auth
            if case .challenge = try await http.send("POST", path, body: body) {
                throw MatrixHTTPError(status: 401, code: "", message: "The current password is not right.")
            }
        }
    }

    // MARK: Deletion

    /// Whether the account can be deleted here. An account
    /// that signs in through a web page is deleted there: the Account
    /// settings link to that page ("Delete Account" under Manage Account).
    public func canDeleteAccountHere() -> Bool {
        guard let session = try? currentClient?.session() else { return false }
        return session.oauthData == nil
    }

    /// Deactivates the account on its homeserver, which also asks it to erase
    /// what it holds of it, then signs out here and removes the account's
    /// data from this device. The server confirms with the password or with
    /// single sign-on; nothing is removed here unless it agreed.
    /// - Parameters:
    ///   - password: Empty for an account without one.
    ///   - confirmed: What an earlier call returned, once its page is done.
    /// - Returns: The page to confirm on, or nil when the account is deleted.
    public func deleteAccount(password: String, confirmed: WebConfirmation? = nil) async throws -> WebConfirmation? {
        guard let userId = userId() else { throw RoomToolError.unavailable }
        let path = ["v3", "account", "deactivate"]
        let pending: WebConfirmation? = try await http { http in
            var body: [String: Any] = ["erase": true]
            if let confirmed { body["auth"] = ["session": confirmed.session] }
            guard case .challenge(let challenge) = try await http.send("POST", path, body: body) else { return nil }
            switch ServerConfirmation(challenge, prefersWeb: password.isEmpty) {
            case .web:
                let session = challenge.session ?? ""
                return WebConfirmation(page: try http.singleSignOnPage(session: session), session: session)
            case .password where password.isEmpty:
                throw MatrixHTTPError(status: 401, code: "", message: "This server asks for your password to delete the account.")
            case .password:
                break
            case nil:
                throw MatrixHTTPError(
                    status: 401, code: "", message: "This server wants a confirmation Metrix cannot give. Delete the account on its website."
                )
            }
            var auth: [String: Any] = [
                "type": "m.login.password", "password": password,
                "identifier": ["type": "m.id.user", "user": userId]
            ]
            auth["session"] = challenge.session
            body["auth"] = auth
            if case .challenge = try await http.send("POST", path, body: body) {
                throw MatrixHTTPError(status: 401, code: "", message: "The password is not right.")
            }
            return nil
        }
        if let pending { return pending }
        await logout()
        return nil
    }

    /// A request that waits for the person to confirm it on the server's
    /// single sign-on page.
    public struct WebConfirmation: Sendable {
        public let page: URL
        let session: String
    }

    // MARK: Presence

    /// Nil when the server keeps no presence, or does not share this one.
    public func presence(userId: String) async -> Presence? {
        guard let reply = try? await http({ try await $0.call("GET", ["v3", "presence", userId, "status"]) }),
              let state = (reply["presence"] as? String).flatMap(Presence.State.init) else { return nil }
        let ago = (reply["last_active_ago"] as? NSNumber)?.doubleValue
        return Presence(
            state: state, message: reply["status_msg"] as? String ?? "",
            lastActive: ago.map { Date(timeIntervalSinceNow: -$0 / 1000) }
        )
    }

    public func setPresence(_ presence: Presence) async throws {
        guard let userId = userId() else { throw RoomToolError.unavailable }
        _ = try await http {
            try await $0.call("PUT", ["v3", "presence", userId, "status"], body: [
                "presence": presence.state.rawValue, "status_msg": presence.message
            ])
        }
    }
}
