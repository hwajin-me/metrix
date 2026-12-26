import Contacts
import RelayInterface
import RelayKit

@MainActor
enum NotificationContacts {
    /// A room link identifies the other person only in a one-to-one room.
    /// In groups, match the actual author through the existing trust and space rules.
    static func person(owner: String, room: RoomSummary, sender: String, direct: Bool,
                       account: String?, declined: Bool, lookup: () -> ContactPerson?,
                       member: (String) -> ContactPerson?) -> ContactPerson? {
        guard !owner.isEmpty, owner == account, !sender.isEmpty, sender != owner,
              room.membership == .joined, !room.isSpace, room.isDirect == direct, !declined else { return nil }
        if direct {
            guard room.directUserId == sender else { return nil }
            return lookup()
        }
        return member(sender)
    }

    private static func person(owner: String, room: RoomSummary, sender: String, direct: Bool,
                               server: String?) -> ContactPerson? {
        person(owner: owner, room: room, sender: sender, direct: direct, account: ContactLinks.account,
               declined: ContactLinks.declinedRooms.contains(room.id)) {
            ContactLinks.person(for: room, ownServer: server)
        } member: {
            ContactLinks.vouched($0, ownServer: server, allowed: ContactLinks.allowed(in: room.parentSpaceIds))
        }
    }

    private static var available: Bool {
        guard ContactsDirectory.shared.enabled, ContactsDirectory.shared.isAuthorized,
              ContactsDirectory.shared.readyForNotifications else { return false }
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status == ContactsDirectory.shared.authorizationStatus else { return false }
        #if os(iOS)
        return status == .authorized || status == .limited
        #else
        return status == .authorized
        #endif
    }

    static func names(for event: RoomNotificationEvent, service: MatrixService, preview: NotificationPreview) -> NotificationNames {
        var contact: ContactPerson?
        if preview != .nothing, available, let owner = service.userId(), let sender = event.senderId,
           let room = service.publishedRoom(event.roomId) {
            contact = person(owner: owner, room: room, sender: sender, direct: event.isDirect, server: service.ownServer)
        }
        return NotificationNames(roomName: event.roomName, author: event.messageAuthor, isDirect: event.isDirect,
                                 contactName: contact?.name, contactID: contact?.id)
    }

    static func caller(in room: RoomSummary, service: MatrixService?, sender: String? = nil) -> String? {
        guard room.isDirect, NotificationPreview.current != .nothing, available, let service,
              let owner = service.userId(), let peer = sender ?? room.directUserId else { return nil }
        return person(owner: owner, room: room, sender: peer, direct: true, server: service.ownServer)?.name
    }

    #if os(iOS)
    static func publish(_ service: MatrixService) {
        let store = NotificationIcon.defaults
        guard NotificationPreview.current != .nothing, case .loggedIn = service.authState, let owner = service.userId(),
              owner == ContactLinks.account, available else {
            NotificationContactIndex.save(nil, in: store)
            return
        }
        var index = NotificationContactIndex(owner: owner)
        let server = service.ownServer
        let directory = ContactsDirectory.shared
        if ContactLinks.trustsBridges(on: server) { index.trustedServer = server }
        let declined = ContactLinks.declinedRooms
        let manual = ContactLinks.userLinks
        for room in service.rooms where room.membership == .joined && !room.isSpace && !declined.contains(room.id) {
            let rule = ContactLinks.allowed(in: room.parentSpaceIds).intersection(directory.linkFields).rawValue
            if !room.isDirect { index.groupRules[room.id] = rule }
            guard let sender = room.isDirect ? room.directUserId : room.lastSenderId,
                  let match = person(owner: owner, room: room, sender: sender, direct: room.isDirect, server: server)
            else { continue }
            if room.isDirect {
                index.directRooms[room.id] = .init(sender: sender, identifier: match.id)
                if manual[room.id] != nil { continue }
            }
            index.members[rule, default: [:]][sender] = match.id
        }
        if !index.groupRules.isEmpty { index.includeMatrixLinks(directory.notificationMatrixLinks) }
        index.groupRules = index.groupRules.filter {
            index.members[$0.value] != nil || index.trustedServer != nil ||
                !ContactLinkFields(rawValue: $0.value).isDisjoint(with: .matrixIDs)
        }
        NotificationContactIndex.save(index, in: store)
    }
    #endif
}
