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
import SwiftUI

// MARK: - Verification Sheet

/// A sheet that drives the interactive session verification flow.
///
/// Supports two verification methods:
/// - **SAS emoji comparison** — compare emoji across two devices.
/// - **Recovery key** — enter the account's security key to verify directly.
///
/// When no other verified devices are available, recovery key entry is shown
/// as the primary option. Otherwise both methods are offered side-by-side.
struct VerificationSheet: View {
    var viewModel: any SessionVerificationViewModelProtocol
    @Environment(\.dismiss) private var dismiss
    @State private var recoveryKeyInput = ""

    var body: some View {
        SheetStack(
            title: "Verify Session",
            action: mainAction,
            secondaryAction: otherAction,
            cancelTitle: cancelTitle,
            onCancel: cancel
        ) {
            ScrollView {
                switch viewModel.state {
                case .idle:
                    SheetStep(
                        symbol: "checkmark.shield.fill",
                        title: "Prove This Is You",
                        detail: viewModel.hasOtherDevices
                            ? "Choose how to verify this session."
                            : "Enter your security key to verify this session."
                    )
                case .requesting, .waitingForOtherDevice, .sasStarted:
                    VStack(spacing: UIArea.pages.gap(14)) {
                        SheetStep(
                            title: "Waiting for Other Device",
                            detail: "Accept the verification request on the other device."
                        )
                        counterpartIdentity
                    }
                case .waitingForApproval:
                    VStack(spacing: UIArea.pages.gap(14)) {
                        SheetStep(title: "Completing Verification", detail: "Waiting for the other device to confirm.")
                        counterpartIdentity
                    }
                case .showingEmojis:
                    emojiView
                case .enteringRecoveryKey:
                    recoveryKeyView
                case .recoveringWithKey:
                    SheetStep(
                        title: "Verifying with Security Key",
                        detail: "Recovering encryption keys from the server."
                    )
                case .verified:
                    SheetStep(
                        symbol: "checkmark.circle.fill",
                        tint: .green,
                        title: "Verified",
                        detail: "This session has been successfully verified."
                    )
                case .cancelled:
                    SheetStep(
                        symbol: "xmark.circle.fill",
                        tint: .secondary,
                        title: "Cancelled",
                        detail: "Verification was cancelled."
                    )
                case .failed(let message):
                    SheetStep(
                        symbol: "exclamationmark.triangle.fill",
                        tint: .red,
                        title: "Verification Failed",
                        detail: "\(message)"
                    )
                }
            }
            .contentMargins(24, for: .scrollContent)
            .scrollBounceBehavior(.basedOnSize)
        }
        .sheetFrame(width: 460, height: 440)
    }

    // MARK: - Buttons

    private var mainAction: SheetAction? {
        switch viewModel.state {
        case .idle: viewModel.hasOtherDevices ? anotherDevice : securityKey
        case .enteringRecoveryKey:
            SheetAction(title: "Verify", isDisabled: normalizedRecoveryKey.isEmpty) {
                Task { await viewModel.submitRecoveryKey(normalizedRecoveryKey) }
            }
        case .showingEmojis:
            SheetAction(title: "They Match") { Task { await viewModel.approveVerification() } }
        case .verified, .cancelled, .failed:
            SheetAction(title: "Done") { dismiss() }
        default: nil
        }
    }

    private var otherAction: SheetAction? {
        guard case .idle = viewModel.state else { return nil }
        return viewModel.hasOtherDevices ? securityKey : anotherDevice
    }

    private var anotherDevice: SheetAction {
        SheetAction(title: "Another Device", role: nil) { Task { await viewModel.requestVerification() } }
    }

    private var securityKey: SheetAction {
        SheetAction(title: "Use Security Key", role: nil) { viewModel.startRecoveryKeyEntry() }
    }

    private var cancelTitle: LocalizedStringKey? {
        switch viewModel.state {
        case .enteringRecoveryKey: "Back"
        case .showingEmojis: "They Don\u{2019}t Match"
        case .verified, .cancelled, .failed: nil
        default: "Cancel"
        }
    }

    private func cancel() {
        switch viewModel.state {
        case .enteringRecoveryKey:
            recoveryKeyInput = ""
            viewModel.resetToIdle()
        case .showingEmojis: Task { await viewModel.declineVerification() }
        case .requesting, .waitingForOtherDevice, .sasStarted: Task { await viewModel.cancelVerification() }
        default: dismiss()
        }
    }

    // MARK: - Steps

    private var normalizedRecoveryKey: String {
        recoveryKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var recoveryKeyView: some View {
        VStack(spacing: UIArea.pages.gap(20)) {
            SheetStep(
                symbol: "key.fill",
                title: "Enter Security Key",
                detail: "Enter the security key you received when setting up account recovery."
            )
            SecureField("Security Key", text: $recoveryKeyInput)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.go)
                #endif
                .sheetField()
                .onSubmit {
                    guard !normalizedRecoveryKey.isEmpty else { return }
                    Task { await viewModel.submitRecoveryKey(normalizedRecoveryKey) }
                }
        }
    }

    // MARK: - Emoji Comparison

    private var counterpartIdentity: some View {
        VStack(spacing: UIArea.pages.gap(4)) {
            if let displayName = viewModel.counterpartDisplayName, !displayName.isEmpty {
                Text(verbatim: displayName)
                    .font(.headline)
            }
            if let user = viewModel.counterpartUserId { Text(verbatim: user) }
            if let device = viewModel.counterpartDeviceId { Text("Device ID: \(device)") }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .padding(.horizontal)
    }

    private var emojiView: some View {
        VStack(spacing: UIArea.pages.gap(14)) {
            SheetStep(
                symbol: "face.smiling",
                title: "Compare Emoji",
                detail: "Confirm that the following emoji appear on both devices, in the same order."
            )

            counterpartIdentity

            VStack(spacing: UIArea.pages.gap(12)) {
                let topRow = Array(viewModel.emojis.prefix(4))
                let bottomRow = Array(viewModel.emojis.dropFirst(4))
                HStack(spacing: 0) {
                    ForEach(topRow) { emoji in
                        emojiCell(emoji)
                            .frame(maxWidth: .infinity)
                    }
                }
                HStack(spacing: 0) {
                    ForEach(bottomRow) { emoji in
                        emojiCell(emoji)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(.horizontal, UIArea.pages.gap(16))
            .padding(.vertical, UIArea.pages.gap(12))
        }
        .frame(maxWidth: .infinity)
    }

    private func emojiCell(_ emoji: VerificationEmoji) -> some View {
        VStack(spacing: UIArea.pages.gap(4)) {
            Text(emoji.symbol)
                .font(.system(size: UIArea.pages.size(32)))
            Text(emoji.label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
        }

    }
}
