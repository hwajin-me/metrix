// Copyright 2026 Link Dupont
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AuthenticationServices
import RelayInterface
import RelayKit
import SwiftUI

/// The sign-in page for users who already have a Matrix account.
///
/// Supports password login (via Matrix ID and password), OAuth/OIDC login and
/// single sign-on. Once a server is known, the page offers what that server
/// takes; until then, or when it cannot be asked, password and browser.
private struct ServerQuestion: Equatable {
    let server: String?
    let attempt: Int
}

struct SignInPage: View {
    @Binding var step: LoginStep
    var hint: AppActions.SignInHint? = nil
    @Environment(\.matrixService) private var matrixService
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Environment(\.errorReporter) private var errorReporter
    @Environment(\.scenePhase) private var scenePhase
    @State private var editedLogin = false
    @State private var matrixID = MatrixID()
    @State private var matrixIDText = ""
    @State private var matrixIDError: String?
    @FocusState private var matrixIDFieldFocused: Bool
    @State private var password = ""
    @State private var customDeviceID = ""
    @State private var customHomeserver = ""
    @State private var prefilledID: String?
    @State private var advancedExpanded = false
    /// What the server offers, and which server that is.
    @State private var options: (server: String, value: LoginOptions)?
    /// The question being asked of the server, while it has not answered.
    @State private var asking: (server: String, id: UUID)?
    /// The server that could not say what it offers.
    @State private var unreachableServer: String?
    /// Bumped to ask the server again.
    @State private var askAttempt = 0
    /// The attempt last asked: a new one is a retry, asked at once.
    @State private var askedAttempt = 0

    var body: some View {
        signInForm
            .scrollableLoginPage()
        #if DEBUG
        .onAppear(perform: prefillForTesting)
        #endif
        .onAppear(perform: prefillFromOtherDevices)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { prefillFromOtherDevices() }
        }
        .onChange(of: NearbyDevices.shared.offeredAccount) { prefillFromOtherDevices() }
    }

    private var signInForm: some View {
        VStack(spacing: UIArea.pages.gap(24)) {
            SignInHeader()

            VStack(spacing: UIArea.pages.gap(12)) {
                MatrixIDField(
                    text: Binding(get: { matrixIDText }, set: { value in
                        editedLogin = true
                        if let prefilledID, value != prefilledID {
                            self.prefilledID = nil
                            customHomeserver = ""
                            advancedExpanded = false
                        }
                        if value != matrixIDText { password = "" }
                        matrixIDText = value
                        matrixID = (try? MatrixIDParseStrategy().parse(value)) ?? MatrixID()
                    }),
                    error: matrixIDError,
                    isFocused: $matrixIDFieldFocused
                )
                if takesPassword {
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .onChange(of: password) { editedLogin = true }
                        .loginField()
                        .onSubmit(signIn)
                }

                DisclosureGroup(isExpanded: $advancedExpanded) {
                    TextField("Homeserver URL (optional)", text: Binding(
                        get: { customHomeserver },
                        set: { value in
                            editedLogin = true
                            if value != customHomeserver { password = "" }
                            customHomeserver = value
                        }
                    ))
                        .loginField()
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        .padding(.top, UIArea.pages.gap(8))
                    if takesPassword {
                        TextField("New Device ID (optional)", text: $customDeviceID)
                            .loginField()
                            .autocorrectionDisabled()
                            .padding(.top, UIArea.pages.gap(8))
                        Text("Use a unique ID. A new device may need verification to read encrypted messages.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } label: {
                    Button("Advanced") {
                        withAnimation {
                            advancedExpanded.toggle()
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
                }
            }
            .onChange(of: matrixIDFieldFocused) { _, focused in
                if !focused {
                    validateMatrixID()
                }
            }
            .onChange(of: matrixIDText) {
                if matrixIDError != nil {
                    matrixIDError = nil
                }
            }

            VStack(spacing: UIArea.pages.gap(10)) {
                if takesPassword {
                    Button(action: signIn) {
                        Text("Sign in")
                            .frame(maxWidth: .infinity)
                    }
                    .loginPrimaryButton()
                    .disabled(!matrixID.isValid || password.isEmpty)

                    if offersBrowser { OrDivider() }
                }

                if serverOptions?.oauth ?? true {
                    Button { signInWithBrowser() } label: {
                        Label("Sign in with Browser", systemImage: "globe")
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                    }
                    .loginSecondaryButton()
                    .disabled(server == nil)
                }
                if let serverOptions, serverOptions.sso {
                    if serverOptions.providers.isEmpty {
                        ssoButton("Single Sign-On", providerId: nil)
                    }
                    ForEach(serverOptions.providers) { provider in
                        ssoButton(provider.name, providerId: provider.id)
                    }
                }
                serverStatus
                if !takesPassword, !offersBrowser {
                    Text("This server offers no way to sign in that Metrix supports.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .task(id: ServerQuestion(server: server, attempt: askAttempt)) { await askServer() }

            Button("Don't have an account? Get started", action: goToPickServer)
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
        }
        .loginColumn(maxWidth: 340)
    }

    /// The account of the person's other devices, when those sync settings.
    private func prefillFromOtherDevices() {
        guard !editedLogin, matrixIDText.isEmpty, password.isEmpty, customHomeserver.isEmpty else { return }
        if let hint {
            prefilledID = hint.userID
            matrixIDText = hint.userID
            customHomeserver = hint.homeserver
            advancedExpanded = !customHomeserver.isEmpty
            validateMatrixID()
            return
        }
        guard let account = SettingsSync.shared.knownAccount() ?? NearbyDevices.shared.offeredAccount else { return }
        prefilledID = account.userId
        matrixIDText = account.userId
        customHomeserver = account.homeserver
        advancedExpanded = true
        validateMatrixID()
    }

    #if DEBUG
    /// Development builds only: fills the form from the environment the app
    /// was launched with, so a test run against the local test server needs
    /// no typing in a simulator. Release builds compile none of this.
    private func prefillForTesting() {
        let environment = ProcessInfo.processInfo.environment
        guard matrixIDText.isEmpty, let id = environment["METRIX_TEST_MATRIX_ID"] else { return }
        matrixIDText = id
        password = environment["METRIX_TEST_PASSWORD"] ?? ""
        if let homeserver = environment["METRIX_TEST_HOMESERVER"] {
            customHomeserver = homeserver
            advancedExpanded = true
        }
        validateMatrixID()
    }
    #endif

    // MARK: - Server

    /// The server to sign in to, as far as it has been typed.
    private var server: String? {
        let custom = customHomeserver.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? MatrixID.server(in: matrixIDText) : MatrixID.server(in: custom) ?? custom
    }

    /// What the typed server offers, once it has answered.
    private var serverOptions: LoginOptions? {
        options?.server == server ? options?.value : nil
    }

    private var takesPassword: Bool { serverOptions?.password ?? true }
    private var offersBrowser: Bool { serverOptions.map { $0.oauth || $0.sso } ?? true }

    private func askServer() async {
        guard let server, let service = matrixService as? MatrixService else { return }
        // Not a half-typed name: a host with a dot and a top-level part,
        // localhost, or either with a port written out.
        guard Self.looksComplete(server) else { return }
        // Not while it is being typed: half a name may be someone else's.
        if askAttempt == askedAttempt { try? await Task.sleep(for: .seconds(1)) }
        askedAttempt = askAttempt
        guard !Task.isCancelled else { return }
        // Its own token: the same server asked again must not be cleared by
        // the earlier, cancelled question.
        let id = UUID()
        asking = (server, id)
        defer { if asking?.id == id { asking = nil } }
        do {
            let value = try await service.loginOptions(server: server)
            guard !Task.isCancelled else { return }
            withAnimation {
                options = (server, value)
                unreachableServer = nil
            }
        } catch {
            guard !Task.isCancelled else { return }
            withAnimation { unreachableServer = server }
            AccessibilityNotification.Announcement("Couldn't reach \(server).").post()
        }
    }

    /// Whether the typed server is being asked, or could not be reached.
    /// Until it answers, every way of signing in stays on offer.
    @ViewBuilder
    private var serverStatus: some View {
        if let server, serverOptions == nil {
            if asking?.server == server {
                HStack(spacing: UIArea.pages.gap(6)) {
                    ProgressView().controlSize(.small)
                    Text("Checking \(server)…")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            } else if unreachableServer == server {
                HStack(spacing: UIArea.pages.gap(6)) {
                    Label("Couldn't reach \(server).", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    Button("Try Again") {
                        unreachableServer = nil
                        askAttempt &+= 1
                    }
                        .buttonStyle(.borderless)
                }
                .font(.footnote)
            }
        }
    }

    /// Whether a typed server is whole enough to ask: "matrix.org",
    /// "localhost:8008", "http://10.0.0.2:8008", "[::1]:8448", not "matrix.o"
    /// or "http:".
    static func looksComplete(_ server: String) -> Bool {
        var rest = Substring(server)
        if let scheme = rest.range(of: "://") { rest = rest[scheme.upperBound...] }
        let hostAndPort = rest.split(separator: "/", maxSplits: 1).first ?? ""
        var host = hostAndPort
        if hostAndPort.hasPrefix("[") {
            guard let close = hostAndPort.firstIndex(of: "]") else { return false }
            host = hostAndPort[...close]
            let port = hostAndPort[hostAndPort.index(after: close)...]
            return port.isEmpty || (port.hasPrefix(":") && port.count > 1 && port.dropFirst().allSatisfy(\.isNumber))
        }
        if let colon = hostAndPort.lastIndex(of: ":") {
            let port = hostAndPort[hostAndPort.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy(\.isNumber) else { return false }
            host = hostAndPort[..<colon]
        }
        if host == "localhost" { return true }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        // An IPv4 address, written out in full.
        if labels.count == 4, labels.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) }) { return true }
        return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty } && (labels.last?.count ?? 0) >= 2
    }

    private func ssoButton(_ name: String, providerId: String?) -> some View {
        Button { signInWithBrowser(sso: true, providerId: providerId) } label: {
            Label("Continue with \(name)", systemImage: "person.badge.key")
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
        }
        .loginSecondaryButton()
    }

    // MARK: - Validation

    private func validateMatrixID() {
        if matrixIDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (!matrixIDText.hasPrefix("@") && MatrixID.server(in: matrixIDText) != nil) {
            // An empty field is neutral. A server alone allows browser sign-in.
            matrixID = MatrixID()
            matrixIDError = nil
            return
        }
        let strategy = MatrixIDParseStrategy()
        do {
            matrixID = try strategy.parse(matrixIDText)
            matrixIDText = MatrixIDFormat().format(matrixID)
            matrixIDError = nil
        } catch {
            matrixID = MatrixID()
            matrixIDError = error.readableDescription
        }
    }

    // MARK: - Actions

    private var effectiveHomeserver: String {
        let trimmed = customHomeserver.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? matrixID.homeserver : trimmed
    }

    private func signIn() {
        guard matrixID.isValid, !password.isEmpty else { return }
        let deviceID = customDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await matrixService.login(
                username: matrixID.username,
                password: password,
                homeserver: effectiveHomeserver,
                deviceId: deviceID.isEmpty ? nil : deviceID
            )
            if case .error(let msg) = matrixService.authState {
                errorReporter.report(.loginFailed(msg))
            }
        }
    }

    /// Signs in on the server's own page: its OAuth page, or single sign-on
    /// with one of its services.
    private func signInWithBrowser(sso: Bool = false, providerId: String? = nil) {
        guard let server else { return }
        let openURL: @concurrent @Sendable (URL) async throws -> URL = { [webAuthenticationSession] url in
            try await webAuthenticationSession.authenticate(
                using: url,
                callbackURLScheme: OAuthClientIdentity.redirectScheme,
                preferredBrowserSession: .shared
            )
        }
        Task {
            do {
                if sso, let service = matrixService as? MatrixService {
                    await service.startSSOLogin(homeserver: server, providerId: providerId, openURL: openURL)
                } else {
                    try await matrixService.startOAuthLogin(homeserver: server, openURL: openURL)
                }
            } catch let error as ASWebAuthenticationSessionError
                where error.code == .canceledLogin {
                return
            } catch {
                // Said once: the state may hold the same failure.
                errorReporter.report(.loginFailed(error.readableDescription))
                return
            }
            if case .error(let msg) = matrixService.authState {
                errorReporter.report(.loginFailed(msg))
            }
        }
    }

    private func goToPickServer() {
        step = .pickServer
    }
}

// MARK: - Header

/// The heading and subheading for the sign-in form.
private struct SignInHeader: View {
    var body: some View {
        VStack(spacing: UIArea.pages.gap(8)) {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: UIArea.pages.size(40)))
                .foregroundStyle(.tint)
                .symbolRenderingMode(.hierarchical)
                .accessibilityHidden(true)

            Text("Sign in to your account")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .font(.title2)
                .bold()

            Text("Enter your Matrix ID, or only your server to sign in with its single sign-on.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Matrix ID Field

/// A text field for entering a Matrix ID with inline validation error display.
private struct MatrixIDField: View {
    @Binding var text: String
    var error: String?
    var isFocused: FocusState<Bool>.Binding
    @State private var showingError = false

    var body: some View {
        TextField("@user:home.server", text: $text)
            .textContentType(.username)
            .loginField()
            .focused(isFocused)
            .autocorrectionDisabled()
            .overlay(alignment: .trailing) {
                if let error {
                    Button("Matrix ID Error", systemImage: "exclamationmark.circle.fill") {
                        showingError.toggle()
                    }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.red)
                    .buttonStyle(.plain)
                    .popover(isPresented: $showingError, arrowEdge: .trailing) {
                        Text(error)
                            .font(.callout)
                            .padding()
                    }
                    .padding(.trailing, UIArea.pages.gap(6))
                }
            }
    }
}

// MARK: - Or Divider

/// A horizontal divider with "or" text in the center.
private struct OrDivider: View {
    var body: some View {
        HStack {
            VStack { Divider() }
            Text("or")
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack { Divider() }
        }
    }
}

// MARK: - Preview

#Preview {
    SignInPage(step: .constant(.signIn))
        .frame(width: 700, height: 580)
}
