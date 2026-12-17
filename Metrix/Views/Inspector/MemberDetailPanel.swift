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

/// A slide-in panel that displays a user's profile within the Members tab.
///
/// Shows the user's avatar, display name, Matrix ID, role badge, a "Message" button
/// for opening a DM, info section, and moderation actions (mute, kick, ban, ignore).
struct MemberDetailPanel: View {
    let profile: UserProfile
    let roomId: String

    /// Whether the current user has permission to change roles.
    var canEditRoles = false

    /// Whether the current user has permission to kick members.
    var canKick = false

    /// Whether the current user has permission to ban members.
    var canBan = false

    /// Called when the user selects a new power level for this member.
    var onRoleChange: ((Int64) async throws -> Void)?

    /// Called when the user taps the "Message" button to open a DM.
    var onMessageTap: (() -> Void)?

    /// Called when the user taps the back button to return to the member list.
    var onBack: () -> Void

    /// Called after a kick or ban succeeds, so the parent can refresh.
    var onModerationAction: (() -> Void)?

    @Environment(\.matrixService) private var matrixService
    @State private var isIgnored = false
    @State private var isPerformingAction = false
    @State private var confirmationAction: ModerationAction?
    @State private var showRoleChangeDialog = false
    @State private var isLoadingAvatar = false

    private var isSelf: Bool {
        profile.userId == matrixService.userId()
    }

    private var name: String {
        profile.displayName ?? profile.userId
    }

    var body: some View {
        Form {
            Section { headerSection.frame(maxWidth: .infinity) }
                .listRowBackground(Color.clear)
            if !isSelf, let onMessageTap {
                Section { Button("Message", systemImage: "bubble.left.fill", action: onMessageTap) }
            }
            infoSection
            if !isSelf {
                MemberTrustSection(userId: profile.userId, name: name).id(profile.userId)
                actionsSection
            }
        }
        .formStyle(.grouped)
        #if os(macOS)
            .safeAreaInset(edge: .top) { backHeader }
        #endif
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(isPerformingAction || isLoadingAvatar)
        .task(id: profile.userId) {
            // Another person: not the one before's answer meanwhile.
            isIgnored = false
            isIgnored = (try? await matrixService.isUserIgnored(userId: profile.userId)) ?? false
        }
        .confirmationDialog(
            confirmationAction?.title ?? "",
            isPresented: Binding(
                get: { confirmationAction != nil },
                set: { if !$0 { confirmationAction = nil } }
            ),
            presenting: confirmationAction
        ) { action in
            Button(action.confirmLabel, role: .destructive) {
                performAction(action)
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.message(for: name))
        }
        .confirmationDialog(
            "Change Role",
            isPresented: $showRoleChangeDialog
        ) {
            Button("Administrator (100)") { changeRole(to: 100) }
            Button("Moderator (50)") { changeRole(to: 50) }
            Button("Member (0)") { changeRole(to: 0) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Change role for \(name)")
        }
    }

    // MARK: - Back Header

    private var backHeader: some View {
        HStack {
            Button(action: onBack) {
                Label("Members", systemImage: "chevron.left")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(spacing: 6) {
            AvatarView(name: name, mxcURL: profile.avatarURL, size: 80, colorID: profile.userId)
                .shadow(color: .black.opacity(0.1), radius: 4, y: 2)
                .overlay(alignment: .bottomTrailing) {
                    if profile.avatarURL != nil {
                        Button("View Avatar", systemImage: "magnifyingglass") {
                            Task { await openAvatarViewer() }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(.gray, in: .circle)
                    }
                }

            Text(name)
                .font(.title3)
                .bold()

            Text(profile.userId)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            if let role = profile.role, role != .user {
                if canEditRoles, !isSelf, !profile.isCreator {
                    Button {
                        showRoleChangeDialog = true
                    } label: {
                        HStack(spacing: 4) {
                            MemberRoleBadge(role: role, isCreator: profile.isCreator)
                            Image(systemName: "chevron.up.chevron.down")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Change Role")
                    .padding(.top, 4)
                } else {
                    MemberRoleBadge(role: role, isCreator: profile.isCreator)
                        .padding(.top, 4)
                }
            } else if canEditRoles, !isSelf {
                // Regular member — show a tappable "Member" badge to allow promotion
                Button {
                    showRoleChangeDialog = true
                } label: {
                    HStack(spacing: 4) {
                        Text("Member")
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.1), in: Capsule())
                        Image(systemName: "chevron.up.chevron.down")
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Info

    private var infoSection: some View {
        Section {
            InspectorInfoRow(label: "Matrix ID", value: profile.userId)

            if let displayName = profile.displayName {
                InspectorInfoRow(label: "Display Name", value: displayName)
            }

            if let powerLevel = profile.powerLevel {
                InspectorInfoRow(
                    label: "Power Level",
                    value: profile.isCreator ? "∞" : "\(powerLevel)"
                )
            }
        } header: {
            Label("Info", systemImage: "person.circle")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private var actionsSection: some View {
        Section("Actions") {
            ModerationButton(
                label: isIgnored ? "Unignore User" : "Ignore User",
                icon: isIgnored ? "eye" : "eye.slash", color: .secondary
            ) { confirmationAction = isIgnored ? .unignore : .ignore }
        }
        if canKick || canBan {
            Section {
                if canKick {
                    Button("Kick from Room", systemImage: "door.left.hand.open", role: .destructive) {
                        confirmationAction = .kick
                    }
                }
                if canBan {
                    Button("Ban from Room", systemImage: "xmark.shield", role: .destructive) {
                        confirmationAction = .ban
                    }
                }
            }
        }
    }

    // MARK: - Avatar Viewer

    private func openAvatarViewer() async {
        guard let mxcURL = profile.avatarURL, !isLoadingAvatar else { return }
        isLoadingAvatar = true
        defer { isLoadingAvatar = false }

        guard
            let data = await matrixService.mediaContent(
                mxcURL: mxcURL, mediaSourceJSON: nil
            )
        else { return }
        MediaViewer.show(.image(data), title: profile.displayName ?? profile.userId)
    }

    // MARK: - Action Handling

    private func changeRole(to powerLevel: Int64) {
        isPerformingAction = true
        Task {
            defer { isPerformingAction = false }
            try? await onRoleChange?(powerLevel)
        }
    }

    private func performAction(_ action: ModerationAction) {
        isPerformingAction = true
        Task {
            defer { isPerformingAction = false }
            do {
                switch action {
                case .kick:
                    try await matrixService.kickMember(
                        roomId: roomId, userId: profile.userId, reason: nil
                    )
                    onModerationAction?()
                case .ban:
                    try await matrixService.banMember(
                        roomId: roomId, userId: profile.userId, reason: nil
                    )
                    onModerationAction?()
                case .ignore:
                    try await matrixService.ignoreUser(userId: profile.userId)
                    isIgnored = true
                case .unignore:
                    try await matrixService.unignoreUser(userId: profile.userId)
                    isIgnored = false
                }
            } catch {
                // Errors are silently handled; a future enhancement could surface these.
            }
        }
    }
}

// MARK: - Moderation Action

private enum ModerationAction: Identifiable {
    case kick, ban, ignore, unignore

    var id: String {
        switch self {
        case .kick: "kick"
        case .ban: "ban"
        case .ignore: "ignore"
        case .unignore: "unignore"
        }
    }

    var title: String {
        switch self {
        case .kick: "Kick User"
        case .ban: "Ban User"
        case .ignore: "Ignore User"
        case .unignore: "Unignore User"
        }
    }

    var confirmLabel: String {
        switch self {
        case .kick: "Kick"
        case .ban: "Ban"
        case .ignore: "Ignore"
        case .unignore: "Unignore"
        }
    }

    func message(for name: String) -> String {
        switch self {
        case .kick:
            "Remove \(name) from this room. They can rejoin if invited."
        case .ban:
            "Ban \(name) from this room. They will not be able to rejoin until unbanned."
        case .ignore:
            "Ignore \(name). Their messages will be hidden across all rooms."
        case .unignore:
            "Stop ignoring \(name). Their messages will be visible again."
        }
    }
}

// MARK: - Moderation Button

private struct ModerationButton: View {
    let label: String
    let icon: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .frame(width: 20)
                Text(label)

                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#Preview("Administrator") {
    MemberDetailPanel(
        profile: UserProfile(
            userId: "@alice:matrix.org",
            displayName: "Alice Smith",
            role: .administrator,
            powerLevel: 100
        ),
        roomId: "!design:matrix.org",
        canEditRoles: true,
        onRoleChange: { _ in },
        onMessageTap: { print("Message tapped") },
        onBack: { print("Back tapped") }
    )
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 260, height: 600)
}

#Preview("Creator") {
    MemberDetailPanel(
        profile: UserProfile(
            userId: "@bob:matrix.org",
            displayName: "Bob Chen",
            role: .administrator,
            powerLevel: 100,
            isCreator: true
        ),
        roomId: "!design:matrix.org",
        canEditRoles: true,
        onRoleChange: { _ in },
        onMessageTap: { print("Message tapped") },
        onBack: { print("Back tapped") }
    )
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 260, height: 600)
}
