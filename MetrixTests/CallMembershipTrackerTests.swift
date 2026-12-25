// Copyright 2026 Denis Florent Media Group SRL
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation
import Testing

@testable import RelayKit

/// Pins who receives a call's media key.
///
/// The SDK's widget path encrypts to-device messages with
/// `CollectStrategy::AllDevices`: asked for a user's `*`, it serves every
/// device it knows of that user, verified or not. These tests hold Metrix to
/// addressing only the devices that announced themselves in the call.
struct CallMembershipTrackerTests {

    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private var nowMs: Int { Int(now.timeIntervalSince1970 * 1000) }

    /// A membership in the per-device format Metrix and Element X publish.
    private func member(_ user: String, _ device: String, createdMs: Int? = nil, expiresMs: Int = 14_400_000) -> [String: Any] {
        [
            "type": CallEncryptionService.callMemberEventType,
            "state_key": "_\(user)_\(device)_m.call",
            "sender": user,
            "origin_server_ts": createdMs ?? nowMs,
            "content": [
                "application": "m.call", "call_id": "", "device_id": device,
                "created_ts": createdMs ?? nowMs, "expires": expiresMs,
                "membershipID": UUID().uuidString, "scope": "m.room",
            ] as [String: Any],
        ]
    }

    private func departure(_ user: String, _ device: String) -> [String: Any] {
        ["type": CallEncryptionService.callMemberEventType, "state_key": "_\(user)_\(device)_m.call",
         "sender": user, "content": [String: Any]()]
    }

    @Test func unrelatedSessions() {
        for (key, value) in [("call_id", "other"), ("scope", "m.user"), ("application", "other")] {
            var tracker = CallMembershipTracker()
            var event = member("@alice:a.org", "PHONE")
            tracker.apply(event: event)
            var content = event["content"] as! [String: Any]
            content[key] = value
            event["content"] = content
            let changed = tracker.apply(event: event)
            #expect(changed)
            #expect(tracker.membersByStateKey.isEmpty)
            event["content"] = ["memberships": [content]]
            tracker.apply(event: event)
            #expect(tracker.membersByStateKey.isEmpty)
        }
    }

    @Test("Keys go to the devices in the call, never to a user's every device")
    func targetsAreExplicitDevices() {
        var tracker = CallMembershipTracker()
        tracker.apply(events: [member("@alice:a.org", "ALICEPHONE"), member("@bob:b.org", "BOBMAC")])

        let targets = tracker.targets(ownUserId: "@me:m.org", ownDeviceId: "METRIX", now: now)

        #expect(targets == ["@alice:a.org": ["ALICEPHONE"], "@bob:b.org": ["BOBMAC"]])
        #expect(!targets.values.joined().contains("*"))
    }

    @Test("This device is excluded, the user's other devices in the call are not")
    func ownDevice() {
        var tracker = CallMembershipTracker()
        tracker.apply(events: [member("@me:m.org", "METRIX"), member("@me:m.org", "MYPHONE")])

        // The phone joined the same call and must be able to decrypt this Mac.
        #expect(tracker.targets(ownUserId: "@me:m.org", ownDeviceId: "METRIX", now: now) == ["@me:m.org": ["MYPHONE"]])
    }

    @Test("A departure removes the device")
    func departureRemoves() {
        var tracker = CallMembershipTracker()
        tracker.apply(event: member("@alice:a.org", "ALICEPHONE"))
        let changed = tracker.apply(event: departure("@alice:a.org", "ALICEPHONE"))

        #expect(changed)
        #expect(tracker.targets(ownUserId: "@me:m.org", ownDeviceId: "METRIX", now: now).isEmpty)
    }

    private func room(_ user: String, _ membership: String) -> [String: Any] {
        ["type": "m.room.member", "state_key": user, "sender": "@admin:a.org", "content": ["membership": membership]]
    }

    private func targets(_ tracker: CallMembershipTracker) -> [String: [String]] {
        tracker.targets(ownUserId: "@me:m.org", ownDeviceId: "METRIX", now: now)
    }

    @Test("Who is kicked, banned or gone gets no more keys", arguments: ["leave", "ban", "invite", "knock"])
    func whoLeavesTheRoomGetsNoKeys(membership: String) {
        var tracker = CallMembershipTracker()
        tracker.apply(events: [member("@alice:a.org", "PHONE"), member("@alice:a.org", "MAC"), member("@bob:b.org", "BOBMAC")])
        tracker.apply(event: room("@alice:a.org", membership))
        #expect(targets(tracker) == ["@bob:b.org": ["BOBMAC"]])
    }

    @Test("Leaving the room is reported once, as a departure")
    func aLeaverIsADeparture() {
        var tracker = CallMembershipTracker()
        tracker.apply(event: member("@alice:a.org", "PHONE"))
        // Being joined already, or leaving without a call, changes nothing.
        let joined = tracker.apply(event: room("@alice:a.org", "join"))
        let other = tracker.apply(event: room("@bob:b.org", "leave"))
        let left = tracker.apply(event: room("@alice:a.org", "leave"))
        let again = tracker.apply(event: room("@alice:a.org", "ban"))
        #expect(!joined && !other && left && !again)
    }

    @Test("A call event of someone not in the room brings nobody back")
    func aLeaversCallEventsWait() {
        var tracker = CallMembershipTracker()
        tracker.apply(event: room("@alice:a.org", "leave"))
        let changed = tracker.apply(event: member("@alice:a.org", "PHONE"))
        #expect(!changed)
        #expect(targets(tracker).isEmpty)
    }

    @Test("Joining the room and the call again works, whichever comes first", arguments: [true, false])
    func aRejoinWorks(roomFirst: Bool) {
        var tracker = CallMembershipTracker()
        tracker.apply(events: [member("@alice:a.org", "PHONE"), room("@alice:a.org", "leave")])
        // The old membership is not taken up again by joining the room alone.
        var alone = tracker
        alone.apply(event: room("@alice:a.org", "join"))
        #expect(targets(alone).isEmpty)
        let events = [room("@alice:a.org", "join"), member("@alice:a.org", "MAC")]
        let changed = tracker.apply(events: roomFirst ? events : events.reversed())
        #expect(changed)
        #expect(targets(tracker) == ["@alice:a.org": ["MAC"]])
    }

    @Test("Being put out of the room is told apart from hanging up, once")
    func removalIsReported() {
        var tracker = CallMembershipTracker()
        tracker.apply(events: [member("@alice:a.org", "PHONE"), member("@bob:b.org", "BOBMAC")])
        tracker.apply(event: departure("@bob:b.org", "BOBMAC"))
        #expect(tracker.takeRemoved().isEmpty)
        // Also of someone who hung up before: they still have the key.
        tracker.apply(events: [room("@alice:a.org", "ban"), room("@bob:b.org", "leave")])
        #expect(tracker.takeRemoved() == ["@alice:a.org", "@bob:b.org"])
        tracker.apply(event: room("@alice:a.org", "leave"))
        #expect(tracker.takeRemoved().isEmpty)
    }

    /// The room list asks for the memberships of those who write only, so the
    /// widget driver may not know that someone has been removed.
    @Test("Who the SDK says is not in the room gets no key")
    func membershipIsLookedUp() async {
        let targets = ["@alice:a.org": ["PHONE"], "@gone:b.org": ["MAC"], "@who:c.org": ["PC"]]
        let result = await CallMembershipTracker.joined(targets) { user in
            if user == "@who:c.org" { throw CancellationError() }
            return user == "@alice:a.org"
        }
        #expect(result.targets == ["@alice:a.org": ["PHONE"]])
        #expect(result.outside == ["@gone:b.org"])
        #expect(result.unknown == ["@who:c.org"])
    }

    @Test("A look-up that never ends holds nothing up", .timeLimit(.minutes(1)))
    func aLookUpThatNeverEndsDoesNotHoldTheCall() async {
        let targets = ["@alice:a.org": ["PHONE"], "@slow:b.org": ["MAC"], "@slower:c.org": ["PC"]]
        let (never, hold) = AsyncStream.makeStream(of: Void.self)
        defer { hold.finish() }
        let result = await CallMembershipTracker.joined(targets, within: .seconds(1)) { user in
            // Like the SDK's: does not end when cancelled.
            if user != "@alice:a.org" { await Task.detached { for await _ in never {} }.value }
            return true
        }
        #expect(result.targets == ["@alice:a.org": ["PHONE"]])
        #expect(result.outside.isEmpty)
        #expect(result.unknown == ["@slow:b.org", "@slower:c.org"])
    }

    @Test("An answer after the limit is passed on", .timeLimit(.minutes(1)))
    func aLateAnswerIsPassedOn() async {
        let (answer, give) = AsyncStream.makeStream(of: Void.self)
        let (heard, tell) = AsyncStream.makeStream(of: String.self)
        let result = await CallMembershipTracker.joined(["@gone:b.org": ["MAC"]], within: .milliseconds(50)) { _ in
            for await _ in answer {}
            return false
        } late: { user, joined in tell.yield("\(user) \(joined)") }
        #expect(result.unknown == ["@gone:b.org"])
        give.finish()
        var late = heard.makeAsyncIterator()
        #expect(await late.next() == "@gone:b.org false")
    }

    @Test("A look-up that began before someone joined does not shut them out")
    func anOlderAnswerDoesNotUndoAJoin() {
        var tracker = CallMembershipTracker()
        tracker.apply(event: member("@alice:a.org", "PHONE"))
        let before = tracker.joins
        tracker.apply(event: room("@alice:a.org", "join"))
        let changed = tracker.lookedUpOutside("@alice:a.org", joinsBefore: before)
        #expect(!changed && targets(tracker) == ["@alice:a.org": ["PHONE"]])
        let later = tracker.lookedUpOutside("@alice:a.org", joinsBefore: tracker.joins)
        #expect(later && targets(tracker).isEmpty)
    }

    @Test("A key that could not be sent is tried for as long as the call lasts")
    func aFailedSendIsTriedOnAndOn() {
        #expect(CallViewModel.retryDelay(after: 0, sendFailed: true) == .seconds(2))
        #expect(CallViewModel.retryDelay(after: 500, sendFailed: true) == .seconds(60))
        #expect(CallViewModel.retryDelay(after: 3, sendFailed: false) == .seconds(30))
        #expect(CallViewModel.retryDelay(after: 4, sendFailed: false) == nil)
    }

    @Test("Someone outside who announces a device again is looked up again")
    func whoComesBackIsLookedUpAgain() {
        var tracker = CallMembershipTracker()
        tracker.apply(event: member("@alice:a.org", "PHONE"))
        tracker.setJoined(false, user: "@alice:a.org")
        let events = [member("@alice:a.org", "PHONE"), member("@bob:b.org", "MAC")]
        tracker.apply(events: events)
        #expect(tracker.returning(in: events) == ["@alice:a.org"])
        #expect(targets(tracker) == ["@bob:b.org": ["MAC"]])
        let changed = tracker.setJoined(true, user: "@alice:a.org")
        #expect(changed && targets(tracker)["@alice:a.org"] == ["PHONE"])
        #expect(tracker.returning(in: events).isEmpty)
    }

    @Test("What was looked up holds until they join again")
    func lookedUpRemovalHolds() {
        var tracker = CallMembershipTracker()
        tracker.apply(event: member("@alice:a.org", "PHONE"))
        let changed = tracker.setJoined(false, user: "@alice:a.org")
        #expect(changed && targets(tracker).isEmpty)
        #expect(tracker.takeRemoved() == ["@alice:a.org"])
        tracker.apply(events: [room("@alice:a.org", "join"), member("@alice:a.org", "PHONE")])
        #expect(targets(tracker) == ["@alice:a.org": ["PHONE"]])
    }

    @Test("A lapsed membership no longer receives keys")
    func expiredIsExcluded() {
        var tracker = CallMembershipTracker()
        // Created five hours ago with a four-hour lifetime: a client that
        // crashed without leaving.
        tracker.apply(event: member("@alice:a.org", "STALE", createdMs: nowMs - 5 * 3_600_000))

        #expect(tracker.targets(ownUserId: "@me:m.org", ownDeviceId: "METRIX", now: now).isEmpty)
    }

    @Test("An event under someone else's state key counts for nobody")
    func senderIsAuthoritative() {
        var tracker = CallMembershipTracker()
        // Mallory announces a device under Alice's state key. The event is
        // dropped: it can neither steer a key to Alice's device nor earn
        // Mallory one, since nothing says Mallory holds a device in the call.
        var forged = member("@mallory:x.org", "ALICEPHONE")
        forged["state_key"] = "_@alice:a.org_ALICEPHONE_m.call"
        let applied = tracker.apply(event: forged)

        #expect(!applied)
        #expect(tracker.targets(ownUserId: "@me:m.org", ownDeviceId: "METRIX", now: now).isEmpty)
    }

    @Test("The legacy per-user format is understood")
    func legacyFormat() {
        var tracker = CallMembershipTracker()
        tracker.apply(event: [
            "type": CallEncryptionService.callMemberEventType, "state_key": "@carol:c.org",
            "sender": "@carol:c.org", "origin_server_ts": nowMs,
            "content": ["memberships": [
                ["device_id": "CAROL1", "expires": 3_600_000, "created_ts": nowMs],
                ["device_id": "CAROL2", "expires": 3_600_000, "created_ts": nowMs],
            ]] as [String: Any],
        ])

        #expect(tracker.targets(ownUserId: "@me:m.org", ownDeviceId: "METRIX", now: now) == ["@carol:c.org": ["CAROL1", "CAROL2"]])
    }

    @Test("Other event types and replays change nothing")
    func noiseIsIgnored() {
        var tracker = CallMembershipTracker()
        let event = member("@alice:a.org", "ALICEPHONE")
        let first = tracker.apply(event: event)
        let replay = tracker.apply(event: event)
        let unrelated = tracker.apply(event: ["type": "m.room.topic", "state_key": "", "sender": "@alice:a.org"])
        #expect(first)
        #expect(replay == false, "an identical event is not a change")
        #expect(unrelated == false)
    }
    @Test("A member can only announce or withdraw their own devices")
    func stateKeyMustBelongToSender() {
        var tracker = CallMembershipTracker()
        tracker.apply(events: [member("@alice:a.org", "ALICEPHONE")])

        // Mallory writes under Alice's state key: a departure, then a device.
        var eviction = departure("@alice:a.org", "ALICEPHONE")
        eviction["sender"] = "@mallory:m.org"
        var takeover = member("@alice:a.org", "ALICEPHONE")
        takeover["sender"] = "@mallory:m.org"

        let evicted = tracker.apply(event: eviction)
        let takenOver = tracker.apply(event: takeover)
        #expect(!evicted)
        #expect(!takenOver)
        let targets = tracker.targets(ownUserId: "@me:m.org", ownDeviceId: "METRIX", now: now)
        #expect(targets == ["@alice:a.org": ["ALICEPHONE"]])
    }
}
