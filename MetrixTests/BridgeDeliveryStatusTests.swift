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
}
