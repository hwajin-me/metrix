// SlashCommandTests.swift (this fork's overlay)

import Testing
@testable import Relay
@testable import RelayKit

/// Who a moderation command acts on, and what may never be sent as a message.
struct SlashCommandTests {
    private let alice = "@alice:example.org"
    private let bob = "@bob:example.org"

    private func pill(_ name: String, _ id: String) -> String {
        "[\(ComposeViewModel.markdownEscaped(name))](https://matrix.to/#/\(id))"
    }

    @Test func typedUserAndReason() {
        let target = SlashCommand.target("@alice:example.org:8448 spam  links", mentions: [])
        #expect(target?.userId == "@alice:example.org:8448")
        #expect(target?.reason == "spam  links")
        #expect(SlashCommand.target(alice, mentions: [])?.reason == nil)
    }

    @Test(arguments: ["", "alice", "@alice", "alice:example.org", "@:example.org", "\"@alice:example.org\""])
    func notOneUser(_ argument: String) {
        #expect(SlashCommand.target(argument, mentions: []) == nil)
    }

    @Test func pillAndReason() {
        let target = SlashCommand.target(pill("Alice", alice) + " spam", mentions: [alice])
        #expect(target?.userId == alice)
        #expect(target?.reason == "spam")
    }

    @Test func someoneNamedInTheReasonIsNotTheTarget() {
        let argument = pill("Alice", alice) + " insulted " + pill("Bob", bob)
        #expect(SlashCommand.target(argument, mentions: [bob, alice])?.userId == alice)
        // A link typed by hand, with only Bob a real pill, names nobody.
        #expect(SlashCommand.target(argument, mentions: [bob]) == nil)
        #expect(SlashCommand.target("\(alice) insulted " + pill("Bob", bob), mentions: [bob])?.userId == alice)
    }

    @Test func aDisplayNameCannotPointElsewhere() {
        let name = "x](https://matrix.to/#/\(bob)) ["
        #expect(SlashCommand.target(pill(name, alice), mentions: [bob, alice])?.userId == alice)
    }

    @Test func whichTextActsOnTheRoom() {
        #expect(SlashCommand.actsOnRoom("/ban"))
        #expect(SlashCommand.actsOnRoom("/KICK \(alice)"))
        #expect(SlashCommand.actsOnRoom("/topic\nnew"))
        #expect(!SlashCommand.actsOnRoom("//ban \(alice)"))
        #expect(!SlashCommand.actsOnRoom("/me bans"))
        #expect(!SlashCommand.actsOnRoom("/banana"))
    }

    @Test func geoURI() {
        #expect(GeoURI.string(latitude: 37.566535, longitude: -0.000001, accuracy: 4.2) == "geo:37.56654,-0.00000;u=5")
        #expect(GeoURI.string(latitude: 1, longitude: 2, accuracy: 0) == "geo:1.00000,2.00000")
    }
}
