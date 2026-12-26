import Foundation
import Intents
import RelayInterface
import Testing
@testable import Metrix

/// Synthetic identities only. No address book, session or push service is needed.
@MainActor
struct NotificationIdentityTests {
    private let owner = "@me:example.org"
    private let sender = "@contact:example.org"
    private let contact = ContactPerson(id: "card", name: "Local name 💕", hasImage: false)

    private func resolve(_ room: RoomSummary, from author: String, direct: Bool = true,
                         account: String = "@me:example.org", declined: Bool = false) -> ContactPerson? {
        NotificationContacts.person(owner: owner, room: room, sender: author, direct: direct,
                                    account: account, declined: declined,
                                    lookup: { contact }, member: { $0 == sender ? contact : nil })
    }

    @Test func focusMatchesOnlyTheVerifiedSenderInDirectAndGroupIntents() {
        for direct in [true, false] {
            let linked = NotificationNames(roomName: "Team", author: "Profile", isDirect: direct,
                                           contactName: contact.name, contactID: contact.id)
            let person = BannerSupport.senderPerson(names: linked, senderId: sender, image: nil)
            #expect(person.contactIdentifier == contact.id)
            #expect(person.personHandle?.value == sender)
            #expect(person.customIdentifier == sender)
            for (name, id) in [(nil, contact.id), (" ", contact.id), ("Local", "")] {
                let unlinked = NotificationNames(roomName: "Team", author: contact.name, isDirect: direct,
                                                 contactName: name, contactID: id)
                #expect(BannerSupport.senderPerson(names: unlinked, senderId: sender, image: nil).contactIdentifier == nil)
            }
        }
    }

    @Test func onlyTheBoundPeerCanUseAManualLink() {
        var room = RoomSummary(id: "!room:example.org", name: "Custom room", isDirect: true)
        #expect(resolve(room, from: sender) == nil)
        room.directUserId = sender
        #expect(resolve(room, from: sender) == contact)
        #expect(resolve(room, from: "@other:example.org") == nil)
        #expect(resolve(room, from: sender, account: "@other:example.org") == nil)
        #expect(resolve(room, from: sender, declined: true) == nil)
        #expect(resolve(room, from: sender, direct: false) == nil)
        room.directUserId = owner
        #expect(resolve(room, from: owner) == nil)
    }

    @Test func groupUsesTheAuthorAndNeverBorrowsTheRoomLink() {
        let room = RoomSummary(id: "!group:example.org", name: "Team")
        #expect(resolve(room, from: sender, direct: false) == contact)
        #expect(resolve(room, from: "@else:example.org", direct: false) == nil)
        #expect(resolve(room, from: sender, direct: false, declined: true) == nil)
        let names = NotificationNames(roomName: room.name, author: "Remote", isDirect: false, contactName: contact.name)
        #expect(names.title == "Local name 💕 in Team")
    }

    @Test func customLabelsRespectPreviewAndCallPrivacy() {
        let names = NotificationNames(roomName: "Room", author: "Remote", isDirect: true, contactName: contact.name)
        #expect(names.usesContact)
        #expect(NotificationPreview.nameOnly.banner(names: names, message: "Private") == (contact.name, "New message"))
        #expect(NotificationPreview.nothing.banner(names: names, message: "Private") == ("Metrix", "New message"))
        #expect(NotificationPreview.nameAndMessage.callName(roomName: "Room", contactName: contact.name) == contact.name)
        #expect(NotificationPreview.nothing.callName(roomName: "Room", contactName: contact.name) == "Metrix Call")
        #expect(NotificationNames(roomName: "Room", author: nil, isDirect: true, contactName: "  ").title == "Room")
        #expect(NotificationNames(roomName: "Room", author: nil, isDirect: true, contactName: "sms_12345678").title == "sms_12345678")
    }

    @Test func extensionRejectsStaleOrUnrelatedReferences() throws {
        let suite = "test.notification-links." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var index = NotificationContactIndex(owner: owner)
        index.directRooms["room"] = .init(sender: sender, identifier: contact.id)
        NotificationContactIndex.save(index, in: defaults)
        let current = try #require(NotificationContactIndex.load(from: defaults))
        #expect(current.identifier(owner: owner, room: "room", sender: sender, direct: true) == contact.id)
        #expect(current.identifier(owner: owner, room: "other", sender: sender, direct: true) == nil)
        #expect(current.identifier(owner: owner, room: "room", sender: sender, direct: false) == nil)
        #expect(current.identifier(owner: owner, room: "room", sender: "@other:example.org", direct: true) == nil)
        #expect(current.identifier(owner: "@other:example.org", room: "room", sender: sender, direct: true) == nil)
        NotificationContactIndex.save(nil, in: defaults)
        #expect(NotificationContactIndex.load(from: defaults) == nil)
    }

    @Test func groupReferencesStayWithinTheirMatchingRules() {
        var index = NotificationContactIndex(owner: owner)
        index.groupRules = ["team": 1, "restricted": 0]
        index.directRooms["manual"] = .init(sender: sender, identifier: contact.id)
        #expect(index.identifier(owner: owner, room: "team", sender: sender, direct: false) == nil)
        index.members[1] = [sender: "verified"]
        #expect(index.identifier(owner: owner, room: "team", sender: sender, direct: false) == "verified")
        #expect(index.identifier(owner: owner, room: "restricted", sender: sender, direct: false) == nil)
        #expect(index.identifier(owner: owner, room: "team", sender: sender, direct: true) == nil)
        #expect(index.identifier(owner: owner, room: "manual", sender: sender, direct: true) == contact.id)
    }

    @Test func groupMetadataSurvivesTitleDeduplication() {
        let same = NotificationNames(roomName: "Team", author: "Remote", isDirect: false, contactName: "Team")
        #expect(same.group == "Team")
        #expect(same.title == "Team")
        let empty = NotificationNames(roomName: " \n ", author: "Alice", isDirect: false)
        #expect(empty.group?.isEmpty == false)
        #expect(empty.title.contains("Alice"))
        #expect(NotificationNames(roomName: "Alice", author: "Alice", isDirect: true).group == nil)
        #expect(NotificationPreview.nothing.banner(names: empty, message: "Private") == ("Metrix", "New message"))
    }

    @Test func backgroundGroupMatchesAnAuthorWhoHasNeverBeenLast() throws {
        let first = ContactRecord(id: "a", displayName: "First", matrixIDs: ["@first:example.org", "@shared:example.org"])
        let second = ContactRecord(id: "b", displayName: "Second", matrixIDs: [sender, "@shared:example.org"])
        var index = NotificationContactIndex(owner: owner)
        let rule = ContactLinkFields.matrixIDs.rawValue
        index.groupRules = ["team": rule, "restricted": ContactLinkFields.phoneNumbers.rawValue]
        index.members[rule] = ["@first:example.org": "a"]
        index.includeMatrixLinks(ContactMatcher(records: [first, second]).uniqueMatrixLinks)
        let encoded = try PropertyListEncoder().encode(index)
        #expect(encoded.range(of: Data(sender.utf8)) == nil)
        let saved = try PropertyListDecoder().decode(NotificationContactIndex.self, from: encoded)
        #expect(saved.identifier(owner: owner, room: "team", sender: sender, direct: false) == "b")
        #expect(saved.identifier(owner: owner, room: "team", sender: "@shared:example.org", direct: false) == nil)
        #expect(saved.identifier(owner: owner, room: "restricted", sender: sender, direct: false) == nil)
        #expect(saved.identifier(owner: owner, room: "team", sender: "@Contact:example.org", direct: false) == nil)
        #expect(saved.identifier(owner: owner, room: "team", sender: sender, direct: true) == nil)
    }

    @Test func groupBridgeQueriesRequireServerAndFieldPermission() {
        let id = "@imessage_12345678=40botplatform.maapservice.com:example.org"
        var index = NotificationContactIndex(owner: owner)
        index.groupRules = ["phone": ContactLinkFields.phoneNumbers.rawValue, "email": ContactLinkFields.emailAddresses.rawValue]
        #expect(index.bridgeQuery(owner: owner, room: "phone", sender: id, direct: false) == nil)
        index.trustedServer = "example.org"
        #expect(index.bridgeQuery(owner: owner, room: "phone", sender: id, direct: false) == .init(phone: "12345678", email: nil))
        #expect(index.bridgeQuery(owner: owner, room: "email", sender: id, direct: false) ==
                .init(phone: nil, email: "12345678@botplatform.maapservice.com"))
        #expect(index.bridgeQuery(owner: owner, room: "phone", sender: id + ".other", direct: false) == nil)
        #expect(index.bridgeQuery(owner: owner, room: "phone", sender: id, direct: true) == nil)
        #expect(index.bridgeQuery(owner: sender, room: "phone", sender: id, direct: false) == nil)
        #expect(index.bridgeQuery(owner: owner, room: "unknown", sender: id, direct: false) == nil)
    }
}
