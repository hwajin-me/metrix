// ServerAdminView.swift
//
// Users, rooms and registration tokens of the homeserver, for its
// administrators. Opened from the Account settings, where the entry shows only
// when the server grants it.

import RelayInterface
import RelayKit
import SwiftUI

struct ServerAdminSection: View {
    @Environment(\.matrixService) private var matrixService
    @State private var isShowing = false

    var body: some View {
        Section {
            Button("Server Administration…", systemImage: "server.rack") { isShowing = true }
                .sheet(isPresented: $isShowing) {
                    if let service = matrixService as? MatrixService { ServerAdminView(service: service) }
                }
        } footer: {
            Text("You are an administrator of this homeserver.")
        }
    }
}

/// Runs an action, and keeps what went wrong.
@Observable
final class AdminTask {
    private(set) var isWorking = false
    var problem: String?

    func run(_ action: @escaping () async throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        problem = nil
        Task {
            defer { isWorking = false }
            do { try await action() } catch is CancellationError {} catch { problem = error.localizedDescription }
        }
    }
}

private struct ServerAdminView: View {
    private enum Pane: String, CaseIterable {
        case users = "Users", rooms = "Rooms", tokens = "Invitations", media = "Files", server = "Server"
    }

    let service: MatrixService
    @Environment(\.dismiss) private var dismiss
    @State private var pane = Pane.users
    /// Whether the server is a Tuwunel with tuwunel-ext.
    @State private var isExtended = false
    @State private var version: String?

    var body: some View {
        NavigationStack {
            Group {
                switch pane {
                case .users: AdminUsers(service: service)
                case .rooms: AdminRooms(service: service)
                case .tokens: AdminTokens(service: service)
                case .media: TuwunelMedia(service: service)
                case .server: TuwunelServerPane(service: service)
                }
            }
            .safeAreaInset(edge: .top) {
                Picker("Show", selection: $pane) {
                    ForEach(Pane.allCases.filter { isExtended || ![.media, .server].contains($0) }, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            .safeAreaInset(edge: .bottom) {
                if let version { Text(version).font(.caption).foregroundStyle(.secondary).padding(6) }
            }
            .navigationTitle("Server")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .sheetFrame(width: 600, height: 640)
        .environment(\.isTuwunelExtended, isExtended)
        .task {
            isExtended = await service.hasAdminExtensions()
            version = await service.adminServerVersion()
        }
    }
}

extension EnvironmentValues {
    @Entry var isTuwunelExtended = false
}

/// A searched list that loads page by page.
struct AdminList<Item: Identifiable & Sendable, Row: View>: View {
    let prompt: String
    /// Changes when the list has to be read again.
    let revision: Int
    let load: (_ search: String, _ from: String?) async throws -> AdminPage<Item>
    @ViewBuilder let row: (Item) -> Row

    @State private var search = ""
    @State private var items: [Item] = []
    @State private var next: String?
    @State private var total: Int?
    @State private var isLoading = true
    @State private var problem: String?
    /// Counts reads from the start, so a page of an older one is not appended.
    @State private var generation = 0

    var body: some View {
        List {
            TextField(prompt, text: $search)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if let problem { Text(problem).foregroundStyle(.red) }
            ForEach(items, content: row)
            if isLoading {
                ProgressView().frame(maxWidth: .infinity)
            } else if let next {
                Button("Show More") { Task { await read(from: next) } }
            } else if items.isEmpty, problem == nil {
                Text("Nothing found.").foregroundStyle(.secondary)
            }
            if let total { Text("\(total) in all").font(.caption).foregroundStyle(.secondary) }
        }
        .task(id: "\(revision) \(search)") {
            try? await Task.sleep(for: .milliseconds(search.isEmpty ? 0 : 300))
            guard !Task.isCancelled else { return }
            await read(from: nil)
        }
    }

    private func read(from start: String?) async {
        let asked = search
        if start == nil { generation += 1 }
        let mine = generation
        isLoading = true
        problem = nil
        do {
            let page = try await load(asked.trimmingCharacters(in: .whitespacesAndNewlines), start)
            // An answer to what is no longer asked.
            guard mine == generation, asked == search, !Task.isCancelled else { return }
            // The server's pages may overlap when something changed between them.
            let known = Set(start == nil ? [] : items.map(\.id))
            items = (start == nil ? [] : items) + page.items.filter { !known.contains($0.id) }
            next = page.items.isEmpty ? nil : page.next
            total = page.total
        } catch {
            guard mine == generation, asked == search, !Task.isCancelled else { return }
            problem = error.localizedDescription
        }
        isLoading = false
    }
}

// MARK: - Users

private struct AdminUsers: View {
    let service: MatrixService
    @State private var revision = 0
    @State private var isCreating = false

    var body: some View {
        AdminList(prompt: "Search users", revision: revision) {
            try await service.adminUsers(search: $0, from: $1)
        } row: { user in
            NavigationLink { AdminUserPage(service: service, userId: user.id) { revision += 1 } } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(user.displayName ?? user.id).lineLimit(1)
                    Text(user.id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if !user.marks.isEmpty {
                        Text(user.marks.joined(separator: ", ")).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New User", systemImage: "person.badge.plus") { isCreating = true }
            }
        }
        .sheet(isPresented: $isCreating) { NewUserSheet(service: service) { revision += 1 } }
    }
}

private extension AdminUser {
    var marks: [String] {
        var marks: [String] = []
        if isAdmin { marks.append("Administrator") }
        if isDeactivated { marks.append("Deactivated") }
        if isLocked { marks.append("Locked") }
        if isSuspended { marks.append("Suspended") }
        return marks
    }
}

private struct NewUserSheet: View {
    let service: MatrixService
    let onCreate: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var displayName = ""
    @State private var password = ""
    @State private var isAdmin = false
    @State private var task = AdminTask()

    var body: some View {
        NavigationStack {
            Form {
                TextField("Username", text: $name)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                TextField("Display Name", text: $displayName)
                SecureField("Password", text: $password).textContentType(.newPassword)
                Toggle("Administrator", isOn: $isAdmin)
                if let problem = task.problem { Text(problem).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle("New User")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        task.run {
                            _ = try await service.adminCreateUser(
                                name: name, displayName: displayName, password: password, isAdmin: isAdmin
                            )
                            onCreate()
                            dismiss()
                        }
                    }
                    .disabled(name.isEmpty || password.isEmpty || task.isWorking)
                }
            }
        }
        .sheetFrame(width: 400, height: 320)
    }
}

private struct AdminUserPage: View {
    private enum Question: Identifiable {
        case makeAdmin, deactivate, erase
        var id: Self { self }
    }

    let service: MatrixService
    let userId: String
    let onChange: () -> Void

    @State private var user: AdminUser?
    @State private var devices: [AdminDevice] = []
    @Environment(\.isTuwunelExtended) private var isExtended
    @State private var task = AdminTask()
    @State private var question: Question?
    @State private var isResetting = false
    @State private var password = ""

    private var isSelf: Bool { service.userId() == userId }

    var body: some View {
        Form {
            if let problem = task.problem { Text(problem).foregroundStyle(.red) }
            if let user {
                Section {
                    LabeledContent("Matrix ID") { Text(user.id).textSelection(.enabled) }
                    if let name = user.displayName { LabeledContent("Name", value: name) }
                    if let created = user.createdAt {
                        LabeledContent("Created", value: created.formatted(date: .abbreviated, time: .shortened))
                    }
                    if user.isDeactivated { Text("This account is deactivated.").foregroundStyle(.orange) }
                }
                if isSelf {
                    Section { Text("This is your own account.").foregroundStyle(.secondary) }
                } else if !user.isDeactivated {
                    actions(user)
                }
                if !devices.isEmpty {
                    Section("Sessions") { ForEach(devices, content: deviceRow) }
                }
                if isExtended {
                    TuwunelUserSections(service: service, userId: userId) {
                        onChange()
                        Task { await load() }
                    }
                }
            } else if task.problem == nil {
                ProgressView()
            }
        }
        .formStyle(.grouped)
        .disabled(task.isWorking)
        .navigationTitle(user?.displayName ?? userId)
        .task { await load() }
        .alert("Reset Password", isPresented: $isResetting) {
            SecureField("New Password", text: $password)
            Button("Reset and Sign Out Everywhere", role: .destructive) {
                let new = password
                password = ""
                guard !new.isEmpty else { return }
                change { try await service.adminResetPassword(userId, to: new, signOut: true) }
            }
            Button("Cancel", role: .cancel) { password = "" }
        } message: {
            Text("All of \(userId)'s sessions are signed out. Encrypted messages they have no recovery for are lost to them.")
        }
        .confirmationDialog(
            title, isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
            titleVisibility: .visible, presenting: question
        ) { question in
            switch question {
            case .makeAdmin:
                Button("Make Administrator") { change { try await service.adminSet(userId, isAdmin: true) } }
            case .deactivate:
                Button("Deactivate", role: .destructive) { change { try await service.adminDeactivate(userId, erase: false) } }
            case .erase:
                Button("Deactivate and Erase", role: .destructive) {
                    change { try await service.adminDeactivate(userId, erase: true) }
                }
            }
        } message: { question in
            switch question {
            case .makeAdmin: Text("\(userId) will be able to do everything you can here, to you as well.")
            case .deactivate: Text("\(userId) is signed out, leaves every room and cannot sign in again.")
            case .erase: Text("As deactivating, and what \(userId) wrote is hidden from people who join later. This cannot be undone.")
            }
        }
    }

    private var title: String {
        switch question {
        case .makeAdmin: "Make an administrator?"
        case .deactivate: "Deactivate this account?"
        case .erase: "Deactivate and erase this account?"
        case nil: ""
        }
    }

    @ViewBuilder
    private func actions(_ user: AdminUser) -> some View {
        Section {
            Toggle("Administrator", isOn: Binding(get: { user.isAdmin }, set: { value in
                if value { question = .makeAdmin } else { change { try await service.adminSet(userId, isAdmin: false) } }
            }))
            Toggle("Suspended", isOn: Binding(get: { user.isSuspended }, set: { value in
                change { try await service.adminSet(userId, isSuspended: value) }
            }))
            Toggle("Locked", isOn: Binding(get: { user.isLocked }, set: { value in
                change { try await service.adminSet(userId, isLocked: value) }
            }))
        } footer: {
            Text("A suspended user can read but not write. A locked one can do neither until you unlock them.")
        }
        Section {
            Button("Reset Password…") { isResetting = true }
            Button("Deactivate…", role: .destructive) { question = .deactivate }
            Button("Deactivate and Erase…", role: .destructive) { question = .erase }
        }
    }

    private func deviceRow(_ device: AdminDevice) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name ?? device.id)
                Text([device.id, device.address, device.lastSeen?.formatted(date: .abbreviated, time: .shortened)]
                    .compactMap(\.self).joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !isSelf {
                Spacer()
                Button("Sign Out", role: .destructive) {
                    change { try await service.adminSignOut(userId, device: device.id) }
                }
            }
        }
    }

    private func load() async {
        do {
            user = try await service.adminUser(userId)
            devices = try await service.adminDevices(userId)
        } catch {
            if !Task.isCancelled { task.problem = error.localizedDescription }
        }
    }

    /// Reads the account again afterwards: what the server made of it is what shows.
    private func change(_ action: @escaping () async throws -> Void) {
        task.run {
            try await action()
            user = try await service.adminUser(userId)
            devices = try await service.adminDevices(userId)
            onChange()
        }
    }
}

// MARK: - Rooms

private struct AdminRooms: View {
    let service: MatrixService
    @State private var revision = 0
    @State private var direct: Set<String> = []
    @Environment(\.isTuwunelExtended) private var isExtended

    var body: some View {
        AdminList(prompt: "Search rooms", revision: revision) {
            try await service.adminRooms(search: $0, from: $1)
        } row: { room in
            NavigationLink { AdminRoomPage(service: service, room: room) { revision += 1 } } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(room.name ?? room.alias ?? room.id).lineLimit(1)
                    Text("\(direct.contains(room.id) ? "Direct chat, " : "")\(room.members) members, \(room.localMembers) local")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: isExtended) { if isExtended { direct = (try? await service.adminDirectRooms()) ?? [] } }
    }
}

private struct AdminRoomPage: View {
    let service: MatrixService
    let room: AdminRoom
    let onChange: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isBlocked: Bool?
    @State private var asksTakeOver = false
    @Environment(\.isTuwunelExtended) private var isExtended
    @State private var asksDelete = false
    @State private var notice: String?
    @State private var task = AdminTask()

    var body: some View {
        Form {
            if let problem = task.problem { Text(problem).foregroundStyle(.red) }
            if let notice { Text(notice) }
            if task.isWorking { ProgressView() }
            Section {
                LabeledContent("Room ID") { Text(room.id).textSelection(.enabled) }
                if let alias = room.alias { LabeledContent("Address", value: alias) }
                if let creator = room.creator { LabeledContent("Created by", value: creator) }
                LabeledContent("Members", value: "\(room.members), \(room.localMembers) local")
                LabeledContent("Encrypted", value: room.isEncrypted ? "Yes" : "No")
                LabeledContent("In the directory", value: room.isPublic ? "Yes" : "No")
            }
            Section {
                if let isBlocked {
                    Toggle("Blocked", isOn: Binding(get: { isBlocked }, set: { value in
                        task.run {
                            try await service.adminBlock(roomId: room.id, value)
                            self.isBlocked = value
                        }
                    }))
                } else if !task.isWorking {
                    Button("Read Whether It Is Blocked", action: readBlock)
                }
                Button("Make Me an Administrator Here…") { asksTakeOver = true }
                    .confirmationDialog("Join this room as an administrator?", isPresented: $asksTakeOver, titleVisibility: .visible) {
                        Button("Make Me an Administrator") {
                            task.run {
                                try await service.adminTakeOver(roomId: room.id)
                                notice = "You are an administrator of this room, or invited to it as one."
                            }
                        }
                    } message: { Text("Everyone in the room can see this.") }
                Button("Delete Room…", role: .destructive) { asksDelete = true }
                    .confirmationDialog("Delete this room?", isPresented: $asksDelete, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) { delete(block: false) }
                        Button("Delete and Block", role: .destructive) { delete(block: true) }
                    } message: {
                        Text("Everyone on this server leaves \(room.name ?? room.id), and its messages are erased from the server. This cannot be undone.")
                    }
            } footer: {
                Text("Nobody on this server can join a blocked room.")
            }
            if isExtended { TuwunelRoomSections(service: service, roomId: room.id, isEncrypted: room.isEncrypted) }
        }
        .formStyle(.grouped)
        .disabled(task.isWorking)
        .navigationTitle(room.name ?? room.alias ?? "Room")
        .onAppear(perform: readBlock)
    }

    private func readBlock() {
        task.run { isBlocked = try await service.adminIsBlocked(roomId: room.id) }
    }

    private func delete(block: Bool) {
        task.run {
            try await service.adminDelete(roomId: room.id, block: block)
            onChange()
            dismiss()
        }
    }
}

// MARK: - Registration tokens

private struct AdminTokens: View {
    let service: MatrixService
    @State private var tokens: [AdminToken]?
    @State private var task = AdminTask()
    @State private var isCreating = false

    var body: some View {
        List {
            if let problem = task.problem { Text(problem).foregroundStyle(.red) }
            ForEach(tokens ?? []) { token in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(token.id).font(.body.monospaced()).textSelection(.enabled)
                        Text(token.summary).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    ShareLink(item: token.id).labelStyle(.iconOnly)
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        task.run {
                            try await service.adminDelete(token: token.id)
                            tokens = try await service.adminTokens()
                        }
                    }
                    .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
        }
        .overlay {
            if tokens?.isEmpty == true {
                ContentUnavailableView(
                    "No Registration Tokens", systemImage: "ticket",
                    description: Text("A token lets someone create an account here.")
                )
            } else if tokens == nil, task.problem == nil {
                ProgressView()
            }
        }
        .disabled(task.isWorking)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Token", systemImage: "plus") { isCreating = true }.disabled(tokens == nil)
            }
        }
        .confirmationDialog("New registration token", isPresented: $isCreating, titleVisibility: .visible) {
            Button("For One Person, 7 Days") { create(uses: 1, days: 7) }
            Button("For 10 People, 30 Days") { create(uses: 10, days: 30) }
            Button("Without Limit") { create(uses: nil, days: nil) }
        } message: {
            Text("Whoever has it can create an account.")
        }
        .task {
            do { tokens = try await service.adminTokens() } catch {
                if !Task.isCancelled { task.problem = error.localizedDescription }
            }
        }
    }

    private func create(uses: Int?, days: Double?) {
        task.run {
            try await service.adminCreateToken(uses: uses, expiresAt: days.map { .now.addingTimeInterval($0 * 86_400) })
            tokens = try await service.adminTokens()
        }
    }
}

private extension AdminToken {
    var summary: String {
        var parts = [usesAllowed.map { "\(completed) of \($0) used" } ?? "\(completed) used, no limit"]
        if let expiresAt {
            let date = expiresAt.formatted(date: .abbreviated, time: .shortened)
            parts.append(expiresAt < .now ? "expired \(date)" : "until \(date)")
        }
        return parts.joined(separator: ", ")
    }
}
