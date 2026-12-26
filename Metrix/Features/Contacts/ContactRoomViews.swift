// ContactRoomViews.swift
// Metrix
//
// SPDX-License-Identifier: Apache-2.0

import RelayInterface
import SwiftUI

/// Which contact a conversation belongs to.
///
/// A room's name and a person's display name are whatever someone in the
/// room made them, so neither may put a contact's name and photo on a
/// conversation by itself: anyone could pass for anyone. A conversation gets
/// a contact in one of three ways only:
///
/// - The user linked them (``link(_:to:)``).
/// - The other person's Matrix ID, which the server vouches for, stands in
///   the contact's card.
/// - That Matrix ID is of the user's own homeserver and carries the
///   contact's number or address, as the accounts a bridge makes do
///   (`@imessage_8210…:own.server`), and the user said that only bridges
///   make such accounts there (``trustsBridgesKey``). On a server where
///   anyone may register, anyone could pick such a name.
///
/// Links belong to the account that made them: the next account to sign in
/// on this device starts with none.
///
/// Anything else that looks like a contact is a suggestion (``suggestion(for:)``)
/// until the user says so.
@MainActor
enum ContactLinks {
    private static let rulesKey = "contacts.spaceFields"
    private static let moreKey = "contacts.additionalLinks"
    static let linksKey = "contacts.roomLinks"
    static let declinedKey = "contacts.declinedRooms"
    static let trustsBridgesKey = "contacts.trustsOwnServerBridges"

    /// The signed-in account, whose links these are. Set by the app as the
    /// account changes.
    static var account: String?

    private static func key(_ base: String) -> String? { account.map { base + "." + $0 } }

    /// What is stored, read once rather than for each room of each list:
    /// read again when the account changes or this device writes it.
    private struct Stored {
        let account: String?
        let links: [String: String]
        let additional: [String: [String]]
        let rules: [String: Int]
        let declined: Set<String>
    }
    private static var cache: Stored?


    private static var stored: Stored {
        if let cache, cache.account == account { return cache }
        let fresh = Stored(
            account: account,
            links: key(linksKey).flatMap { UserDefaults.standard.dictionary(forKey: $0) as? [String: String] } ?? [:],
            additional: key(moreKey).flatMap { UserDefaults.standard.dictionary(forKey: $0) as? [String: [String]] } ?? [:],
            rules: key(rulesKey).flatMap { UserDefaults.standard.dictionary(forKey: $0) as? [String: Int] } ?? [:],
            declined: Set(key(declinedKey).flatMap { UserDefaults.standard.stringArray(forKey: $0) } ?? [])
        )
        cache = fresh
        return fresh
    }

    private static var links: [String: String] {
        get { stored.links }
        set {
            if let key = key(linksKey) { UserDefaults.standard.set(newValue, forKey: key) }
            cache = nil
        }
    }

    private static var declined: Set<String> {
        get { stored.declined }
        set {
            if let key = key(declinedKey) { UserDefaults.standard.set(newValue.sorted(), forKey: key) }
            cache = nil
        }
    }

    /// Whether the user said that only bridges make accounts with numbers
    /// and addresses in their names on this server. Said of one server, it
    /// says nothing of the next one signed in to.
    static func trustsBridges(on server: String?) -> Bool {
        guard let server else { return false }
        return UserDefaults.standard.bool(forKey: trustsBridgesKey + "." + server.lowercased())
    }

    static func setTrustsBridges(_ trusts: Bool, on server: String?) {
        guard let server else { return }
        UserDefaults.standard.set(trusts, forKey: trustsBridgesKey + "." + server.lowercased())
        ContactsDirectory.shared.touch()
    }

    /// Forgets what an account linked, when it signs out for good.
    static func forget(account: String) {
        for base in [linksKey, declinedKey, rulesKey, moreKey] { UserDefaults.standard.removeObject(forKey: base + "." + account) }
        cache = nil
    }

    static func allowed(in spaces: Set<String>) -> ContactLinkFields {
        _ = ContactsDirectory.shared.revision
        return .allowed(in: spaces, rules: stored.rules)
    }

    static func setAllowed(_ fields: ContactLinkFields, in space: String, for owner: String) {
        guard owner == account, let key = key(rulesKey) else { return }
        var rules = stored.rules
        rules[space] = fields == .all ? nil : fields.rawValue
        UserDefaults.standard.set(rules, forKey: key)
        cache = nil
        ContactsDirectory.shared.touch()
    }

    /// The contact a conversation shows.
    static func person(for room: RoomSummary, ownServer: String?) -> ContactPerson? {
        let directory = ContactsDirectory.shared
        guard directory.enabled, directory.isAuthorized, !room.isSpace else { return nil }
        if declined.contains(room.id) { return nil }
        if let id = links[room.id] { return directory.person(id: id) }
        guard let userId = room.directUserId else { return nil }
        return vouched(userId, ownServer: ownServer, allowed: allowed(in: room.parentSpaceIds))
    }

    /// The contact of a Matrix ID that the server vouches for.
    static func vouched(_ userId: String, ownServer: String?, allowed: ContactLinkFields = .all) -> ContactPerson? {
        let directory = ContactsDirectory.shared
        if trustsBridges(on: ownServer), isBridged(userId, ownServer: ownServer) {
            // An RCS service may be saved by its number or its full email.
            // Resolve both together so two different cards remain ambiguous.
            return directory.person(roomName: nil, directUserId: userId,
                                    directDisplayName: trustedServiceNumber(userId), allowed: allowed)
        }
        // Elsewhere only the ID as a whole counts, not what its name carries.
        guard !allowed.isDisjoint(with: .matrixIDs) else { return nil }
        return directory.person(matrixID: userId)
    }

    /// Only used after verifying the bridge's server. Never read a number from a room title.
    nonisolated static func trustedServiceNumber(_ userId: String) -> String? {
        guard userId.hasPrefix("@"), userId.contains(":"), let bridge = BridgeAddress(userId),
              bridge.address != bridge.display else { return nil }
        return bridge.display
    }

    /// Whether an account is of the user's own server, where a number or an
    /// address in its name was put by a bridge and not by its owner.
    nonisolated static func isBridged(_ userId: String, ownServer: String?) -> Bool {
        guard let ownServer, let colon = userId.firstIndex(of: ":") else { return false }
        return userId[userId.index(after: colon)...].lowercased() == ownServer.lowercased()
    }

    /// A contact the conversation's name points at, for the user to confirm.
    static func suggestion(for room: RoomSummary, ownServer: String?) -> ContactPerson? {
        guard !room.isSpace, links[room.id] == nil, !declined.contains(room.id),
              person(for: room, ownServer: ownServer) == nil else { return nil }
        return ContactsDirectory.shared.person(roomName: room.name, directUserId: room.directUserId, directDisplayName: nil, allowed: allowed(in: room.parentSpaceIds))
    }

    /// Why a conversation shows its contact.
    enum Source { case user, card, bridge }

    static func source(for room: RoomSummary, matched person: ContactPerson, ownServer: String?) -> Source {
        if links[room.id] != nil { return .user }
        // Only a trusted local bridge could have matched anything besides the full ID.
        guard let userId = room.directUserId, trustsBridges(on: ownServer),
              isBridged(userId, ownServer: ownServer) else { return .card }
        guard !allowed(in: room.parentSpaceIds).isDisjoint(with: .matrixIDs) else { return .bridge }
        return ContactsDirectory.shared.person(matrixID: userId)?.id == person.id ? .card : .bridge
    }

    /// Every link the user made, by room, also of rooms no longer here.
    static var userLinks: [String: String] { links }
    /// The rooms the user said show no contact.
    static var declinedRooms: Set<String> { declined }

    /// Takes back a link, or a refusal: the conversation is as if never
    /// decided, and may be suggested again.
    private static var additional: [String: [String]] {
        get { stored.additional }
        set {
            if let key = key(moreKey) { UserDefaults.standard.set(newValue, forKey: key) }
            cache = nil
        }
    }
    static func roomsLinked(to id: String) -> [String] {
        let other = additional
        return links.compactMap { room, primary in
            primary == id || other[room]?.contains(id) == true ? room : nil
        }.sorted()
    }
    static func linkedIDs(_ room: String) -> [String] {
        guard let first = links[room] else { return [] }
        return [first] + (additional[room] ?? []).filter { $0 != first }
    }
    static func setPeople(_ ids: [String], room: String) {
        guard account != nil else { return }
        var seen = Set<String>()
        let ordered = ids.filter { !$0.isEmpty && seen.insert($0).inserted }
        links[room] = ordered.first
        additional[room] = ordered.count > 1 ? Array(ordered.dropFirst()) : nil
        declined.remove(room)
        ContactsDirectory.shared.touch()
    }

    static func reset(roomID: String) {
        additional[roomID] = nil
        if links[roomID] != nil { links[roomID] = nil }
        if declined.contains(roomID) { declined.remove(roomID) }
        ContactsDirectory.shared.touch()
    }

    static func link(_ room: RoomSummary, to person: ContactPerson) {
        setPeople([person.id], room: room.id)
    }

    /// Shows the conversation as itself, whatever it looks like.
    static func unlink(_ room: RoomSummary) {
        additional[room.id] = nil
        links[room.id] = nil
        declined.insert(room.id)
        ContactsDirectory.shared.touch()
    }
}

/// The server part of the signed-in user's Matrix ID.
private struct OwnServerKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var ownServer: String? {
        get { self[OwnServerKey.self] }
        set { self[OwnServerKey.self] = newValue }
    }
}

extension MatrixServiceProtocol {
    /// The server part of the signed-in user's Matrix ID.
    @MainActor var ownServer: String? {
        guard let userId = userId(), let colon = userId.firstIndex(of: ":") else { return nil }
        return String(userId[userId.index(after: colon)...])
    }
}

/// A conversation's name: the contact's, or else the room's own.
struct ContactNameText: View {
    let room: RoomSummary
    @Environment(\.matrixService) private var matrixService

    var body: some View {
        Text(ContactLinks.person(for: room, ownServer: matrixService.ownServer)?.name ?? room.name)
    }
}

/// A conversation's picture: the contact's photo where there is one, or else
/// the room's avatar.
struct ContactAvatarView: View {
    let room: RoomSummary
    let size: CGFloat
    @Environment(\.matrixService) private var matrixService

    var body: some View {
        if let owner = matrixService.userId() {
            PersonalConversationAvatar(room: room, size: size, owner: owner)
        } else {
            DefaultConversationAvatar(room: room, size: size)
        }
    }
}

struct DefaultConversationAvatar: View {
    let room: RoomSummary
    let size: CGFloat
    @Environment(\.matrixService) private var matrixService
    @State private var photo: (id: String, image: PlatformImage)?

    var body: some View {
        let person = ContactLinks.person(for: room, ownServer: matrixService.ownServer)
        Color.clear
            .frame(width: size, height: size)
            .overlay {
                if let photo, photo.id == person?.id, person?.hasImage == true {
                    AvatarPhoto(image: photo.image, size: size)
                        .accessibilityHidden(true)
                        .transition(.identity)
                } else {
                    AvatarView(name: person?.name ?? room.name, mxcURL: room.conversationPicture, size: size, colorID: room.directUserId, shape: ConversationIcon.shape(size), symbol: room.avatarSymbol)
                        .transition(.identity)
                }
            }
            .clipShape(ConversationIcon.shape(size))
            .transaction { $0.animation = nil }
            .task(id: "\(person?.id ?? ""):\(person?.hasImage == true):\(ContactsDirectory.shared.revision)") {
                guard let person, person.hasImage else { photo = nil; return }
                // Keep the same person's picture while refreshing. Never carry
                // it across a contact change or keep it after access is lost.
                if photo?.id != person.id { photo = nil }
                let data = await ContactsDirectory.shared.thumbnail(for: person.id)
                guard !Task.isCancelled else { return }
                guard let data, let image = PlatformImage(data: data) else { photo = nil; return }
                photo = (person.id, image)
            }
    }
}

/// Conversations with one person, kept together the way Messages keeps them.
@MainActor
enum ContactGrouping {
    static let key = "contacts.groupConversations"

    /// Leaves the first conversation of each person in `rooms`, which is the
    /// one the list's order puts first, and returns the others by it.
    static func group(_ rooms: [RoomSummary], ownServer: String?) -> (shown: [RoomSummary], others: [String: [RoomSummary]]) {
        let directory = ContactsDirectory.shared
        guard directory.enabled, directory.isAuthorized,
              UserDefaults.standard.object(forKey: key) as? Bool ?? true else { return (rooms, [:]) }
        return group(rooms) { ContactLinks.person(for: $0, ownServer: ownServer)?.id }
    }

    static func group(_ rooms: [RoomSummary], contactID: (RoomSummary) -> String?) -> (shown: [RoomSummary], others: [String: [RoomSummary]]) {
        var first: [String: String] = [:]
        var others: [String: [RoomSummary]] = [:]
        var shown: [RoomSummary] = []
        for room in rooms {
            guard let id = contactID(room) else {
                shown.append(room)
                continue
            }
            if let lead = first[id] {
                others[lead, default: []].append(room)
            } else {
                first[id] = room.id
                shown.append(room)
            }
        }
        return (shown, others)
    }
}

/// Lists the conversations that look like a contact, for the user to link.
struct ContactSuggestionsSection: View {
    @Environment(\.matrixService) private var matrixService

    var body: some View {
        let ownServer = matrixService.ownServer
        let suggestions = matrixService.rooms.compactMap { room in
            ContactLinks.suggestion(for: room, ownServer: ownServer).map { (room: room, person: $0) }
        }
        let shown = Array(suggestions.prefix(50))
        if !suggestions.isEmpty {
            Section {
                ForEach(shown, id: \.room.id) { suggestion in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.room.name).lineLimit(1)
                            Text(suggestion.person.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button("Link") { ContactLinks.link(suggestion.room, to: suggestion.person) }
                        Button("Not Them") { ContactLinks.unlink(suggestion.room) }
                    }
                }
                // Only what is listed above: nothing is linked unseen.
                Button("Link These \(shown.count)") {
                    for suggestion in shown { ContactLinks.link(suggestion.room, to: suggestion.person) }
                }
                if suggestions.count > shown.count {
                    Text("\(suggestions.count - shown.count) more follow once these are decided.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Suggested Links")
            } footer: {
                Text("These conversations are named like one of your contacts. A name can be set by anyone in the conversation, so Metrix shows the contact only once you link it.")
            }
        }
    }
}

/// Chooses the contact a conversation belongs to by hand, whatever its
/// name looks like.
struct ContactPickerSheet: View {
    let room: RoomSummary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.matrixService) private var matrixService
    @State private var query = ""
    @State private var selected = [String]()
    @State private var owner: String?
    @State private var preview: ContactPerson?

    var body: some View {
        let directory = ContactsDirectory.shared
        let people = directory.people()
        let term = query.trimmingCharacters(in: .whitespaces)
        let matching = term.isEmpty ? people : people.filter { $0.name.localizedStandardContains(term) }
        SheetStack(title: "Choose Contacts", search: $query, searchPrompt: "Find a contact") {
            List {
                Section {
                    Button("Save Links (\(selected.count))") {
                        guard let owner, owner == matrixService.userId(), owner == ContactLinks.account else { return }
                        ContactLinks.setPeople(selected, room: room.id)
                        dismiss()
                    }.disabled(owner == nil || owner != matrixService.userId() || !directory.isAuthorized)
                    ForEach(selected, id: \.self) { id in
                        HStack {
                            if let person = directory.person(id: id) {
                                Button(person.name) { preview = person }
                            } else { Text("Unavailable Contact") }
                            Spacer()
                            if id == selected.first { Text("Primary").font(.caption).foregroundStyle(.secondary) }
                            else {
                                Button("Make Primary") { selected.removeAll { $0 == id }; selected.insert(id, at: 0) }
                            }
                            Button("Remove", systemImage: "minus.circle") { selected.removeAll { $0 == id } }.labelStyle(.iconOnly)
                        }.buttonStyle(.borderless)
                    }
                } footer: { Text("The primary contact supplies the name and picture. Additional contacts are linked only on this device.") }
                Section("Contacts") {
                    ForEach(matching) { person in
                        HStack {
                            Button {
                                if selected.contains(person.id) { selected.removeAll { $0 == person.id } }
                                else { selected.append(person.id) }
                            } label: {
                                HStack {
                                    Image(systemName: selected.contains(person.id) ? "checkmark.circle.fill" : "circle")
                                    LinkedContactThumbnail(person: person)
                                    Text(person.name).foregroundStyle(.primary)
                                    Spacer()
                                }.contentShape(Rectangle())
                            }
                            Button("Preview", systemImage: "info.circle") { preview = person }.labelStyle(.iconOnly)
                        }.buttonStyle(.borderless)
                    }
                }
                Button("Don't Show a Contact", systemImage: "person.crop.circle.badge.minus", role: .destructive) {
                    guard owner != nil, owner == matrixService.userId(), owner == ContactLinks.account else { return }
                    ContactLinks.unlink(room)
                    dismiss()
                }
            }
            .onAppear {
                guard owner == nil else { return }
                owner = matrixService.userId()
                selected = ContactLinks.linkedIDs(room.id)
                if selected.isEmpty, let current = ContactLinks.person(for: room, ownServer: matrixService.ownServer) { selected = [current.id] }
            }
            .onChange(of: matrixService.userId()) { dismiss() }
            .sheet(item: $preview) { person in LinkedPersonPreview(person: person) }
            #if os(macOS)
            .listStyle(.inset)
            #endif
            .overlay {
                if people.isEmpty {
                    ContentUnavailableView("No Contacts", systemImage: "person.crop.circle.badge.questionmark")
                } else if matching.isEmpty && selected.isEmpty {
                    ContentUnavailableView.search(text: term).allowsHitTesting(false)
                }
            }
        }
        .sheetFrame(width: 420, height: 520)
    }
}

struct LinkedContactThumbnail: View {
    let person: ContactPerson
    @State private var image: PlatformImage?
    var body: some View {
        Group {
            if let image, person.hasImage {
                AvatarPhoto(image: image, size: 30).clipShape(Circle())
            } else {
                Text(String(person.name.prefix(1))).font(.caption).frame(width: 30, height: 30).background(.quaternary, in: Circle())
            }
        }
        .accessibilityHidden(true)
        .task(id: "\(person.id):\(ContactsDirectory.shared.revision)") {
            image = nil
            guard person.hasImage, let data = await ContactsDirectory.shared.thumbnail(for: person.id), !Task.isCancelled else { return }
            image = PlatformImage(data: data)
        }
    }
}

private struct LinkedPersonPreview: View {
    let person: ContactPerson
    @Environment(\.matrixService) private var service
    @State private var image: PlatformImage?
    var body: some View {
        SheetStack(title: "Contact Preview") {
            List {
                if let current = ContactsDirectory.shared.person(id: person.id) {
                    HStack {
                        if let image, current.hasImage { AvatarPhoto(image: image, size: 56).clipShape(Circle()) }
                        Text(current.name).font(.headline)
                    }
                    Section("Linked Conversations") {
                        let names = Dictionary(uniqueKeysWithValues: service.rooms.map { ($0.id, $0.name) })
                        let ids = ContactLinks.roomsLinked(to: person.id)
                        if ids.isEmpty { Text("No saved links") }
                        ForEach(ids, id: \.self) { Text(names[$0] ?? $0) }
                    }
                } else { Text("Unavailable Contact") }
            }
        }
        .sheetFrame(width: 380, height: 410)
        .task(id: ContactsDirectory.shared.revision) {
            image = nil
            if let data = await ContactsDirectory.shared.thumbnail(for: person.id), !Task.isCancelled {
                image = PlatformImage(data: data)
            }
        }
    }
}
