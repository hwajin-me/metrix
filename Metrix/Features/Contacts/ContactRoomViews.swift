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
///   (`@imessage_8210…:own.server`). Only that server's administrator makes
///   such accounts.
///
/// Anything else that looks like a contact is a suggestion (``suggestion(for:)``)
/// until the user says so.
@MainActor
enum ContactLinks {
    static let linksKey = "contacts.roomLinks"
    static let declinedKey = "contacts.declinedRooms"

    private static var links: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: linksKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: linksKey) }
    }

    private static var declined: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: declinedKey) ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: declinedKey) }
    }

    /// The contact a conversation shows.
    static func person(for room: RoomSummary, ownServer: String?) -> ContactPerson? {
        let directory = ContactsDirectory.shared
        guard directory.enabled, directory.isAuthorized, !room.isSpace else { return nil }
        if declined.contains(room.id) { return nil }
        if let id = links[room.id] { return directory.person(id: id) }
        guard let userId = room.directUserId else { return nil }
        return vouched(userId, ownServer: ownServer)
    }

    /// The contact of a Matrix ID that the server vouches for.
    static func vouched(_ userId: String, ownServer: String?) -> ContactPerson? {
        let directory = ContactsDirectory.shared
        if isBridged(userId, ownServer: ownServer) {
            return directory.person(roomName: nil, directUserId: userId, directDisplayName: nil)
        }
        // Elsewhere only the ID as a whole counts, not what its name carries.
        return directory.person(matrixID: userId)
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
        return ContactsDirectory.shared.person(roomName: room.name, directUserId: room.directUserId, directDisplayName: nil)
    }

    static func isLinkedByUser(_ room: RoomSummary) -> Bool { links[room.id] != nil }

    static func link(_ room: RoomSummary, to person: ContactPerson) {
        declined.remove(room.id)
        links[room.id] = person.id
        ContactsDirectory.shared.touch()
    }

    /// Shows the conversation as itself, whatever it looks like.
    static func unlink(_ room: RoomSummary) {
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
    @State private var photo: PlatformImage?

    var body: some View {
        let person = ContactLinks.person(for: room, ownServer: matrixService.ownServer)
        Group {
            if let photo, person?.hasImage == true {
                Image(nsImage: photo)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(.circle)
                    .accessibilityHidden(true)
            } else {
                AvatarView(name: person?.name ?? room.name, mxcURL: room.avatarURL, size: size)
            }
        }
        .task(id: person?.id) {
            guard let person, person.hasImage,
                  let data = await ContactsDirectory.shared.thumbnail(for: person.id) else {
                photo = nil
                return
            }
            photo = PlatformImage(data: data)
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
        var first: [String: String] = [:]
        var others: [String: [RoomSummary]] = [:]
        var shown: [RoomSummary] = []
        for room in rooms {
            guard let person = ContactLinks.person(for: room, ownServer: ownServer) else {
                shown.append(room)
                continue
            }
            if let lead = first[person.id] {
                others[lead, default: []].append(room)
            } else {
                first[person.id] = room.id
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
        if !suggestions.isEmpty {
            Section {
                ForEach(suggestions.prefix(50), id: \.room.id) { suggestion in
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
                Button("Link All \(suggestions.count)") {
                    for suggestion in suggestions { ContactLinks.link(suggestion.room, to: suggestion.person) }
                }
            } header: {
                Text("Suggested Links")
            } footer: {
                Text("These conversations are named like one of your contacts. A name can be set by anyone in the conversation, so Metrix shows the contact only once you link it.")
            }
        }
    }
}
