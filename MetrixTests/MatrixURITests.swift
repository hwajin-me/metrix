// MatrixURITests.swift
//
// The links that open Metrix

import Foundation
import RelayInterface
import Testing

@testable import Metrix

struct MatrixURITests {
    private func parse(_ link: String) -> MatrixURI? { URL(string: link).flatMap(MatrixURI.init(url:)) }

    @Test(arguments: ["matrix:", "metrix:", "metrix://", "MATRIX:"])
    func opensEachKind(_ scheme: String) {
        #expect(parse("\(scheme)r/some:example.org") == .room(alias: "#some:example.org", via: []))
        #expect(parse("\(scheme)roomid/abc:example.org?via=a.org&via=b.org")
            == .roomId(id: "!abc:example.org", via: ["a.org", "b.org"]))
        #expect(parse("\(scheme)u/alice:example.org?action=chat") == .user(id: "@alice:example.org"))
        #expect(parse("\(scheme)roomid/abc:example.org/e/ev?via=a.org")
            == .event(roomId: "!abc:example.org", eventId: "$ev", via: ["a.org"]))
        #expect(parse("\(scheme)r/some:example.org/e/ev")
            == .event(roomId: "#some:example.org", eventId: "$ev", via: []))
    }

    @Test func roomIdWithoutServerName() {
        #expect(parse("matrix:roomid/abcdef") == .roomId(id: "!abcdef", via: []))
    }

    @Test func matrixToKeepsTheEvent() {
        for event in ["$ev", "%24ev"] {
            #expect(parse("https://matrix.to/#/!abc:example.org/\(event)?via=a.org")
                == .event(roomId: "!abc:example.org", eventId: "$ev", via: ["a.org"]))
            #expect(parse("https://matrix.to/#/%23some:example.org/\(event)")
                == .event(roomId: "#some:example.org", eventId: "$ev", via: []))
        }
        #expect(parse("https://matrix.to/#/@alice:example.org") == .user(id: "@alice:example.org"))
    }

    /// The sign-in callback has a scheme of its own and is no link.
    @Test(arguments: [
        "us.myong.metrix:/?code=abc", "metrix:", "metrix://", "metrix://r/", "matrix:r/nohost",
        "matrix:u/alice", "matrix:x/some:example.org", "https://example.com/#/@alice:example.org",
    ])
    func refusesOthers(_ link: String) {
        #expect(parse(link) == nil)
    }

    @Test func staysInTheApp() throws {
        let url = try #require(URL(string: "metrix://r/some:example.org"))
        #expect(LinkPolicy.isOpenable(url))
        #expect(!LinkPolicy.opensOutside(url))
    }
}
