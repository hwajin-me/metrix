import Foundation
import RelayInterface
import Testing
@testable import RelayKit

// Each actor receives a fresh handle to the isolated suite. Passing it
// through an assertion macro can retain a second reference on the caller.
private nonisolated func archiveDefaults(_ suite: String) throws -> sending UserDefaults {
    guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileReadUnknown) }
    return defaults
}

struct ContentArchiveTests {
    @Test func streamedAttachmentSizeValidation() {
        #expect(MatrixService.attachmentSizeMatches(actual: 220 * 1_024 * 1_024, expected: 220 * 1_024 * 1_024))
        #expect(MatrixService.attachmentSizeMatches(actual: 42, expected: nil))
        #expect(MatrixService.attachmentSizeMatches(actual: 42, expected: 0))
        #expect(MatrixService.attachmentSizeMatches(actual: 0, expected: 0))
        #expect(!MatrixService.attachmentSizeMatches(actual: 41, expected: 42))
        #expect(!MatrixService.attachmentSizeMatches(actual: 0, expected: nil))
        #expect(!MatrixService.attachmentSizeMatches(actual: nil, expected: nil))
    }

    @Test func attachmentArchiveRejectsWrongSizeAndCanBeReplaced() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let defaults = try archiveDefaults(suite)
        defaults.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: defaults)
        await archive.save("mxc-key", account: "@me:example.org", data: Data("broken".utf8))
        #expect(await archive.preview("mxc-key", account: "@me:example.org", filename: "file.zip",
                                      expectedSize: 12) == nil)

        let source = root.appending(path: "fresh.zip")
        try Data("valid replacement".utf8).write(to: source)
        await archive.save("mxc-key", account: "@me:example.org", source: source, replacingExisting: true)
        let preview = try #require(await archive.preview("mxc-key", account: "@me:example.org",
                                                         filename: "file.zip", expectedSize: 17))
        #expect(try Data(contentsOf: preview) == Data("valid replacement".utf8))
        try FileManager.default.removeItem(at: preview)
    }

    @Test func historyCountsIncomingHighlightsOnlyOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let prefs = try archiveDefaults(suite)
        prefs.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: prefs)
        let date = Date.now
        let incoming = TimelineMessage(id: "$one", senderID: "@a:example.org", body: "hello", timestamp: date,
                                       isOutgoing: false, isHighlighted: true)
        let outgoing = TimelineMessage(id: "$two", senderID: "@me:example.org", body: "hi", timestamp: date,
                                       isOutgoing: true, isHighlighted: true)
        let account = "@me:example.org"
        await archive.record([incoming, outgoing, incoming], room: "r", account: account)
        let rows = try await archive.history(account: account, day: date).rows
        #expect(rows.count == 2)
        #expect(rows.count { $0.received == true } == 1)
        #expect(rows.count { $0.highlighted == true } == 1)
    }

    @Test func retentionAndIsolation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = try archiveDefaults(suite)
        settings.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: settings)
        let bytes = Data("example".utf8)
        await archive.save("key", account: "a", data: bytes)
        #expect(await archive.read("key", account: "a") == bytes)
        #expect(await archive.read("key", account: "b") == nil)
        #expect(await archive.read("other", account: "a") == nil)
        let prefs = try archiveDefaults(suite)
        prefs.set(false, forKey: ContentArchive.enabledKey)
        #expect(await archive.read("key", account: "a") == nil)
        prefs.set(true, forKey: ContentArchive.enabledKey)
        #expect(await archive.read("key", account: "a") == bytes)
    }

    @Test func mergeAndRedaction() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = try archiveDefaults(suite)
        settings.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: settings)
        func message(_ id: String, _ kind: TimelineMessage.Kind = .text) -> TimelineMessage {
            TimelineMessage(id: id, eventID: id, senderID: "sender", body: "body",
                            timestamp: Date(timeIntervalSince1970: 1), isOutgoing: false, kind: kind)
        }
        await archive.record([message("$1"), message("local"), message("$3", .encrypted)], room: "room", account: "a")
        await archive.record([message("$2"), message("$1", .redacted)], room: "room", account: "a")
        await archive.record([message("$1")], room: "room", account: "a")
        let directory = root.appending(path: ContentArchive.hash("a"))
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let data = try Data(contentsOf: #require(files.first))
        let entries = try JSONDecoder().decode([String: ContentArchive.Entry].self, from: data)
        let history = try await archive.history(account: "a", day: Date(timeIntervalSince1970: 1))
        #expect(history.rows.count == 1)
        #expect(!history.incomplete)
        let corrupt = directory.appending(path: "unreadable-0.json")
        try Data("broken".utf8).write(to: corrupt)
        let partial = try await archive.history(account: "a", day: Date(timeIntervalSince1970: 1))
        #expect(partial.incomplete)
        #expect(partial.rows == history.rows)
        try FileManager.default.removeItem(at: corrupt)
        #expect(try await !archive.history(account: "a", day: Date(timeIntervalSince1970: 1)).incomplete)
        #expect(try await archive.history(account: "a", day: Date(timeIntervalSince1970: 172800)).rows.isEmpty)
        #expect(entries.count == 2)
        #expect(entries["$1"]?.body == "")
        #expect(entries["$2"]?.body == "body")
    }

    @Test func failedWriteRecoversPerAccount() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = try archiveDefaults(suite)
        settings.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: settings)
        try Data().write(to: root)
        await archive.save("first", account: "a", data: Data([1]))
        #expect(await archive.reconcile(account: "a") == .incomplete)
        #expect(await archive.reconcile(account: "b") == .local)
        try FileManager.default.removeItem(at: root)
        await archive.save("second", account: "a", data: Data([2]))
        #expect(await archive.reconcile(account: "a") == .incomplete)
        await archive.save("first", account: "a", data: Data([1]))
        #expect(await archive.reconcile(account: "a") == .local)
    }

    @Test func migratedWritersMergeInEitherOrder() throws {
        let date = Date(timeIntervalSince1970: 123)
        func entry(_ body: String, removed: Bool = false, age: Double = 0) -> ContentArchive.Entry {
            .init(room: "r", sender: "a", body: body, timestamp: date, edited: true, redacted: removed,
                  attachment: nil, observedAt: date.addingTimeInterval(age))
        }
        let first = try JSONEncoder().encode(["a": entry("first"), "b": entry("old"), "c": entry("", removed: true)])
        let second = try JSONEncoder().encode(["d": entry("second"), "b": entry("new", age: 10), "c": entry("old", age: 20)])
        for (local, remote) in [(first, second), (second, first)] {
            let result = try ContentArchive.merged(local: local, remote: remote)
            let rows = try JSONDecoder().decode([String: ContentArchive.Entry].self, from: result)
            #expect(rows.count == 4)
            #expect(rows["b"]?.body == "new")
            #expect(rows["c"]?.redacted == true)
        }
        #expect(throws: DecodingError.self) {
            try ContentArchive.merged(local: first, remote: Data("broken".utf8))
        }
    }

    private actor SimulatedDrive {
        var calls = 0
        func transfer() -> ContentArchive.Status {
            calls += 1
            switch calls {
            case 1: return .unavailable
            case 2: return .incomplete
            default: return .queued
            }
        }
    }

    @Test func offlineMaintenanceDoesNotSuppressRetry() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = try archiveDefaults(suite)
        let drive = SimulatedDrive()
        let archive = ContentArchive(root: root, defaults: settings) { _, _ in await drive.transfer() }
        for _ in 0..<4 { await archive.maintain(account: "a") }
        // Unavailable and incomplete both retry. Only success starts the cooldown.
        #expect(await drive.calls == 3)
        await archive.maintain(account: "b")
        #expect(await drive.calls == 4)
    }

    @Test func openedMediaSurvivesPendingEviction() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let prefs = try archiveDefaults(suite)
        prefs.set(30, forKey: ContentArchive.preference(.media, account: "a", field: "cache"))
        let archive = ContentArchive(root: root, defaults: prefs) { _, _ in .queued }
        let data = Data([1, 2, 3])
        let source = root.appending(path: "original")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: source)
        let old = Date(timeIntervalSince1970: 12345)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: source.path)
        await archive.save("key", account: "a", source: source)
        let file = root.appending(path: ContentArchive.hash("a")).appending(path: ContentArchive.hash("key") + ".media")
        let saved = try #require(file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        #expect(saved > old)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        await archive.reused("key", account: "a", data: data)
        try await archive.finishEviction(file, modified: old)
        #expect(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        #expect(await archive.read("key", account: "a") == data)
        try await archive.finishEviction(file, modified: old)
        #expect(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        try await archive.finishEviction(file, modified: old)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await archive.reused("key", account: "a", data: data)
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func newBatchAfterRetryExhaustion() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = try archiveDefaults(suite)
        let archive = ContentArchive(root: root, defaults: settings) { _, _ in .unavailable }
        await archive.save("first", account: "a", data: Data([1]))
        for _ in 0..<4 { await archive.flush(account: "a") }
        #expect(await archive.retryCount["a"] == 3)
        await archive.save("next", account: "a", data: Data([2]))
        await archive.flush(account: "a")
        #expect(await archive.retryCount["a"] == 1)
    }

    @Test func backgroundFlushDrainsOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = try archiveDefaults(suite)
        let drive = SimulatedDrive()
        let archive = ContentArchive(root: root, defaults: settings) { files, _ in
            #expect(files.count == 2)
            _ = await drive.transfer()
            return .queued
        }
        await archive.save("one", account: "a", data: Data([1]))
        await archive.save("two", account: "a", data: Data([2]))
        await archive.flush(account: "b")
        await archive.flush(account: "a")
        await archive.flush(account: "a")
        #expect(await drive.calls == 1)
    }
}

struct ArchivePolicyTests {
    @Test func independentSnapshotsAndPositionOrdering() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let prefs = try archiveDefaults(suite)
        prefs.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: prefs)
        let now = Date()
        await archive.store(.init(updated: now, name: "Example"), kind: .profile, account: "a")
        let graph = [ContentArchive.Space(id: "s", name: "Team", topic: nil, avatar: nil, rooms: ["r"])]
        await archive.store(.init(updated: now, spaces: graph), kind: .spaces, account: "a")
        await archive.savePosition(account: "a", room: "r", event: "$new", atBottom: false, date: now)
        await archive.savePosition(account: "a", room: "r", event: "$old", atBottom: true, date: now.addingTimeInterval(-30))
        let again = ContentArchive(root: root, defaults: try archiveDefaults(suite))
        #expect(await again.snapshot(.profile, account: "a")?.name == "Example")
        #expect(await again.snapshot(.spaces, account: "a")?.spaces == graph)
        #expect(await again.snapshot(.position, account: "a", room: "r")?.event == "$new")
        #expect(await again.snapshot(.position, account: "a", room: "other") == nil)
        #expect(await again.snapshot(.position, account: "b", room: "r") == nil)
        #expect(try await again.localBytes(account: "a").count == 3)
    }

    @Test func expiryKeepsOtherCategoriesAndOtherAccounts() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let prefs = try archiveDefaults(suite)
        prefs.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: prefs)
        let old = TimelineMessage(id: "$past", senderID: "a", body: "past", timestamp: Date(timeIntervalSince1970: 100), isOutgoing: false)
        for account in ["a", "b"] {
            await archive.record([old], room: "r", account: account)
            await archive.save("data", account: account, data: Data([7]))
        }
        let update = try archiveDefaults(suite)
        let unrelated = root.appending(path: ContentArchive.hash("a")).appending(path: "notes-0.json")
        try Data([1]).write(to: unrelated)
        update.set(7, forKey: ContentArchive.preference(.messages, account: "a", field: "retention"))
        #expect(await archive.reconcile(account: "a") == .local)
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        try FileManager.default.removeItem(at: unrelated)
        await archive.record([old], room: "r", account: "a")
        #expect(try await archive.localBytes(account: "a")[.messages] == nil)
        #expect(try await archive.localBytes(account: "a")[.media] == 1)
        #expect(try await archive.localBytes(account: "b")[.messages] != nil)
        update.set(false, forKey: ContentArchive.preference(.media, account: "a", field: "enabled"))
        await archive.save("more", account: "a", data: Data([7]))
        #expect(try await archive.localBytes(account: "a")[.media] == 1)
    }

    @Test func independentlyConfiguredAgeBoundaries() throws {
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let prefs = try archiveDefaults(suite)
        let key = ContentArchive.preference(.position, account: "a", field: "cache")
        prefs.set(7, forKey: key)
        let rule = ContentArchive.Policy(.position, owner: ContentArchive.hash("a"), defaults: prefs)
        let now = Date()
        #expect(rule.canOffload(now.addingTimeInterval(-7 * 86400), now: now))
        #expect(!rule.canOffload(now.addingTimeInterval(-7 * 86400 + 1), now: now))
        #expect(rule.archiveDays == 0)
        prefs.set(0, forKey: key)
        #expect(!ContentArchive.Policy(.position, owner: ContentArchive.hash("a"), defaults: prefs).canOffload(.distantPast))
        prefs.set(17, forKey: ContentArchive.preference(.media, account: "a", field: "retention"))
        #expect(ContentArchive.Policy(.media, owner: ContentArchive.hash("a"), defaults: prefs).archiveDays == 0)
    }

    @Test func avatarLimitAndExpiry() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for i in 0...2 {
            let url = directory.appending(path: String(i))
            try Data(count: 10).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(i + 1))], ofItemAtPath: url.path)
        }
        #expect(AvatarCacheBudget.trim(directory, limit: 100, expiry: Date(timeIntervalSince1970: 2)) == 20)
        #expect(AvatarCacheBudget.trim(directory, limit: 10, expiry: nil) == 10)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["2"])
    }
}
