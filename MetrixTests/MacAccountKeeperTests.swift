import AppKit
import Foundation
import RelayInterface
import Testing
@testable import Metrix
@testable import RelayKit

/// MACOS-LIFECYCLE-001: what goes on without a window. No view is made here.
@MainActor
struct MacAccountKeeperTests {
    private func reaches(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func signingOutForgetsTheAccountWithoutAWindow() async {
        let service = PreviewMatrixService()
        service.authState = .loggedIn(userId: "@a:example.org")
        var forgotten = 0, signedIn: [Bool] = []
        let keeper = MacAccountKeeper(service: service, signedIn: { signedIn.append($0) }, forget: { forgotten += 1 },
                                      showBadge: { _ in }, announce: { _ in })
        keeper.observe()
        #expect(await reaches { signedIn == [true] })
        #expect(forgotten == 0)
        service.authState = .loggedOut
        #expect(await reaches { forgotten == 1 && signedIn == [true, false] })
        withExtendedLifetime(keeper) {}
    }

    /// The part that runs before the next sign-in may start.
    @Test func theSignOutPathForgetsBeforeItEnds() async throws {
        let service = MatrixService()
        var forgotten = 0
        let keeper = MacAccountKeeper(service: service, signedIn: { _ in }, forget: { forgotten += 1 },
                                      showBadge: { _ in }, announce: { _ in })
        keeper.begin(service: service, calls: CallManager(), actions: AppActions(), startsSession: false)
        let willSignOut = try #require(service.willSignOut)
        await willSignOut()
        #expect(forgotten == 1)
    }

    @Test func badgeAndVerificationFollowTheServiceWithoutAWindow() async {
        let service = PreviewMatrixService()
        service.rooms = []
        var badges: [String?] = [], asked: [String] = []
        let keeper = MacAccountKeeper(service: service, signedIn: { _ in }, forget: {},
                                      showBadge: { badges.append($0) }, announce: { asked.append($0.flowId) })
        keeper.observe()
        #expect(await reaches { badges == [nil] })
        var room = RelayInterface.RoomSummary(id: "!a:example.org", name: "A")
        room.notificationMode = .allMessages
        room.notificationCount = 3
        service.rooms = [room]
        #expect(await reaches { badges.last == "3" })
        service.rooms = []
        #expect(await reaches { badges.last == .some(nil) && badges.count == 3 })
        service.pendingVerificationRequest = IncomingVerificationRequest(deviceId: "D", senderId: "@a:example.org", flowId: "flow")
        #expect(await reaches { asked == ["flow"] })
        withExtendedLifetime(keeper) {}
    }

    @Test func badgeCountsByRule() {
        let service = PreviewMatrixService()
        func room(_ id: String, _ mode: RelayInterface.RoomNotificationMode?, direct: Bool = false) -> RelayInterface.RoomSummary {
            var room = RelayInterface.RoomSummary(id: id, name: id)
            room.notificationMode = mode
            room.isDirect = direct
            room.notificationCount = 10
            room.highlightCount = 1
            return room
        }
        for (mode, count) in [(RelayInterface.RoomNotificationMode.mute, 0), (.mentionsAndKeywordsOnly, 1), (.allMessages, 10)] {
            service.rooms = [room("a", mode)]
            #expect(MacAccountKeeper.badgeCount(service) == UInt(count))
        }
        // No rule of its own: everything of a direct chat, mentions of a room.
        service.rooms = [room("a", nil, direct: true), room("b", nil)]
        #expect(MacAccountKeeper.badgeCount(service) == 11)
    }
}

@MainActor
struct MacUpdatesTests {
    private func make(_ tag: String, _ told: @escaping @MainActor (MacUpdates.Answer) -> Void) throws -> (MacUpdates, UserDefaults, String) {
        let suite = "updates-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (MacUpdates(defaults: defaults, installed: "1.2.3-4", latest: { tag }, notify: told), defaults, suite)
    }

    @Test(.timeLimit(.minutes(1))) func theDailyCheckTellsOnceAndWaitsForNobody() async throws {
        var told: [MacUpdates.Answer] = []
        let (updates, defaults, suite) = try make("v1.2.10-1") { told.append($0) }
        defer { defaults.removePersistentDomain(forName: suite) }
        let day = Date(timeIntervalSince1970: 1_000_000)
        await updates.checkIfDue(now: day)
        #expect(NSApp.modalWindow == nil)
        let release = try #require(MacUpdates.Release(tag: "v1.2.10-1"))
        #expect(told == [.available(release)] && updates.available == release)
        await updates.checkIfDue(now: day + 3_600)
        await updates.checkIfDue(now: day + 90_000)
        #expect(told.count == 1)
    }

    @Test func nothingNewIsNotMentioned() async throws {
        var told: [MacUpdates.Answer] = []
        for tag in ["v1.2.3-4", "v1.2.3-3", "not a version"] {
            let (updates, defaults, suite) = try make(tag) { told.append($0) }
            defer { defaults.removePersistentDomain(forName: suite) }
            await updates.checkIfDue()
            #expect(updates.available == nil)
        }
        #expect(told.isEmpty)
    }

    @Test func onlyAVersionBecomesAnAddress() {
        #expect(MacUpdates.Release(tag: "v1.2.3-4")?.page.absoluteString.hasSuffix("/metrix-v1.2.3-4") == true)
        for tag in ["1.2.3-4", "v1.2.3", "v1.2.3-4/../x", "v1.2.3-4\n", ""] { #expect(MacUpdates.Release(tag: tag) == nil) }
    }
}

@MainActor
struct ActivityLogRedactorTests {
    @Test func namesAndAddressesStayBehind() throws {
        let events = [
            ActivityEvent(category: .sync, severity: .info, source: "S", summary: "Opened Family Trip",
                          detail: "@anna:example.org wrote $abcdefghijklmnopqrstuvwxyz012345 at https://matrix.example.org/_matrix/x?user=anna",
                          roomId: "!one:example.org", metadata: ["userId": "@anna:example.org", "roomName": "Family Trip"]),
            ActivityEvent(category: .sync, severity: .info, source: "S", summary: "Family Trip and Family, in !one:example.org",
                          detail: "Delay: 1.0s (slot 1/2)", metadata: ["homeserver": "example.org", "count": "3"]),
        ]
        let redacted = ActivityLogRedactor.redact(events, rooms: ["!one:example.org": "Family Trip", "!two:example.org": "Family"])
        let text = String(decoding: try JSONEncoder().encode(redacted), as: UTF8.self)
        for secret in ["Family", "Trip", "anna", "example.org", "$abc"] { #expect(!text.contains(secret), "\(secret)") }
        #expect(redacted[0].summary == "Opened room-1")
        #expect(redacted[0].roomId == "room-1" && redacted[0].metadata == ["userId": "user-1", "roomName": "room-1"])
        #expect(redacted[1].summary == "room-1 and room-2, in room-1")
        #expect(redacted[1].detail == "Delay: 1.0s (slot 1/2)" && redacted[1].metadata["count"] == "3")
        #expect(redacted.map(\.id) == events.map(\.id))
    }

    @Test func aFormerNameIsKnownToo() {
        let old = ActivityEvent(category: .sync, severity: .info, source: "S", summary: "Entered Old Name",
                                roomId: "!one:example.org", metadata: ["roomName": "Old Name"])
        let redacted = ActivityLogRedactor.redact([old], rooms: ["!one:example.org": "New Name"])
        #expect(redacted[0].summary == "Entered room-1" && redacted[0].metadata["roomName"] == "room-1")
    }
}

@MainActor
struct IdleLoopTests {
    @Observable final class Switch { var isOn = false; @ObservationIgnored var reads = 0 }

    @Test(.timeLimit(.minutes(1))) func waitingForASwitchDoesNotPoll() async throws {
        let feature = Switch()
        var isDone = false
        let task = Task { await waits { feature.reads += 1; return feature.isOn }; isDone = true }
        try await Task.sleep(for: .milliseconds(300))
        let reads = feature.reads
        try await Task.sleep(for: .seconds(1))
        #expect(feature.reads == reads && !isDone)
        feature.isOn = true
        await task.value
        #expect(isDone)
        let cancelled = Task { await waits { false } }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        await cancelled.value
    }
}
