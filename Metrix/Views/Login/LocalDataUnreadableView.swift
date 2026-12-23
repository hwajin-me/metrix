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

/// Shown when the key that encrypted the local data is gone from the Keychain.
///
/// This state is not an error, and presenting it as one would be a lie in the
/// user's disfavour. Metrix encrypts everything it caches — the Olm account, the
/// message keys, the search index — with a key held only in this Mac's
/// Keychain and never backed up anywhere. Losing that key is what makes the
/// data unreadable to anyone who takes the disk, and it makes it unreadable to
/// Metrix on exactly the same terms. The design worked; the user is simply on
/// the wrong side of it now.
///
/// So the screen says what happened, why it is not recoverable, and what
/// signing in again does and does not bring back. Anything vaguer would leave
/// someone believing their messages were deleted.
struct LocalDataUnreadableView: View {
    let userId: String

    @Environment(\.matrixService) private var matrixService

    @State private var isResetting = false
    @State private var confirmReset = false

    var body: some View {
        VStack(spacing: UIArea.pages.gap(24)) {
            Spacer()

            Image(systemName: "lock.trianglebadge.exclamationmark")
                .font(.system(size: UIArea.pages.size(56)))
                .foregroundStyle(.tint)
                .symbolRenderingMode(.hierarchical)
                .accessibilityHidden(true)

            VStack(spacing: UIArea.pages.gap(10)) {
                Text("This \(PlatformActions.deviceName) can no longer read its saved messages")
                    .font(.title2)
                    .bold()
                    .multilineTextAlignment(.center)

                Text("Your messages have not been deleted, and nothing has been exposed.")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(alignment: .leading, spacing: UIArea.pages.gap(12)) {
                explanation(
                    "key.slash",
                    "Metrix encrypts everything it stores on this \(PlatformActions.deviceName) with a key kept in your "
                        + "Keychain. That key is gone — most often after a Keychain reset, a "
                        + "migration to new hardware, or restoring the app from a backup."
                )
                explanation(
                    "lock.shield",
                    "Without it the cached data cannot be decrypted, by Metrix or by anyone else. "
                        + "That is the protection working as intended, not a fault."
                )
                explanation(
                    "arrow.clockwise",
                    "Signing in again clears the unreadable cache and downloads your rooms and "
                        + "recent messages from \(homeserverName) afresh."
                )
                explanation(
                    "exclamationmark.triangle",
                    "Older encrypted messages stay unreadable on this \(PlatformActions.deviceName) unless you restore "
                        + "them from key backup, or verify this device from another one that "
                        + "still has the keys."
                )
            }
            .frame(maxWidth: 460, alignment: .leading)

            VStack(spacing: UIArea.pages.gap(8)) {
                Button {
                    confirmReset = true
                } label: {
                    if isResetting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Clear Local Data and Sign In Again")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.extraLarge)
                .disabled(isResetting)
                .alert("Clear local data?", isPresented: $confirmReset) {
                    Button("Cancel", role: .cancel) {}
                    Button("Clear Local Data", role: .destructive) { resetAndSignIn() }
                } message: {
                    Text("This removes the local message cache and keys from this device. You may need your recovery key or another verified device to read encrypted messages.")
                }

                Text(userId)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Spacer()
        }
        .padding(.horizontal, UIArea.pages.gap(24))
        .padding(.vertical, UIArea.pages.gap(28))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scrollableLoginPage()
    }

    /// The homeserver from the user ID, so the text names a place the user
    /// recognises rather than saying "the server".
    private var homeserverName: String {
        userId.split(separator: ":").dropFirst().first.map(String.init) ?? "your homeserver"
    }

    private func explanation(_ symbol: String, _ text: String) -> some View {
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

    private func resetAndSignIn() {
        isResetting = true
        Task {
            await matrixService.signOutAndResetLocalData()
            isResetting = false
        }
    }
}

#Preview {
    LocalDataUnreadableView(userId: "@alice:matrix.org")
        .frame(width: 620, height: 640)
}
