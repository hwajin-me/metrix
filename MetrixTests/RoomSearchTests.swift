import Foundation
import Testing

@testable import RelayInterface

struct RoomSearchTests {
    private func score(_ needle: String, _ name: String, _ identifiers: [String?] = []) -> Int? {
        RoomSearch.score(needle, name: name, identifiers: identifiers)
    }

    @Test func closerMatchesScoreLower() {
        #expect(score("design", "Design") == 0)
        #expect(score("des", "Design") == 1)
        #expect(score("team", "Design Team") == 2)
        #expect(score("sig", "Design") == 3)
        #expect(score("bob", "Robert", ["@bob:example.org"]) == 4)
        #expect(score("dsgn", "Design") == 5)
    }

    @Test func unrelatedAndSingleScatteredLettersDoNotMatch() {
        #expect(score("xyz", "Design", [nil]) == nil)
        #expect(score("z", "Design") == nil)
    }

    @Test func matrixToAddressPrefersTheAlias() {
        #expect(RoomSummary.matrixToURL(alias: "#a:example.org", id: "!b:example.org").absoluteString
            == "https://matrix.to/#/%23a:example.org")
    }

    @Test func roomAddressNamesAServerOnlyWithoutAnAlias() {
        let via = RoomSummary.server(ofUser: "@me:example.org:8448")
        #expect(RoomSummary.matrixToURL(alias: nil, id: "!b", via: via).absoluteString
            == "https://matrix.to/#/!b?via=example.org:8448")
        #expect(RoomSummary.matrixToURL(alias: "#a/b?:x.org", id: "!b", via: via).absoluteString
            == "https://matrix.to/#/%23a%2Fb%3F:x.org")
    }

    @Test func messageAddressEncodesBothParts() {
        #expect(RoomSummary.matrixToURL(roomId: "!r:a.org", eventId: "$e/1", via: "a.org").absoluteString
            == "https://matrix.to/#/!r:a.org/$e%2F1?via=a.org")
    }
}
