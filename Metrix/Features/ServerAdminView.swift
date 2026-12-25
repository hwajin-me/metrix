// ServerAdminView.swift
//
// Users, rooms and registration tokens of the homeserver, for its
// administrators. Opened from the Account settings, where the entry shows only
// when the server grants it.

import Foundation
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
            do { try await action() } catch is CancellationError {} catch { problem = error.readableDescription }
        }
    }
}

private struct ServerAdminView: View {
    private enum Pane: String, CaseIterable {
        case users = "Users", rooms = "Rooms", tokens = "Invitations", media = "Files", server = "Server"
        case tools = "Admin API"

        var symbol: String {
            switch self {
            case .users: "person.2"
            case .rooms: "bubble.left.and.bubble.right"
            case .tokens: "ticket"
            case .media: "photo.on.rectangle"
            case .server: "server.rack"
            case .tools: "wrench.and.screwdriver"
            }
        }
    }

    let service: MatrixService
    @Environment(\.dismiss) private var dismiss
    @State private var pane: Pane? = .users
    /// Whether the server is a Tuwunel with tuwunel-ext.
    @State private var isExtended = false
    @State private var version: String?
    @State private var userCount: Int?
    @State private var roomCount: Int?
    @State private var refreshing = false
    @State private var checked: Date?
    @State private var failed = false

    private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let owner = service.userId()
        async let extended = service.hasAdminExtensions()
        async let server = service.adminServerVersion()
        async let users = try? service.adminUsers(search: "", from: nil)
        async let rooms = try? service.adminRooms(search: "", from: nil)
        let result = await (extended, server, users, rooms)
        guard !Task.isCancelled, owner == service.userId() else { return }
        isExtended = result.0
        version = result.1
        userCount = result.2?.total
        roomCount = result.3?.total
        failed = result.2 == nil || result.3 == nil
        checked = .now
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(service.homeserverAddress() ?? "Matrix", systemImage: "server.rack")
                    .font(.headline).textSelection(.enabled)
                Spacer()
                if refreshing { ProgressView().controlSize(.small) }
                else { Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).accessibilityLabel("Refresh Server Information") }
            }
            if let version { Text(version).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if failed { Text("Some statistics are unavailable. Check server support and your permissions.").font(.caption) }
            if let checked { Text("Checked \(checked, style: .time)").font(.caption2).foregroundStyle(.secondary) }
        }.padding(.vertical, 4)
    }

    private func destination(_ item: Pane) -> some View {
        HStack {
            Label(item.rawValue, systemImage: item.symbol)
            Spacer()
            if let count = item == .users ? userCount : item == .rooms ? roomCount : nil {
                Text(count, format: .number).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private var sections: [Pane] {
        Pane.allCases.filter { isExtended || ![.media, .server].contains($0) }
    }

    var body: some View {
        Group {
            #if os(macOS)
            NavigationSplitView {
                List(selection: $pane) {
                    overview.selectionDisabled()
                    ForEach(sections, id: \.self) { section in destination(section).tag(section) }
                }
                .navigationTitle("Administration")
                .navigationSplitViewColumnWidth(min: 180, ideal: 210)
            } detail: {
                NavigationStack { content(pane ?? .users).navigationTitle((pane ?? .users).rawValue) }
                    .id(pane)
            }
            .frame(minWidth: 820, idealWidth: 980, minHeight: 560, idealHeight: 720)
            #else
            NavigationStack {
                List {
                    Section { overview }
                    Section("Manage") {
                        ForEach(sections, id: \.self) { section in
                            NavigationLink { content(section).navigationTitle(section.rawValue) } label: { destination(section) }
                        }
                    }
                }
                .refreshable { await refresh() }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
                .navigationTitle("Administration")
            }
            #endif
        }
        #if os(macOS)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        #endif
        .environment(\.isTuwunelExtended, isExtended)
        .task { await refresh() }
    }

    @ViewBuilder private func content(_ pane: Pane) -> some View {
        switch pane {
        case .users: AdminUsers(service: service)
        case .rooms: AdminRooms(service: service)
        case .tokens: AdminTokens(service: service)
        case .media: TuwunelMedia(service: service)
        case .server: TuwunelServerPane(service: service)
        case .tools: AdminOperations(service: service)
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
    var includes: (Item) -> Bool = { _ in true }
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
            if let problem { Text(problem).foregroundStyle(.red) }
            Section {
                ForEach(items.filter(includes), content: row)
            } header: {
                Text(total.map { "\($0.formatted()) results · \(items.filter(includes).count) shown" }
                    ?? "\(items.filter(includes).count) shown")
            }
            if isLoading {
                ProgressView().frame(maxWidth: .infinity)
            } else if problem != nil {
                Button("Retry") { Task { await read(from: next) } }
            } else if let next {
                Button("Show More") { Task { await read(from: next) } }
            } else if items.filter(includes).isEmpty, problem == nil {
                ContentUnavailableView.search(text: search)
            }

        }
        .searchable(text: $search, prompt: prompt)
        .task(id: "\(revision) \(search)") {
            generation += 1
            items = []
            next = nil
            total = nil
            problem = nil
            isLoading = true
            try? await Task.sleep(for: .milliseconds(search.isEmpty ? 0 : 300))
            guard !Task.isCancelled else { return }
            await read(from: nil)
        }
    }

    private func read(from start: String?) async {
        let asked = search
        generation += 1
        let mine = generation
        isLoading = true
        problem = nil
        do {
            let page = try await load(asked.trimmingCharacters(in: .whitespacesAndNewlines), start)
            // An answer to what is no longer asked.
            guard mine == generation, asked == search, !Task.isCancelled else { return }
            // The server's pages may overlap when something changed between them.
            var known = Set(start == nil ? [] : items.map(\.id))
            items = (start == nil ? [] : items) + page.items.filter { known.insert($0.id).inserted }
            next = page.items.isEmpty || page.next == start ? nil : page.next
            total = page.total
        } catch {
            guard mine == generation, asked == search, !Task.isCancelled else { return }
            problem = error.readableDescription
        }
        isLoading = false
    }
}

// MARK: - Users

private struct AdminUsers: View {
    let service: MatrixService
    @State private var revision = 0
    @State private var isCreating = false
    @State private var filter = UserFilter.all

    private enum UserFilter: String, CaseIterable {
        case all = "All", active = "Active", deactivated = "Deactivated", admins = "Admins"
        func includes(_ user: AdminUser) -> Bool {
            switch self {
            case .all: true
            case .active: !user.isDeactivated
            case .deactivated: user.isDeactivated
            case .admins: user.isAdmin
            }
        }
    }

    var body: some View {
        AdminList(prompt: "Search users", revision: revision, load: {
            try await service.adminUsers(search: $0, from: $1,
                deactivated: filter == .deactivated ? true : filter == .active ? false : nil,
                adminsOnly: filter == .admins)
        }, includes: { filter.includes($0) }) { user in
            NavigationLink { AdminUserPage(service: service, userId: user.id) { revision += 1 } } label: {
                HStack(spacing: UIArea.pages.gap(12)) {
                    AdminAvatar(title: user.title, symbol: "person")
                    VStack(alignment: .leading, spacing: UIArea.pages.gap(4)) {
                        Text(user.title).font(.headline).lineLimit(1)
                        if user.id != user.title {
                            Text(user.id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if !user.marks.isEmpty {
                            ViewThatFits(in: .horizontal) {
                                HStack { ForEach(user.marks, id: \.self) { AdminBadge(title: $0) } }
                                Text(user.marks.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(.vertical, UIArea.pages.gap(4))
                .opacity(user.isDeactivated ? 0.55 : 1)

            }
        }
        .onChange(of: filter) { revision += 1 }
        .safeAreaInset(edge: .top) {
            Picker("User status", selection: $filter) {
                ForEach(UserFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding()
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
    var title: String {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return String(id.drop(while: { $0 == "@" }).prefix(while: { $0 != ":" }))
    }

    var marks: [String] {
        var marks: [String] = []
        if isAdmin { marks.append("Admin") }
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
        SheetStack(
            title: "New User",
            action: SheetAction(
                title: "Create",
                isDisabled: name.isEmpty || password.isEmpty,
                isBusy: task.isWorking,
                perform: create
            )
        ) {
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
        }
        .sheetFrame(width: 440, height: 380)
    }

    private func create() {
        task.run {
            _ = try await service.adminCreateUser(
                name: name, displayName: displayName, password: password, isAdmin: isAdmin
            )
            onCreate()
            dismiss()
        }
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
    @State private var signingOut: AdminDevice?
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
                    Section("Sessions (\(devices.count))") { ForEach(devices, content: deviceRow) }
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
        .navigationTitle(user?.title ?? userId)
        .task { await load() }
        .confirmationDialog("Sign out this session?", isPresented: Binding(
            get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }
        ), titleVisibility: .visible, presenting: signingOut) { device in
            Button("Sign Out", role: .destructive) {
                change { try await service.adminSignOut(userId, device: device.id) }
            }
        }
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
        } header: {
            Text("Account Actions")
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
                    signingOut = device
                }
            }
        }
    }

    private func load() async {
        do {
            user = try await service.adminUser(userId)
            devices = try await service.adminDevices(userId)
        } catch {
            if !Task.isCancelled { task.problem = error.readableDescription }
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
                HStack(spacing: UIArea.pages.gap(12)) {
                    AdminAvatar(title: room.name ?? room.alias ?? "", symbol: "bubble.left.and.bubble.right")
                    VStack(alignment: .leading, spacing: UIArea.pages.gap(4)) {
                        Text(room.name ?? room.alias ?? room.id).font(.headline).lineLimit(1)
                        if room.name != nil || room.alias != nil {
                            Text(room.alias ?? room.id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Text("\(room.members) members · \(room.localMembers) local")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            if room.isEncrypted { AdminBadge(title: "Encrypted") }
                            if room.isPublic { AdminBadge(title: "Public") }
                            if direct.contains(room.id) { AdminBadge(title: "Direct chat") }
                        }
                    }
                }
                .padding(.vertical, UIArea.pages.gap(4))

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
    @State private var deleting: AdminToken?
    @State private var task = AdminTask()
    @State private var isCreating = false

    var body: some View {
        List {
            if let problem = task.problem { Text(problem).foregroundStyle(.red) }
            Section("Registration Tokens (\((tokens ?? []).count))") {
                ForEach(tokens ?? []) { token in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(token.id).font(.body.monospaced()).textSelection(.enabled)
                            Text(token.summary).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        ShareLink(item: token.id).labelStyle(.iconOnly)
                        Button("Delete", systemImage: "trash", role: .destructive) {
                            deleting = token
                        }
                        .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                }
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
        .confirmationDialog("Delete registration token?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { token in
            Button("Delete", role: .destructive) {
                task.run {
                    try await service.adminDelete(token: token.id)
                    tokens = try await service.adminTokens()
                }
            }
        } message: { _ in
            Text("People with this token will no longer be able to register using it.")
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
                if !Task.isCancelled { task.problem = error.readableDescription }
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

private struct AdminOperations: View {
    let service: MatrixService
    @Environment(\.isTuwunelExtended) private var extended
    @State private var search = ""

    var body: some View {
        List {
            ForEach(["GET", "POST", "PUT", "DELETE"], id: \.self) { method in
                Section(method) {
                    ForEach(AdminOperation.all.filter {
                        $0.method == method && (extended || !$0.extended) &&
                        (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) ||
                         $0.route.localizedCaseInsensitiveContains(search))
                    }) { operation in
                        NavigationLink {
                            AdminOperationForm(service: service, operation: operation)
                                .id(operation.id)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(operation.title)
                                Text(operation.route).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Search operations or paths")
    }
}

private struct AdminOperationForm: View {
    let service: MatrixService
    let operation: AdminOperation
    @State private var values: [String: String] = [:]
    @State private var query = "{}"
    @State private var bodyText = "{}"
    @State private var task = AdminTask()
    @State private var confirm = false
    @State private var result: String?

    var body: some View {
        Form {
            Section(operation.method + " " + operation.route) {
                ForEach(operation.fields, id: \.self) { field in
                    TextField(String(field.dropFirst()), text: Binding<String>(
                        get: { values[field] ?? "" }, set: { values[field] = $0 }
                    ))
                }
            }
            Section {
                TextField("Query", text: $query, axis: .vertical).font(.body.monospaced())
            } header: {
                Text("Query parameters")
            } footer: {
                Text("Use JSON with string values, for example {\"limit\":\"50\"}.")
            }
            if operation.method != "GET" {
                Section("JSON body") {
                    TextField("Body", text: $bodyText, axis: .vertical)
                        .lineLimit(3...15).font(.body.monospaced())
                }
            }
            Section {
                if task.isWorking { ProgressView() }
                else if operation.method == "GET" { Button("Fetch", action: submit) }
                else { Button("Review Changes…") { confirm = true } }
                if let problem = task.problem { Text(problem).foregroundStyle(.red) }
            }
            if let result {
                Section("Response") {
                    Text(verbatim: result).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .autocorrectionDisabled()
        #if os(iOS)
        .textInputAutocapitalization(.never)
        #endif
        .disabled(task.isWorking)
        .navigationTitle(operation.title)
        .onAppear {
            if bodyText == "{}" { bodyText = operation.example }
            if query == "{}" { query = operation.queryExample }
        }
        .confirmationDialog(operation.title, isPresented: $confirm, titleVisibility: .visible) {
            Button("Apply to Server", role: .destructive, action: submit)
        } message: {
            Text("This may be irreversible. Server: \(service.homeserverAddress() ?? "")\n\(operation.fields.compactMap { values[$0] }.joined(separator: " · "))\n\(query)\n\(bodyText)")
        }
    }

    private func submit() {
        result = nil
        task.run {
            result = try await service.runAdminOperation(operation, values: values, query: query, body: bodyText)
        }
    }
}
