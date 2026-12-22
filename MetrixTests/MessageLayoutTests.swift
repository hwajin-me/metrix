import Contacts
import SwiftUI
import Testing
@testable import Metrix

struct MessageLayoutTests {
    @Test("Every picture size leaves a target a finger can hit")
    func target() {
        for size in SenderPictureSize.allCases where size != .hidden {
            let rect = CGRect(x: 16, y: 100, width: size.points, height: size.points)
            let bounds = SenderPictureTarget(gap: 7).path(in: rect).boundingRect
            #expect(bounds.width >= 40 && bounds.height >= 48)
            #expect(bounds.minX == 0)
            // Down to the picture's foot and never over the bubble.
            #expect(bounds.maxY == rect.maxY)
            #expect(bounds.maxX < rect.maxX + 7)
        }
    }

    @Test("Badge counts follow the setting, mentions first")
    func badges() {
        var unread = SpaceUnread()
        unread.add(urgent: true, messages: 5, mentions: 2)
        #expect(SpaceBadge.both.counts(of: unread).map(\.number) == [2, 5])
        #expect(SpaceBadge.messages.counts(of: unread).map(\.number) == [5])
        #expect(SpaceBadge.mentions.counts(of: unread).map(\.isMention) == [true])
        #expect(SpaceBadge.dot.counts(of: unread).isEmpty)
        #expect(SpaceBadge.both.counts(of: SpaceUnread()).isEmpty)
    }

    @Test("A Matrix ID is found under the person's own label")
    func customLabel() {
        let card = CNMutableContact()
        card.contactRelations = [
            CNLabeledValue(label: "Chat", value: CNContactRelation(name: "@a:x.org")),
            CNLabeledValue(label: "Sister", value: CNContactRelation(name: "@b:x.org")),
        ]
        card.instantMessageAddresses = [
            CNLabeledValue(label: nil, value: CNInstantMessageAddress(username: "@c:x.org", service: "Matrix")),
        ]
        func ids(_ fields: ContactLinkFields, _ label: String) -> [String] {
            ContactsDirectory.matrixFields(of: card, fields: fields, label: label).map(\.matrixID)
        }
        #expect(ids(.labelled, "chat") == ["@c:x.org", "@a:x.org"])
        #expect(ids(.labelled, "Matrix") == ["@c:x.org"])
        #expect(ids(.instantMessage, "Chat") == ["@c:x.org"])
        #expect(ids(.phoneNumbers, "Chat").isEmpty)
    }
}
