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
import RelayKit
import SwiftUI

/// What the Mac's inspector column holds, as the info page of a conversation
/// in Messages: who it is, what was shared, and the rest behind rows.
struct RoomInfoSheet: View {
    let selection: RoomInfoSelection
    let onMessageUser: (String) -> Void
    let onScrollToMessage: (String) -> Void
    let onOpenThread: (String) -> Void
    let onLeave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @State private var viewModel: TimelineInspectorViewModel
    @State private var selectedProfile: UserProfile?
    @State private var sheet: Shared?
    @State private var chosenThread: String?
    @State private var confirmsLeaving = false

    private enum Shared: String, Identifiable {
        case threads, media, widgets, contact
        var id: String { rawValue }
    }

    init(
        selection: RoomInfoSelection,
        onMessageUser: @escaping (String) -> Void,
        onScrollToMessage: @escaping (String) -> Void,
        onOpenThread: @escaping (String) -> Void,
        onLeave: @escaping () -> Void
    ) {
        self.selection = selection
        self.onMessageUser = onMessageUser
        self.onScrollToMessage = onScrollToMessage
        self.onOpenThread = onOpenThread
        self.onLeave = onLeave
        _viewModel = State(initialValue: TimelineInspectorViewModel(roomId: selection.roomId, context: .room))
        _selectedProfile = State(initialValue: selection.profile)
    }

    private var room: RoomSummary? { matrixService.rooms.first { $0.id == selection.roomId } }

    var body: some View {
        NavigationStack {
            Group {
                if selection.profile != nil {
                    members
                } else {
                    info
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } }
            }
        }
        .task { await viewModel.load(service: matrixService) }
        .sheet(item: $sheet) {
            guard let thread = chosenThread else { return }
            chosenThread = nil
            onOpenThread(thread)
        } content: { sheet in
            switch sheet {
            case .threads:
                ThreadListSheet(roomId: selection.roomId) { rootEventId in
                    chosenThread = rootEventId
                    self.sheet = nil
                }
            case .media: MediaGallery(roomId: selection.roomId, onScrollToMessage: onScrollToMessage)
            case .widgets: WidgetList(roomId: selection.roomId)
            case .contact: if let room { ContactPickerSheet(room: room) }
            }
        }
        .alert("Leave Conversation?", isPresented: $confirmsLeaving) {
            Button("Cancel", role: .cancel) {}
            Button("Leave", role: .destructive, action: leave)
        } message: {
            Text("You can undo this for 10 seconds. After that you\u{2019}ll need to be invited again, or join again yourself.")
        }
    }

    private var info: some View {
        List {
            if let room {
                Section { header(room) }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            Section {
                if let room, let owner = matrixService.userId(), room.membership == .joined {
                    ConversationIconButton(room: room, owner: owner)
                    ConversationPinButton(room: room)
                    if room.isOneToOne, let id = room.directUserId, id != owner {
                        PersonPinButton(owner: owner, person: .init(id: id, name: room.name))
                    }
                }
                row("Photos and Videos", "photo.on.rectangle") { sheet = .media }
                row("Threads", "bubble.left.and.text.bubble.right") { sheet = .threads }
                row("Widgets", "square.grid.2x2") { sheet = .widgets }
            }
            if let room, room.isDirect { contactSection(room) }
            Section {
                NavigationLink {
                    page("Details") {
                        InspectorGeneralTab(viewModel: viewModel, context: .room, onPinnedMessageTap: onScrollToMessage)
                    }
                } label: { Label("Details", systemImage: "info.circle") }
                NavigationLink { members } label: {
                    LabeledContent {
                        if let count = viewModel.details?.memberCount { Text(count, format: .number) }
                    } label: {
                        Label("Members", systemImage: "person.2")
                    }
                }
                NavigationLink {
                    page("Notifications") { InspectorNotificationsTab(viewModel: viewModel) }
                } label: { Label("Notifications", systemImage: "bell") }
                NavigationLink {
                    page("Behavior") { InspectorBehaviorTab(roomId: selection.roomId) }
                } label: { Label("Behavior", systemImage: "slider.horizontal.3") }
                NavigationLink {
                    page("Security & Privacy") { InspectorSecurityTab(viewModel: viewModel) }
                } label: {
                    LabeledContent {
                        if let details = viewModel.details { Text(details.isEncrypted ? "Encrypted" : "Not Encrypted") }
                    } label: {
                        Label("Security & Privacy", systemImage: "lock.shield")
                    }
                }
                if viewModel.details?.permissions?.canChangePermissions == true {
                    NavigationLink {
                        page("Permissions") { InspectorPermissionsTab(viewModel: viewModel) }
                    } label: { Label("Permissions", systemImage: "person.badge.shield.checkmark") }
                }
            }
            Section {
                Button("Leave Conversation", role: .destructive) { confirmsLeaving = true }
            }
        }
        .navigationTitle("Info")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func header(_ room: RoomSummary) -> some View {
        VStack(spacing: UIArea.info.gap(6)) {
            ContactAvatarView(room: room, size: UIArea.info.size(96))
            ContactNameText(room: room)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            if let topic = viewModel.details?.topic, !topic.isEmpty {
                Text(topic)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
    }

    @ViewBuilder
    private func contactSection(_ room: RoomSummary) -> some View {
        let contacts = ContactsDirectory.shared
        let person = ContactLinks.person(for: room, ownServer: matrixService.ownServer)
        Section {
            if contacts.enabled, contacts.isAuthorized {
                Button { sheet = .contact } label: {
                    LabeledContent {
                        Text(person?.name ?? "Choose\u{2026}")
                    } label: {
                        Label("Contact", systemImage: "person.crop.circle")
                    }
                }
                .tint(.primary)
            } else {
                NavigationLink { page("Contacts") { SettingsContactsTab() } } label: {
                    Label("Connect Apple Contacts", systemImage: "person.crop.circle.badge.plus")
                }
            }
        } footer: {
            if person == nil { Text("Shows the name and photo from your contacts for this conversation.") }
        }
    }

    private var members: some View {
        page("Members") {
            InspectorMembersTab(
                viewModel: viewModel, context: .room, selectedProfile: $selectedProfile, onMessageUser: onMessageUser
            )
        }
    }

    private func page(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        content().navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .tint(.primary)
    }

    /// Hidden now, left once the time to undo is over: the list says so.
    private func leave() {
        guard let account = matrixService.userId() else { return }
        do {
            try PendingRoomLeaves.shared.leave(
                roomId: selection.roomId, name: room?.name ?? selection.roomId, account: account
            )
            dismiss()
            onLeave()
        } catch {
            errorReporter.report(.roomLeaveFailed(error.localizedDescription))
        }
    }
}
