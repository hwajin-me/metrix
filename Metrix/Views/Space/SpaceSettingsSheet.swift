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

/// A sheet for editing the settings of a space (name, topic, avatar,
/// join rules, visibility, and history visibility).
///
/// Only presented when the current user has admin privileges in the space.
/// Changes are saved individually as each field is committed, matching the
/// behavior of the existing room security settings.
struct SpaceSettingsSheet: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @State private var saveFailure: String?
    @Environment(\.dismiss) private var dismiss

    let spaceId: String
    let initialDetails: RoomDetails

    @State private var name: String
    @State private var topic: String
    @State private var savedName: String
    @State private var savedTopic: String
    @State private var joinRule: String
    /// Whether the directory lists it; `nil` until the server has said.
    @State private var isPublic: Bool?
    @State private var historyVisibility: String
    @State private var isSaving = false
    /// Closed by the user: a failure is told in the window, not here.
    @State private var isClosing = false
    @State private var showImagePicker = false
    @State private var showIconPicker = false
    @State private var notificationMode: RoomNotificationMode?
    @State private var isLoadingNotificationMode = true

    init(spaceId: String, details: RoomDetails) {
        self.spaceId = spaceId
        self.initialDetails = details
        _name = State(initialValue: details.name)
        _topic = State(initialValue: details.topic ?? "")
        _savedName = State(initialValue: details.name)
        _savedTopic = State(initialValue: details.topic ?? "")
        _joinRule = State(initialValue: details.joinRule ?? "invite")
        _historyVisibility = State(initialValue: details.historyVisibility ?? "shared")
    }

    var body: some View {
        SheetStack(title: "Space Settings", cancelTitle: "Done", onCancel: close) {
            settingsForm
                .disabled(isSaving)
        }
        .sheetFrame(width: 500, height: 620)
        .alert("Couldn't Save", isPresented: Binding(get: { saveFailure != nil }, set: { if !$0 { saveFailure = nil } })) {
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
        .task { isPublic = try? await matrixService.isRoomInDirectory(roomId: spaceId) }
        .task {
            notificationMode = try? await matrixService.getRoomNotificationMode(roomId: spaceId)
            isLoadingNotificationMode = false
        }
    }

    // MARK: - Form

    private var settingsForm: some View {
        Form {
            Section {
                avatarSection
                identitySection
            }

            Section("Access") {
                accessSection
                visibilitySection
                historySection
            }

            // Notifications for a space cover every room inside it, which is
            // the setting people look for first and the reason this sheet
            // exists rather than being a rename dialog.
            SpaceNotificationSection(
                spaceId: spaceId,
                notificationMode: $notificationMode,
                isLoading: $isLoadingNotificationMode
            )
            AlertChoiceSection(target: .space(spaceId))
        }
        .formStyle(.grouped)
    }

    // MARK: - Identity

    private var identitySection: some View {
        Group {
            TextField("Space Name", text: $name)
                .onSubmit { saveName() }

            TextField("Topic", text: $topic, axis: .vertical)
                .lineLimit(3...6)
                .onSubmit { saveTopic() }
        }
    }

    // MARK: - Access (Join Rule)

    private var accessSection: some View {
        Picker("Who Can Join", selection: saving($joinRule) { try await matrixService.updateJoinRule(roomId: spaceId, rule: $0) }) {
            Label("Anyone Can Join", systemImage: "globe").tag("public")
            Label("Invite Only", systemImage: "envelope").tag("invite")
            Label("Request to Join", systemImage: "hand.raised").tag("knock")
        }
    }

    // MARK: - Visibility

    private var visibilitySection: some View {
        Toggle(isOn: Binding(get: { isPublic ?? false }, set: { listed in
            saving($isPublic) { _ in try await matrixService.updateRoomVisibility(roomId: spaceId, isPublic: listed) }
                .wrappedValue = listed
        })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Listed in Public Rooms Directory")
                Text(isPublic == nil ? "Not known right now." : isPublic == true
                     ? "This space appears in the public directory."
                     : "This space is hidden from the public directory.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(isPublic == nil)
    }

    // MARK: - History Visibility

    private var historySection: some View {
        Picker("Who Can Read History", selection: saving($historyVisibility) {
            try await matrixService.updateHistoryVisibility(roomId: spaceId, visibility: $0)
        }) {
            Label("Since Joined", systemImage: "person.badge.key").tag("joined")
            Label("Since Invited", systemImage: "envelope").tag("invited")
            Label("Full History", systemImage: "person.2").tag("shared")
            Label("Anyone", systemImage: "globe").tag("world_readable")
        }
    }

    // MARK: - Avatar

    /// As the space has it now: a new picture shows once it is synced.
    private var avatarURL: String? {
        guard let space = matrixService.spaces.first(where: { $0.id == spaceId }) else { return initialDetails.avatarURL }
        return space.avatarURL
    }

    private var avatarSection: some View {
        HStack {
            AvatarView(
                name: name,
                mxcURL: avatarURL,
                size: UIArea.spaces.size(64),
                shape: AnyShape(.rect(cornerRadius: Radius.large, style: .continuous)), symbol: "square.grid.2x2.fill"
            )

            Spacer()

            Menu("Change Picture") {
                Button("Choose Image\u{2026}", systemImage: "photo") { showImagePicker = true }
                Button("Choose Icon\u{2026}", systemImage: "square.grid.2x2") { showIconPicker = true }
                if avatarURL != nil {
                    Button("Remove Picture", systemImage: "trash", role: .destructive, action: removeAvatar)
                }
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .fixedSize()
            .sheet(isPresented: $showIconPicker) {
                SpaceIconPicker { data in
                    performUpdate {
                        try await matrixService.uploadRoomAvatar(roomId: spaceId, mimeType: "image/png", data: data)
                    }
                }
            }
        }
    }

    // MARK: - Save Actions

    /// Also saves what was typed but not confirmed with Return.
    private func close() {
        isClosing = true
        saveName()
        saveTopic()
        dismiss()
    }

    private func saveName() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != savedName else { return }
        performUpdate {
            try await matrixService.setRoomName(roomId: spaceId, name: trimmed)
            savedName = trimmed
        }
    }

    private func saveTopic() {
        let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != savedTopic else { return }
        performUpdate {
            try await matrixService.setRoomTopic(roomId: spaceId, topic: trimmed)
            savedTopic = trimmed
        }
    }

    /// Saves a choice as it is made, and takes it back if that fails.
    private func saving<Value>(
        _ value: Binding<Value>, _ save: @escaping (Value) async throws -> Void
    ) -> Binding<Value> {
        Binding(get: { value.wrappedValue }, set: { new in
            let old = value.wrappedValue
            value.wrappedValue = new
            performUpdate {
                do { try await save(new) } catch {
                    value.wrappedValue = old
                    throw error
                }
            }
        })
    }

    private func removeAvatar() {
        performUpdate { try await matrixService.removeRoomAvatar(roomId: spaceId) }
    }

    private func handleImageSelection(_ result: Result<[URL], Error>) {
        performUpdate {
            guard let url = try result.get().first else { return }
            let payload = try await AvatarUpload.load(url)
            try await matrixService.uploadRoomAvatar(roomId: spaceId, mimeType: payload.mimeType, data: payload.data)
        }
    }

    private func performUpdate(_ action: @escaping () async throws -> Void) {
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await action()
            } catch {
                if isClosing {
                    errorReporter.report(.roomSettingsFailed(error.readableDescription))
                } else {
                    saveFailure = error.readableDescription
                }
            }
        }
    }

}

// MARK: - Previews

#Preview {
    SpaceSettingsSheet(
        spaceId: "!space-work:matrix.org",
        details: RoomDetails(
            id: "!space-work:matrix.org",
            name: "Work",
            topic: "Work-related rooms and discussions",
            isPublic: false,
            canonicalAlias: "#work:matrix.org",
            memberCount: 48,
            members: [],
            joinRule: "invite",
            historyVisibility: "shared"
        )
    )
    .environment(\.matrixService, PreviewMatrixService())
}
