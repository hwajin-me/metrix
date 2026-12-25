// SPDX-License-Identifier: Apache-2.0
import Foundation
import RelayInterface
import Testing
@testable import Metrix

@MainActor
struct MessageGroupingIncrementalTests {
    @Test func duplicateIDsKeepTheLatestValueAtTheFirstPosition() {
        let original = TimelineMessage(id: "$echo", senderID: "@a:example.org", body: "Local",
                                       timestamp: Date(timeIntervalSince1970: 1), isOutgoing: true)
        let next = TimelineMessage(id: "$next", senderID: "@b:example.org", body: "Next",
                                   timestamp: Date(timeIntervalSince1970: 2), isOutgoing: false)
        var confirmed = original
        confirmed.body = "Confirmed"

        let cache = TimelineRowCache()
        let first = TimelineRowCache.Key(version: 1, reachedStart: true, membership: true, state: true)
        let snapshot = cache.snapshot(first, messages: [original, next, confirmed])
        #expect(snapshot.rows.map { $0.message.id } == ["$echo", "$next"])
        #expect(snapshot.rows.first?.message.body == "Confirmed")

        let second = TimelineRowCache.Key(version: 2, reachedStart: true, membership: true, state: true)
        confirmed.body = "Edited"
        let updated = cache.snapshot(second, changedIDs: ["$echo"], messages: [confirmed, next])
        #expect(updated.rows == MessageRowBuilder.buildRows(for: [confirmed, next], hasReachedStart: true))
    }

    @Test func sharedReadersAppearOnceAtTheEndOfAMessageRun() {
        let first = TimelineMessage(id: "$first", senderID: "@sender:example.org", body: "First",
                                    timestamp: Date(timeIntervalSince1970: 1), isOutgoing: true)
        var second = TimelineMessage(id: "$second", senderID: "@sender:example.org", body: "Second",
                                     timestamp: Date(timeIntervalSince1970: 2), isOutgoing: true)
        second.readByUserIds = ["@reader:example.org"]
        let rows = MessageRowBuilder.buildRows(for: [first, second], hasReachedStart: true)
        #expect(rows.map(\.info.readerPreview) == [[], ["@reader:example.org"]])
        #expect(rows.first?.info.hasReaders == true)
        #expect(MessageReaders.all(for: first, in: [first, second]) == ["@reader:example.org"])
    }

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
