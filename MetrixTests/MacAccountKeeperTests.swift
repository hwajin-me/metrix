import AppKit
import Foundation
import RelayInterface
import SwiftUI
import Testing
import UserNotifications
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
        // Again once the client is gone: until then it still reported.
        let didSignOut = try #require(service.didSignOut)
        didSignOut()
        #expect(forgotten == 2)
        withExtendedLifetime(keeper) {}
    }

    @Test func nothingIsAnnouncedWhileSigningOut() {
        #expect(MacAccountKeeper.mayNotify(.loggedIn(userId: "@a:example.org")))
        for state in [AuthState.unknown, .loggedOut, .loggingIn, .error("x"), .keychainUnavailable] {
            #expect(!MacAccountKeeper.mayNotify(state))
        }
    }

    /// Clicking a banner can launch the app: whose it is can only be told
    /// once the saved session is back.
    @Test func aBannerWaitsForTheSavedSession() async {
        let service = MatrixService()
        let keeper = MacAccountKeeper(service: service, signedIn: { _ in }, forget: {}, showBadge: { _ in }, announce: { _ in })
        let delegate = UNUserNotificationCenter.current().delegate
        defer { UNUserNotificationCenter.current().delegate = delegate }
        keeper.receiveNotifications(for: service, actions: AppActions())
        #expect(UNUserNotificationCenter.current().delegate === keeper.notificationDelegate)
        #expect(service.authState == .unknown)
        _ = await keeper.notificationDelegate.signedInUser()
        // Restored: under test there never is a session.
        #expect(service.authState == .loggedOut)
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

    /// Texts as the app logs them, what must not be left, and what should.
    @Test(arguments: [
        ("Camera: Anna’s iPhone [external]", ["deviceName": "Anna’s iPhone"], ["Anna", "iPhone"], "Camera: device-1 [external]"),
        ("Microphone: Anna’s AirPods", ["deviceName": "Anna’s AirPods"], ["Anna", "AirPods"], "Microphone: device-1"),
        ("Identity: @anna:example.org:ABCDEFGHIJ, sid: PA_x, name: Anna B.", ["displayName": "Anna B."],
         ["anna", "Anna", "example.org", "ABCDEFGHIJ"], nil),
        ("_@anna:example.org_ABCDEFGHIJ_m.call — SFU: https://sfu.example.org/x", [:], ["anna", "example.org", "ABCDEFGHIJ"], nil),
        ("Failed to send attachment tax 2026.pdf in x", ["fileName": "tax 2026.pdf"], ["tax", "2026"], "Failed to send attachment file-1 in x"),
        ("The file “tax.pdf” couldn’t be opened", [:], ["tax"], "The file “file-1” couldn’t be opened"),
        ("no media at mxc://example.org/AbCdEf", [:], ["example.org", "AbCdEf"], "no media at mxc://server-1"),
        ("could not connect to matrix.example.org:8448", [:], ["example"], "could not connect to server-1"),
        ("refused by 192.0.2.17:443 and 2001:db8::17", [:], ["192.0", "2001", "db8"], "refused by address-1 and address-2"),
        ("PUT /rooms/%21abc%3Aexample.org/send/m.room.message", [:], ["abc", "example.org"], "PUT /rooms/room-1/send/m.room.message"),
        ("device: QnV0b24, member: 7f3a9c, index: 1", [:], ["QnV0b24", "7f3a9c"], "device: device-1, member: device-2, index: 1"),
        ("Incoming verification request from device abcDEF123", [:], ["abcDEF123"], "Incoming verification request from device device-1"),
        ("open /Users/anna/Library/x.db failed", [:], ["anna"], "open ~ failed"),
        ("https://user:pw@example.org/_matrix?access_token=abc", [:], ["user", "pw", "example.org", "abc"], "https://server-1"),
        // Hosts that begin as event types and bundle IDs do, and in other scripts.
        ("im.example.org, us.example.net:8448, io.example.com, net.example.org, m.example.org", [:], ["example"],
         "server-1, server-2, server-3, server-4, server-5"),
        ("bücher.example, xn--bcher-kva.example, пример.рф, example.xn--p1ai, 예시.한국 and example.org에서", [:],
         ["bücher", "bcher", "пример", "example", "예시"], "server-1, server-2, server-3, server-4, server-5 and server-6에서"),
        ("@anna:bücher.example joined, @anna:example.org에서", [:], ["anna", "cher", "example"], "user-1 joined, user-2에서"),
        ("1https://matrix.example.org/x", [:], ["example"], "1https://server-1"),
        ("m.room.message, com.apple.main-thread, io.element.call.reaction, us.myong.metrix", [:], [],
         "m.room.message, com.apple.main-thread, io.element.call.reaction, us.myong.metrix"),
        // Nothing to take out: the log must still say something.
        ("Delay: 1.0s (slot 1/2), at 12:34:56, m.call.member and org.matrix.msc3401.call.member", [:], [],
         "Delay: 1.0s (slot 1/2), at 12:34:56, m.call.member and org.matrix.msc3401.call.member"),
        ("Phase: active → rebuilding, MatrixRustSDK.ClientError, M_FORBIDDEN", [:], [],
         "Phase: active → rebuilding, MatrixRustSDK.ClientError, M_FORBIDDEN"),
    ] as [(String, [String: String], [String], String?)])
    func whatTheAppLogs(text: String, metadata: [String: String], secrets: [String], expected: String?) throws {
        let event = ActivityEvent(category: .call, severity: .info, source: "S", summary: "x", detail: text, metadata: metadata)
        let redacted = ActivityLogRedactor.redact([event], rooms: [:])
        let all = String(decoding: try JSONEncoder().encode(redacted), as: UTF8.self)
        for secret in secrets { #expect(!all.contains(secret), "\(secret) in \(all)") }
        if let expected { #expect(redacted[0].detail == expected) }
    }

    /// 40,000 characters without a break took half a minute.
    @Test(arguments: ["a", "a.", "@", "a@", "!", "#a", "“", "1:", "::", "f", "A", "-", "/Users", "https", "participantId: ["])
    func aLongTextTakesNoTime(run: String) {
        let text = String(repeating: run, count: 40_000 / run.count)
        let event = ActivityEvent(category: .call, severity: .info, source: "S", summary: text)
        var redacted: [ActivityEvent] = []
        let took = ContinuousClock().measure { redacted = ActivityLogRedactor.redact([event], rooms: [:]) }
        #expect(took < .seconds(1), "\(run): \(took)")
        #expect(redacted[0].summary.hasSuffix("… (\(text.count) characters)") && redacted[0].summary.count < 4_100)
    }

    @Test("What the cut through a long text goes through is not left in part")
    func theCutLeavesNoPart() {
        // The name, an ID and a quoted file lie across the cut in turn.
        for secret in ["Anna Berg", "@anna:example.org", "“Anna 2026.pdf”"] {
            for before in 1..<secret.count {
                let text = String(repeating: "x ", count: ActivityLogRedactor.longest / 2).dropLast(before) + secret + " and more"
                let event = ActivityEvent(category: .call, severity: .info, source: "S", summary: String(text))
                let summary = ActivityLogRedactor.redact([event], rooms: ["!one:example.org": "Anna Berg"])[0].summary.prefix { $0 != "…" }
                #expect(!summary.localizedCaseInsensitiveContains("a"), "\(secret), \(before)")
            }
        }
    }

    @Test func aRoomsNameInItsTextsIsKeptBesideThem() {
        let log = ActivityLog()
        log.know(room: "!one:example.org", as: "Old Name")
        log.log(category: .timeline, severity: .info, source: "S", summary: "Suspending timeline for Old Name", roomId: "!one:example.org")
        // Renamed since, or left: the room list does not know that name.
        let redacted = ActivityLogRedactor.redact(log.events, rooms: ["!one:example.org": "New Name"])
        #expect(redacted[0].summary == "Suspending timeline for room-1")
    }

    @Test(.timeLimit(.minutes(1))) func aFullLogIsExportedBesideTheMainActor() async throws {
        let rooms = Dictionary(uniqueKeysWithValues: (0..<500).map { ("!\($0):example.org", "Room number \($0)") })
        let events = (0..<10_000).map { index in
            ActivityEvent(category: .timeline, severity: .info, source: "S",
                          summary: "\(index) diff(s) in Room number \(index % 500): 1 → 2 items",
                          detail: "@user\(index):example.org at https://example.org/\(index)", roomId: "!\(index % 500):example.org")
        }
        var longest = Duration.zero, isDone = false
        let watch = Task {
            var last = ContinuousClock.now
            while !isDone {
                try? await Task.sleep(for: .milliseconds(5))
                longest = max(longest, ContinuousClock.now - last)
                last = .now
            }
        }
        let start = ContinuousClock.now
        let data = try #require(await ActivityLogRedactor.export(events, rooms: rooms))
        let took = ContinuousClock.now - start
        isDone = true
        await watch.value
        Attachment.record("10,000 events in \(took), main actor held for \(longest) at most", named: "export-time.txt")
        #expect(longest < took / 2)
        #expect(!String(decoding: data, as: UTF8.self).contains("Room number"))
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

@MainActor struct OfflineBannerTests {
    @Test func aStuckSyncIsToldInAnyState() async throws {
        for (state, stuck, network, shown) in [
            (SyncState.offline, true, true, true), (.idle, true, true, true), (.syncing, true, true, true),
            (.running, false, true, false), (.offline, false, true, false),
        ] {
            let service = PreviewMatrixService()
            service.syncState = state
            service.isSyncStopOverdue = stuck
            service.isNetworkConnected = network
            let view = NSHostingView(rootView: OfflineBanner().environment(\.matrixService, service).frame(width: 260))
            view.layoutSubtreeIfNeeded()
            #expect((view.fittingSize.height > 20) == shown, "\(state) \(stuck)")
            guard shown, state == .offline else { continue }
            view.frame.size = view.fittingSize
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            Attachment.record(try #require(image.representation(using: .png, properties: [:])), named: "stuck.png")
        }
    }
}
