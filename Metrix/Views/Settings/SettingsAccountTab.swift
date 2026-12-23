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
import ImageIO
#if os(iOS)
import PhotosUI
#endif

/// The Account tab of the Settings window, displaying the user's profile avatar,
/// display name, user ID, account info, and logout/cache actions.
struct SettingsAccountTab: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter

    @State private var displayName = ""
    @State private var savedDisplayName = ""
    @State private var avatarURL: String?
    @State private var isEditingDisplayName = false
    @State private var editedDisplayName = ""
    @State private var showImagePicker = false
    @State private var confirmingRemoval = false
    @State private var updatingAvatar = false
    #if os(iOS)
    @State private var photoItem: PhotosPickerItem?
    @State private var showPhotos = false
    #endif
    @State private var showLogoutConfirmation = false
    @State private var showClearCacheConfirmation = false
    @State private var profileURL: URL?
    @State private var deactivateURL: URL?

    private var userId: String? { matrixService.userId() }

    private var localpart: String {
        guard let userId else { return "?" }
        let name = userId.hasPrefix("@") ? userId.dropFirst() : userId[...]
        return String(name.split(separator: ":", maxSplits: 1).first ?? name)
    }

    private var resolvedDisplayName: String {
        displayName.isEmpty ? localpart : displayName
    }

    /// Links out to the homeserver's own account pages, including deletion.
    ///
    /// App Store guideline 5.1.1(v) requires an app that offers account
    /// creation to offer deletion. On Matrix the account belongs to the
    /// homeserver, not to Metrix, so the honest implementation sends the user
    /// where the account actually lives — the approach Element X takes.
    ///
    /// Only servers using next-generation auth publish these URLs. On a legacy
    /// password server the section stays hidden rather than offering a link
    /// that goes nowhere.
    @ViewBuilder
    private var manageAccountSection: some View {
        if profileURL != nil || deactivateURL != nil {
            Section {
                if let profileURL {
                    Link(destination: profileURL) {
                        Label("Account Settings", systemImage: "person.crop.circle")
                    }
                }
                if let deactivateURL {
                    Link(destination: deactivateURL) {
                        Label("Delete Account", systemImage: "trash")
                    }
                    .tint(.red)
                }
            } header: {
                Text("Manage Account")
            } footer: {
                Text("These pages are hosted by your homeserver, and open in your browser.")
            }
        }
    }

    private var profileAvatarSize: CGFloat {
        #if os(iOS)
        60
        #else
        80
        #endif
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: UIArea.pages.gap(8)) {
                    AvatarView(
                        name: resolvedDisplayName,
                        mxcURL: avatarURL,
                        size: profileAvatarSize,
                        colorID: userId
                    )
                    .overlay(alignment: .bottomTrailing) {
                        Menu {
                            #if os(iOS)
                            Button("Photo Library", systemImage: "photo.on.rectangle") { showPhotos = true }
                            #endif
                            Button("Choose File", systemImage: "folder") { showImagePicker = true }
                            if avatarURL != nil {
                                Button("Remove Photo", systemImage: "trash", role: .destructive) {
                                    confirmingRemoval = true
                                }
                            }
                        } label: {
                            Group {
                                if updatingAvatar { ProgressView().controlSize(.small) }
                                else { Image(systemName: "pencil").font(.body.weight(.medium)) }
                            }
                            .frame(width: UIArea.pages.size(34), height: UIArea.pages.size(34))
                            .foregroundStyle(.white)
                            .background(Color.accentColor, in: .circle)
                            .frame(width: UIArea.pages.size(44), height: UIArea.pages.size(44)).contentShape(.circle)
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                        .disabled(updatingAvatar)
                        .accessibilityLabel("Change photo").accessibilityIdentifier("account.avatar")
                        .help("Change photo")
                        .offset(x: 10, y: 8)
                    }

                    VStack(spacing: 2) {
                        Text(resolvedDisplayName)
                            #if os(iOS)
                            .font(.title3.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            #else
                            .font(.title2)
                            .bold()
                            #endif

                        if let userId {
                            Text(userId)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, UIArea.pages.gap(8))
            }

            Section {

                LabeledContent("Display Name") {
                    if isEditingDisplayName {
                        HStack(spacing: UIArea.pages.gap(6)) {
                            TextField("Display Name", text: $editedDisplayName)
                                .labelsHidden()
                                .sheetField()
                                .onSubmit { saveDisplayName() }

                            Button("Save Display Name", systemImage: "checkmark.circle.fill") {
                                saveDisplayName()
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.tint)
                        }
                    } else {
                        HStack(spacing: UIArea.pages.gap(6)) {
                            Text(resolvedDisplayName)
                                .foregroundStyle(displayName.isEmpty ? .secondary : .primary)

                            Button("Edit Display Name", systemImage: "pencil") {
                                editedDisplayName = displayName
                                isEditingDisplayName = true
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                if let userId {
                    CopyableLabeledContent("User ID", value: userId)
                }
                if let homeserver = matrixService.homeserverAddress() {
                    ServerAliasField(server: homeserver)
                        .id(homeserver)
                    CopyableLabeledContent("Homeserver", value: homeserver)
                }
                if let deviceId = matrixService.deviceId() {
                    CopyableLabeledContent("Device ID", value: deviceId)
                }
            } header: {
                HStack {
                    Text("Account Info")
                    Spacer()
                    if let server = matrixService.homeserverAddress() { ServerAliasLabel(server: server) }
                }
            }

            SyncStatusSection()

            Section("Search Index") {
                LabeledContent("Status", value: matrixService.searchIndexStatus)
                Text("The message search index is stored on this device and is not included in iCloud sync. It is kept up to date as messages arrive and as history is fetched. Korean initial-consonant and Japanese kana searches cover messages currently loaded on this device.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Rebuild Search Index on Next Launch", systemImage: "arrow.clockwise") {
                    matrixService.rebuildSearchIndexOnNextLaunch()
                }
            }

            AccountSecuritySection()

            Section { SignInAgainButton() }

            Section {
                Button("Clear Cache…", systemImage: "arrow.triangle.2.circlepath") { showClearCacheConfirmation = true }
                Button("Log Out…", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                    showLogoutConfirmation = true
                }
                .foregroundStyle(.red)
            }

            manageAccountSection
        }
        .formStyle(.grouped)
        .task(id: matrixService.syncState) {
            let account = userId
            let previousName = savedDisplayName
            let previousAvatar = avatarURL
            let name = await matrixService.userDisplayName()
            guard !Task.isCancelled, account == userId else { return }
            if !isEditingDisplayName, savedDisplayName == previousName, let name {
                displayName = name
                savedDisplayName = name
            }
            let avatar = await matrixService.userAvatarURL()
            guard !Task.isCancelled, account == userId else { return }
            if avatarURL == previousAvatar { avatarURL = avatar }
            guard matrixService.syncState == .running else { return }

            // Resolved once the session is live: the URLs come from the
            // homeserver's OIDC metadata, which is unavailable before sync.
            if profileURL == nil {
                let url = await accountURL(for: .profile)
                guard !Task.isCancelled, account == userId else { return }
                profileURL = url
            }
            if deactivateURL == nil {
                let url = await accountURL(for: .deactivate)
                guard !Task.isCancelled, account == userId else { return }
                deactivateURL = url
            }
        }
        .confirmationDialog("Remove profile photo?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Remove Photo", role: .destructive) { Task { await removeAvatar() } }
        }
        #if os(iOS)
        .photosPicker(isPresented: $showPhotos, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            Task {
                await updateAvatar {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    return try await Task.detached(priority: .userInitiated) { try AvatarUpload(data) }.value
                }
            }
        }
        #endif
        .fileImporter(
            isPresented: $showImagePicker,
            allowedContentTypes: AvatarUpload.acceptedTypes,
            allowsMultipleSelection: false
        ) { result in
            handleImageSelection(result)
        }
        .alert("Log Out", isPresented: $showLogoutConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Log Out", role: .destructive) {
                Task { await matrixService.logout() }
            }
        } message: {
            Text("Logging out removes local messages and encryption keys from this device. Make sure you have your recovery key or another verified device before continuing.")
        }
        .alert("Clear Cache", isPresented: $showClearCacheConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Cache", role: .destructive) {
                Task { await matrixService.clearLocalData() }
            }
        } message: {
            Text(
                "This will delete all locally cached data and resync from the server. You will remain logged in."
            )
        }
    }

    // MARK: - Actions

    private func saveDisplayName() {
        let trimmed = editedDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != savedDisplayName else {
            isEditingDisplayName = false
            return
        }
        Task {
            do {
                try await matrixService.setDisplayName(trimmed)
                displayName = trimmed
                savedDisplayName = trimmed
            } catch {
                errorReporter.report(.displayNameUpdateFailed(error.readableDescription))
            }
            isEditingDisplayName = false
        }
    }

    /// Asks the homeserver for one of its account pages.
    ///
    /// Failures are swallowed on purpose: a server that publishes no such URL
    /// is the normal case on legacy auth, not an error worth interrupting the
    /// user over. The section simply does not appear.
    private func accountURL(for action: AccountAction) async -> URL? {
        guard let string = try? await matrixService.accountManagementURL(action: action) else {
            return nil
        }
        return URL(string: string)
    }

    private func handleImageSelection(_ result: Result<[URL], Error>) {
        Task {
            await updateAvatar {
                guard let url = try result.get().first else { throw CancellationError() }
                return try await AvatarUpload.load(url)
            }
        }
    }

    private func updateAvatar(_ load: () async throws -> AvatarUpload) async {
        guard !updatingAvatar else { return }
        updatingAvatar = true
        defer { updatingAvatar = false }
        do {
            let payload = try await load()
            try Task.checkCancellation()
            try await matrixService.uploadUserAvatar(mimeType: payload.mimeType, data: payload.data)
            avatarURL = await matrixService.userAvatarURL()
        } catch is CancellationError {
        } catch CocoaError.userCancelled {
        } catch {
            errorReporter.report(.avatarUpdateFailed(error.readableDescription))
        }
    }

    private func removeAvatar() async {
        guard !updatingAvatar else { return }
        updatingAvatar = true
        defer { updatingAvatar = false }
        do {
            try await matrixService.removeUserAvatar()
            avatarURL = nil
        } catch {
            errorReporter.report(.avatarUpdateFailed(error.readableDescription))
        }
    }
}

// MARK: - Copyable Labeled Content

/// A read-only labeled row with a copy button, used for account info fields.
private struct CopyableLabeledContent: View {
    let label: String
    let value: String

    init(_ label: String, value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: UIArea.pages.gap(6)) {
                Text(value)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("Copy \(label)", systemImage: "doc.on.doc") {
                    PlatformActions.copy(value)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
        }
    }
}

// MARK: - Preview

#Preview {
    TabView {
        SettingsAccountTab()
            .tabItem { Label("Account", systemImage: "person.crop.circle") }
    }
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 480)
}

/// A local display label. Connection and authentication always use the original URL.
struct ServerAliasField: View {
    @AppStorage private var alias: String
    let server: String

    init(server: String) {
        self.server = server
        _alias = AppStorage(wrappedValue: "", "server.alias." + server)
    }

    var body: some View {
        // Labelled on its row: an iOS form shows a text field's title only
        // as the prompt, which leaves the row unnamed once the field is empty.
        LabeledContent("Server Name") {
            HStack {
                TextField("Server Name", text: $alias, prompt: Text("A name of your own"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .onSubmit { alias = alias.trimmingCharacters(in: .whitespacesAndNewlines) }
                if !alias.isEmpty {
                    Button("Reset Server Name", systemImage: "xmark.circle.fill") { alias = "" }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct ServerAliasLabel: View {
    @AppStorage private var alias: String
    init(server: String) { _alias = AppStorage(wrappedValue: "", "server.alias." + server) }
    var body: some View {
        if !alias.isEmpty { Text(alias).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
    }
}


/// Matrix creates a new device on sign-in. Make local key removal explicit
/// and never start sign-out merely because the session expired.
struct SignInAgainButton: View {
    @Environment(\.matrixService) private var service
    @Environment(AppActions.self) private var actions: AppActions?
    @State private var confirming = false
    @State private var requestedID: String?

    private var accountID: String? {
        if case .loggedIn(let id) = service.authState { return id }
        return nil
    }

    var body: some View {
        Button {
            requestedID = accountID
            confirming = true
        } label: {
            Label("Sign In Again", systemImage: "person.crop.circle.badge.checkmark")
                .font(.body)
                .contentShape(.rect)
        }
            #if os(macOS)
            .buttonStyle(.bordered)
            .controlSize(.regular)
            #endif
            .accessibilityIdentifier("account.signInAgain")
            .disabled(accountID == nil)
            .help(accountID == nil ? String(localized: "Your account is still loading.") : "")
            .alert("Sign in again?", isPresented: $confirming) {
                Button("Cancel", role: .cancel) {}
                Button("Log Out and Sign In Again", role: .destructive) {
                    guard let userID = requestedID, userID == accountID else { return }
                    let server = service.homeserverAddress() ?? ""
                    Task {
                        guard service.authState == .loggedIn(userId: userID) else { return }
                        actions?.signInHint = .init(userID: userID, homeserver: server)
                        await service.logout()
                    }
                }
            } message: {
                Text("This logs you out and removes local messages and encryption keys from this device before opening sign-in. Have your recovery key or another verified device ready to restore encrypted history.")
            }
    }
}

/// Inspect the bytes rather than trusting a filename supplied by a picker.
nonisolated struct AvatarUpload: Sendable {
    let mimeType: String
    let data: Data

    static let acceptedTypes: [UTType] = [.png, .jpeg, .gif, .heic, .heif, .webP, .svg]

    private init(png: Data) {
        mimeType = "image/png"
        data = png
    }

    static func load(_ url: URL) async throws -> Self {
        let upload = try await Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if ["svg", "webp"].contains(url.pathExtension.lowercased()) {
                return try await AvatarUpload(png: UploadPNG.encode(url, maxSide: 1024))
            }
            return try AvatarUpload(Data(contentsOf: url, options: .mappedIfSafe))
        }.value
        try Task.checkCancellation()
        return upload
    }

    init(_ input: Data) throws {
        guard let source = CGImageSourceCreateWithData(input as CFData, nil),
              let type = CGImageSourceGetType(source), CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatus(source) == .statusComplete else { throw CocoaError(.fileReadCorruptFile) }
        if type as String == UTType.gif.identifier {
            mimeType = "image/gif"
            data = input
            return
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let output = NSMutableData()
        let png = type as String == UTType.png.identifier || type as String == UTType.webP.identifier
        let format: UTType = png ? .png : .jpeg
        guard let destination = CGImageDestinationCreateWithData(output, format.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        mimeType = png ? "image/png" : "image/jpeg"
        data = output as Data
    }
}
