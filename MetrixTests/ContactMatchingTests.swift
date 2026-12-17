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
