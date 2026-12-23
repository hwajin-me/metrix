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

import RelayInterface
import class RelayKit.MatrixService
import SwiftUI

/// The root view: the demo while it runs, else login, loading or the main content, by ``AuthState``.
struct ContentView: View {
    @Environment(AppActions.self) private var actions: AppActions?
    /// The demo's own, so that the account's drafts are there after it.
    @State private var demoDrafts = ComposeDraftStore()

    var body: some View {
        Group {
            if let demo = actions?.demo {
                // The app as it is, on the demo's account.
                MainView()
                    .environment(\.matrixService, demo)
                    .environment(\.composeDraftStore, demoDrafts)
            } else {
                AccountContent()
            }
        }
        .onChange(of: actions?.demo == nil) {
            demoDrafts.removeAll()
        }
        .relayErrorAlert()
    }
}

/// What the signed-in account, or its absence, calls for.
private struct AccountContent: View {
    @Environment(AppActions.self) private var actions: AppActions?
    @Environment(\.matrixService) private var matrixService
    @Environment(\.scenePhase) private var scenePhase

    private struct DeviceShareRun: Equatable {
        let service: ObjectIdentifier
        let isActive: Bool
        var account: String? = nil
    }

    private var isActive: Bool {
        #if os(iOS)
        scenePhase == .active
        #else
        true
        #endif
    }

    /// The account signed in, if any.
    private var signedInAccount: String? {
        if case .loggedIn(let userId) = matrixService.authState { userId } else { nil }
    }

    var body: some View {
        Group {
            switch matrixService.authState {
            case .unknown:
                if let service = matrixService as? MatrixService, service.awaitingSessionConfirmation {
                    ContentUnavailableView {
                        Label("Resume Your Session", systemImage: "person.crop.circle")
                    } description: {
                        Text("Automatic sign-in is off on this device. Continue to resume syncing messages.")
                    } actions: {
                        Button("Continue") { Task { await service.continueSavedSession() } }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    ProgressView("Loading…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .task { await matrixService.restoreSession() }
                }
            case .loggedOut, .loggingIn, .error:
                // One login view across the attempt, so a failed or
                // cancelled sign-in returns to the page it started from
                // instead of the welcome page.
                // Hidden and disabled while signing in, not covered: a
                // field's focus ring shows through whatever lies over it.
                LoginView(hint: actions?.signInHint)
                    .onAppear { actions?.signInHint = nil }
                    .opacity(matrixService.authState == .loggingIn ? 0 : 1)
                    .disabled(matrixService.authState == .loggingIn)
                    .overlay {
                        if matrixService.authState == .loggingIn {
                            ProgressView("Signing in…")
                                .controlSize(.large)
                                .padding(32)
                                .glassEffect(.regular, in: .rect(cornerRadius: 28))
                        }
                    }
            case .loggedIn:
                switch matrixService.syncState {
                case .idle:
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                        Text("Syncing your rooms…")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Text("This may take a moment on first sign-in.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task { matrixService.startSyncIfNeeded() }
                case .syncing, .running, .offline:
                    MainView()
                case .error:
                    MainView()
                }
            case .localDataUnreadable(let userId):
                LocalDataUnreadableView(userId: userId)
            case .keychainUnavailable:
                KeychainUnavailableView()
            }
        }
        .task(id: isActive) { if isActive { await MessageFocusIntent.refresh() } }
        .modifier(PriorityPublisher(account: signedInAccount, active: isActive, online: matrixService.syncState == .running))
        .modifier(BridgeRulesUpdater(account: signedInAccount))
        .onChange(of: signedInAccount) {
            MessageBursts.shared.clear()
            NearbyDevices.shared.stop()
        }
        .onChange(of: matrixService.spaces.map(\.id), initial: true) {
            if let account = signedInAccount {
                CombinedSpaces.shared.updateSpaces(matrixService.spaces, account: account)
            }
        }
        // Devices of the person nearby, signed in or not; on iOS only while
        // in front, as the app closes its stores behind.
        .task(id: DeviceShareRun(service: ObjectIdentifier(matrixService), isActive: isActive, account: signedInAccount)) {
            NearbyDevices.shared.stop()
            guard isActive else { return }
            await NearbyDevices.shared.run(service: matrixService)
        }
        // The newest messages through iCloud, for the same devices.
        .task(id: DeviceShareRun(service: ObjectIdentifier(matrixService), isActive: isActive)) {
            guard isActive else { return }
            await CloudActivity.shared.run(service: matrixService)
        }
    }
}

#Preview {
    ContentView()
}
