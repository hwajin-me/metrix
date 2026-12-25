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

/// The Security & Privacy tab of the timeline inspector, showing room access settings,
/// encryption status, and history visibility.
///
/// When the current user has sufficient power level, the join rule, history visibility,
/// and directory visibility become editable. Each section is gated by the corresponding
/// fine-grained permission from ``RoomPermissions``.
struct InspectorSecurityTab: View {
    @AppStorage(EncryptionWarnings.storageKey) private var hidesEncryptionWarnings = false
    let viewModel: TimelineInspectorViewModel

    @State private var isSaving = false
    @State private var saveFailure: String?

    /// Directory visibility is a server-side setting that requires admin privileges.
    private var canEditVisibility: Bool { viewModel.isCurrentUserAdmin }
    private var canEditJoinRules: Bool { viewModel.canEditJoinRules }
    private var canEditHistoryVisibility: Bool { viewModel.canEditHistoryVisibility }

    var body: some View {
        Group {
            if let details = viewModel.details {
                RoomToolsForm(roomId: details.id, isEncrypted: details.isEncrypted) {
                    encryptionSection(details)
                    visibilitySection(details)
                    joinRuleSection(details)
                    historySection(details)
                }
                .id(details.id)
            } else {
                Form {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, UIArea.info.gap(40))
                }
                .formStyle(.grouped)
            }
        }
        .disabled(isSaving)
        .task(id: viewModel.details == nil) { await viewModel.loadDirectoryVisibility() }
        .alert("Couldn’t Save", isPresented: Binding(get: { saveFailure != nil }, set: { if !$0 { saveFailure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(saveFailure ?? "") }
    }

    // MARK: - Encryption

    private func encryptionSection(_ details: RoomDetails) -> some View {
        Section {
            SecurityStatusRow(
                icon: details.isEncrypted ? "lock.fill" : "lock.open",
                color: details.isEncrypted ? .green : (hidesEncryptionWarnings ? .secondary : .orange),
                title: details.isEncrypted ? "End-to-End Encrypted" : "Not Encrypted",
                detail: details.isEncrypted
                    ? "Messages are secured with end-to-end encryption."
                    : hidesEncryptionWarnings
                        ? "Messages are sent without end-to-end encryption."
                        : "Messages are not encrypted and may be visible to the server."
            )
            .padding(.vertical, 2)
        } header: {
            Label("Encryption", systemImage: "lock.shield")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Directory Visibility

    private func visibilitySection(_: RoomDetails) -> some View {
        let listed = viewModel.isInDirectory
        let detail = switch listed {
        case true?: "This room appears in the public directory."
        case false?: "This room is hidden from the public directory."
        case nil: "Not known right now."
        }
        return Section {
            if canEditVisibility {
                Toggle(
                    isOn: Binding(
                        get: { listed ?? false },
                        set: { newValue in
                            performUpdate { try await viewModel.updateRoomVisibility(isPublic: newValue) }
                        }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Listed in Public Rooms Directory")

                        Text(detail)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(listed == nil)
                .padding(.vertical, 2)
            } else {
                SecurityStatusRow(
                    icon: listed == true ? "globe" : "eye.slash",
                    color: listed == true ? .blue : .secondary,
                    title: listed == true ? "Public Rooms Directory" : "Not Listed",
                    detail: detail
                )
                .padding(.vertical, 2)
            }
        } header: {
            Label("Public Directory Visibility", systemImage: "globe")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Join Rule

    private func joinRuleSection(_ details: RoomDetails) -> some View {
        Section {
            if canEditJoinRules {
                Picker(
                    "Join Rule",
                    selection: Binding(
                        get: { details.joinRule ?? "invite" },
                        set: { newValue in
                            performUpdate { try await viewModel.updateJoinRule(newValue) }
                        }
                    )
                ) {
                    Label("Anyone Can Join", systemImage: "globe").tag("public")
                    Label("Invite Only", systemImage: "envelope").tag("invite")
                    Label("Request to Join", systemImage: "hand.raised").tag("knock")
                }
                .pickerStyle(.menu)
            } else {
                SecurityStatusRow(
                    icon: RoomAccessLabels.joinRuleIcon(details.joinRule),
                    color: .secondary,
                    title: RoomAccessLabels.joinRuleLabel(details.joinRule),
                    detail: RoomAccessLabels.joinRuleDescription(details.joinRule)
                )
                .padding(.vertical, 2)
            }
        } header: {
            Label("Who Can Join", systemImage: "door.left.hand.open")
                .foregroundStyle(.secondary)
        } footer: {
            if canEditJoinRules { Text(RoomAccessLabels.joinRuleDescription(details.joinRule)) }
        }
    }

    // MARK: - History Visibility

    private func historySection(_ details: RoomDetails) -> some View {
        Section {
            if canEditHistoryVisibility {
                Picker(
                    "History Visibility",
                    selection: Binding(
                        get: { details.historyVisibility ?? "shared" },
                        set: { newValue in
                            performUpdate { try await viewModel.updateHistoryVisibility(newValue) }
                        }
                    )
                ) {
                    Label("Since Joined", systemImage: "person.badge.key").tag("joined")
                    Label("Since Invited", systemImage: "envelope").tag("invited")
                    Label("Full History", systemImage: "person.2").tag("shared")
                    Label("Anyone (World Readable)", systemImage: "globe").tag("world_readable")
                }
                .pickerStyle(.menu)
            } else {
                SecurityStatusRow(
                    icon: RoomAccessLabels.historyIcon(details.historyVisibility),
                    color: RoomAccessLabels.historyColor(details.historyVisibility),
                    title: RoomAccessLabels.historyLabel(details.historyVisibility),
                    detail: RoomAccessLabels.historyDescription(details.historyVisibility)
                )
                .padding(.vertical, 2)
            }
        } header: {
            Label("Who Can Read History", systemImage: "clock.arrow.circlepath")
                .foregroundStyle(.secondary)
        } footer: {
            if canEditHistoryVisibility { Text(RoomAccessLabels.historyDescription(details.historyVisibility)) }
        }
    }

    // MARK: - Actions

    private func performUpdate(_ action: @escaping () async throws -> Void) {
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await action()
            } catch {
                await viewModel.reload()
                saveFailure = error.readableDescription
            }
        }
    }
}

// MARK: - Security Status Row

/// A read-only row displaying a status icon, title, and detail description.
/// Used in the Security and Settings inspector tabs to show non-editable state.
struct SecurityStatusRow: View {
    let icon: String
    let color: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: UIArea.info.gap(12)) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(color)
                .frame(width: UIArea.info.size(32))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)

                Text(detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }
}

#Preview("Read Only") {
    InspectorSecurityTab(viewModel: .preview())
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}
#Preview("Admin") {
    InspectorSecurityTab(viewModel: .preview(asAdmin: true))
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}
