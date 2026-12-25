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
import class RelayKit.MatrixService
import class RelayKit.ContentArchive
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
    @AppStorage(MatrixService.keepSignedInKey) private var keepSignedIn = true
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
                    Text("Choose a new Device ID in Advanced when signing in with a password.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Account Info")
                    Spacer()
                    if let server = matrixService.homeserverAddress() { ServerAliasLabel(server: server) }
                }
            }

            SyncStatusSection()
            ArchiveSettings(account: matrixService.userId()) {
                await (matrixService as? MatrixService)?.trimAvatarCache()
            }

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

            if matrixService is MatrixService {
                Section {
                    Toggle("Keep Me Signed In", isOn: $keepSignedIn)
                } footer: {
                    Text("Automatically resume your saved session on this device, including during background refresh. When off, Metrix waits for you to tap Continue after launch. Log out to remove the session. Your server may require sign-in again.")
                }
            }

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
            if !isEditingDisplayName, savedDisplayName == previousName, account != nil {
                let name = name ?? ""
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
            Text("Logging out removes session data, encryption keys, and the edit and deletion history saved on this device. Unencrypted local and iCloud archives are kept. Make sure you have your recovery key or another verified device before continuing.")
        }
        .alert("Clear Cache", isPresented: $showClearCacheConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Cache", role: .destructive) {
                MessageBubbleContent.invalidateParseCaches()
                Task { await matrixService.clearLocalData() }
            }
        } message: {
            Text(
                "This clears cached events, media, avatars and the share sheet room list, then syncs again. You stay signed in. Archives, the search index and pending shares are kept."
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
                Text("This removes session data, encryption keys, and the edit and deletion history saved on this device before opening sign-in. Unencrypted local and iCloud archives are kept. Have your recovery key or another verified device ready to restore encrypted history.")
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

private struct ArchiveSettings: View {
    let account: String?
    let trim: @MainActor () async -> Void
    @AppStorage(ContentArchive.enabledKey) private var enabled = true
    @AppStorage(ContentArchive.driveKey) private var drive = true
    @AppStorage(ContentArchive.optimizeKey) private var optimize = true
    @State private var status: ContentArchive.Status?
    @State private var revision = 0
    @State private var browsing = false
    @State private var managing = false

    var body: some View {
        Section {
            Toggle("Keep Account and Conversation Archives", isOn: $enabled)
            if let account {
                Button("Storage and Retention…") { managing = true }
                    .sheet(isPresented: $managing, onDismiss: {
                        revision += 1
                        Task {
                            await trim()
                            if enabled && !drive { _ = await ContentArchive.shared.reconcile(account: account) }
                        }
                    }) {
                        ArchiveManagement(account: account, drive: drive, optimize: optimize, trim: trim).id(account)
                    }
            }
            if enabled {
                Toggle("Save Archive to iCloud Drive", isOn: Binding(
                    get: { drive },
                    set: { value in
                        if value { ContentArchive.chooseCurrentDrive() }
                        drive = value
                    }
                ))
                #if os(iOS)
                if drive {
                    Toggle("Optimize iPhone Storage", isOn: $optimize)
                    if optimize {
                        Text("Local copies can be removed after the selected period once iCloud copies are verified. Opening them again may require a connection.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                #endif
                if let account {
                    Button("Browse Archived Messages") { browsing = true }
                        .sheet(isPresented: $browsing) { ArchiveHistory(account: account).id(account) }
                }
                if drive, let account {
                    Button("Sync Archive Now") { revision += 1 }
                        .disabled(status == nil)
                    Group {
                        switch status {
                        case .none: Text("Checking iCloud Drive…")
                        case .local: Text("Saved on this device")
                        case .queued: Text("iCloud Drive manages upload progress.")
                        case .unavailable: Text("iCloud Drive unavailable. Keeping local copies.")
                        case .incomplete: Text("Some items could not be saved. Check storage and try again.")
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .task(id: "\(account)-\(optimize)-\(revision)") {
                        status = nil
                        let result = await ContentArchive.shared.reconcile(account: account)
                        if !Task.isCancelled { status = result }
                    }
                }
            }
        } header: {
            Text("Storage and iCloud")
        } footer: {
            Text("Profiles, spaces, reading positions, loaded messages and downloaded originals are archived without app encryption, including content from encrypted rooms. Sign-out and Clear Cache keep archives. Use Storage and Retention to manage local copies and automatic expiry. Session data and the search index stay encrypted.")
        }
    }
}

struct MessageHistoryButton: View {
    let account: String
    var roomIDs: Set<String>? = nil
    @State private var presented = false

    var body: some View {
        Button("Message History", systemImage: "clock.arrow.circlepath") { presented = true }
            .sheet(isPresented: $presented) {
                ArchiveHistory(account: account, roomIDs: roomIDs).id(account)
            }
    }
}

private struct ArchiveHistory: View {
    let account: String
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date()
    @State private var query = ""
    var roomIDs: Set<String>? = nil
    @State private var filter = 0
    @State private var rows: [ContentArchive.Entry]?
    @State private var incomplete = false
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        NavigationStack {
            VStack {
                DatePicker("Date", selection: $date, in: ...Date(), displayedComponents: .date)
                    .padding(.horizontal)
                if failed {
                    ContentUnavailableView {
                        Label("Archive Unavailable", systemImage: "icloud.slash")
                    } description: {
                        Text("Some files may still be downloading from iCloud Drive.")
                    } actions: {
                        Button("Try Again") { retry += 1 }
                    }
                } else if let rows {
                    if incomplete {
                        HStack {
                            Text("Some archive files are unavailable. Showing available messages.")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Try Again") { retry += 1 }
                        }
                        .padding(.horizontal)
                    }
                    let received = rows.count { $0.received == true }
                    let mentions = rows.count { $0.highlighted == true }
                    Picker("Messages", selection: $filter) {
                        Text("All").tag(0)
                        Text("Received (\(received))").tag(1)
                        Text("Mentions (\(mentions))").tag(2)
                    }.pickerStyle(.segmented).padding(.horizontal)
                    Text("Counts cover archived messages for this day. Mentions include keyword highlights. Older entries without counts appear under All.")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                    let matches = rows.filter {
                        (filter == 0 || (filter == 1 ? $0.received == true : $0.highlighted == true)) &&
                        (query.isEmpty || $0.body.localizedCaseInsensitiveContains(query) || $0.sender.localizedCaseInsensitiveContains(query))
                    }
                    List(matches.indices, id: \.self) { index in
                        let row = matches[index]
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.sender).bold()
                            Text(row.body).textSelection(.enabled)
                            HStack {
                                Text(row.room).lineLimit(1)
                                Spacer()
                                Text(row.timestamp, style: .time)
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .overlay {
                        if matches.isEmpty && !incomplete { ContentUnavailableView("No Messages", systemImage: "tray") }
                    }
                } else {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            }
            .navigationTitle("Archived Messages")
            .searchable(text: $query, prompt: "Search this day")
            .toolbar { Button("Done") { dismiss() } }
            .task(id: "\(date.timeIntervalSince1970)-\(retry)") {
                rows = nil
                failed = false
                do {
                    let result = try await ContentArchive.shared.history(account: account, day: date)
                    guard !Task.isCancelled else { return }
                    incomplete = result.incomplete
                    rows = result.rows.filter { roomIDs?.contains($0.room) ?? true }
                } catch {
                    if !Task.isCancelled { failed = true }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 460)
        #endif
    }
}

struct LocalMediaStorage: View {
    @Environment(\.matrixService) private var matrixService
    @State private var files: [ContentArchive.LocalMediaFile] = []
    @State private var renderedAccount: String?
    @State private var loading = true
    @State private var failed = false

    var body: some View {
        let account = matrixService.userId()
        let visibleFiles = renderedAccount == account ? files : []
        Form {
            if let account {
                Section {
                    LabeledContent("Saved Media", value: visibleFiles.reduce(Int64(0)) { $0 + $1.bytes }.formatted(.byteCount(style: .file)))
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload(account) } }
                        .disabled(loading)
                }
                Section {
                    if loading && visibleFiles.isEmpty {
                        ProgressView()
                    } else if failed {
                        Text("Couldn’t read the local archive.").foregroundStyle(.secondary)
                    } else if visibleFiles.isEmpty {
                        Text("No saved media on this device.").foregroundStyle(.secondary)
                    }
                    ForEach(visibleFiles) { file in
                        NavigationLink {
                            LocalMediaFileDetail(file: file, account: account) { await reload(account) }
                        } label: {
                            LabeledContent {
                                Text(file.bytes, format: .byteCount(style: .file))
                            } label: {
                                Text("Saved File \(file.id.suffix(6).uppercased())")
                                if file.modified != .distantPast {
                                    Text(file.modified, format: .dateTime.year().month().day().hour().minute())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Local Archive Files")
                } footer: {
                    Text("Open a file to view its details or remove this device’s copy. A saved copy may be downloaded again when you open the media.")
                }
            } else {
                Text("Sign in to manage saved media.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Local Storage")
        .task(id: account) {
            files = []
            if let account { await reload(account) }
        }
        .refreshable {
            if let account { await reload(account) }
        }
    }

    private func reload(_ account: String) async {
        guard matrixService.userId() == account else { return }
        loading = true
        defer { loading = false }
        do {
            let saved = try await ContentArchive.shared.localMediaFiles(account: account)
            guard !Task.isCancelled, matrixService.userId() == account else { return }
            files = saved
            renderedAccount = account
            failed = false
        } catch is CancellationError {
        } catch {
            if matrixService.userId() == account { failed = true }
        }
    }
}

private struct LocalMediaFileDetail: View {
    let file: ContentArchive.LocalMediaFile
    let account: String
    let onRemoved: () async -> Void
    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @State private var preview: NSImage?
    @State private var confirming = false
    @State private var removing = false
    @State private var failed = false

    var body: some View {
        Form {
            if let preview, matrixService.userId() == account {
                Image(nsImage: preview)
                    .resizable().scaledToFit()
                    .frame(maxHeight: 240)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Saved image preview")
            }
            Section {
                LabeledContent("Size", value: file.bytes.formatted(.byteCount(style: .file)))
                if file.modified != .distantPast {
                    LabeledContent("Last Updated") { Text(file.modified, format: .dateTime.year().month().day().hour().minute()) }
                }
            }
            if matrixService is MatrixService, matrixService.userId() == account {
                Button("Remove Local Copy", role: .destructive) { confirming = true }
                    .disabled(removing)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Saved File")
        .task(id: file.id) {
            guard matrixService.userId() == account else { return }
            let image = await ContentArchive.shared.localMediaThumbnail(id: file.id, account: account)
            guard !Task.isCancelled, matrixService.userId() == account else { return }
            preview = image
        }
        .alert("Remove Local Copy?", isPresented: $confirming) {
            Button("Remove", role: .destructive) {
                Task { await remove() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the archive file from this device. If no other copy exists, it may be unavailable later.")
        }
        .alert("Couldn’t Remove File", isPresented: $failed) {
            Button("OK") {}
        }
    }

    private func remove() async {
        guard !removing, let matrix = matrixService as? MatrixService else { return }
        removing = true
        defer { removing = false }
        do {
            try await matrix.removeLocalMedia(id: file.id, account: account)
            await onRemoved()
            dismiss()
        } catch is CancellationError {
        } catch {
            failed = true
        }
    }
}

private struct ArchiveManagement: View {
    typealias Kind = ContentArchive.Category
    let account: String
    let drive, optimize: Bool
    let trim: @MainActor () async -> Void
    @AppStorage(ContentArchive.maintenanceKey) private var interval = 60
    @AppStorage(ContentArchive.avatarLimitKey) private var avatarLimit = 256
    @AppStorage(ContentArchive.avatarDaysKey) private var avatarDays = 0
    @Environment(\.dismiss) private var dismiss
    @State private var sizes: [Kind: Int64]?
    @State private var profile: ContentArchive.Snapshot?
    @State private var spaces: ContentArchive.Snapshot?
    @State private var working = false
    @State private var result: ContentArchive.Status?
    @State private var revision = 0

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let sizes {
                        LabeledContent("Local Archive", value: sizes.values.reduce(0, +).formatted(.byteCount(style: .file)))
                    }
                    NavigationLink("Manage Local Media") { LocalMediaStorage() }
                    Button("Check Storage and Apply Policies") { revision += 1 }
                        .disabled(working)
                    if working { ProgressView() }
                    if result == .incomplete { Text("Some items could not be processed. Try again.") }
                    if result == .unavailable { Text("iCloud unavailable. Local copies remain on this device.") }
                } footer: {
                    Text("Sizes show local archive files only. Cache periods free local space after iCloud verification. Archive periods delete expired copies on this device and in the connected iCloud archive. These settings apply to this account on this device.")
                }
                Section {
                    Picker("Maintenance Interval", selection: $interval) {
                        ForEach(ContentArchive.intervals, id: \.self) { minutes in
                            if minutes < 60 { Text("\(minutes) minutes").tag(minutes) }
                            else if minutes == 60 { Text("1 hour").tag(minutes) }
                            else { Text("\(minutes / 60) hours").tag(minutes) }
                        }
                    }
                    Picker("Avatar Disk Limit", selection: $avatarLimit) {
                        ForEach(ContentArchive.avatarLimits, id: \.self) { Text("\($0) MiB").tag($0) }
                    }
                    Picker("Keep Cached Avatars", selection: $avatarDays) {
                        ForEach(ContentArchive.periods, id: \.self) { days in
                            if days == 0 { Text("Until Space Is Needed").tag(0) }
                            else { Text("\(days) days").tag(days) }
                        }
                    }
                } header: { Text("Device Cache") } footer: {
                    Text("Maintenance runs while the app is active and when it resumes. The oldest avatars are removed first when the size limit is exceeded.")
                }
                ForEach(Kind.allCases, id: \.self) { kind in
                    ArchiveRuleSection(kind: kind, account: account, drive: drive, optimize: optimize,
                                       bytes: sizes?[kind] ?? 0)
                }
                if let profile {
                    Section("Saved Profile") {
                        Text(profile.name ?? account)
                        if let avatar = profile.avatar { Text(avatar).font(.caption).textSelection(.enabled) }
                        Text(profile.updated, style: .date)
                    }
                }
                if let saved = spaces?.spaces {
                    Section("Saved Spaces") {
                        ForEach(saved, id: \.id) { space in
                            DisclosureGroup(space.name) {
                                if let topic = space.topic { Text(topic) }
                                ForEach(space.rooms, id: \.self) { Text($0).textSelection(.enabled) }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Storage and Retention")
            .toolbar { Button("Done") { dismiss() } }
            .task(id: revision) {
                working = true
                let archive = ContentArchive.shared
                if revision > 0 {
                    await trim()
                    result = await archive.reconcile(account: account)
                }
                sizes = try? await archive.localBytes(account: account)
                profile = await archive.snapshot(.profile, account: account)
                spaces = await archive.snapshot(.spaces, account: account)
                working = false
            }
        }
        #if os(macOS)
        .frame(minWidth: 510, minHeight: 520)
        #endif
    }
}

private struct ArchiveRuleSection: View {
    typealias Kind = ContentArchive.Category
    let kind: Kind
    let drive, optimize: Bool
    let bytes: Int64
    @AppStorage private var enabled: Bool
    @AppStorage private var cloud: Bool
    @AppStorage private var cache: Int
    @AppStorage private var retention: Int
    @State private var proposed = 0
    @State private var confirming = false

    init(kind: Kind, account: String, drive: Bool, optimize: Bool, bytes: Int64) {
        self.kind = kind
        self.drive = drive
        self.optimize = optimize
        self.bytes = bytes
        func key(_ field: String) -> String { ContentArchive.preference(kind, account: account, field: field) }
        _enabled = AppStorage(wrappedValue: true, key("enabled"))
        _cloud = AppStorage(wrappedValue: true, key("drive"))
        #if os(iOS)
        _cache = AppStorage(wrappedValue: 30, key("cache"))
        #else
        _cache = AppStorage(wrappedValue: 0, key("cache"))
        #endif
        _retention = AppStorage(wrappedValue: 0, key("retention"))
    }

    private var title: LocalizedStringKey {
        switch kind {
        case .profile: "User Profile"
        case .spaces: "Spaces"
        case .position: "Reading Positions"
        case .messages: "Messages"
        case .media: "Media and Files"
        }
    }

    private var options: some View {
        ForEach(ContentArchive.periods, id: \.self) { days in
            if days == 0 { Text("Forever").tag(0) }
            else { Text("\(days) days").tag(days) }
        }
    }

    var body: some View {
        Section {
            Toggle("Archive on This Device", isOn: $enabled)
            if enabled {
                Toggle("Sync with iCloud Drive", isOn: $cloud).disabled(!drive)
                if drive && cloud && optimize {
                    Picker("Keep Downloaded", selection: $cache) { options }
                }
                Picker("Keep in Archive", selection: Binding(get: { retention }, set: { days in
                    if days == 0 || (retention > 0 && days >= retention) { retention = days }
                    else { proposed = days; confirming = true }
                })) { options }
            }
        } header: {
            HStack {
                Text(title)
                Spacer()
                Text(bytes.formatted(.byteCount(style: .file)))
            }
        } footer: {
            if enabled {
                if kind == .messages {
                    Text("Message retention starts at the end of the message’s UTC day. Local cache age starts at the last file update.")
                } else if kind == .media {
                    Text("Media age is measured from the last use of each copy. Removing a local download keeps the verified iCloud copy.")
                } else {
                    Text("Periods start at the last saved update. Only the latest version is kept.")
                }
            }
        }
        .alert("Shorten Archive Retention?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Keep for \(proposed) Days", role: .destructive) { retention = proposed }
        } message: {
            Text("Existing copies older than the selected period will be deleted from this device and, when sync is enabled, from iCloud Drive during maintenance. This cannot be undone. Matrix server history is unaffected.")
        }
    }
}
