import Foundation
import Testing
@testable import Metrix

nonisolated struct ContactMatchingTests {
    private let alice = ContactRecord(
        id: "alice", displayName: "Alice", phones: ["+82 10-4833-8795"],
        emails: ["Alice@Example.com"], matrixIDs: ["@Alice:Example.org"]
    )

    @Test func phoneFormats() {
        let matcher = ContactMatcher(records: [alice])
        for value in ["+82 10-4833-8795", "01048338795", "821048338795", "0082 10 4833 8795"] {
            #expect(matcher.match(roomName: value, directUserId: nil, directDisplayName: nil) == alice.id)
        }
    }

    @Test func emailAndMatrixID() {
        let matcher = ContactMatcher(records: [alice])
        #expect(matcher.match(roomName: "ALICE@example.COM", directUserId: nil, directDisplayName: nil) == alice.id)
        #expect(matcher.match(roomName: nil, directUserId: "@Alice:EXAMPLE.ORG", directDisplayName: nil) == alice.id)
        #expect(matcher.match(roomName: nil, directUserId: "@alice:other.org", directDisplayName: nil) == nil)
    }

    @Test func bridgePrefixes() {
        let matcher = ContactMatcher(records: [alice])
        for prefix in ["imessage", "sms", "whatsapp", "signal", "telegram", "kakaotalk", "custom"] {
            #expect(matcher.match(roomName: "\(prefix)_821048338795", directUserId: nil, directDisplayName: nil) == alice.id)
            #expect(matcher.match(roomName: nil, directUserId: "@\(prefix)_821048338795:bridge.org", directDisplayName: nil) == alice.id)
        }
        #expect(matcher.match(roomName: nil, directUserId: "@imessage_447786205094:bridge.org", directDisplayName: nil) == nil)
    }

    @Test func encodedEmail() {
        let matcher = ContactMatcher(records: [alice])
        #expect(matcher.match(roomName: nil, directUserId: "@imessage_alice=40example.com:bridge.org", directDisplayName: nil) == alice.id)
        #expect(matcher.match(roomName: nil, directUserId: nil, directDisplayName: "sms_ALICE@example.com") == alice.id)
    }

    @Test func decoratedBridgeAddressesRespectFieldAndAmbiguityRules() {
        let value = "imessage_alice=40example.com 💕"
        let matcher = ContactMatcher(records: [alice])
        #expect(matcher.match(roomName: value, directUserId: nil, directDisplayName: nil) == alice.id)
        #expect(matcher.match(roomName: value, directUserId: nil, directDisplayName: nil, allowed: .phoneNumbers) == nil)
        let other = ContactRecord(id: "other", displayName: "Other", emails: ["alice@example.com"])
        #expect(ContactMatcher(records: [alice, other]).match(roomName: value, directUserId: nil, directDisplayName: nil) == nil)
        let phone = ContactRecord(id: "phone", displayName: "Phone", phones: ["12345678"])
        let service = "imessage_12345678=40botplatform.maapservice.com 💕"
        #expect(ContactMatcher(records: [phone]).match(roomName: service, directUserId: nil, directDisplayName: nil) == nil)
    }

    @Test func verifiedServiceNumberHonorsAmbiguityAndFieldRestrictions() {
        let address = "12345678@botplatform.maapservice.com"
        let id = "@imessage_12345678=40botplatform.maapservice.com:example.org"
        let number = ContactLinks.trustedServiceNumber(id)
        #expect(number == "12345678")
        #expect(ContactLinks.trustedServiceNumber("@imessage_12345678=40example.org:example.org") == nil)
        #expect(ContactLinks.trustedServiceNumber("imessage_12345678=40botplatform.maapservice.com 💕") == nil)
        let phone = ContactRecord(id: "phone", displayName: "Phone", phones: ["1234-5678"])
        let email = ContactRecord(id: "email", displayName: "Email", emails: [address])
        let matcher = ContactMatcher(records: [phone, email])
        #expect(matcher.match(roomName: nil, directUserId: id, directDisplayName: number) == nil)
        #expect(matcher.match(roomName: nil, directUserId: id, directDisplayName: number, allowed: .phoneNumbers) == phone.id)
        #expect(matcher.match(roomName: nil, directUserId: id, directDisplayName: number, allowed: .emailAddresses) == email.id)
    }

    @Test func ambiguity() {
        let other = ContactRecord(id: "other", displayName: "Other", phones: ["01048338795"],
                                  emails: ["alice@example.com"], matrixIDs: ["@Alice:example.org"])
        let matcher = ContactMatcher(records: [alice, other])
        for value in ["821048338795", "alice@example.com", "@Alice:example.org"] {
            #expect(matcher.match(roomName: value, directUserId: nil, directDisplayName: nil) == nil)
        }
        let duplicate = ContactMatcher(records: [alice, alice])
        #expect(duplicate.match(roomName: "01048338795", directUserId: nil, directDisplayName: nil) == alice.id)
    }

    @Test func shortNumbersAndUnrelatedText() {
        let matcher = ContactMatcher(records: [
            ContactRecord(id: "short", displayName: "Short", phones: ["123456"]),
            ContactRecord(id: "seven", displayName: "Seven", phones: ["1234567"]), alice
        ])
        #expect(matcher.match(roomName: "123456", directUserId: nil, directDisplayName: nil) == nil)
        #expect(matcher.match(roomName: "1234567", directUserId: nil, directDisplayName: nil) == "seven")
        #expect(matcher.match(roomName: "Meeting 01048338795", directUserId: nil, directDisplayName: nil) == nil)
        #expect(matcher.match(roomName: nil, directUserId: nil, directDisplayName: nil) == nil)
    }

    @Test func disabledFields() {
        let phones = ContactMatcher(records: [alice], fields: .phoneNumbers)
        #expect(phones.match(roomName: "alice@example.com", directUserId: "@alice:example.org", directDisplayName: nil) == nil)
        let emails = ContactMatcher(records: [alice], fields: .emailAddresses)
        #expect(emails.match(roomName: "01048338795", directUserId: nil, directDisplayName: nil) == nil)
        let disabled = ContactMatcher(records: [alice], fields: [])
        #expect(disabled.match(roomName: "01048338795", directUserId: "@alice:example.org", directDisplayName: "alice@example.com") == nil)
        for field in [ContactLinkFields.instantMessage, .socialProfiles, .urls] {
            let matcher = ContactMatcher(records: [alice], fields: field)
            #expect(matcher.match(roomName: nil, directUserId: "@Alice:EXAMPLE.ORG", directDisplayName: nil) == alice.id)
        }
    }

    @Test func matrixLinks() {
        #expect(ContactMatcher.matrixID("https://matrix.to/#/@Alice:Example.org") == "@Alice:example.org")
        #expect(ContactMatcher.matrixID("matrix:u/alice:example.org?action=chat") == "@alice:example.org")
        #expect(ContactMatcher.matrixID("https://example.org/@alice:example.org") == nil)
    }

    @Test func numbersThatOnlyEndAlikeAreDifferentPeople() {
        let matcher = ContactMatcher(records: [
            ContactRecord(id: "a", displayName: "A", phones: ["+1 212 555 1234"], emails: [], matrixIDs: [], hasImage: false)
        ])
        #expect(matcher.match(roomName: "+1 646 555 1234", directUserId: nil, directDisplayName: nil) == nil)
        #expect(matcher.match(roomName: "+44 212 555 1234", directUserId: nil, directDisplayName: nil) == nil)
        #expect(matcher.match(roomName: "+12125551234", directUserId: nil, directDisplayName: nil) == "a")
        #expect(matcher.match(roomName: "2125551234", directUserId: nil, directDisplayName: nil) == "a")
    }

    @Test func nationalAndInternationalFormsMeet() {
        let matcher = ContactMatcher(records: [
            ContactRecord(id: "a", displayName: "A", phones: ["010-4833-8795"], emails: [], matrixIDs: [], hasImage: false)
        ])
        #expect(matcher.match(roomName: "+821048338795", directUserId: nil, directDisplayName: nil) == "a")
        #expect(matcher.match(roomName: "imessage_821048338795", directUserId: nil, directDisplayName: nil) == "a")
        #expect(matcher.match(roomName: "+821148338795", directUserId: nil, directDisplayName: nil) == nil)
    }

    @Test func matrixLocalpartsKeepTheirCase() {
        let matcher = ContactMatcher(records: [
            ContactRecord(id: "a", displayName: "A", phones: [], emails: [], matrixIDs: ["@Alice:Example.org"], hasImage: false)
        ])
        #expect(matcher.match(roomName: nil, directUserId: "@Alice:example.org", directDisplayName: nil) == "a")
        #expect(matcher.match(roomName: nil, directUserId: "@alice:example.org", directDisplayName: nil) == nil)
    }
}

extension ContactMatchingTests {
    @Test func parentRulesIntersectAndCannotEnableDisabledFields() {
        let rules = ["a": ContactLinkFields.all.subtracting(.phoneNumbers).rawValue,
                     "b": ContactLinkFields.all.subtracting(.matrixIDs).rawValue]
        let allowed = ContactLinkFields.allowed(in: ["a", "b", "other"], rules: rules)
        #expect(allowed == .emailAddresses)
        #expect(ContactLinkFields.allowed(in: [], rules: rules) == .all)
        let matcher = ContactMatcher(records: [alice])
        #expect(matcher.match(roomName: alice.phones.first, directUserId: alice.matrixIDs.first,
                              directDisplayName: nil, allowed: allowed) == nil)
        #expect(matcher.match(roomName: alice.emails.first, directUserId: nil,
                              directDisplayName: nil, allowed: allowed) == alice.id)
        let restricted = ContactMatcher(records: [alice], fields: .phoneNumbers)
        #expect(restricted.match(roomName: alice.emails.first, directUserId: nil,
                                 directDisplayName: nil, allowed: allowed) == nil)
    }

    @Test func legacyAndFieldLinksRemainIndependent() throws {
        let data = Data(#"{"phone":"123","imessage":"","kakao":"","linkedIn":"","spaceID":"a","roomID":"old"}"#.utf8)
        var links = try JSONDecoder().decode(PeerContactLinks.self, from: data)
        links.setRoom("one", space: "a", field: .phone)
        links.setRoom("two", space: "b", field: .phone)
        links.setRoom(nil, space: "a", field: .phone)
        let saved = try JSONDecoder().decode(PeerContactLinks.self, from: JSONEncoder().encode(links))
        #expect(saved.rooms(for: .profile) == ["a": "old"])
        #expect(saved.rooms(for: .phone) == ["b": "two"])
        #expect(saved.rooms(for: .imessage).isEmpty)
    }

    @Test func dialNumberRequiresDigits() {
        var links = PeerContactLinks()
        for invalid in [" ", "+- ()", "++123", "12+3"] {
            links.phone = invalid
            #expect(!links.isValid)
            #expect(links.dialNumber.isEmpty)
        }
        links.phone = "+1 (555) 010-1234"
        #expect(links.isValid)
        #expect(links.dialNumber == "+15550101234")
    }
}
