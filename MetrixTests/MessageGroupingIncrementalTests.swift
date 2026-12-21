// SPDX-License-Identifier: Apache-2.0
import Foundation
import RelayInterface
import Testing
@testable import Metrix

@MainActor
struct MessageGroupingIncrementalTests {
    @Test func randomizedEditsMatchFullRows() {
        var messages = (0..<200).map { index in
            TimelineMessage(id: "$\(index)", senderID: "@a:example.org", body: "Hello",
                            timestamp: Date(timeIntervalSince1970: Double(index * 90)), isOutgoing: false)
        }
        let cache = TimelineRowCache()
        var seed: UInt64 = 42
        for version in 0..<300 {
            seed = seed &* 6364136223846793005 &+ 1
            let index = Int(seed % UInt64(messages.count))
            messages[index].body = "Edit \(version)"
            if version % 7 == 0 {
                messages[index] = TimelineMessage(id: messages[index].id, senderID: "@b:example.org",
                    body: messages[index].body, timestamp: messages[index].timestamp, isOutgoing: false)
            }
            if version % 11 == 0 { messages[index].readByUserIds = ["@reader:example.org"] }
            messages[index].timestamp = Date(timeIntervalSince1970: Double(seed % 100000))
            let key = TimelineRowCache.Key(version: UInt(version), reachedStart: true, membership: true, state: true)
            let snapshot = cache.snapshot(key, changedIDs: version == 0 ? nil : [messages[index].id], messages: messages)
            #expect(snapshot.rows == MessageRowBuilder.buildRows(for: messages, hasReachedStart: true))
        }
    }
}
