import Foundation
import RelayInterface
import Testing
@testable import RelayKit

struct BridgeDeliveryStatusTests {
    private func fixture(_ name: String) throws -> String {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Bridge")
        return try String(contentsOf: directory.appendingPathComponent(name + ".json"), encoding: .utf8)
    }

    @Test func statuses() throws {
        #expect(BridgeDeliveryStatus.parse(try fixture("mss_success"))?.status == .delivered)
        #expect(BridgeDeliveryStatus.parse(try fixture("mss_fail_retriable"))?.status == .failedRetriable("Injected bridge status"))
        #expect(BridgeDeliveryStatus.parse(try fixture("mss_fail_permanent"))?.status == .failedPermanent("Injected bridge status"))
        #expect(BridgeDeliveryStatus.parse(try fixture("mss_success").replacingOccurrences(of: "SUCCESS", with: "NEW_STATUS")) == nil)
        #expect(BridgeDeliveryStatus.parse(try fixture("mss_success").replacingOccurrences(of: "SUCCESS", with: "PENDING"))?.status == .pending)
        #expect(BridgeDeliveryStatus.parse(try fixture("late_echo")) == nil)
    }

    @Test func orderingDuplicatesAndUnknownTargets() throws {
        let success = try #require(BridgeDeliveryStatus.parse(try fixture("mss_success")))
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
        #expect(reducer.latest[success.target] == tied)
        for index in 0..<501 {
            reducer.ingest(.init(id: "event\(index)", target: "target\(index)",
                timestamp: 1, status: .pending, network: nil))
        }
        #expect(reducer.latest.count == 500)
        #expect(reducer.latest[success.target] == nil)
    }

    @Test func noticeRequiresBotAndReply() throws {
        let raw = try fixture("notice_error")
        #expect(BridgeDeliveryStatus.parse(raw) == nil)
        var event = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        var content = try #require(event["content"] as? [String: Any])
        content["m.relates_to"] = ["m.in_reply_to": ["event_id": "$SENT_EVENT"]]
        event["content"] = content
        func json(_ value: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        #expect(BridgeDeliveryStatus.parse(try json(event))?.status == .failedPermanent("Bridge delivery failed: remote service unavailable."))
        event["sender"] = "@alice:localhost"
        #expect(BridgeDeliveryStatus.parse(try json(event)) == nil)
    }
}
