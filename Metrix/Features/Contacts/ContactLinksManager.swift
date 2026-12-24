import RelayInterface
import SwiftUI

/// The label that marks a Matrix ID on a card, saved once it is typed out.
struct ContactLabelField: View {
    @State private var label = ContactsDirectory.shared.customLabel
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Label", text: $label, prompt: Text(ContactLinkFields.standardLabel))
            .focused($focused)
            .autocorrectionDisabled()
            .onSubmit(save)
            .onChange(of: focused) { if !focused { save() } }
            .onDisappear(perform: save)
            .accessibilityIdentifier("contacts.label")
    }

    private func save() {
        let typed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        label = typed.isEmpty ? ContactLinkFields.standardLabel : typed
        ContactsDirectory.shared.customLabel = label
    }
}

/// How many conversations show a contact, and the way to manage them.
struct ContactLinksSection: View {
    @Environment(\.matrixService) private var matrixService
    @State private var managing = false

    var body: some View {
        let ownServer = matrixService.ownServer
        let count = matrixService.rooms.count { ContactLinks.person(for: $0, ownServer: ownServer) != nil }
        Section {
            Button { managing = true } label: {
                LabeledContent {
                    HStack(spacing: UIArea.pages.gap(6)) {
                        Text(count.formatted())
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                } label: { Text("Manage Links").foregroundStyle(Color.primary) }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("contacts.manage")
            // On the row: on a section, every row would present it.
            .sheet(isPresented: $managing) { ContactLinksManager() }
        } footer: {
            Text("See which contact each conversation shows and why, change or remove it, and edit the Matrix IDs on your contacts\u{2019} cards.")
        }
    }
}

/// Every conversation that shows a contact, by the reason it does, the ones
/// told not to, and the Matrix IDs on the contacts' cards.
struct ContactLinksManager: View {
    @Environment(\.matrixService) private var matrixService
    @State private var query = ""
    @State private var choosing: RoomSummary?
    @State private var adding = false
    @State private var removing: CardField?
    @State private var problem: String?
    @State private var confirmsStale = false

    private struct CardField: Identifiable {
        let person: ContactPerson
        let field: ContactMatrixField
        var id: String { person.id + field.id }
    }

    private struct Linked: Identifiable {
        let room: RoomSummary
        let person: ContactPerson
        let source: ContactLinks.Source
        var id: String { room.id }
    }

    var body: some View {
        let directory = ContactsDirectory.shared
        let _ = directory.revision
        let ownServer = matrixService.ownServer
        let rooms = matrixService.rooms
        let linked = rooms.compactMap { room -> Linked? in
            guard let person = ContactLinks.person(for: room, ownServer: ownServer),
                  matches(room.name, person.name) || ContactLinks.linkedIDs(room.id).dropFirst().contains(where: {
                      directory.person(id: $0).map { matches($0.name) } == true
                  }) else { return nil }
            let source = ContactLinks.source(for: room, matched: person, ownServer: ownServer)
            return Linked(room: room, person: person, source: source)
        }
        let declined = rooms.filter { ContactLinks.declinedRooms.contains($0.id) && matches($0.name) }
        let present = Set(rooms.map(\.id))
        // Links whose conversation was left, or whose contact was deleted.
        // Only with both loaded: until then every link would look unused.
        let isLoaded = directory.enabled && directory.isAuthorized && directory.contactCount > 0 && !rooms.isEmpty
        let stale = !isLoaded ? [:] : ContactLinks.userLinks.filter { !present.contains($0.key) || directory.person(id: $0.value) == nil }
        let cards = directory.matrixCards().filter { matches($0.person.name, $0.fields.map(\.matrixID).joined(separator: " ")) }

        SheetStack(title: "Contact Links", search: $query, searchPrompt: "Find a conversation or contact") {
            Form {
                section("Linked by You", linked.filter { $0.source == .user },
                        footer: "You chose these contacts.")
                section("From Contact Cards", linked.filter { $0.source == .card },
                        footer: "The person\u{2019}s Matrix ID is on the contact\u{2019}s card.")
                section("Matched by Bridge", linked.filter { $0.source == .bridge },
                        footer: "The bridge account carries the contact\u{2019}s number or address.")
                if !declined.isEmpty {
                    Section {
                        ForEach(declined) { room in
                            HStack {
                                AvatarView(name: room.name, mxcURL: room.avatarURL, size: UIArea.pages.size(32), symbol: room.avatarSymbol)
                                Text(room.name).lineLimit(1)
                                Spacer()
                                Button("Allow Again") { ContactLinks.reset(roomID: room.id) }.buttonStyle(.borderless)
                            }
                        }
                    } header: { Text("Not Showing a Contact") }
                }
                if !stale.isEmpty, query.isEmpty {
                    Section {
                        Button("Remove \(stale.count) Unused Links\u{2026}", role: .destructive) { confirmsStale = true }
                            .confirmationDialog("Remove \(stale.count) unused links?", isPresented: $confirmsStale, titleVisibility: .visible) {
                                Button("Remove Links", role: .destructive) {
                                    for id in stale.keys { ContactLinks.reset(roomID: id) }
                                }
                            }
                    } footer: {
                        Text("Their conversation or contact isn\u{2019}t on this device. A contact that is still syncing returns by itself.")
                    }
                }
                Section {
                    ForEach(cards, id: \.person.id) { card in
                        VStack(alignment: .leading, spacing: UIArea.pages.gap(6)) {
                            Text(card.person.name)
                            ForEach(card.fields) { field in
                                HStack {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(field.matrixID).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                                        Text(LocalizedStringKey(field.title)).font(.caption)
                                    }
                                    .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("Remove", systemImage: "minus.circle", role: .destructive) {
                                        removing = CardField(person: card.person, field: field)
                                    }
                                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                    Button("Add Matrix ID to a Contact\u{2026}", systemImage: "plus") { adding = true }
                        .accessibilityIdentifier("contacts.addID")
                } header: {
                    Text("Matrix IDs on Contact Cards")
                } footer: {
                    Text("Saved in Contacts as an instant message address labelled \u{201C}\(directory.customLabel)\u{201D}, so your other devices link these people too.")
                }
            }
            .formStyle(.grouped)
        }
        .sheetFrame(width: 520, height: 600)
        .sheet(item: $choosing) { ContactPickerSheet(room: $0) }
        .sheet(isPresented: $adding) { ContactMatrixIDSheet() }
        .confirmationDialog("Remove this Matrix ID from the contact\u{2019}s card?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { item in
            Button("Remove from \(item.person.name)", role: .destructive) {
                attempt { try await ContactsDirectory.shared.removeMatrixField(item.field, from: item.person.id) }
            }
        } message: { Text($0.field.matrixID) }
        .alert("The Contact Couldn\u{2019}t Be Changed", isPresented: Binding(
            get: { problem != nil }, set: { if !$0 { problem = nil } }
        )) {} message: { Text(problem ?? "") }
    }

    private func matches(_ values: String...) -> Bool {
        let term = query.trimmingCharacters(in: .whitespaces)
        return term.isEmpty || values.contains { $0.localizedStandardContains(term) }
    }

    private func attempt(_ work: @escaping () async throws -> Void) {
        Task { do { try await work() } catch { problem = error.localizedDescription } }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ items: [Linked], footer: LocalizedStringKey) -> some View {
        if !items.isEmpty {
            Section { ForEach(items) { row($0) } } header: { Text(title) } footer: { Text(footer) }
        }
    }

    private func row(_ item: Linked) -> some View {
        HStack(spacing: UIArea.pages.gap(10)) {
            ContactAvatarView(room: item.room, size: UIArea.pages.size(32))
            VStack(alignment: .leading, spacing: 1) {
                Text(item.person.name).lineLimit(1)
                let others = ContactLinks.linkedIDs(item.room.id).dropFirst().compactMap { ContactsDirectory.shared.person(id: $0)?.name }
                if !others.isEmpty {
                    HStack {
                        ForEach(Array(ContactLinks.linkedIDs(item.room.id).dropFirst().prefix(3)), id: \.self) { id in
                            if let person = ContactsDirectory.shared.person(id: id) { LinkedContactThumbnail(person: person) }
                        }
                        Text(others.joined(separator: ", ")).font(.caption).lineLimit(2)
                    }
                }
                Text(item.room.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Menu("Edit Link", systemImage: "ellipsis.circle") {
                Button("Change Contact\u{2026}", systemImage: "person.crop.circle") { choosing = item.room }
                if item.source != .card, let userId = item.room.directUserId {
                    Button("Save Matrix ID to Contact Card", systemImage: "square.and.arrow.down") {
                        attempt { try await ContactsDirectory.shared.addMatrixID(userId, to: item.person.id) }
                    }
                }
                Divider()
                if item.source == .user {
                    Button("Remove Link", systemImage: "link.badge.minus") { ContactLinks.reset(roomID: item.room.id) }
                }
                Button("Don\u{2019}t Show a Contact", systemImage: "person.crop.circle.badge.minus", role: .destructive) {
                    ContactLinks.unlink(item.room)
                }
            }
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .fixedSize()
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            #endif
        }
    }
}

/// Writes a Matrix ID on the card of a contact the user picks.
struct ContactMatrixIDSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var matrixID = ""
    @State private var query = ""
    @State private var chosen: ContactPerson?
    @State private var isSaving = false
    @State private var problem: String?

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespaces)
        let people = ContactsDirectory.shared.people().filter { term.isEmpty || $0.name.localizedStandardContains(term) }
        SheetStack(title: "Add Matrix ID", search: $query, searchPrompt: "Find a contact") {
            Form {
                Section {
                    TextField("Matrix ID", text: $matrixID, prompt: Text(verbatim: "@name:example.org"))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    Button(isSaving ? "Saving\u{2026}" : "Save to \(chosen?.name ?? "Contact")", action: save)
                        .disabled(chosen == nil || ContactMatcher.matrixID(matrixID) == nil || isSaving)
                } footer: {
                    if let problem { Text(problem).foregroundStyle(.red) }
                }
                Section("Contact") {
                    ForEach(people) { person in
                        Button { chosen = person } label: {
                            HStack {
                                Text(person.name).foregroundStyle(Color.primary)
                                Spacer()
                                if person.id == chosen?.id {
                                    Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Chosen")
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .sheetFrame(width: 420, height: 520)
    }

    private func save() {
        guard let chosen else { return }
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await ContactsDirectory.shared.addMatrixID(matrixID, to: chosen.id)
                dismiss()
            } catch { problem = error.localizedDescription }
        }
    }
}
