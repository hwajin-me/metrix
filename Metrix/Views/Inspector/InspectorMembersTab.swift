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
import UniformTypeIdentifiers

/// A lightweight transferable payload for dragging a member between role sections.
/// A role change dropped onto a section, awaiting the user's confirmation.
private struct PendingRoleChange: Identifiable {
    let userId: String
    let name: String
    let powerLevel: Int64

    var id: String { userId }

    var roleName: String {
        switch powerLevel {
        case 100...: "an administrator"
        case 50...: "a moderator"
        default: "a regular member"
        }
    }
}

private struct MemberDragItem: Codable, Sendable, Transferable {
    let userId: String

    nonisolated static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .memberDragItem)
    }
}

extension UTType {
    nonisolated fileprivate static let memberDragItem = UTType(
        exportedAs: "com.anomaly.relay.member-drag-item"
    )
}

/// The Members tab of the timeline inspector, showing a searchable list of room members
/// grouped by role, with a slide-in detail panel when a member is selected. Administrators
/// can drag and drop members between role sections to promote or demote them. In space
/// context, an invite section is shown at the top for inviting users by Matrix ID.
struct InspectorMembersTab: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter

    let viewModel: TimelineInspectorViewModel
    var context: InspectorContext = .room

    /// A profile selected externally (e.g. via a `matrix.to` user link tap).
    /// When set, the tab immediately shows the detail panel for this user and
    /// clears the binding so that navigating back returns to the member list.
    @Binding var selectedProfile: UserProfile?

    /// Called when the user taps the "Message" button on a member's detail panel.
    var onMessageUser: ((String) -> Void)?

    @State private var searchText = ""
    @State private var displayedProfile: UserProfile?
    @State private var pendingRoleChange: PendingRoleChange?

    private var filteredMembers: [RoomMemberDetails] {
        guard !searchText.isEmpty else { return viewModel.allMembers }
        return viewModel.allMembers.filter { member in
            let name = member.displayName ?? ""
            return name.localizedStandardContains(searchText)
                || member.userId.localizedStandardContains(searchText)
        }
    }

    /// The members found, by role, in one pass: a room of thousands is
    /// filtered once per keystroke, not once per section.
    private struct Groups {
        var administrators: [RoomMemberDetails] = []
        var moderators: [RoomMemberDetails] = []
        var regular: [RoomMemberDetails] = []
        var isEmpty: Bool { administrators.isEmpty && moderators.isEmpty && regular.isEmpty }
    }

    private var groups: Groups {
        var groups = Groups()
        for member in filteredMembers {
            switch member.role {
            case .administrator: groups.administrators.append(member)
            case .moderator: groups.moderators.append(member)
            default: groups.regular.append(member)
            }
        }
        return groups
    }

    private var canEditRoles: Bool {
        viewModel.permissions?.canChangePermissions ?? false
    }

    private var canKick: Bool {
        viewModel.permissions?.canKick ?? false
    }

    private var canBan: Bool {
        viewModel.permissions?.canBan ?? false
    }

    private var canInvite: Bool {
        viewModel.permissions?.canInvite ?? false
    }

    private func isSelfMember(_ member: RoomMemberDetails) -> Bool {
        member.userId == viewModel.currentUserId
    }

    var body: some View {
        Group {
            #if os(macOS)
                if let profile = displayedProfile {
                    memberDetail(profile)
                } else {
                    memberList
                }
            #else
                memberList
                    .navigationDestination(
                        isPresented: Binding(
                            get: { displayedProfile != nil },
                            set: { if !$0 { displayedProfile = nil } }
                        )
                    ) {
                        if let profile = displayedProfile { memberDetail(profile) }
                    }
            #endif
        }
        .onAppear {
            consumeExternalProfile()
        }
        .onChange(of: selectedProfile) {
            consumeExternalProfile()
        }
        .confirmationDialog(
            pendingRoleChange.map { "Make \($0.name) \($0.roleName)?" } ?? "",
            isPresented: Binding(
                get: { pendingRoleChange != nil },
                set: { if !$0 { pendingRoleChange = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRoleChange
        ) { change in
            Button(change.powerLevel >= 100 ? "Make Administrator" : "Change Role") {
                Task {
                    do {
                        try await viewModel.setMemberPowerLevel(
                            userId: change.userId,
                            powerLevel: change.powerLevel
                        )
                    } catch {
                        // Said, not swallowed: the role would otherwise stay as it was without a word.
                        errorReporter.report(.roleChangeFailed(error.readableDescription))
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            if change.powerLevel >= 100 {
                Text(
                    "An administrator can change the room however they like, and the change cannot be undone by anyone but another administrator."
                )
            } else {
                Text(change.userId)
            }
        }
    }

    // MARK: - Member List

    private func memberDetail(_ profile: UserProfile) -> some View {
        MemberDetailPanel(
            profile: profile,
            roomId: viewModel.roomId,
            canEditRoles: canEditRoles,
            canKick: canKick,
            canBan: canBan,
            onRoleChange: { powerLevel in
                try await viewModel.setMemberPowerLevel(
                    userId: profile.userId,
                    powerLevel: powerLevel
                )
                // Refresh the displayed profile with the updated role
                if let updated = viewModel.allMembers.first(where: { $0.userId == profile.userId }) {
                    displayedProfile = UserProfile(member: updated)
                }
            },
            onMessageTap: onMessageUser.map { handler in
                { handler(profile.userId) }
            },
            onBack: {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    displayedProfile = nil
                }
            },
            onModerationAction: {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    displayedProfile = nil
                }
                Task { await viewModel.loadAllMembers(service: matrixService) }
            }
        )
    }

    private var memberList: some View {
        Form {
            #if os(macOS)
                // In the column, not `searchable`: that puts the field in the
                // window's toolbar, next to the one for conversations.
                Section { searchField }
            #endif
            if context == .space, canInvite {
                Section("Invite to Space") { InviteUserSection(roomId: viewModel.roomId) }
            }
            let groups = groups
            roleSection(
                title: "Administrators", icon: "crown", color: .orange,
                members: groups.administrators, targetPowerLevel: 100)
            roleSection(
                title: "Moderators", icon: "shield.fill", color: .blue,
                members: groups.moderators, targetPowerLevel: 50)
            roleSection(
                title: "Members", icon: "person", color: .secondary,
                members: groups.regular, targetPowerLevel: 0)
            if viewModel.isLoadingMembers {
                ProgressView("Loading members…")
            } else if viewModel.memberLoadFailed {
                Section {
                    if viewModel.memberSessionExpired || errorReporter.needsSignIn {
                        Text("Sign in again to load members.")
                    } else {
                        Text("Couldn’t load all members.").foregroundStyle(.secondary)
                    }
                    Button("Retry") { Task { await viewModel.loadAllMembers(service: matrixService) } }
                }
            } else if viewModel.allMembers.isEmpty {
                ContentUnavailableView("No members", systemImage: "person.2")
            } else if groups.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .formStyle(.grouped)
        #if os(iOS)
            .searchable(text: $searchText, prompt: "Find a Member")
        #endif
        .task { await viewModel.loadAllMembers(service: matrixService) }
    }

    /// Consumes an externally-set ``selectedProfile`` by moving it into the
    /// local ``displayedProfile`` state and clearing the binding.
    private func consumeExternalProfile() {
        if let profile = selectedProfile {
            displayedProfile = profile
            selectedProfile = nil
        }
    }

    // MARK: - Search

    private var searchField: some View {
        HStack(spacing: UIArea.info.gap(6)) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Find a Member", text: $searchText, prompt: Text("Find a Member"))
                .textFieldStyle(.plain)
                .labelsHidden()
            if !searchText.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { searchText = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Role Sections

    @ViewBuilder
    private func roleSection(
        title: String,
        icon: String,
        color: Color,
        members: [RoomMemberDetails],
        targetPowerLevel: Int64
    ) -> some View {
        #if os(iOS)
            if !members.isEmpty {
                Section(title) { memberRows(members) }
            }
        #else
            if !members.isEmpty || (canEditRoles && searchText.isEmpty) {
                Section {
                    if members.isEmpty {
                        dropPlaceholder(color: color)
                            .dropDestination(for: MemberDragItem.self) { items, _ in
                                handleDrop(items, powerLevel: targetPowerLevel)
                            } isTargeted: { _ in
                            }
                    } else {
                        memberRows(members)
                            .dropDestination(for: MemberDragItem.self) { items, _ in
                                handleDrop(items, powerLevel: targetPowerLevel)
                            } isTargeted: { _ in
                            }
                    }
                } header: {
                    HStack {
                        Label(title, systemImage: icon)
                        Spacer()
                        Text(members.count, format: .number)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        #endif
    }

    /// A placeholder drop target shown when a role section has no members.
    private func dropPlaceholder(color: Color) -> some View {
        RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
            .strokeBorder(color.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [6, 3]))
            .frame(height: UIArea.info.size(36))
            .overlay {
                Text("Drag someone here")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
    }

    private func memberRows(_ members: [RoomMemberDetails]) -> some View {
        ForEach(
            members.enumerated(), id: \.element.id
        ) { index, member in
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    displayedProfile = UserProfile(member: member)
                }
            } label: {
                InspectorMemberRow(member: member)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .contextMenu {
                if canEditRoles, !isSelfMember(member), !member.isCreator {
                    Button("Make Administrator") {
                        _ = handleDrop([MemberDragItem(userId: member.userId)], powerLevel: 100)
                    }
                    Button("Make Moderator") {
                        _ = handleDrop([MemberDragItem(userId: member.userId)], powerLevel: 50)
                    }
                    Button("Make Member") {
                        _ = handleDrop([MemberDragItem(userId: member.userId)], powerLevel: 0)
                    }
                }
            }
            #if os(macOS)
                .draggable(MemberDragItem(userId: member.userId)) {
                    if canEditRoles, !isSelfMember(member), !member.isCreator {
                        InspectorMemberRow(member: member)
                        .padding(.horizontal)
                        .padding(.vertical, UIArea.info.gap(6))
                        .frame(width: 240)
                        .background(.regularMaterial, in: .rect(cornerRadius: Radius.medium, style: .continuous))
                    } else {
                        EmptyView()
                    }
                }
            #endif
        }
    }

    // MARK: - Drag & Drop

    /// Asks before applying a dropped role change. A drag item carries only a
    /// user ID, which anything could have put on the pasteboard, so the user
    /// confirms who is being promoted — and only members of the room can be.
    private func handleDrop(_ items: [MemberDragItem], powerLevel: Int64) -> Bool {
        guard canEditRoles, let item = items.first else { return false }
        // Don't allow dropping self
        guard item.userId != viewModel.currentUserId else { return false }
        guard let member = viewModel.allMembers.first(where: { $0.userId == item.userId }) else {
            return false
        }
        // Don't drop into the same role section
        let currentPowerLevel: Int64 =
            switch member.role {
            case .administrator: 100
            case .moderator: 50
            case .user: 0
            }
        guard currentPowerLevel != powerLevel else { return false }
        pendingRoleChange = PendingRoleChange(
            userId: item.userId,
            name: member.displayName ?? item.userId,
            powerLevel: powerLevel
        )
        return true
    }
}

#Preview("Room") {
    InspectorMembersTab(viewModel: .preview(), selectedProfile: .constant(nil))
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}

#Preview("Room (Admin)") {
    InspectorMembersTab(viewModel: .preview(asAdmin: true), selectedProfile: .constant(nil))
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}

#Preview("Space") {
    InspectorMembersTab(
        viewModel: .preview(context: .space),
        context: .space,
        selectedProfile: .constant(nil)
    )
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 280, height: 600)
}
