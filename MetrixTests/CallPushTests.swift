import Foundation
import Testing
@testable import Metrix

struct CallPushTests {
    @Test func duplicateVoIPReportPreservesActiveCall() {
        let active = CallPush.callUUID(eventId: "$active")
        let other = CallPush.callUUID(eventId: "$other")
        #expect(CallPush.reportID(proposed: active, active: active) != active)
        #expect(CallPush.reportID(proposed: other, active: active) == other)
    }

    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func propertyListRoundTrip() throws {
        let original = CallPush(eventId: "$event", roomId: "!room:example.invalid",
                                expiresAt: now.addingTimeInterval(30), isVideo: true, callerName: "Caller")
        let data = try PropertyListSerialization.data(fromPropertyList: original.dictionary, format: .binary, options: 0)
        let dictionary = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(CallPush(dictionary: dictionary, now: now) == original)
    }

    @Test func rejectsInvalidPayloads() {
        let payload = CallPush(eventId: "$event", roomId: "!room:example.invalid",
                               expiresAt: now.addingTimeInterval(30), isVideo: false, callerName: "Caller")
        #expect(CallPush(dictionary: payload.dictionary, now: now.addingTimeInterval(30)) == nil)
        for (key, value) in [("version", 2 as Any), ("version", true), ("expiresAt", Double.nan),
                             ("eventId", ""), ("roomId", "bad"), ("isVideo", 1), ("callerName", "")] {
            var invalid = payload.dictionary
            invalid[key] = value
            #expect(CallPush(dictionary: invalid, now: now) == nil)
        }
    }

    @Test func previewRedactsCaller() {
        #expect(NotificationPreview.nothing.callName(roomName: "Caller") == "Metrix Call")
        #expect(NotificationPreview.nameOnly.callName(roomName: "Caller") == "Caller")
    }
    @Test func stableEventIdentity() {
        let id = CallPush.callUUID(eventId: "$ring")
        #expect(id == CallPush.callUUID(eventId: "$ring"))
        #expect(id != CallPush.callUUID(eventId: "$other"))
        #expect(id.uuidString.split(separator: "-")[2].first == "5")
    }

    @Test func eitherDeliveryOrderAndLateSyncStayFinished() {
        var time = now
        for _ in 0..<2 {
            var history = CallRingHistory(now: { time })
            let ring = CallPush(eventId: "$ring", roomId: "!room:example.invalid",
                expiresAt: now.addingTimeInterval(30), isVideo: false, callerName: "Caller")
            #expect(!history.contains(ring.eventId))
            history.remember(ring)
            #expect(history.contains(ring.eventId))
            #expect(history.contains(ring.eventId))
            time = now.addingTimeInterval(31)
            #expect(!history.contains(ring.eventId))
            time = now
        }
    }

    @Test func expiredPushRetainsReportingIdentity() throws {
        let ring = CallPush(eventId: "$expired", roomId: "!room:example.invalid",
            expiresAt: now.addingTimeInterval(-1), isVideo: false, callerName: "Caller")
        #expect(CallPush(dictionary: ring.dictionary, now: now) == nil)
        let report = try #require(CallPush(dictionary: ring.dictionary, now: now, allowExpired: true))
        #expect(report.callUUID == ring.callUUID)
    }

    @Test func aCallSeenToBeginDoesNotFollowItsRing() {
        var now = Date(timeIntervalSince1970: 1_000)
        var history = CallRingHistory(now: { now })
        #expect(!history.rangLately(in: "!a:x"))
        history.noteRoom("!a:x")
        #expect(history.rangLately(in: "!a:x"))
        #expect(!history.rangLately(in: "!b:x"))
        now += 61
        #expect(!history.rangLately(in: "!a:x"))
    }
}
