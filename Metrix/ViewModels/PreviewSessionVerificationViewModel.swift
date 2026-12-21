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

import Foundation
import RelayInterface

/// A mock implementation of ``SessionVerificationViewModelProtocol`` for use in SwiftUI previews.
///
/// Simulates the verification flow with short delays, progressing through requesting,
/// waiting, emoji comparison, and verified states.
@Observable
final class PreviewSessionVerificationViewModel: SessionVerificationViewModelProtocol {
    private var generation = UUID()

    var state: VerificationState
    var emojis: [VerificationEmoji]
    var counterpartUserId: String? = "@preview:example.org"
    var counterpartDeviceId: String? = "PREVIEWDEVICE"
    var counterpartDisplayName: String? = "Preview Account"
    var hasOtherDevices: Bool

    init(state: VerificationState = .idle, emojis: [VerificationEmoji] = [], hasOtherDevices: Bool = true) {
        self.state = state
        self.emojis = emojis
        self.hasOtherDevices = hasOtherDevices
    }

    func requestVerification() async {
        generation = UUID()
        let currentGeneration = generation
        state = .requesting
        try? await Task.sleep(for: .seconds(1))
        guard generation == currentGeneration, !Task.isCancelled else { return }
        state = .waitingForOtherDevice
        try? await Task.sleep(for: .seconds(2))
        guard generation == currentGeneration, !Task.isCancelled else { return }
        emojis = Self.sampleEmojis
        state = .showingEmojis
    }

    func approveVerification() async {
        generation = UUID()
        let currentGeneration = generation
        state = .waitingForApproval
        try? await Task.sleep(for: .seconds(1))
        guard generation == currentGeneration, !Task.isCancelled else { return }
        state = .verified
    }

    func declineVerification() async {
        generation = UUID()
        state = .cancelled
    }

    func cancelVerification() async {
        generation = UUID()
        state = .cancelled
    }

    func resetToIdle() {
        generation = UUID()
        state = .idle
    }

    func startRecoveryKeyEntry() {
        generation = UUID()
        state = .enteringRecoveryKey
    }

    func submitRecoveryKey(_ key: String) async {
        generation = UUID()
        let currentGeneration = generation
        state = .recoveringWithKey
        try? await Task.sleep(for: .seconds(2))
        guard generation == currentGeneration, !Task.isCancelled else { return }
        state = .verified
    }

    /// Sample emoji data for previewing the emoji comparison step.
    static let sampleEmojis: [VerificationEmoji] = [
        .init(id: 0, symbol: "🐶", label: "Dog"),
        .init(id: 1, symbol: "🔑", label: "Key"),
        .init(id: 2, symbol: "☎️", label: "Telephone"),
        .init(id: 3, symbol: "🎩", label: "Hat"),
        .init(id: 4, symbol: "🏁", label: "Flag"),
        .init(id: 5, symbol: "🚀", label: "Rocket"),
        .init(id: 6, symbol: "🎵", label: "Music")
    ]
}
