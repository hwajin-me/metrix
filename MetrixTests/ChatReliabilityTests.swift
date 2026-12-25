import AppKit
import Foundation
import Testing
import RelayInterface
@testable import RelayKit
@testable import Metrix

struct ChatReliabilityTests {
    private func message(_ event: String, _ body: String, _ state: Int = 0) -> TimelineMessage {
        TimelineMessage(id: event, eventID: event, senderID: "@other:test", body: body, timestamp: .now, isOutgoing: false,
                        kind: state == 2 ? .redacted : .text, isEdited: state == 1)
    }

    @Test func historyOptInIsolationExpiryAndRedactions() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let key = MessageRevisions.key("me")
        let db = MessageRevisions(root: root, defaults: UserDefaults(suiteName: suite)!)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let original = message("$a", "before")
        let edit = message("$a", "after", 1)
        let deleted = message("$a", "hidden", 2)
        try await db.record([original], room: "one", account: "me")
        #expect(!FileManager.default.fileExists(atPath: root.path))
        defaults.set(true, forKey: key)
        defaults.set(0, forKey: key + ".days")
        try await db.record([original, original, edit, edit, deleted, original], room: "one", account: "me")
        let recordedAt = Date.now
        try await db.record([edit], room: "lagged", account: "me", now: recordedAt)
        try await db.record([message("$a", "stale", 1)], room: "lagged", account: "me", now: recordedAt.addingTimeInterval(-1))
        #expect(try await db.load(account: "me", room: "lagged", event: "$a").map(\.body) == ["after"])
        let later = Date.now.addingTimeInterval(86400 * 90)
        let rows = try await db.load(account: "me", room: "one", event: "$a", now: later)
        #expect(rows.map(\.body) == ["", "after", "before"])
        #expect(rows.map(\.state) == [2,1,0])
        #expect(try await db.load(account: "me", room: "two", event: "$a").isEmpty)
        #expect(try await db.load(account: "other", room: "one", event: "$a").isEmpty)
        defaults.set(5, forKey: key + ".days")
        #expect(try await db.load(account: "me", room: "one", event: "$a", now: later).isEmpty)
        try await db.record([original], room: "one", account: "me")
        try await db.maintain(account: "me", erase: true)
        #expect(try await db.load(account: "me", room: "one", event: "$a").isEmpty)
    }

    @Test func importedEditHistoryRespectsPolicyAndReplay() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let key = MessageRevisions.key("me")
        let db = MessageRevisions(root: root, defaults: UserDefaults(suiteName: suite)!)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let now = Date.now
        let edits = [(id: "$a", date: now.addingTimeInterval(-90), body: "first"),
                     (id: "$v0", date: now.addingTimeInterval(-60), body: "current"),
                     (id: "$v1", date: now.addingTimeInterval(-30), body: "previous"),
                     (id: "$v2", date: now.addingTimeInterval(-10), body: "current")]
        try await db.importEdits(edits, account: "me", room: "r", event: "$a")
        #expect(!FileManager.default.fileExists(atPath: root.path))
        defaults.set(true, forKey: key)
        try await db.record([message("$a", "current", 1)], room: "r", account: "me", now: now)
        for _ in 0..<2 { try await db.importEdits(edits, account: "me", room: "r", event: "$a") }
        #expect(try await db.load(account: "me", room: "r", event: "$a").map(\.body) == ["current", "previous", "current", "first"])
        #expect(try await db.load(account: "me", room: "r", event: "$a").last?.state == 0)
        #expect(try await db.load(account: "me", room: "other", event: "$a").isEmpty)
        try await db.maintain(account: "me", erase: true)
        #expect(try await db.load(account: "me", room: "r", event: "$a").isEmpty)
    }

    @MainActor @Test func spaceRulesRespectDomainsMembershipAndConflicts() throws {
        let app = SpaceLinkRule(space: "a", domain: "instagram.com", preferApp: true)
        let web = SpaceLinkRule(space: "b", domain: "instagram.com", preferApp: false)
        let url = try #require(URL(string: "https://www.instagram.com/p/1"))
        #expect(SpaceLinkRule.match(url, spaces: ["a"], rules: [app]) == app)
        #expect(SpaceLinkRule.match(url, spaces: ["b"], rules: [app]) == nil)
        #expect(SpaceLinkRule.match(url, spaces: ["a","b"], rules: [app, web]) == nil)
        for host in ["https://otherinstagram.com", "https://instagram.com.other.com", "https://me@instagram.com", "http://instagram.com"] {
            #expect(SpaceLinkRule.match(URL(string: host)!, spaces: ["a"], rules: [app]) == nil)
        }
        #expect(SpaceLinkRule.normalize(" Instagram.COM ") == "instagram.com")
        #expect(SpaceLinkRule.normalize("bad..host") == nil)
    }

    @MainActor @Test func typographyRetainsParagraphStyleAndDefaults() {
        let text = NSAttributedString(string: "한글\nEnglish")
        #expect(ChatTypography.styled(text, tracking: 0, leading: 0) === text)
        let custom = ChatTypography.styled(text, tracking: 1, leading: 4)
        #expect((custom.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.lineSpacing == 4)
        #expect((custom.attribute(.kern, at: 1, effectiveRange: nil) as? NSNumber)?.doubleValue == 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["METRIX_REVIEW_DIR"] != nil))
    func massiveHistory() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: MessageRevisions.key("me"))
        let db = MessageRevisions(root: root, defaults: UserDefaults(suiteName: suite)!)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let started = ContinuousClock.now
        for batch in 0..<400 {
            let rows = (0..<5000).map { n in
                let id = batch * 5000 + n
                return message("$\(id)", "Synthetic multilingual text · 메시지 \(id)")
            }
            try await db.record(rows, room: "room\(batch % 4)", account: "me")
        }
        let loaded = ContinuousClock.now
        for n in 0..<400 {
            let rows = try await db.load(account: "me", room: "room\(n % 4)", event: "$\(n * 5000 + 4999)")
            #expect(rows.count == 1)
        }
        print("HISTORY rows=2000000 write=\(loaded - started) lookup400=\(ContinuousClock.now - loaded)")
    }
}
