// SingleSignOnTests.swift
// MetrixTests
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing

@testable import Metrix
@testable import RelayKit

@MainActor
struct SingleSignOnTests {
    @Test func readsWhatAServerOffers() {
        let reply: [String: Any] = ["flows": [
            ["type": "m.login.token"], ["type": "m.login.password"],
            ["type": "m.login.sso", "identity_providers": [
                ["id": "one", "name": "Work"], ["id": "two", "name": " "], ["name": "No ID"]
            ]]
        ]]
        let options = LoginOptions(flows: reply, oauth: true)
        #expect(options == LoginOptions(password: true, oauth: true, sso: true, providers: [
            .init(id: "one", name: "Work"), .init(id: "two", name: "two")
        ]))
    }

    @Test func aServerMayNameNoProvider() {
        let options = LoginOptions(flows: ["flows": [["type": "m.login.sso"]]], oauth: false)
        #expect(options == LoginOptions(password: false, oauth: false, sso: true))
    }

    @Test func aStandInForOAuthIsNotOfferedTwice() {
        for key in ["oauth_aware_preferred", "org.matrix.msc3824.delegated_oidc_compatibility"] {
            let reply: [String: Any] = ["flows": [
                ["type": "m.login.sso", key: true, "identity_providers": [["id": "a", "name": "A"]]]
            ]]
            #expect(LoginOptions(flows: reply, oauth: true) == LoginOptions(password: false, oauth: true, sso: false))
            #expect(LoginOptions(flows: reply, oauth: false).sso)
        }
    }

    @Test func confirmsTheWayThePersonSignedIn() {
        func challenge(_ flows: [[String]], session: String? = "s") -> AuthChallenge {
            AuthChallenge(session: session, flows: flows, completed: [], policies: [], message: nil)
        }
        let both = challenge([["m.login.password"], ["m.login.sso"]])
        #expect(ServerConfirmation(both, prefersWeb: false) == .password)
        #expect(ServerConfirmation(both, prefersWeb: true) == .web)
        #expect(ServerConfirmation(challenge([["m.login.sso"]]), prefersWeb: false) == .web)
        #expect(ServerConfirmation(challenge([["m.login.sso"]], session: nil), prefersWeb: true) == nil)
        #expect(ServerConfirmation(challenge([["m.login.password"]]), prefersWeb: true) == .password)
        #expect(ServerConfirmation(challenge([["m.login.email.identity"]]), prefersWeb: true) == nil)
    }

    @Test func theConfirmationPageNamesItsSession() throws {
        let http = try MatrixHTTP(homeserver: "https://example.org/", token: nil)
        #expect(try http.singleSignOnPage(session: "a&b").absoluteString
            == "https://example.org/_matrix/client/v3/auth/m.login.sso/fallback/web?session=a%26b")
    }

    @Test func findsTheServerInWhatWasTyped() {
        #expect(MatrixID.server(in: "@me:example.org") == "example.org")
        #expect(MatrixID.server(in: " example.org ") == "example.org")
        #expect(MatrixID.server(in: "https://matrix.example.org") == "https://matrix.example.org")
        for text in ["", "@me", "@me:", "me", "example.", "me@example.org", "two words.org"] {
            #expect(MatrixID.server(in: text) == nil, "\(text)")
        }
    }
}

@MainActor
struct MediaDiskCacheTests {
    @Test func trimsTheOldestFilesFirst() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "FailedSendTests-trim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (index, name) in ["old", "middle", "new"].enumerated() {
            let url = directory.appending(path: name)
            try Data(count: 1000).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(1000 + index))], ofItemAtPath: url.path
            )
        }
        MediaService.trimDiskCache(at: directory, to: 2000)
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        #expect(left == ["middle", "new"])
    }
}

@MainActor
struct RedTeamFixTests {
    @Test func aCallNamesNoMoreThanAMessageWould() {
        #expect(NotificationPreview.nothing.callTitle(roomName: "Alice", isDirect: true) == "Incoming Call")
        #expect(NotificationPreview.nameOnly.callTitle(roomName: "Alice", isDirect: true) == "Alice is calling")
        #expect(NotificationPreview.nameAndMessage.callTitle(roomName: "Team", isDirect: false) == "Call in Team")
    }

    @Test func unsentRecordingsAreSweptAtStartup() {
        #expect(MediaFileHelper.isDecryptedCopy("voice-\(UUID().uuidString).ogg"))
        #expect(MediaFileHelper.isDecryptedCopy("voice-\(UUID().uuidString).m4a"))
        #expect(!MediaFileHelper.isDecryptedCopy("voice-memo.ogg"))
    }

    @Test func bridgesAreTrustedOneServerAtATime() {
        let server = "redteam-\(UUID().uuidString.lowercased()).example"
        defer { UserDefaults.standard.removeObject(forKey: ContactLinks.trustsBridgesKey + "." + server) }
        #expect(!ContactLinks.trustsBridges(on: server))
        ContactLinks.setTrustsBridges(true, on: server.uppercased())
        #expect(ContactLinks.trustsBridges(on: server))
        #expect(!ContactLinks.trustsBridges(on: "other.example"))
        #expect(!ContactLinks.trustsBridges(on: nil))
        #expect(ContactLinks.isBridged("@imessage_8210:\(server)", ownServer: server))
        #expect(!ContactLinks.isBridged("@imessage_8210:evil.example", ownServer: server))
    }
}

@MainActor
struct RoomShortcutTests {
    @Test func theLastOpenedConversationComesFirst() {
        #expect(RecentRooms.moved("b", toFrontOf: ["a", "b", "c"]) == ["b", "a", "c"])
        #expect(RecentRooms.moved("d", toFrontOf: []) == ["d"])
        let many = (0..<40).map(String.init)
        #expect(RecentRooms.moved("x", toFrontOf: many).count == RecentRooms.limit)
    }

    @Test func recentAndHiddenRoomsBelongToTheirAccount() throws {
        let defaults = try #require(UserDefaults(suiteName: "RoomShortcutTests-\(UUID().uuidString)"))
        RecentRooms.note("!a", account: "@one:x", defaults: defaults)
        RecentRooms.note("!b", account: "@one:x", defaults: defaults)
        #expect(RecentRooms.ids(account: "@one:x", defaults: defaults) == ["!b", "!a"])
        #expect(RecentRooms.ids(account: "@two:x", defaults: defaults).isEmpty)
        #expect(RecentRooms.ids(account: nil, defaults: defaults).isEmpty)

        let hidden = HiddenRooms(defaults: defaults)
        hidden.set("!a", hidden: true, account: "@one:x")
        #expect(hidden.isHidden("!a", account: "@one:x"))
        #expect(!hidden.isHidden("!a", account: "@two:x"))
        hidden.set("!a", hidden: false, account: "@one:x")
        #expect(!hidden.isHidden("!a", account: "@one:x"))
    }
}
