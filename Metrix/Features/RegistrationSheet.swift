// RegistrationSheet.swift
//
// Creates an account on a homeserver and signs in to it.

import AuthenticationServices
import RelayInterface
import RelayKit
import SwiftUI

struct RegistrationSheet: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var server = "matrix.org"
    @State private var homeserver: String?
    @State private var username = ""
    @State private var password = ""
    @State private var repeated = ""
    @State private var token = ""
    @State private var registration: Registration?
    @State private var step: Registration.Step?
    @State private var failure: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        SheetStack(title: "Create an Account", action: mainAction, secondaryAction: otherAction) {
            Form {
                if let step {
                    stage(step)
                } else if homeserver != nil {
                    credentials
                } else {
                    Section {
                        TextField("Homeserver", text: $server)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                    } footer: {
                        Text("The server keeps your account and messages. Its name becomes part of your Matrix ID.")
                    }
                }
                if let failure { Section { Text(failure).foregroundStyle(.red) } }
            }
            .formStyle(.grouped)
            .disabled(task != nil)
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
        .sheetFrame(width: 440, height: 360)
        .onDisappear { task?.cancel() }
    }

    /// The way on from the step that shows.
    private var mainAction: SheetAction? {
        let isBusy = task != nil
        guard let step, let registration else {
            return if homeserver == nil {
                SheetAction(
                    title: "Continue",
                    isDisabled: server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    isBusy: isBusy,
                    perform: chooseServer
                )
            } else {
                SheetAction(
                    title: "Create Account",
                    isDisabled: username.isEmpty || password.isEmpty || password != repeated,
                    isBusy: isBusy,
                    perform: create
                )
            }
        }
        return switch step {
        case .token:
            SheetAction(title: "Continue", isDisabled: token.isEmpty, isBusy: isBusy) {
                advance { try await registration.submit(token: token.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
        case .terms:
            SheetAction(title: "Agree and Continue", isBusy: isBusy) {
                advance { try await registration.acceptTerms() }
            }
        case .web:
            SheetAction(title: "I Have Finished There", isBusy: isBusy) {
                advance { try await registration.resume() }
            }
        case .created: nil
        }
    }

    private var otherAction: SheetAction? {
        guard case .web(let url) = step else { return nil }
        return SheetAction(title: "Open the Server\u{2019}s Page", role: nil) { openURL(url) }
    }

    private var credentials: some View {
        Section {
            TextField("Username", text: $username)
                .textContentType(.username)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            SecureField("Password", text: $password).textContentType(.newPassword)
            SecureField("Repeat Password", text: $repeated).textContentType(.newPassword)
        } footer: {
            if !repeated.isEmpty, password != repeated { Text("The passwords are not the same.") }
        }
    }

    @ViewBuilder
    private func stage(_ step: Registration.Step) -> some View {
        switch step {
        case .token:
            Section {
                SecureField("Registration Token", text: $token)
            } footer: {
                Text("This server takes new accounts by invitation. Its administrator gives out the token.")
            }
        case .terms(let policies):
            Section {
                ForEach(policies) { Link($0.name, destination: $0.url) }
            } footer: {
                Text("The server asks you to agree to these.")
            }
        case .web(let url):
            Section {
                Text("This step happens on \(url.host() ?? "the server") in your browser. Come back here afterwards.")
            }
        case .created:
            Section { Text("Your account was created. Signing in…") }
        }
    }

    private func chooseServer() {
        perform {
            let service = try service()
            let name = server.trimmingCharacters(in: .whitespacesAndNewlines)
            let found = try await service.registrationServer(name)
            try Task.checkCancellation()
            guard found.usesWeb else {
                homeserver = found.homeserver
                return
            }
            // Its own page signs up and signs in, in one go.
            let browser = webAuthenticationSession
            try await service.startOAuthRegistration(homeserver: name) { url in
                try await browser.authenticate(
                    using: url, callbackURLScheme: OAuthClientIdentity.redirectScheme, preferredBrowserSession: .shared
                )
            }
            if case .error(let message) = service.authState { failure = message }
        }
    }

    private func create() {
        guard let homeserver else { return }
        perform {
            let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
            let new = try service().makeRegistration(homeserver: homeserver, username: name, password: password)
            let first = try await new.start()
            registration = new
            try await show(first)
        }
    }

    private func advance(_ action: @escaping () async throws -> Registration.Step) {
        perform { try await show(try await action()) }
    }

    private func show(_ next: Registration.Step) async throws {
        step = next
        guard case .created = next, let homeserver else { return }
        let service = try service()
        await service.login(
            username: username.trimmingCharacters(in: .whitespacesAndNewlines), password: password, homeserver: homeserver
        )
        if case .error(let message) = service.authState {
            failure = "Your account exists, but signing in failed: \(message) Close this and sign in."
        }
    }

    private func service() throws -> MatrixService {
        guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
        return service
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        failure = nil
        task = Task {
            do { try await action() } catch { if !Task.isCancelled { failure = error.readableDescription } }
            if !Task.isCancelled { task = nil }
        }
    }
}
