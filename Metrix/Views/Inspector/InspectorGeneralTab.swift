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

    @State private var isEditing = false
    @State private var editName = ""
    @State private var editTopic = ""
    @State private var editJoinRule = "invite"
    @State private var editIsPublic = false
    @State private var editHistoryVisibility = "shared"
    @State private var isSaving = false
    @State private var saveFailure: String?
    @State private var showImagePicker = false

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
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .disabled(isSaving)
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
            allowedContentTypes: [.png, .jpeg, .gif],
            allowsMultipleSelection: false
        ) { result in
            handleImageSelection(result)
        }
    }

    // MARK: - Content

    private func detailContent(_ details: RoomDetails) -> some View {
        Form {
            #if os(macOS)
                Section { headerSection(details) }
            #else
                detailsSection(details)
            #endif
            if isEditing, isSpace {
                spaceAccessSections(details)
            }
            if !isEditing {
                InspectorAboutSection(details: details)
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
    }

    private func detailsSection(_ details: RoomDetails) -> some View {
        Section {
            if isEditing {
                editingFields(details)
                if canEditAvatar {
                    Button("Change Picture") { showImagePicker = true }
                    if details.avatarURL != nil {
                        Button("Remove Picture", role: .destructive) {
                            performUpdate { try await viewModel.removeRoomAvatar() }
                        }
                    }
                }
            } else {
                LabeledContent("Name", value: details.name)
                if let topic = details.topic, !topic.isEmpty { LabeledContent("Topic", value: topic) }
            }
            LabeledContent("Encryption", value: details.isEncrypted ? "On" : "Off")
            LabeledContent("Visibility", value: details.isPublic ? "Public" : "Private")
            ShareLink(item: matrixToURL(for: details), preview: SharePreview(details.name)) {
                Label("Share \(entityName)", systemImage: "square.and.arrow.up")
            }
            .help("Share \(entityName)")
        }
    }

    // MARK: - Header Section

    private func headerSection(_ details: RoomDetails) -> some View {
        VStack(spacing: 6) {
            AvatarView(name: details.name, mxcURL: details.avatarURL, size: 80)
            if isEditing, canEditAvatar {
                Button("Change Picture") { showImagePicker = true }.help("Change avatar")
                if details.avatarURL != nil {
                    Button("Remove Picture", role: .destructive) {
                        performUpdate { try await viewModel.removeRoomAvatar() }
                    }.help("Remove avatar")
                }
            }

            if isEditing {
                editingFields(details)
            } else {
                readOnlyFields(details)
            }

            statusTiles(details)
        }
        .overlay(alignment: .topTrailing) {
            if !isEditing {
                ShareLink(
                    item: matrixToURL(for: details),
                    preview: SharePreview(details.name)
                ) {
                    Image(systemName: "square.and.arrow.up")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Share \(entityName)")
            }
        }
    }

    // MARK: - Read-Only Fields

    private func readOnlyFields(_ details: RoomDetails) -> some View {
        Group {
            Text(details.name)
                .font(.title3)
                .bold()

            // A readable address only: a bridge's is a row of digits, which
            // says nothing here and is under Info in full.
            if let alias = details.canonicalAlias, alias.count <= 40 {
                Text(alias)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            if let topic = details.topic, !topic.isEmpty {
                Text(topic)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
        }
    }

    // MARK: - Editing Fields

    private func editingFields(_ details: RoomDetails) -> some View {
        Group {
            // Name field
            if canEditName {
                TextField("Name", text: $editName)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.center)
            } else {
                Text(details.name)
                    .font(.title3)
                    .bold()
            }

            // Topic field
            if canEditTopic {
                TextField("Topic", text: $editTopic, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                    .multilineTextAlignment(.center)
            } else if let topic = details.topic, !topic.isEmpty {
                Text(topic)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
        }
    }

    // MARK: - Share URL

    /// Builds a `https://matrix.to` URL for the room or space, preferring the
    /// canonical alias (human-readable) and falling back to the room ID.
    private func matrixToURL(for details: RoomDetails) -> URL {
        let identifier = details.canonicalAlias ?? details.id
        let encoded = identifier.addingPercentEncoding(
            withAllowedCharacters: .urlFragmentAllowed
        )!
        return URL(string: "https://matrix.to/#/\(encoded)")!
    }

    // MARK: - Status Tiles

    private func statusTiles(_ details: RoomDetails) -> some View {
        Group {
            LabeledContent("Encryption", value: details.isEncrypted ? "On" : "Off")
            LabeledContent("Visibility", value: details.isPublic ? "Public" : "Private")
        }
    }

    // MARK: - Edit Mode

    private func enterEditMode(_ details: RoomDetails) {
        editName = details.name
        editTopic = details.topic ?? ""
        editJoinRule = details.joinRule ?? "invite"
        editIsPublic = details.isPublic
        editHistoryVisibility = details.historyVisibility ?? "shared"
        isEditing = true
    }

    // MARK: - Save

    private func save(_ details: RoomDetails) {
        let trimmedName = editName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTopic = editTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameChanged = canEditName && !trimmedName.isEmpty && trimmedName != details.name
        let topicChanged = canEditTopic && trimmedTopic != (details.topic ?? "")
        let joinRuleChanged =
            isSpace && canEditJoinRules && editJoinRule != (details.joinRule ?? "invite")
        let visibilityChanged = isSpace && canEditVisibility && editIsPublic != details.isPublic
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
                if visibilityChanged {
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
        guard case .success(let urls) = result, let url = urls.first else { return }
        guard url.startAccessingSecurityScopedResource() else { return }
        defer { url.stopAccessingSecurityScopedResource() }
        guard let data = try? Data(contentsOf: url) else { return }
        let ext = url.pathExtension.lowercased()
        let mimeType: String =
            switch ext {
            case "png": "image/png"
            case "gif": "image/gif"
            default: "image/jpeg"
            }
        performUpdate { try await viewModel.uploadRoomAvatar(mimeType: mimeType, data: data) }
    }

    // MARK: - Space Access Sections

    @ViewBuilder
    private func spaceAccessSections(_ details: RoomDetails) -> some View {
        // Join Rule
        Section {
            if canEditJoinRules {
                VStack(alignment: .leading, spacing: 8) {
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
                        .padding(.leading, 24)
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
        Section {
            if canEditVisibility {
                Toggle(isOn: $editIsPublic) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Listed in Public Rooms Directory")

                        Text(
                            editIsPublic
                                ? "This \(entityName) appears in the public directory."
                                : "This \(entityName) is hidden from the public directory."
                        )
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 2)
            } else {
                SecurityStatusRow(
                    icon: details.isPublic ? "globe" : "eye.slash",
                    color: details.isPublic ? .blue : .secondary,
                    title: details.isPublic ? "Public Rooms Directory" : "Private",
                    detail: details.isPublic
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
                VStack(alignment: .leading, spacing: 8) {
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
                        .padding(.leading, 24)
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
            try? await action()
        }
    }
}

// MARK: - About Section

private struct InspectorAboutSection: View {
    let details: RoomDetails

    var body: some View {
        Section {
            InspectorInfoRow(label: "Members", value: "\(details.memberCount)")

            if let alias = details.canonicalAlias {
                InspectorInfoRow(label: "Alias", value: alias, isCopyable: true)
            }

            ForEach(details.alternativeAliases, id: \.self) { alias in
                InspectorInfoRow(label: "Address", value: alias, isCopyable: true)
            }
        } header: {
            Label("Info", systemImage: "info.circle")
                .foregroundStyle(.secondary)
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
        result.append(contentsOf: altAliases)
        return result
    }

    var body: some View {
        Section {
            if allAliases.isEmpty {
                Text("No aliases configured")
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
        } header: {
            HStack {
                Label("Aliases", systemImage: "number")
                    .foregroundStyle(.secondary)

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
                    .help("Add alias")
                }
            }
        }
        .disabled(isProcessing)
    }

    // MARK: - Alias Row

    private func aliasRow(_ alias: String) -> some View {
        HStack(spacing: 6) {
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
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("#")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)

                TextField("localpart", text: $newAliasLocalPart)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addAlias() }

                if let homeserver = viewModel.homeserver {
                    Text(":\(homeserver)")
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 6) {
                Button("Cancel") {
                    isAddingAlias = false
                    aliasError = nil
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Spacer()

                Button("Add") {
                    addAlias()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(newAliasLocalPart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let error = aliasError {
                Text(error)
                    .foregroundStyle(.red)
            }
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
                // Check availability first.
                let available = try await viewModel.isRoomAliasAvailable(fullAlias)
                guard available else {
                    aliasError = "Alias is already in use."
                    return
                }

                // Publish the alias in the public rooms directory.
                try await viewModel.publishRoomAlias(fullAlias)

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
        Task {
            defer { isProcessing = false }
            // Build the new alt aliases list: old canonical (if any) + remaining alts,
            // excluding the alias being promoted.
            var newAlt = altAliases.filter { $0 != alias }
            if let oldCanonical = canonicalAlias {
                newAlt.insert(oldCanonical, at: 0)
            }
            try? await viewModel.updateCanonicalAlias(alias, altAliases: newAlt)
        }
    }

    private func removeAlias(_ alias: String) {
        isProcessing = true
        Task {
            defer { isProcessing = false }
            // Unpublish from the public rooms directory.
            _ = try? await viewModel.removeRoomAlias(alias)

            // Update the canonical alias state event.
            if alias == canonicalAlias {
                // Removing the canonical -- promote the first alt, or clear.
                let newCanonical = altAliases.first
                let newAlt = Array(altAliases.dropFirst())
                try? await viewModel.updateCanonicalAlias(newCanonical, altAliases: newAlt)
            } else {
                // Removing an alternative alias.
                let newAlt = altAliases.filter { $0 != alias }
                try? await viewModel.updateCanonicalAlias(canonicalAlias, altAliases: newAlt)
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
            Label("Pinned (\(details.pinnedEventIds.count))", systemImage: "pin.fill")
                .foregroundStyle(.secondary)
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

/// A compact tile showing an icon, category title, and status value.
struct InspectorTile: View {
    let icon: String
    let title: String
    let status: String
    let color: Color

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(color)

            Text(title)
                .foregroundStyle(.secondary)

            Text(status)
                .bold()
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(color.opacity(0.08), in: .rect(cornerRadius: 8))
    }
}

/// A labeled value with optional copy feedback.
struct InspectorInfoRow: View {
    let label: String
    let value: String
    /// Offers a button that copies the value: for IDs too long to show.
    var isCopyable = false
    @State private var didCopy = false

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                Text(value)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    // An ID tells itself apart at both ends.
                    .truncationMode(.middle)
                    .help(value)
                if isCopyable {
                    Button("Copy \(label)", systemImage: didCopy ? "checkmark" : "doc.on.doc") {
                        PlatformActions.copy(value)
                        didCopy = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            didCopy = false
                        }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Copy \(label)")
                }
            }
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
