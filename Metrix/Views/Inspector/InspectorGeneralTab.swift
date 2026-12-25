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

/// The General tab of the timeline inspector, displaying the room's avatar, name,
/// topic, encryption and visibility badges, about info, pinned messages, and room ID.
///
/// When the current user has permission to edit room details, a pencil icon appears
/// on the avatar. Tapping it enters inline editing mode where the name and topic
/// become text fields and avatar change/remove buttons appear. A Save button
/// commits the changes.
struct InspectorGeneralTab: View {
    let viewModel: TimelineInspectorViewModel
    var context: InspectorContext = .room

    /// Called when a pinned message row is tapped. Passes the event ID to scroll to.
    var onPinnedMessageTap: ((String) -> Void)?
    /// Goes to the list of members.
    var onShowMembers: (() -> Void)?

    @Environment(\.matrixService) private var matrixService
    @Environment(AppActions.self) private var appActions: AppActions?
    @State private var isEditing = false
    @State private var editName = ""
    @State private var editTopic = ""
    @State private var editJoinRule = "invite"
    /// The choice made, if one was.
    @State private var editIsPublic: Bool?
    @State private var editHistoryVisibility = "shared"
    @State private var isSaving = false
    @State private var saveFailure: String?
    @State private var showImagePicker = false
    @State private var confirmingPictureRemoval = false

    private var permissions: RoomPermissions? { viewModel.permissions }
    private var canEditName: Bool { permissions?.canEditName ?? false }
    private var canEditTopic: Bool { permissions?.canEditTopic ?? false }
    private var canEditAvatar: Bool { permissions?.canEditAvatar ?? false }
    private var canEditJoinRules: Bool { viewModel.canEditJoinRules }
    private var canEditCanonicalAlias: Bool { viewModel.canEditCanonicalAlias }
    /// Directory visibility is a server-side setting that requires admin privileges.
    private var canEditVisibility: Bool { viewModel.isCurrentUserAdmin }
    private var canEditHistoryVisibility: Bool { viewModel.canEditHistoryVisibility }
    private var isSpace: Bool { context == .space }
    private var entityName: String { isSpace ? "space" : "room" }

    var body: some View {
        Group {
            if let details = viewModel.details {
                detailContent(details)
            } else if viewModel.isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("Details Unavailable", systemImage: "info.circle")
                } description: {
                    Text("Metrix could not load the details of this conversation.")
                } actions: {
                    Button("Try Again") { Task { await viewModel.load(service: matrixService) } }
                }
            }
        }
        .disabled(isSaving)
        .confirmationDialog("Remove picture?", isPresented: $confirmingPictureRemoval, titleVisibility: .visible) {
            Button("Remove Picture", role: .destructive) {
                performUpdate { try await viewModel.removeRoomAvatar() }
            }
        }
        .alert(
            "Couldn't Save",
            isPresented: Binding(get: { saveFailure != nil }, set: { if !$0 { saveFailure = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveFailure ?? "")
        }
        .fileImporter(
            isPresented: $showImagePicker,
            allowedContentTypes: AvatarUpload.acceptedTypes,
            allowsMultipleSelection: false
        ) { result in
            handleImageSelection(result)
        }
    }

    // MARK: - Content

    private func detailContent(_ details: RoomDetails) -> some View {
        Form {
            #if os(macOS)
                Section {
                    headerSection(details)
                        .frame(maxWidth: .infinity)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            #else
                detailsSection(details)
            #endif
            if isEditing, isSpace {
                spaceAccessSections(details)
            }
            if !isEditing {
                InspectorAboutSection(details: details, listsAddresses: !canEditCanonicalAlias)
            }
            if !isEditing, canEditCanonicalAlias {
                InspectorAliasSection(viewModel: viewModel)
            }
            if context == .room, !details.pinnedEventIds.isEmpty, !isEditing {
                InspectorPinnedSection(
                    details: details,
                    onPinnedMessageTap: onPinnedMessageTap
                )
            }
            if !isEditing {
                InspectorFooterSection(roomId: details.id)
            }
        }
        .formStyle(.grouped)
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if isEditing { Button("Cancel") { isEditing = false } }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isEditing {
                    Button("Done") { save(details) }
                } else if viewModel.canEditRoomDetails {
                    Button("Edit") { enterEditMode(details) }
                }
            }
        }
        #endif
    }

    private func detailsSection(_ details: RoomDetails) -> some View {
        Section {
            if isEditing {
                editingFields(details)
                if canEditAvatar {
                    Button("Change Picture") { showImagePicker = true }
                    if details.avatarURL != nil {
                        Button("Remove Picture", role: .destructive) {
                            confirmingPictureRemoval = true
                        }
                    }
                }
            } else {
                LabeledContent("Name", value: details.name)
                if let topic = details.topic, !topic.isEmpty { LabeledContent("Topic", value: topic) }
            }
            LabeledContent("Encryption", value: details.isEncrypted ? "On" : "Off")
            LabeledContent("Visibility", value: details.isPublic ? "Public" : "Private")
            ShareLink(item: shareURL(for: details), preview: SharePreview(details.name)) {
                Label("Share \(entityName)", systemImage: "square.and.arrow.up")
            }
            .help("Share \(entityName)")
        }
    }

    // MARK: - Header Section

    private func headerSection(_ details: RoomDetails) -> some View {
        VStack(spacing: UIArea.info.gap(12)) {
            AvatarView(
                name: details.name, mxcURL: details.avatarURL, size: UIArea.info.size(68),
                shape: isSpace ? AnyShape(.rect(cornerRadius: Radius.extraLarge, style: .continuous)) : AnyShape(.circle)
            )
            if isEditing {
                if canEditAvatar {
                    HStack {
                        Button("Change Picture") { showImagePicker = true }
                        if details.avatarURL != nil {
                            Button("Remove", role: .destructive) {
                                confirmingPictureRemoval = true
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                }
                VStack(spacing: UIArea.info.gap(8)) { editingFields(details) }
                HStack {
                    Button("Cancel", role: .cancel) { isEditing = false }
                        .buttonStyle(.bordered)
                        .keyboardShortcut(.cancelAction)
                    Button("Save") { save(details) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
                .buttonBorderShape(.capsule)
            } else {
                VStack(spacing: UIArea.info.gap(4)) {
                    Text(details.name)
                        .font(.title2)
                        .bold()
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                    statusLine(details)
                    if let topic = details.topic, !topic.isEmpty {
                        Text(topic)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(4)
                            .textSelection(.enabled)
                            .padding(.top, UIArea.info.gap(4))
                    }
                }
                quickActions(details)
            }
        }
        .padding(.vertical, UIArea.info.gap(8))
    }

    /// Whether the conversation is private and protected, at a glance.
    private func statusLine(_ details: RoomDetails) -> some View {
        HStack(spacing: UIArea.info.gap(10)) {
            if !isSpace {
                Label(
                    details.isEncrypted ? "Encrypted" : "Not Encrypted",
                    systemImage: details.isEncrypted ? "lock.fill" : "lock.open.fill"
                )
                .foregroundStyle(details.isEncrypted ? .green : .orange)
            }
            Label(details.isPublic ? "Public" : "Private", systemImage: details.isPublic ? "globe" : "eye.slash")
                .foregroundStyle(.secondary)
        }
        .font(.caption.weight(.medium))
        .labelStyle(.titleAndIcon)
    }

    private func quickActions(_ details: RoomDetails) -> some View {
        HStack(spacing: UIArea.info.gap(8)) {
            if let onShowMembers {
                InspectorAction(title: "Members", symbol: "person.2", action: onShowMembers)
            }
            if !isSpace, let appActions {
                InspectorAction(title: "Threads", symbol: "bubble.left.and.text.bubble.right") { appActions.roomPanel = .threads }
                InspectorAction(title: "Media", symbol: "photo.on.rectangle") { appActions.roomPanel = .media }
            }
            if viewModel.canEditRoomDetails {
                InspectorAction(title: "Edit", symbol: "pencil") { enterEditMode(details) }
            }
            ShareLink(item: shareURL(for: details), preview: SharePreview(details.name)) {
                InspectorActionLabel(title: "Share", symbol: "square.and.arrow.up")
            }
            .buttonStyle(.plain)
            .help("Share \(entityName)")
        }
    }

    // MARK: - Editing Fields

    private func editingFields(_ details: RoomDetails) -> some View {
        Group {
            // Name field
            if canEditName {
                TextField("Name", text: $editName)
                    .multilineTextAlignment(.center)
                    .sheetField()
            } else {
                Text(details.name)
                    .font(.title3)
                    .bold()
            }

            // Topic field
            if canEditTopic {
                TextField("Topic", text: $editTopic, axis: .vertical)
                    .lineLimit(2...4)
                    .multilineTextAlignment(.center)
                    .sheetField()
            } else if let topic = details.topic, !topic.isEmpty {
                Text(topic)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
        }
    }

    // MARK: - Edit Mode

    private func shareURL(for details: RoomDetails) -> URL {
        RoomSummary.matrixToURL(alias: details.canonicalAlias, id: details.id,
                                via: RoomSummary.server(ofUser: matrixService.userId()))
    }

    private func enterEditMode(_ details: RoomDetails) {
        editName = details.name
        editTopic = details.topic ?? ""
        editJoinRule = details.joinRule ?? "invite"
        editIsPublic = nil
        if isSpace { Task { await viewModel.loadDirectoryVisibility() } }
        editHistoryVisibility = details.historyVisibility ?? "shared"
        isEditing = true
    }

    // MARK: - Save

    private func save(_ details: RoomDetails) {
        let trimmedName = editName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTopic = editTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameChanged = canEditName && !trimmedName.isEmpty && trimmedName != details.name
        let topicChanged = canEditTopic && trimmedTopic != (details.topic ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let joinRuleChanged =
            isSpace && canEditJoinRules && editJoinRule != (details.joinRule ?? "invite")
        let visibilityChanged = isSpace && canEditVisibility && editIsPublic != nil && editIsPublic != viewModel.isInDirectory
        let historyChanged =
            isSpace && canEditHistoryVisibility
            && editHistoryVisibility != (details.historyVisibility ?? "shared")

        guard
            nameChanged || topicChanged || joinRuleChanged
                || visibilityChanged || historyChanged
        else {
            isEditing = false
            return
        }

        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                if nameChanged {
                    try await viewModel.setRoomName(trimmedName)
                }
                if topicChanged {
                    try await viewModel.setRoomTopic(trimmedTopic)
                }
                if joinRuleChanged {
                    try await viewModel.updateJoinRule(editJoinRule)
                }
                if visibilityChanged, let editIsPublic {
                    try await viewModel.updateRoomVisibility(isPublic: editIsPublic)
                }
                if historyChanged {
                    try await viewModel.updateHistoryVisibility(editHistoryVisibility)
                }
                isEditing = false
            } catch {
                // What was typed stays, to try again or to cancel.
                saveFailure = error.readableDescription
            }
        }
    }

    // MARK: - Image Handling

    private func handleImageSelection(_ result: Result<[URL], Error>) {
        performUpdate {
            guard let url = try result.get().first else { return }
            let payload = try await AvatarUpload.load(url)
            try await viewModel.uploadRoomAvatar(mimeType: payload.mimeType, data: payload.data)
        }
    }

    // MARK: - Space Access Sections

    @ViewBuilder
    private func spaceAccessSections(_ details: RoomDetails) -> some View {
        // Join Rule
        Section {
            if canEditJoinRules {
                VStack(alignment: .leading, spacing: UIArea.info.gap(8)) {
                    Picker("Join Rule", selection: $editJoinRule) {
                        Label("Anyone Can Join", systemImage: "globe").tag("public")
                        Label("Invite Only", systemImage: "envelope").tag("invite")
                        Label("Request to Join", systemImage: "hand.raised").tag("knock")
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)

                    Text(RoomAccessLabels.joinRuleDescription(editJoinRule, entityName: entityName))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, UIArea.info.gap(24))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            } else {
                SecurityStatusRow(
                    icon: RoomAccessLabels.joinRuleIcon(details.joinRule),
                    color: .secondary,
                    title: RoomAccessLabels.joinRuleLabel(details.joinRule),
                    detail: RoomAccessLabels.joinRuleDescription(details.joinRule, entityName: entityName)
                )
                .padding(.vertical, 2)
            }
        } header: {
            Label("Who Can Join", systemImage: "door.left.hand.open")
                .foregroundStyle(.secondary)
        }

        // Directory Visibility
        let listed = editIsPublic ?? viewModel.isInDirectory
        Section {
            if canEditVisibility {
                Toggle(isOn: Binding(get: { listed ?? false }, set: { editIsPublic = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Listed in Public Rooms Directory")

                        Text(
                            listed == nil ? "Not known right now." : listed == true
                                ? "This \(entityName) appears in the public directory."
                                : "This \(entityName) is hidden from the public directory."
                        )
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
                    detail: listed == nil ? "Not known right now." : listed == true
                        ? "This \(entityName) appears in the public directory."
                        : "This \(entityName) is hidden from the public directory."
                )
                .padding(.vertical, 2)
            }
        } header: {
            Label("Public Directory Visibility", systemImage: "globe")
                .foregroundStyle(.secondary)
        }

        // History Visibility
        Section {
            if canEditHistoryVisibility {
                VStack(alignment: .leading, spacing: UIArea.info.gap(8)) {
                    Picker("History Visibility", selection: $editHistoryVisibility) {
                        Label("Since Joined", systemImage: "person.badge.key").tag("joined")
                        Label("Since Invited", systemImage: "envelope").tag("invited")
                        Label("Full History", systemImage: "person.2").tag("shared")
                        Label("Anyone (World Readable)", systemImage: "globe").tag("world_readable")
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)

                    Text(RoomAccessLabels.historyDescription(editHistoryVisibility))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, UIArea.info.gap(24))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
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
        }
    }

    private func performUpdate(_ action: @escaping () async throws -> Void) {
        isSaving = true
        Task {
            defer { isSaving = false }
            do { try await action() }
            catch { saveFailure = error.readableDescription }
        }
    }
}

// MARK: - About Section

private struct InspectorAboutSection: View {
    let details: RoomDetails
    /// Off where a section of its own lists and edits them.
    let listsAddresses: Bool

    var body: some View {
        Section("About") {
            InspectorInfoRow(label: "Members", value: "\(details.memberCount)")
            if listsAddresses {
                if let alias = details.canonicalAlias {
                    InspectorInfoRow(label: "Address", value: alias, isCopyable: true)
                }
                ForEach(Array(Set(details.alternativeAliases).subtracting([details.canonicalAlias ?? ""])).sorted(), id: \.self) { alias in
                    InspectorInfoRow(label: "Other Address", value: alias, isCopyable: true)
                }
            }
        }
    }
}

// MARK: - Alias Management Section

/// Displays and manages room aliases (canonical and alternative) for users
/// with `canEditCanonicalAlias` permission.
private struct InspectorAliasSection: View {
    let viewModel: TimelineInspectorViewModel

    @State private var isAddingAlias = false
    @State private var newAliasLocalPart = ""
    @State private var aliasError: String?
    @State private var publishedAliases: Set<String> = []
    @State private var removedAliases: Set<String> = []
    @State private var isProcessing = false

    private var details: RoomDetails? { viewModel.details }
    private var canonicalAlias: String? { details?.canonicalAlias }
    private var altAliases: [String] { details?.alternativeAliases ?? [] }

    /// All aliases (canonical first, then alternatives) for display.
    private var allAliases: [String] {
        var result: [String] = []
        if let canonical = canonicalAlias {
            result.append(canonical)
        }
        // A server may list the main address among the others too.
        result.append(contentsOf: altAliases.filter { !result.contains($0) })
        var seen = Set<String>()
        return result.filter { seen.insert($0).inserted }
    }

    var body: some View {
        Section {
            if allAliases.isEmpty {
                Text("No addresses yet")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            } else {
                ForEach(Array(allAliases.enumerated()), id: \.element) { index, alias in
                    aliasRow(alias)
                }
            }

            if isAddingAlias {
                addAliasField
            }
            if let error = aliasError {
                Text(error)
                    .foregroundStyle(.red)
            }
        } header: {
            HStack {
                Text("Addresses")

                Spacer()

                if !isAddingAlias {
                    Button {
                        isAddingAlias = true
                        newAliasLocalPart = ""
                        aliasError = nil
                    } label: {
                        Image(systemName: "plus")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Add an address")
                    .accessibilityLabel("Add an address")
                }
            }
        }
        .disabled(isProcessing)
    }

    // MARK: - Alias Row

    private func aliasRow(_ alias: String) -> some View {
        HStack(spacing: UIArea.info.gap(6)) {
            if alias == canonicalAlias {
                Image(systemName: "star.fill")
                    .foregroundStyle(.yellow)
                    .help("Primary alias")
            } else {
                Image(systemName: "star.fill")
                    .hidden()
            }

            Text(alias)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            Spacer()
        }
        .contextMenu {
            if alias != canonicalAlias {
                Button("Set as Primary", systemImage: "star") {
                    setAsPrimary(alias)
                }
            }
            Button("Remove", systemImage: "trash", role: .destructive) {
                removeAlias(alias)
            }
        }
    }

    // MARK: - Add Alias Field

    private var addAliasField: some View {
        VStack(alignment: .leading, spacing: UIArea.info.gap(4)) {
            HStack(spacing: UIArea.info.gap(4)) {
                Text("#")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)

                TextField("localpart", text: $newAliasLocalPart)
                    .sheetField()
                    .onSubmit { addAlias() }

                if let homeserver = viewModel.homeserver {
                    Text(":\(homeserver)")
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: UIArea.info.gap(6)) {
                Button("Cancel") {
                    isAddingAlias = false
                    aliasError = nil
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Add") {
                    addAlias()
                }
                .buttonStyle(.borderedProminent)
                .disabled(newAliasLocalPart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .buttonBorderShape(.capsule)

        }
    }

    // MARK: - Actions

    private func addAlias() {
        let localPart = newAliasLocalPart.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !localPart.isEmpty else { return }
        guard let homeserver = viewModel.homeserver else {
            aliasError = "Unable to determine homeserver."
            return
        }

        let fullAlias = "#\(localPart):\(homeserver)"
        isProcessing = true
        aliasError = nil

        Task {
            defer { isProcessing = false }
            do {
                if !publishedAliases.contains(fullAlias) {
                    let available = try await viewModel.isRoomAliasAvailable(fullAlias)
                    guard available else {
                        aliasError = "Alias is already in use."
                        return
                    }
                    guard try await viewModel.publishRoomAlias(fullAlias) else {
                        aliasError = "Unable to publish address."
                        return
                    }
                    publishedAliases.insert(fullAlias)
                    removedAliases.remove(fullAlias)
                }

                // Add to the canonical alias state event.
                if canonicalAlias == nil {
                    // No canonical alias yet -- set this as the primary.
                    try await viewModel.updateCanonicalAlias(fullAlias, altAliases: altAliases)
                } else {
                    // Append as an alternative alias.
                    var updatedAlt = altAliases
                    updatedAlt.append(fullAlias)
                    try await viewModel.updateCanonicalAlias(canonicalAlias, altAliases: updatedAlt)
                }

                isAddingAlias = false
                newAliasLocalPart = ""
            } catch {
                aliasError = error.readableDescription
            }
        }
    }

    private func setAsPrimary(_ alias: String) {
        isProcessing = true
        aliasError = nil
        Task {
            defer { isProcessing = false }
            // Build the new alt aliases list: old canonical (if any) + remaining alts,
            // excluding the alias being promoted.
            var newAlt = altAliases.filter { $0 != alias }
            if let oldCanonical = canonicalAlias, !newAlt.contains(oldCanonical) {
                newAlt.insert(oldCanonical, at: 0)
            }
            do {
                try await viewModel.updateCanonicalAlias(alias, altAliases: newAlt)
            } catch {
                aliasError = error.readableDescription
            }
        }
    }

    private func removeAlias(_ alias: String) {
        isProcessing = true
        aliasError = nil
        Task {
            defer { isProcessing = false }
            do {
                if !removedAliases.contains(alias) {
                    guard try await viewModel.removeRoomAlias(alias) else {
                        aliasError = "Unable to remove address."
                        return
                    }
                    removedAliases.insert(alias)
                    publishedAliases.remove(alias)
                }
                let remaining = altAliases.filter { $0 != alias }
                if alias == canonicalAlias {
                    try await viewModel.updateCanonicalAlias(remaining.first, altAliases: Array(remaining.dropFirst()))
                } else {
                    try await viewModel.updateCanonicalAlias(canonicalAlias, altAliases: remaining)
                }
            } catch {
                aliasError = error.readableDescription
            }
        }
    }
}

// MARK: - Pinned Section

private struct InspectorPinnedSection: View {
    let details: RoomDetails
    var onPinnedMessageTap: ((String) -> Void)?

    var body: some View {
        Section {
            PinnedMessagesView(
                roomId: details.id,
                scrollable: false,
                onSelectMessage: onPinnedMessageTap
            )
            .padding(.vertical, 2)
        } header: {
            HStack {
                Text("Pinned")
                Spacer()
                Text(details.pinnedEventIds.count, format: .number)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Footer Section

private struct InspectorFooterSection: View {
    let roomId: String

    var body: some View {
        InspectorInfoRow(label: "Room ID", value: roomId, isCopyable: true)
    }
}

// MARK: - Shared Components

/// A large target with its name under it, in the row of things to do.
struct InspectorAction: View {
    let title: LocalizedStringKey
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { InspectorActionLabel(title: title, symbol: symbol) }
            .buttonStyle(.plain)
    }
}

struct InspectorActionLabel: View {
    let title: LocalizedStringKey
    let symbol: String

    var body: some View {
        VStack(spacing: UIArea.info.gap(4)) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(height: UIArea.info.size(22))
            Text(title)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, UIArea.info.gap(8))
        .background(.fill.tertiary, in: .rect(cornerRadius: Radius.medium, style: .continuous))
        .contentShape(.rect(cornerRadius: Radius.medium, style: .continuous))
    }
}

/// One fact: beside its label when short, under it when it is an ID.
struct InspectorInfoRow: View {
    let label: String
    let value: String
    /// Offers a button that copies the value: for IDs too long to show.
    var isCopyable = false
    @State private var didCopy = false

    var body: some View {
        if isCopyable {
            HStack(alignment: .center, spacing: UIArea.info.gap(8)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(value)
                        .font(.callout)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        // An ID tells itself apart at both ends.
                        .truncationMode(.middle)
                        .help(value)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Button("Copy \(label)", systemImage: didCopy ? "checkmark" : "doc.on.doc", action: copy)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .contentTransition(.symbolEffect(.replace))
                    .help("Copy \(label)")
            }
        } else {
            LabeledContent(label) {
                Text(value)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
        }
    }

    private func copy() {
        PlatformActions.copy(value)
        didCopy = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopy = false
        }
    }
}

#Preview("Room") {
    InspectorGeneralTab(viewModel: .preview())
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}

#Preview("Room (Admin)") {
    InspectorGeneralTab(viewModel: .preview(asAdmin: true))
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}

#Preview("Direct") {
    InspectorGeneralTab(viewModel: .preview(isDirect: true))
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}

#Preview("Space") {
    InspectorGeneralTab(viewModel: .preview(context: .space), context: .space)
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}

#Preview("Space (Admin)") {
    InspectorGeneralTab(viewModel: .preview(context: .space, asAdmin: true), context: .space)
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}
