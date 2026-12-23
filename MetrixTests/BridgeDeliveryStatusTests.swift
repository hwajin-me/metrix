import Foundation
import RelayInterface
import Testing
@testable import RelayKit

struct BridgeDeliveryStatusTests {
    @Test func resentFailureRemainsAFailure() {
        var reducer = BridgeDeliveryStatus()
        reducer.ingest(.init(id: "$failure", target: "$original", timestamp: 1,
                             status: .failedRetriable("Offline"), network: nil))
        reducer.ingest(.init(id: "$resent", target: "$original", timestamp: 2,
                             status: .failedResent("Offline"), network: nil))
        #expect(reducer.latest["$original"]?.status == .failedResent("Offline"))
    }

    @Test func untrustedLabelsAndFutureTime() {
        #expect(BridgeDeliveryStatus.safeLabel("ok\n\u{202E}text\u{0000}") == "oktext")
        #expect(BridgeDeliveryStatus.safeLabel(String(repeating: "x", count: 200)).count == 160)
        #expect(BridgeDeliveryStatus.boundedTimestamp(Int64.max, now: 100) == 100)
    }

    @Test func deliveredWinsATie() {
        var reducer = BridgeDeliveryStatus()
        reducer.ingest(.init(id: "$1", target: "$m", timestamp: 5, status: .failedPermanent("x"), network: nil))
        reducer.ingest(.init(id: "$2", target: "$m", timestamp: 5, status: .delivered, network: nil))
        #expect(reducer.latest["$m"]?.status == .delivered)
    }

    @Test func noticesOfTheMautrixBridges() {
        let certain = "\u{26A0}\u{FE0F} Your message was not bridged: not logged in"
        #expect(BridgeDeliveryStatus.isFailureNotice(certain))
        #expect(BridgeDeliveryStatus.noticeReason(certain) == "not logged in")
        #expect(BridgeDeliveryStatus.isFailureNotice("\u{26A0}\u{FE0F} Your message may not have been bridged: timed out"))
        #expect(!BridgeDeliveryStatus.isFailureNotice("Your message was bridged"))
        #expect(!BridgeDeliveryStatus.isFailureNotice("The build failed to send"))
        #expect(BridgeDeliveryStatus.noticeReason("Failed to bridge: x") == "Failed to bridge: x")
    }

    @Test func onlyABotOfTheUsersOwnServerIsConsidered() {
        let user = "@me:example.org"
        #expect(BridgeDeliveryStatus.mayBeBridgeBot("@signalbot:example.org", user: user))
        #expect(!BridgeDeliveryStatus.mayBeBridgeBot("@signalbot:evil.org", user: user))
        #expect(!BridgeDeliveryStatus.mayBeBridgeBot("@alice:example.org", user: user))
        #expect(!BridgeDeliveryStatus.mayBeBridgeBot("@signalbot:example.org", user: nil))
        #expect(BridgeDeliveryStatus.knownNetwork("whatsapp") == "WhatsApp")
        #expect(BridgeDeliveryStatus.knownNetwork("Your bank") == nil)
    }

    @Test func permanentReceipts() {
        for code in ["M_FORBIDDEN", "M_NOT_FOUND", "M_UNKNOWN_TOKEN"] {
            #expect(MatrixService.permanentReceiptFailure(code))
        }
        #expect(!MatrixService.permanentReceiptFailure("M_LIMIT_EXCEEDED"))
    }

    private func parse(_ json: String) -> BridgeDeliveryStatus.Update? {
        BridgeDeliveryStatus.parse(json, trustedSenders: ["@bridgebot:localhost"])
    }

    private func fixture(_ name: String) throws -> String {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Bridge")
        return try String(contentsOf: directory.appendingPathComponent(name + ".json"), encoding: .utf8)
    }

    @Test func senderTrust() throws {
        let raw = try fixture("mss_success")
        #expect(BridgeDeliveryStatus.parse(raw) == nil)
        #expect(parse(raw.replacingOccurrences(of: "@bridgebot:localhost", with: "@talbot:other.org")) == nil)
        #expect(BridgeDeliveryStatus.parse(raw, trustedSenders: ["@bridgebot:localhost"]) != nil)
    }

    @Test func ownerStatusesAreScopedToTheSignedInSender() throws {
        let owner = "@me:localhost"
        let raw = try fixture("mss_success").replacingOccurrences(of: "@bridgebot:localhost", with: owner)
        #expect(BridgeDeliveryStatus.parse(raw, owner: owner, expectedSender: owner)?.status == .delivered)
        #expect(BridgeDeliveryStatus.parse(raw, owner: "@other:localhost") == nil)
        #expect(BridgeDeliveryStatus.parse(raw, owner: owner, expectedSender: "@other:localhost") == nil)
        #expect(BridgeDeliveryStatus.parse(raw.replacingOccurrences(of: "m.reference", with: "m.annotation"), owner: owner) == nil)
    }

    @Test func explicitRetryLimitsAndExpiryOverrideLegacyStatus() throws {
        let raw = try fixture("mss_fail_retriable")
        var event = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        var content = try #require(event["content"] as? [String: Any])
        event["sender"] = "@me:localhost"
        func status(_ flag: Any, _ error: String) throws -> BridgeStatus? {
            content["can_retry"] = flag
            content["error"] = error
            event["content"] = content
            let json = String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
            return BridgeDeliveryStatus.parse(json, owner: "@me:localhost")?.status
        }
        let terminal = BridgeStatus.failedPermanent("Injected bridge status")
        #expect(try status(true, "delivery_refused") == .failedRetriable("Injected bridge status"))
        #expect(try status(false, "delivery_refused") == terminal)
        #expect(try status(1, "delivery_refused") == terminal)
        #expect(try status("true", "delivery_refused") == terminal)
        #expect(try status(true, "delivery_unknown") == terminal)
        #expect(try status(true, "delivery_expired") == terminal)
        content["status"] = "FAIL_PERMANENT"
        #expect(try status(false, "delivery_expired") == terminal)
    }

    @Test func koreanNoticesRequireTrustedReply() throws {
        for body in ["❌ 전송 실패: 요청 거부 또는 결과 불확실", "❌ 수정 실패: 거부", "❌ 삭제 실패: 거부",
                     "⚠️ 메시지가 너무 늦게 브리지에 도착해 카카오톡으로 보내지 않았습니다.",
                     "⚠️ 브리지(test)의 응답을 10분 동안 확인하지 못해 서버가 이 메시지의 전달을 중단했습니다."] {
            let event: [String: Any] = ["type": "m.room.message", "event_id": "$notice", "sender": "@bridgebot:localhost",
                "content": ["msgtype": "m.notice", "body": body, "m.relates_to": ["m.in_reply_to": ["event_id": "$original"]]]]
            let raw = String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
            let parsed = try #require(parse(raw))
            #expect(parsed.target == "$original")
            #expect(parsed.status == .failedPermanent(BridgeDeliveryStatus.noticeReason(body)))
            #expect(BridgeDeliveryStatus.parse(raw, owner: "@bridgebot:localhost") == nil)
            #expect(parse(raw.replacingOccurrences(of: "m.in_reply_to", with: "other")) == nil)
            #expect(parse(raw.replacingOccurrences(of: "m.notice", with: "m.text")) == nil)
        }
        #expect(!BridgeDeliveryStatus.isFailureNotice("일반 메시지 전송 실패: 예시"))
    }

    @Test func statuses() throws {
        #expect(parse(try fixture("mss_success"))?.status == .delivered)
        #expect(parse(try fixture("mss_fail_retriable"))?.status == .failedRetriable("Injected bridge status"))
        #expect(parse(try fixture("mss_fail_permanent"))?.status == .failedPermanent("Injected bridge status"))
        #expect(parse(try fixture("mss_success").replacingOccurrences(of: "SUCCESS", with: "NEW_STATUS")) == nil)
        #expect(parse(try fixture("mss_success").replacingOccurrences(of: "SUCCESS", with: "PENDING"))?.status == .pending)
        #expect(parse(try fixture("late_echo")) == nil)
    }

    @Test func orderingDuplicatesAndUnknownTargets() throws {
        let success = try #require(parse(try fixture("mss_success")))
        var reducer = BridgeDeliveryStatus()
        reducer.ingest(success)
        reducer.ingest(success)
        #expect(reducer.latest.count == 1)
        // No target message needs to exist yet.
        #expect(reducer.latest["$SENT_EVENT"]?.status == .delivered)
        let stale = BridgeDeliveryStatus.Update(id: "$stale", target: success.target,
            timestamp: success.timestamp - 1, status: .pending, network: nil)
        reducer.ingest(stale)
        #expect(reducer.latest[success.target] == success)
        let tied = BridgeDeliveryStatus.Update(id: "$tie", target: success.target,
            timestamp: success.timestamp, status: .pending, network: nil)
        reducer.ingest(tied)
        reducer.ingest(success)
        #expect(reducer.latest[success.target] == success)
        for index in 0..<501 {
            reducer.ingest(.init(id: "event\(index)", target: "target\(index)",
                timestamp: 1, status: .pending, network: nil))
        }
        #expect(reducer.latest.count == 500)
        #expect(reducer.latest[success.target] == nil)
    }

    @Test func noticeRequiresBotAndReply() throws {
        let raw = try fixture("notice_error")
        #expect(parse(raw) == nil)
        var event = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        var content = try #require(event["content"] as? [String: Any])
        content["m.relates_to"] = ["m.in_reply_to": ["event_id": "$SENT_EVENT"]]
        event["content"] = content
        func json(_ value: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        #expect(parse(try json(event))?.status == .failedPermanent("Bridge delivery failed: remote service unavailable."))
        content["body"] = "No error: command failed in an unrelated tool"
        event["content"] = content
        #expect(parse(try json(event)) == nil)
        content["body"] = "Bridge delivery failed: remote service unavailable."
        event["content"] = content
        event["sender"] = "@alice:localhost"
        #expect(parse(try json(event)) == nil)
    }
    @Test func retryUsesOriginalAndCannotOverwriteAcknowledgement() throws {
        for sent in [true, false] {
            var reducer = BridgeDeliveryStatus()
            reducer.ingest(.init(id: "$failure", target: "$original", timestamp: 1,
                                 status: .failedRetriable("Offline"), network: "iMessage", retryUntil: 30))
            let started = reducer.beginRetry("$original", now: 2)
            let attempt = try #require(started)
            #expect(attempt.usesAppleRetry)
            let json = try JSONSerialization.jsonObject(with: Data(attempt.reactionContent().utf8))
            let relation = (json as? [String: [String: String]])?["m.relates_to"]
            #expect(relation == ["key": "🔁", "rel_type": "m.annotation", "event_id": "$original"])
            let second = reducer.beginRetry("$original", now: 3)
            #expect(second == nil)
            reducer.ingest(.init(id: "$success", target: "$original", timestamp: 2,
                                 status: .delivered, network: "iMessage"))
            reducer.finishRetry(attempt, sent: sent)
            let final = try #require(reducer.latest["$original"])
            #expect(reducer.display(final, now: 4) == .delivered)
        }
    }

    @Test func retryExpiryAndLegacyAppleReports() throws {
        let raw = try fixture("mss_fail_retriable")
        var event = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        var content = try #require(event["content"] as? [String: Any])
        content["network"] = "sms"
        content["can_retry"] = true
        func report() throws -> BridgeDeliveryStatus.Update {
            event["content"] = content
            let raw = String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
            return try #require(parse(raw))
        }
        let terminal = BridgeStatus.failedPermanent("Injected bridge status")
        #expect(try report().status == terminal)
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        event["origin_server_ts"] = now
        content["retry_until_ms"] = now - 1
        #expect(try report().status == terminal)
        content["retry_until_ms"] = now + 60_000
        var reducer = BridgeDeliveryStatus()
        let current = try report()
        reducer.ingest(current)
        #expect(current.usesAppleRetry)
        #expect(reducer.display(current, now: now) == .failedRetriable("Injected bridge status"))
        #expect(reducer.display(current, now: now + 60_000) == terminal)
        let late = reducer.beginRetry(current.target, now: now + 60_000)
        #expect(late == nil)
    }

    @Test func terminalTiesAndHistoricalPagesCannotEnableRetry() {
        var reducer = BridgeDeliveryStatus()
        let old = BridgeDeliveryStatus.Update(id: "$old", target: "$m", timestamp: 5,
                                              status: .failedRetriable("old"), network: nil)
        reducer.ingest(old)
        reducer.ingest(.init(id: "$no", target: "$m", timestamp: 5,
                             status: .failedPermanent("no"), network: nil))
        #expect(reducer.latest["$m"]?.status == .failedPermanent("no"))
        reducer.ingest(.init(id: "$ok", target: "$m", timestamp: 6, status: .delivered, network: nil))
        for i in 0..<5100 {
            reducer.ingest(.init(id: "e\(i)", target: "t\(i)", timestamp: 7, status: .pending, network: nil))
        }
        reducer.ingest(old)
        #expect(reducer.latest["$m"] == nil)
    }
}
