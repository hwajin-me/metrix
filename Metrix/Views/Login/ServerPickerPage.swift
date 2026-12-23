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
import SwiftUI

/// The server picker page where users choose a homeserver to create an account.
///
/// A curated list of homeservers, each with its own way to an account, and a
/// link to the public directory of the rest.
struct ServerPickerPage: View {
    @Binding var step: LoginStep
    @Environment(\.matrixService) private var matrixService
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Environment(\.errorReporter) private var errorReporter

    var body: some View {
        Form {
            Section {
                ForEach(HomeServer.primary) { server in
                    HomeServerRow(server: server) { logInWithBrowser(server: server) }
                }
            } header: {
                ServerPickerHeader()
                    .textCase(nil)
            }

            Section("More Providers") {
                ForEach(HomeServer.more) { server in
                    HomeServerRow(server: server) { logInWithBrowser(server: server) }
                }
                DirectoryLinkRow()
            }

            Section {
            } footer: {
                Button("I already have an account", action: goToSignIn)
                    .buttonStyle(.borderless)
                    .font(.body)
                    .frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .readableContentWidth(560)
    }

    // MARK: - Actions

    private func logInWithBrowser(server: HomeServer) {
        Task {
            do {
                try await matrixService.startOAuthLogin(
                    homeserver: server.id
                ) { [webAuthenticationSession] url in
                    try await webAuthenticationSession.authenticate(
                        using: url,
                        callbackURLScheme: OAuthClientIdentity.redirectScheme,
                        preferredBrowserSession: .shared
                    )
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

    private func goToSignIn() {
        step = .signIn
    }
}

// MARK: - Header

/// The heading and subheading for the server picker.
private struct ServerPickerHeader: View {
    var body: some View {
        VStack(spacing: UIArea.pages.gap(8)) {
            Image(systemName: "network")
                .font(.largeTitle)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            Text("Choose a provider")
                .font(.title)
                .bold()
                .foregroundStyle(.primary)

            Text(
                "Pick a server to create your account. You can message anyone on Matrix, no matter which provider they use."
            )
            .font(.body)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 400)
        .frame(maxWidth: .infinity)
        .padding(.bottom, UIArea.pages.gap(16))
    }
}

// MARK: - Server Row

/// A single homeserver: what it is, and the way to an account on it.
///
/// Servers that support OAuth continue in the browser's sign-in session.
/// Those that don't open their own registration page.
private struct HomeServerRow: View {
    let server: HomeServer
    let oauthAction: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: UIArea.pages.gap(12)) {
            ProviderIcon(symbol: server.icon)

            VStack(alignment: .leading, spacing: 2) {
                Text(server.name)
                    .font(.headline)
                Text(server.description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button("About \(server.name)", systemImage: "info.circle") { openURL(server.learnMoreURL) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("About \(server.name)")

            Group {
                if let signUpURL = server.signUpURL {
                    Button("Sign Up") { openURL(signUpURL) }
                        .help("Opens the registration page in your browser")
                } else {
                    Button("Continue", action: oauthAction)
                        .help("Sign in with your browser")
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .accessibilityLabel(server.signUpURL == nil ? "Continue with \(server.name)" : "Sign up with \(server.name)")
        }
        .padding(.vertical, UIArea.pages.gap(4))
    }
}

/// A provider's symbol on a tile, as in System Settings.
private struct ProviderIcon: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.body)
            .foregroundStyle(.tint)
            .frame(width: UIArea.pages.size(34), height: UIArea.pages.size(34))
            .background(.tint.opacity(0.14), in: .rect(cornerRadius: Radius.small, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: - Directory Link

/// A row that links to the full homeserver directory.
private struct DirectoryLinkRow: View {
    var body: some View {
        Link(destination: HomeServer.directoryURL) {
            HStack(spacing: UIArea.pages.gap(12)) {
                ProviderIcon(symbol: "list.bullet")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Browse more servers")
                        .font(.headline)
                    Text("Find more servers at joinmatrix.org.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "arrow.up.right")
                    .foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.vertical, UIArea.pages.gap(4))
    }
}

// MARK: - Preview

#Preview {
    ServerPickerPage(step: .constant(.pickServer))
        .frame(width: 700, height: 580)
}
