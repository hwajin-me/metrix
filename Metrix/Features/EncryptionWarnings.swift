// EncryptionWarnings.swift
//
// For people whose server keeps conversations unencrypted on purpose: the
// reminders about encryption and verification can be turned off. What is
// encrypted and what is not stays stated, without alarm, and a contact's
// changed identity is still reported: that may be an attack, and messages
// wait for an answer to it.

import RelayInterface
import RelayKit
import SwiftUI

nonisolated enum EncryptionWarnings {
    static let storageKey = "hideEncryptionWarnings"
}

/// Whether the conversation list asks to verify this session.
nonisolated enum VerificationReminder {
    static let storageKey = "hideVerificationReminder"
}

struct EncryptionWarningsSection: View {
    @AppStorage(EncryptionWarnings.storageKey) private var isHidden = false
    @AppStorage(VerificationReminder.storageKey) private var hidesReminder = false

    var body: some View {
        ManagedEncryptionSection()
        Section {
            Toggle("Remind Me to Verify This Session", isOn: Binding(
                get: { !hidesReminder && !isHidden }, set: { hidesReminder = !$0 }
            ))
            .disabled(isHidden)
        } footer: {
            Text("The notice in the conversation list while this session is not verified. Requests from your other devices still appear.")
        }
        Section {
            Toggle("Hide Encryption Warnings", isOn: $isHidden)
        } footer: {
            Text("For servers that keep conversations unencrypted on purpose. Metrix stops reminding you about rooms without encryption and about verifying this session. This does not change how messages are sent: in a room without encryption, the server can read them.")
        }
    }
}

/// On a server that keeps its users' keys (tuwunel-ext): the recovery key,
/// and this session's verification with it.
private struct ManagedEncryptionSection: View {
    @Environment(\.matrixService) private var matrixService
    @State private var status: ManagedEncryption?
    @State private var forcedOff = false
    @State private var key: String?
    @State private var isWorking = false
    @State private var notice: String?
    @State private var asksForKey = false

    private var service: MatrixService? { matrixService as? MatrixService }

    var body: some View {
        Section {
            if let status {
                switch status.state {
                case .serverManaged:
                    if !matrixService.isSessionVerified {
                        Button("Verify This Session with the Server's Key") {
                            perform {
                                try await service?.recoverWithManagedKey()
                                notice = "This session is verified."
                            }
                        }
                    }
                    if let key {
                        Text(key).font(.body.monospaced()).textSelection(.enabled).privacySensitive()
                        Button("Hide Recovery Key") { self.key = nil }
                    } else {
                        Button("Show Recovery Key…") { asksForKey = true }
                            .confirmationDialog("Show your recovery key?", isPresented: $asksForKey, titleVisibility: .visible) {
                                Button("Show") { perform { key = try await service?.managedRecoveryKey() } }
                            } message: {
                                Text("Whoever sees it can read your encrypted messages. The server logs that you looked.")
                            }
                    }
                case .unprovisioned:
                    Button("Let the Server Manage My Keys") {
                        perform {
                            try await service?.setUpManagedEncryption()
                            self.status = await service?.managedEncryption()
                        }
                    }
                case .userManaged:
                    Text("You manage your own encryption keys.")
                }
            }
            if forcedOff { Label("Your server creates every new room without encryption.", systemImage: "lock.open") }
            if let notice { Text(notice).foregroundStyle(.secondary) }
        } header: {
            if status != nil || forcedOff { Text("Your Server") }
        } footer: {
            if status != nil {
                Text("This server can keep its users' encryption keys. Whoever runs it can then read their encrypted messages.")
            }
        }
        .disabled(isWorking)
        .task {
            status = await service?.managedEncryption()
            forcedOff = await service?.serverDisablesEncryption() ?? false
        }
        .onDisappear { key = nil }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        isWorking = true
        notice = nil
        Task {
            defer { isWorking = false }
            do { try await action() } catch { notice = error.readableDescription }
        }
    }
}
