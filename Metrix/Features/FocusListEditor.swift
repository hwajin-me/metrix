import RelayInterface
import SwiftUI

struct FocusListSettings: View {
    @Environment(\.matrixService) private var service
    @AppStorage(FocusLists.key) private var data = Data()
    @AppStorage(FocusAudience.activeKey, store: NotificationIcon.defaults) private var active = ""
    @AppStorage(MessageFilterSettings.conditionsKey) private var directConditions = Data()
    @State private var editing: FocusAudience?
    @State private var deleting: FocusAudience?

    var body: some View {
        let lists = (try? PropertyListDecoder().decode([FocusAudience].self, from: data)) ?? []
        let owner = service.userId()
        let mine = lists.filter { $0.owner == owner }
        VStack(alignment: .leading, spacing: 12) {
            if !directConditions.isEmpty {
                Label("Sender or text filter active in Apple Focus", systemImage: "line.3.horizontal.decrease.circle")
                    .font(.footnote)
            }
            if !active.isEmpty && active != FocusAudience.directID {
                if let selected = mine.first(where: { $0.id == active }) {
                    LabeledContent("Active message list", value: selected.name)
                } else {
                    Label("Messages silenced", systemImage: "bell.slash")
                    Text("This list is unavailable. Choose another list or remove it in Message defaults or Apple Focus.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(mine) { list in
                HStack {
                    Button { editing = list } label: {
                        VStack(alignment: .leading) {
                            Text(list.name).foregroundStyle(Color.accentColor)
                            if list.mode == .account {
                                Text("This account").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text(list.mode == .allow ? "Allow selected" : "Silence selected")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text("Senders \(list.senders.count) · Conversations \(list.rooms.count)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .accessibilityHint("Edit this Focus list")
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = list }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("Delete \(list.name)")
                        .accessibilityIdentifier("notifications.focus.delete")
                }
            }
            if let owner, !owner.isEmpty {
                Button("New Focus List", systemImage: "plus.circle") { editing = FocusAudience(owner: owner) }
                    .accessibilityIdentifier("notifications.focus.new")
            }
        }
        .sheet(item: $editing) { list in FocusListEditor(draft: list) }
        .confirmationDialog("Delete this Focus list?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { item in
            Button("Delete", role: .destructive) {
                guard service.userId() == item.owner else { return }
                let current = FocusLists.read()
                guard current.contains(item) else { return }
                FocusLists.write(current.filter { $0.id != item.id })
            }
        } message: { _ in
            Text("Remove this list from any Apple Focus that uses it. An unavailable list keeps messages quiet.")
        }
    }
}

struct FocusListEditor: View {
    @Environment(\.matrixService) private var service
    @Environment(\.dismiss) private var dismiss
    private let original: FocusAudience
    @State private var draft: FocusAudience
    @State private var confirmDiscard = false
    @State private var stale = false
    @State private var baseline: FocusAudience?

    init(draft: FocusAudience) {
        original = draft
        _draft = State(initialValue: draft)
        _baseline = State(initialValue: FocusLists.read().first { $0.id == draft.id })
    }

    @State private var query = ""
    @State private var otherNames: [String] = []
    @State private var source = Source.people
    @State private var choices: [Source: [Choice]] = [:]

    private enum Source: CaseIterable { case people, contacts, rooms }
    private struct ChoiceRequest: Equatable {
        let source: Source
        let revision: Int
        let roomCount: Int
    }
    nonisolated private struct Choice: Identifiable, Sendable {
        let id: String
        let title: String
    }

    private var duplicate: Bool {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && otherNames.contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    private var canSave: Bool { draft.valid && service.userId() == draft.owner && !duplicate }

    private var explanation: LocalizedStringKey {
        switch draft.mode {
        case .account: "All messages for this account can alert. Your selections are kept for later."
        case .allow: "Only selected senders or conversations can alert for this account."
        case .silence: "Selected senders or conversations stay quiet. Other messages for this account can alert."
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("List name", text: $draft.name)
                        .accessibilityIdentifier("notifications.focus.name")
                        .accessibilityHint(duplicate ? "Choose a different list name." : "Name this list for Apple Focus.")
                    if duplicate {
                        Label("Choose a different list name.", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red).font(.callout)
                    }
                    LabeledContent("Receiving account", value: draft.owner)
                    MessageTypePicker(selection: Binding(get: { draft.alerts ?? .standard }, set: {
                        draft.alerts = $0 == .standard ? nil : $0
                    })).accessibilityIdentifier("notifications.focus.type")
                    Picker("Rule", selection: $draft.mode) {
                        Text("Entire account").tag(FocusAudience.Mode.account)
                        Text("Allow selected").tag(FocusAudience.Mode.allow)
                        Text("Silence selected").tag(FocusAudience.Mode.silence)
                    }
                } footer: {
                    Text(explanation)
                    Text("Messages must also match the alert type selected in Apple Focus or Message defaults.")
                    if draft.mode != .account && draft.senders.isEmpty && draft.rooms.isEmpty {
                        Text("Select at least one sender or conversation to save.")
                    }
                }
                if draft.mode != .account { selection }
                Section {
                    Text("Lists are stored on this device and removed on sign-out. Changes to a contact card do not change your selection.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(original.name.isEmpty ? "New Focus List" : "Edit Focus List")
            .interactiveDismissDisabled(draft != original)
            .alert("List changed", isPresented: $stale) {
                Button("Close") { dismiss() }
            } message: {
                Text("Another window changed this list or used its name. Reopen the list to review the latest settings.")
            }
            .confirmationDialog("Discard changes?", isPresented: $confirmDiscard) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
            .onChange(of: duplicate) {
                if duplicate { AccessibilityNotification.Announcement(String(localized: "Choose a different list name.")).post() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if draft == original { dismiss() } else { confirmDiscard = true }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard canSave else { return }
                        guard let lists = FocusLists.updating(draft, expected: baseline, in: FocusLists.read()) else {
                            stale = true
                            return
                        }
                        FocusLists.write(lists)
                        dismiss()
                    }.disabled(!canSave)
                }
            }
            .onAppear { otherNames = FocusLists.read().filter { $0.id != draft.id }.map(\.name) }
            .task(id: ChoiceRequest(source: source, revision: source == .contacts ? ContactsDirectory.shared.revision : 0,
                                    roomCount: service.rooms.count)) { await loadChoices() }
            .onChange(of: source) { query = "" }
            .onChange(of: service.userId()) { dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 560, minHeight: 500, idealHeight: 640)
        #endif
    }

    @ViewBuilder private var selection: some View {
        Section {
            DisclosureGroup("Selected senders (\(draft.senders.count))") {
                ForEach(draft.senders.sorted(), id: \.self) { id in choice(.init(id: id, title: id), room: false) }
            }
            DisclosureGroup("Selected conversations (\(draft.rooms.count))") {
                ForEach(draft.rooms.sorted(), id: \.self) { id in choice(.init(id: id, title: id), room: true) }
            }
            Picker("Source", selection: $source) {
                Text("Matrix").tag(Source.people)
                Text("Contacts").tag(Source.contacts)
                Text("Rooms").tag(Source.rooms)
            }.pickerStyle(.segmented)
            TextField(source == .rooms ? "Search conversations" : "Search or paste a Matrix ID", text: $query)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .accessibilityIdentifier("notifications.focus.search")
            if source != .rooms, let id = ContactMatcher.matrixID(query), !draft.senders.contains(id) {
                Button("Add \(id)") { draft.senders.insert(id); query = "" }
            }
            let matches = (choices[source] ?? []).lazy.filter {
                query.isEmpty || $0.title.localizedStandardContains(query) || $0.id.localizedStandardContains(query)
            }
            let rows = Array(matches.prefix(81))
            if rows.isEmpty && (source == .rooms || ContactMatcher.matrixID(query) == nil) {
                if !query.isEmpty {
                    Text("No matches. Try a different name or ID.").foregroundStyle(.secondary)
                } else {
                    switch source {
                    case .people: Text("No direct conversations yet. Paste a Matrix ID to add a sender.")
                    case .contacts: Text("No linked contacts. Check Contacts settings or paste a Matrix ID.")
                    case .rooms: Text("No joined conversations yet.")
                    }
                }
            }
            ForEach(rows.prefix(80)) { row in choice(row, room: source == .rooms) }
            if rows.count > 80 { Text("Search to narrow the results.").font(.footnote) }
        } footer: {
            switch source {
            case .people: Text("Each selected Matrix ID matches across rooms and Spaces. You can also paste an ID such as @alex:example.org.")
            case .contacts: Text("Choose each Matrix ID to include. A linked person may have multiple IDs.")
            case .rooms: Text("Selecting a conversation matches every sender in it.")
            }
        }
    }

    private func choice(_ row: Choice, room: Bool) -> some View {
        let selected = (room ? draft.rooms : draft.senders).contains(row.id)
        return Button {
            if room {
                if selected { draft.rooms.remove(row.id) } else { draft.rooms.insert(row.id) }
            } else {
                if selected { draft.senders.remove(row.id) } else { draft.senders.insert(row.id) }
            }
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(row.title)
                    if row.title != row.id { Text(row.id).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            }.frame(minHeight: 40).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func loadChoices() async {
        guard draft.owner == service.userId() else { return }
        let requested = source
        choices[requested] = nil
        var table = [String: String]()
        let server = service.ownServer
        let linked = requested == .contacts && ContactLinks.account == draft.owner
        for (index, room) in service.rooms.enumerated() {
            if index.isMultiple(of: 128) {
                await Task.yield()
                guard !Task.isCancelled else { return }
            }
            guard !room.isSpace, room.membership == .joined else { continue }
            if requested == .rooms { table[room.id] = room.name; continue }
            guard let raw = room.directUserId, let id = ContactMatcher.matrixID(raw),
                  id != draft.owner, table[id] == nil else { continue }
            if requested == .people { table[id] = room.name }
            else if linked { table[id] = ContactLinks.person(for: room, ownServer: server)?.name }
        }
        if requested == .contacts {
            for (index, card) in ContactsDirectory.shared.matrixCards(sorted: false).enumerated() {
                if index.isMultiple(of: 128) {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                }
                for field in card.fields {
                    guard let id = ContactMatcher.matrixID(field.matrixID), id != draft.owner, table[id] == nil,
                          ContactsDirectory.shared.person(matrixID: id)?.id == card.person.id else { continue }
                    table[id] = card.person.name
                }
            }
        }
        let rows = await Self.sortedChoices(table)
        guard !Task.isCancelled, requested == source, draft.owner == service.userId() else { return }
        choices[requested] = rows
    }

    @concurrent private static func sortedChoices(_ table: [String: String]) async -> [Choice] {
        table.map { Choice(id: $0.key, title: $0.value) }.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

/// Group members can be selected even without a DM or address-book entry.
struct FocusListShortcut: View {
    @Environment(\.matrixService) private var service
    @AppStorage(FocusLists.key) private var data = Data()
    @State private var editing: FocusAudience?
    let target: AlertTarget

    var body: some View {
        if let owner = service.userId(), !(service is DemoMatrixService) {
            let lists = (try? PropertyListDecoder().decode([FocusAudience].self, from: data)) ?? []
            Section("Apple Focus") {
                Menu("Add to Focus List", systemImage: "person.crop.circle.badge.plus") {
                    Button("New Focus List") { edit(FocusAudience(owner: owner)) }
                    ForEach(lists.filter { $0.owner == owner && $0.mode != .account }) { list in
                        Button(list.name) { edit(list) }
                    }
                }
            }
            .sheet(item: $editing) { list in FocusListEditor(draft: list) }
        }
    }

    private func edit(_ list: FocusAudience) {
        var updated = list
        switch target {
        case .person(let id): updated.senders.insert(FocusAudience.canonical(id))
        case .room(let id): updated.rooms.insert(id)
        default: return
        }
        editing = updated
    }
}
