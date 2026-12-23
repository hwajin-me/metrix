// Copyright 2026 Denis Florent Media Group SRL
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
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Shown when the Keychain will not supply what Metrix needs to open its data.
///
/// Metrix encrypts everything it stores with a key held in the Keychain, and
/// keeps the session there too. When the Keychain does not answer, the only
/// alternatives to this screen are worse: storing messages unencrypted, or
/// treating a key that may well exist as lost — whose recovery clears data
/// the key could still open. So Metrix opens nothing, says why, and lets the
/// user try again. Nothing is deleted by trying.
struct KeychainUnavailableView: View {
    @Environment(\.matrixService) private var matrixService

    @State private var isRetrying = false

    var body: some View {
        VStack(spacing: UIArea.pages.gap(24)) {
            Spacer()

            Image(systemName: "lock.shield")
                .font(.system(size: UIArea.pages.size(56)))
                .foregroundStyle(.tint)
                .symbolRenderingMode(.hierarchical)
                .accessibilityHidden(true)

            VStack(spacing: UIArea.pages.gap(10)) {
                Text("Metrix can’t reach your Keychain")
                    .font(.title2)
                    .bold()
                    .multilineTextAlignment(.center)

                Text("Nothing has been lost, and nothing has been stored unprotected.")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(alignment: .leading, spacing: UIArea.pages.gap(12)) {
                ExplanationRow(
                    symbol: "key.horizontal",
                    text: "Metrix encrypts everything it keeps on this \(PlatformActions.deviceName) with a key held in your "
                        + "Keychain, and keeps your session there too. The Keychain didn’t "
                        + "provide them just now."
                )
                ExplanationRow(
                    symbol: "hand.raised",
                    text: "Metrix won’t store your messages without that protection, so it has "
                        + "opened nothing rather than fall back to keeping them in the clear."
                )
                ExplanationRow(
                    symbol: "arrow.clockwise",
                    text: "This is usually temporary. Trying again changes nothing on disk. If it "
                        + "keeps happening, restarting your \(PlatformActions.deviceName) normally restores access."
                )
            }
            .frame(maxWidth: 460, alignment: .leading)

            Button {
                retry()
            } label: {
                if isRetrying {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Try Again")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.extraLarge)
            .disabled(isRetrying)

            Spacer()
        }
        .padding(.horizontal, UIArea.pages.gap(24))
        .padding(.vertical, UIArea.pages.gap(28))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scrollableLoginPage()
        // Often only the first unlock, or the app started early by iOS: it
        // tries again by itself, a few times, and as soon as data opens.
        .task {
            for wait in [2, 5, 15, 30] {
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                guard !isRetrying else { continue }
                isRetrying = true
                await matrixService.restoreSession()
                isRetrying = false
            }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            if !isRetrying { retry() }
        }
        #endif
    }

    private func retry() {
        isRetrying = true
        Task {
            await matrixService.restoreSession()
            isRetrying = false
        }
    }
}

/// One line of the explanation: a symbol and the sentence beside it.
private struct ExplanationRow: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: UIArea.pages.gap(10)) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: UIArea.pages.size(20))
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

#Preview {
    KeychainUnavailableView()
        .frame(width: 620, height: 560)
}
