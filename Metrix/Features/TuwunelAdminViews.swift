// TuwunelAdminViews.swift
//
// The administration tuwunel-ext adds, inside ServerAdminView. Shown only on a
// server that has it.

import Foundation
import RelayInterface
import RelayKit
import SwiftUI

// MARK: - A user

struct TuwunelUserSections: View {
    private enum Question: String, Identifiable {
        case key, provision, replaceKeys, rotate, recovery, signOut, delete
        var id: String { rawValue }
    }

    let service: MatrixService
    let userId: String
    /// The account is gone or changed: the page has to be read again.
    let onChange: () -> Void

    @State private var task = AdminTask()
    @State private var encryption: ManagedEncryption?
    @State private var recovery: RecoverySummary?
    @State private var profile: [ProfileField]?
    @State private var recoveryKey: String?
    @State private var question: Question?
    @State private var edited: ProfileField?
    @State private var newValue = ""
    @State private var isEditingData = false

    private var isSelf: Bool { service.userId() == userId }

    var body: some View {
        Group {
            if let problem = task.problem { Section { Text(problem).foregroundStyle(.red) } }
            if let encryption { encryptionSection(encryption) }
            if let recovery { recoverySection(recovery) }
            ForEach(profile ?? []) { profileSection($0) }
            Section {
                Button("Edit Account Data…") { isEditingData = true }
                    .sheet(isPresented: $isEditingData) {
                        JSONSheet(title: "Account Data", canDelete: true) { type, _, content in
                            try await service.adminSetAccountData(userId, type: type, content: content)
                        }
                    }
                if !isSelf {
                    Button("Sign Out Everywhere…", role: .destructive) { question = .signOut }
                    Button("Delete Account Completely…", role: .destructive) { question = .delete }
                }
            } header: {
                // Always there, so it carries what the page needs once.
                Text("Tuwunel")
                    .task { await load() }
                    .onDisappear { recoveryKey = nil }
                    .confirmationDialog(
                        title, isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
                        titleVisibility: .visible, presenting: question, actions: answers, message: message
                    )
                    .alert("Set \(edited?.id ?? "")", isPresented: Binding(get: { edited != nil }, set: { if !$0 { edited = nil } }), presenting: edited) { field in
                        TextField("Value", text: $newValue)
                        Button("Set") {
                            let value = newValue
                            change { try await service.adminSetProfile(userId, field: field.id, value: value) }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: { _ in
                        Text("This comes before what the bridges say, as the server is configured.")
                    }
            }
        }
        .disabled(task.isWorking)
    }

    private func encryptionSection(_ encryption: ManagedEncryption) -> some View {
        Section("Server-Managed Encryption") {
            LabeledContent("Keys", value: encryption.state.label)
            if let sessions = encryption.sessions { LabeledContent("Sessions known", value: sessions.formatted()) }
            if let events = encryption.decryptedEvents { LabeledContent("Messages decrypted", value: events.formatted()) }
            switch encryption.state {
            case .unprovisioned:
                Button("Let the Server Manage the Keys…") { question = .provision }
            case .serverManaged:
                if let recoveryKey {
                    Text(recoveryKey).font(.body.monospaced()).textSelection(.enabled).privacySensitive()
                    Button("Hide Recovery Key") { self.recoveryKey = nil }
                } else {
                    Button("Show Recovery Key…") { question = .key }
                }
                Button("Replace Recovery Key…") { question = .rotate }
            case .userManaged:
                Button("Replace the User's Own Keys…", role: .destructive) { question = .replaceKeys }
            }
        }
    }

    private func recoverySection(_ recovery: RecoverySummary) -> some View {
        Section("Recovery") {
            LabeledContent("Secrets stored", value: recovery.storedSecrets.count.formatted())
            LabeledContent("Key backups", value: recovery.backups.formatted())
            LabeledContent("Cross-signing", value: recovery.hasCrossSigning ? "Set up" : "Not set up")
            if recovery.backups > 0 || recovery.hasCrossSigning || !recovery.storedSecrets.isEmpty || recovery.hasDefaultKey {
                Button("Reset Recovery…", role: .destructive) { question = .recovery }
            }
        }
    }

    private func profileSection(_ field: ProfileField) -> some View {
        Section(field.id == "avatar_url" ? "Picture's Source" : "Name's Source") {
            LabeledContent("Shown", value: field.published ?? "Nothing")
            if field.published != field.effective {
                Button("Publish \(field.effective ?? "Nothing")") {
                    change { try await service.adminResolveProfile(userId) }
                }
            }
            ForEach(field.sources) { source in
                HStack {
                    LabeledContent(source.name, value: source.value ?? "Nothing")
                    Button("Remove", systemImage: "minus.circle") {
                        change {
                            if source.name == "manual" {
                                try await service.adminSetProfile(userId, field: field.id, value: nil)
                            } else {
                                try await service.adminRemoveProfileSource(userId, field: field.id, source: source.name)
                            }
                        }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
            }
            Toggle("Locked", isOn: Binding(get: { field.isLocked }, set: { value in
                change { try await service.adminLockProfile(userId, field: field.id, value) }
            }))
            Button("Set a Value…") {
                newValue = field.sources.first { $0.name == "manual" }?.value ?? field.effective ?? ""
                edited = field
            }
        }
    }

    private var title: String {
        switch question {
        case .key: "Show the recovery key?"
        case .provision: "Let the server manage the keys?"
        case .replaceKeys: "Replace the user's own keys?"
        case .rotate: "Replace the recovery key?"
        case .recovery: "Reset recovery?"
        case .signOut: "Sign out everywhere?"
        case .delete: "Delete this account completely?"
        case nil: ""
        }
    }

    @ViewBuilder
    private func answers(_ question: Question) -> some View {
        switch question {
        case .key:
            Button("Show") { task.run { recoveryKey = try await service.adminRecoveryKey(userId) } }
        case .provision:
            Button("Let the Server Manage Them") { change { try await service.adminProvision(userId, force: false) } }
        case .replaceKeys:
            Button("Replace", role: .destructive) { change { try await service.adminProvision(userId, force: true) } }
        case .rotate:
            Button("Replace") {
                recoveryKey = nil
                change { try await service.adminRotateRecoveryKey(userId) }
            }
        case .recovery:
            Button("Reset", role: .destructive) { change { try await service.adminDeleteRecovery(userId) } }
        case .signOut:
            Button("Sign Out Everywhere", role: .destructive) { change { try await service.adminSignOutEverywhere(userId) } }
        case .delete:
            Button("Delete Completely", role: .destructive) { change { try await service.adminHardDelete(userId) } }
        }
    }

    private func message(_ question: Question) -> some View {
        switch question {
        case .key: Text("With it anyone can read \(userId)'s encrypted messages. The server logs that you looked.")
        case .provision: Text("The server will be able to read \(userId)'s encrypted messages.")
        case .replaceKeys: Text("\(userId)'s recovery key and verified sessions stop working, and the server will be able to read their encrypted messages. This cannot be undone.")
        case .rotate: Text("The key \(userId) has now stops working. Give them the new one.")
        case .recovery: Text("\(userId)'s secret storage, key backups and cross-signing are deleted. Messages whose keys are only in the backup are lost to them. This cannot be undone.")
        case .signOut: Text("All of \(userId)'s sessions end. Encrypted messages they have no recovery for are lost to them.")
        case .delete: Text("\(userId) is deactivated and erased, with sessions, keys and account data. This cannot be undone.")
        }
    }

    private func load() async {
        encryption = try? await service.adminEncryption(userId)
        recovery = try? await service.adminRecovery(userId)
        profile = try? await service.adminProfile(userId)
    }

    private func change(_ action: @escaping () async throws -> Void) {
        task.run {
            try await action()
            await load()
            onChange()
        }
    }
}

private extension ManagedEncryption.State {
    var label: String {
        switch self {
        case .unprovisioned: "Not set up"
        case .serverManaged: "Kept by the server"
        case .userManaged: "Kept by the user"
        }
    }
}

/// An event type, its key and its content, as JSON.
private struct JSONSheet: View {
    let title: String
    var hasKey = false
    var canDelete = false
    let save: (_ type: String, _ key: String, _ content: String?) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var type = ""
    @State private var key = ""
    @State private var content = "{}"
    @State private var confirmDeletion = false
    @State private var task = AdminTask()

    var body: some View {
        SheetStack(
            title: LocalizedStringKey(title),
            action: SheetAction(title: "Save", isDisabled: type.isEmpty, isBusy: task.isWorking) { run(content) }
        ) {
            Form {
                TextField("Type", text: $type)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                if hasKey {
                    TextField("State Key", text: $key)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                Section("Content") {
                    TextEditor(text: $content)
                        .font(.body.monospaced())
                        .frame(minHeight: 140)
                        .autocorrectionDisabled()
                }
                if let problem = task.problem { Text(problem).foregroundStyle(.red) }
                Section {
                    if canDelete {
                        Button("Delete This Type…", role: .destructive) { confirmDeletion = true }
                            .disabled(type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .confirmationDialog("Delete this type?", isPresented: $confirmDeletion, titleVisibility: .visible) {
                                Button("Delete", role: .destructive) { run(nil) }
                            } message: {
                                Text(hasKey ? "Delete \(type) with state key \(key)?" : "Delete account data for \(type)?")
                            }
                    }
                } footer: {
                    Text("This replaces what is there now, unchecked.")
                }
            }
            .formStyle(.grouped)
            .disabled(task.isWorking)
        }
        .sheetFrame(width: 480, height: 460)
    }

    private func run(_ content: String?) {
        task.run {
            try await save(type.trimmingCharacters(in: .whitespacesAndNewlines), key, content)
            dismiss()
        }
    }
}

// MARK: - A room

struct TuwunelRoomSections: View {
    let service: MatrixService
    let roomId: String
    let isEncrypted: Bool

    @State private var task = AdminTask()
    @State private var saved: RoomSettings?
    @State private var edited = RoomSettings.empty
    @State private var alias = ""
    @State private var notice: String?
    @State private var isSendingState = false
    @State private var managesEncryption = false

    var body: some View {
        Group {
            if let saved {
                Section {
                    TextField("Name", text: $edited.name)
                    TextField("Topic", text: $edited.topic, axis: .vertical)
                    TextField("Main Address", text: $edited.canonicalAlias)
                        .autocorrectionDisabled()
                    choice("Who Can Join", $edited.joinRule, ["public", "invite", "knock", "private"])
                    choice("History", $edited.historyVisibility, ["shared", "invited", "joined", "world_readable"])
                    choice("Guests", $edited.guestAccess, ["can_join", "forbidden"])
                    Toggle("In the Directory", isOn: $edited.isPublic)
                    Toggle("On This Server Only", isOn: $edited.isFederationDisabled)
                    Button("Save Settings") {
                        task.run {
                            let result = try await service.adminChange(roomId: roomId, from: saved, to: edited)
                            self.saved = result
                            edited = result
                            notice = "Saved."
                        }
                    }
                    .disabled(saved == edited)
                } header: {
                    Text("Settings")
                } footer: {
                    if !saved.isAdminJoined {
                        Text("You are not in this room. Changing it, or its members, makes you join it as an administrator, and everyone there can see that.")
                    }
                }
                Section("Addresses on This Server") {
                    ForEach(saved.aliases, id: \.self) { alias in
                        HStack {
                            Text(alias)
                            Spacer()
                            Button("Remove", systemImage: "minus.circle") {
                                task.run {
                                    try await service.adminRemoveAlias(alias, roomId: roomId)
                                    try await read()
                                }
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        TextField("#name:server", text: $alias).autocorrectionDisabled()
                        Button("Add") {
                            task.run {
                                try await service.adminAddAlias(alias, roomId: roomId)
                                alias = ""
                                try await read()
                            }
                        }
                        .disabled(alias.isEmpty)
                    }
                }
            }
            Section {
                NavigationLink("Members") { TuwunelMembers(service: service, roomId: roomId) }
                NavigationLink("Messages") {
                    TuwunelEvents(service: service, roomId: roomId, title: "Messages") {
                        try await service.adminMessages(roomId: roomId, from: $0)
                    }
                }
                if managesEncryption, isEncrypted {
                    NavigationLink("Decrypted Messages") {
                        TuwunelEvents(service: service, roomId: roomId, title: "Decrypted Messages") {
                            try await service.adminDecryptedMessages(roomId: roomId, from: $0)
                        }
                    }
                    Button("Decrypt What the Server Can") {
                        task.run {
                            let result = try await service.adminDecrypt(roomId: roomId)
                            notice = "\(result.decrypted) messages decrypted. For \(result.missingKeys) there is no key."
                        }
                    }
                }
                Button("Send State Event…") { isSendingState = true }
                    .sheet(isPresented: $isSendingState) {
                        JSONSheet(title: "State Event", hasKey: true) { type, key, content in
                            try await service.adminSendState(roomId: roomId, type: type, key: key, content: content ?? "{}")
                        }
                    }
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if let problem = task.problem { Text(problem).foregroundStyle(.red) }
            } header: {
                Text("Tuwunel").task {
                    managesEncryption = (try? await service.adminManagesEncryption()) ?? false
                    do { try await read() } catch { if !Task.isCancelled { task.problem = error.readableDescription } }
                }
            }
        }
        .disabled(task.isWorking)
    }

    private func read() async throws {
        let settings = try await service.adminSettings(roomId: roomId)
        // What is being typed outlives the change of an address; the rest
        // follows the room, or saving would undo what others changed.
        edited = saved.map { edited.rebased(from: $0, onto: settings) } ?? settings
        saved = settings
    }

    private func choice(_ title: String, _ value: Binding<String>, _ options: [String]) -> some View {
        Picker(title, selection: value) {
            // Whatever it is now, such as a rule this server cannot set.
            if !options.contains(value.wrappedValue) {
                Text(value.wrappedValue.isEmpty ? "Not set" : value.wrappedValue).tag(value.wrappedValue)
            }
            ForEach(options, id: \.self) { Text($0.replacingOccurrences(of: "_", with: " ").capitalized).tag($0) }
        }
    }
}

private struct TuwunelMembers: View {
    private struct Action: Identifiable {
        let id = UUID()
        let kind: AdminMemberAction
        let userId: String
    }

    let service: MatrixService
    let roomId: String
    @State private var members: [String]?
    @State private var search = ""
    @State private var banned = ""
    @State private var action: Action?
    @State private var reason = ""
    @State private var task = AdminTask()

    var body: some View {
        List {
            if let problem = task.problem { Text(problem).foregroundStyle(.red) }
            ForEach((members ?? []).filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { member in
                HStack {
                    Text(member).lineLimit(1)
                    Spacer()
                    if member != service.userId() {
                        Menu("More", systemImage: "ellipsis.circle") {
                            Button("Remove…", role: .destructive) { action = Action(kind: .kick, userId: member) }
                            Button("Ban…", role: .destructive) { action = Action(kind: .ban, userId: member) }
                        }
                        .labelStyle(.iconOnly)
                        .fixedSize()
                    }
                }
            }
            HStack {
                TextField("Unban", text: $banned, prompt: Text("@user:server")).labelsHidden().autocorrectionDisabled()
                Button("Unban") {
                    act(.unban, banned.trimmingCharacters(in: .whitespacesAndNewlines), "")
                    banned = ""
                }
                .disabled(banned.isEmpty)
            }
        }
        .overlay { if members == nil, task.problem == nil { ProgressView() } }
        .disabled(task.isWorking)
        .searchable(text: $search, prompt: "Search members")
        .navigationTitle("Members")
        .task { task.run { members = try await service.adminMembers(roomId: roomId).sorted() } }
        .alert(
            action?.kind == .ban ? "Ban this person?" : "Remove this person?",
            isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }), presenting: action
        ) { action in
            TextField("Reason", text: $reason)
            Button(action.kind == .ban ? "Ban" : "Remove", role: .destructive) {
                act(action.kind, action.userId, reason)
                reason = ""
            }
            Button("Cancel", role: .cancel) { reason = "" }
        } message: { action in
            Text("\(action.userId). You join this room as an administrator if you are not in it.")
        }
    }

    private func act(_ kind: AdminMemberAction, _ userId: String, _ reason: String) {
        task.run {
            try await service.adminAct(kind, on: userId, roomId: roomId, reason: reason)
            members = try await service.adminMembers(roomId: roomId).sorted()
        }
    }
}

/// Events the server shows its administrator, page by page.
private struct TuwunelEvents: View {
    let service: MatrixService
    /// Nil for a search over all rooms.
    let roomId: String?
    let title: String
    let load: (_ from: String?) async throws -> AdminEventPage

    @State private var events: [AdminEvent] = []
    @State private var next: String?
    @State private var skipped = 0
    @State private var hasLoaded = false
    @State private var deleted: AdminEvent?
    @State private var task = AdminTask()

    var body: some View {
        List {
            if let problem = task.problem { Text(problem).foregroundStyle(.red) }
            ForEach(events) { event in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(event.sender).font(.caption).lineLimit(1)
                        Spacer()
                        if let date = event.date {
                            Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption2)
                        }
                    }
                    .foregroundStyle(.secondary)
                    Text(event.isRedacted ? "Deleted" : event.text)
                        .foregroundStyle(event.isRedacted ? .secondary : .primary)
                        .textSelection(.enabled)
                    if roomId == nil, let room = event.roomId {
                        Text(room).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
                .contextMenu {
                    if !event.isRedacted { Button("Delete…", systemImage: "trash", role: .destructive) { deleted = event } }
                }
            }
            if task.isWorking {
                ProgressView().frame(maxWidth: .infinity)
            } else if let next {
                Button("Show More") { read(from: next) }
            } else if hasLoaded, events.isEmpty {
                ContentUnavailableView("No Messages", systemImage: "bubble.left", description: Text("No messages match this request."))
            }
            if skipped > 0 { Text("\(skipped) encrypted messages are not shown.").font(.caption).foregroundStyle(.secondary) }
        }
        .navigationTitle(title)
        .task { if !hasLoaded { read(from: nil) } }
        .confirmationDialog(
            "Delete this message?", isPresented: Binding(get: { deleted != nil }, set: { if !$0 { deleted = nil } }),
            titleVisibility: .visible, presenting: deleted
        ) { event in
            Button("Delete", role: .destructive) {
                guard let room = event.roomId ?? roomId else { return }
                task.run {
                    try await service.adminDelete(event: event.id, roomId: room)
                    events.removeAll { $0.id == event.id }
                }
            }
        } message: { _ in
            Text("It is deleted for everyone, or on this server only if you have no right to in the room. This cannot be undone.")
        }
    }

    private func read(from start: String?) {
        task.run {
            let page = try await load(start)
            let known = Set(events.map(\.id))
            events += page.events.filter { !known.contains($0.id) }
            next = page.next == start ? nil : page.next
            let sum = skipped.addingReportingOverflow(max(0, page.skipped))
            skipped = sum.overflow ? Int.max : sum.partialValue
            hasLoaded = true
        }
    }
}

// MARK: - The server

struct TuwunelServerPane: View {
    let service: MatrixService
    @State private var search: SearchIndexStatus?
    @State private var managesEncryption = false
    @State private var sessions: [ImpersonationSession] = []
    @State private var query = ""
    @State private var searched: String?
    @State private var asksProvision = false
    @State private var isLoading = true
    @State private var endingSession: ImpersonationSession?
    @State private var notice: String?
    @State private var task = AdminTask()

    var body: some View {
        Form {
            if let problem = task.problem { Text(problem).foregroundStyle(.red) }
            if let notice { Text(notice) }
            if isLoading { ProgressView("Loading server information…") }
            if let search {
                Section("Search in All Rooms") {
                    if search.isConfigured {
                        HStack {
                            TextField("Words", text: $query).onSubmit { submit() }
                            Button("Search", action: submit).disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        LabeledContent("Index", value: search.needsReindex ? "Needs to be rebuilt" : search.state.capitalized)
                        if let error = search.error { Text(error).font(.caption).foregroundStyle(.red) }
                        Button("Rebuild the Index") {
                            task.run {
                                try await service.adminReindex()
                                self.search = try await service.adminSearchStatus()
                            }
                        }
                        .disabled(search.state == "running")
                    } else {
                        Text("This server has no search index.").foregroundStyle(.secondary)
                    }
                }
            }
            Section("Server-Managed Encryption") {
                LabeledContent("Mode", value: managesEncryption ? "On" : "Off")
                if managesEncryption {
                    Button("Set Up Everyone Who Is Not Yet…") { asksProvision = true }
                        .confirmationDialog("Let the server manage everyone's keys?", isPresented: $asksProvision, titleVisibility: .visible) {
                            Button("Set Up") {
                                task.run {
                                    let result = try await service.adminProvisionAll()
                                    notice = "\(result.provisioned) set up, \(result.skipped) left as they were, \(result.failed) failed."
                                }
                            }
                        } message: {
                            Text("Those who manage their own keys keep them. The server will be able to read the others' encrypted messages.")
                        }
                }
            }
            if !sessions.isEmpty {
                Section {
                    ForEach(sessions) { session in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(session.userId)
                                Text(session.name ?? session.deviceId).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("End", role: .destructive) { endingSession = session }
                        }
                    }
                } header: {
                    Text("Sessions Opened by Administrators")
                } footer: {
                    Text("Opened as someone else, from the server's admin page.")
                }
            }
        }
        .formStyle(.grouped)
        .disabled(task.isWorking)
        .navigationDestination(item: $searched) { words in
            TuwunelEvents(service: service, roomId: nil, title: words) { try await service.adminSearch(words, from: $0) }
        }
        .confirmationDialog("End this administrator session?", isPresented: Binding(
            get: { endingSession != nil }, set: { if !$0 { endingSession = nil } }
        ), titleVisibility: .visible, presenting: endingSession) { session in
            Button("End Session", role: .destructive) {
                task.run {
                    try await service.adminClose(session)
                    sessions = try await service.adminImpersonations()
                }
            }
        }
        .task {
            defer { isLoading = false }
            // Each is an extension a server may not have: then it is left out.
            search = try? await service.adminSearchStatus()
            managesEncryption = (try? await service.adminManagesEncryption()) ?? false
            sessions = (try? await service.adminImpersonations()) ?? []
        }
    }

    private func submit() {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { searched = words }
    }
}

struct TuwunelMedia: View {
    let service: MatrixService
    @State private var revision = 0
    @State private var deleted: AdminMedia?
    @State private var task = AdminTask()

    var body: some View {
        AdminList(prompt: "Search files", revision: revision) {
            try await service.adminMedia(search: $0, from: $1)
        } row: { media in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(media.name ?? media.mediaId).lineLimit(1)
                    Text([media.type, media.size.map { $0.formatted(.byteCount(style: .file)) }, media.uploader]
                        .compactMap(\.self).joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Delete", systemImage: "trash", role: .destructive) { deleted = media }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let problem = task.problem { Text(problem).foregroundStyle(.red).padding(UIArea.pages.gap(6)) }
        }
        .disabled(task.isWorking)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Read Again", systemImage: "arrow.clockwise") {
                    task.run {
                        try await service.adminRefreshMedia()
                        revision += 1
                    }
                }
            }
        }
        .confirmationDialog(
            "Delete this file?", isPresented: Binding(get: { deleted != nil }, set: { if !$0 { deleted = nil } }),
            titleVisibility: .visible, presenting: deleted
        ) { media in
            Button("Delete", role: .destructive) {
                task.run {
                    try await service.adminDelete(media: media)
                    revision += 1
                }
            }
        } message: { media in
            Text("\(media.name ?? media.mediaId) is removed from the server, and from every message that shows it. This cannot be undone.")
        }
    }
}
