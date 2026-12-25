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
    /// The names of files already on disk come from it.
    @Test func hashIsLowercaseSHA256() {
        #expect(ContentArchive.hash("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func fullFetchRetainsRelationsAndSurfacesWriteFailure() async throws {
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
        var row = TimelineMessage(id: "$event", senderID: "a", body: "reply", timestamp: date,
            isOutgoing: false, reactions: [.init(key: "👍", count: 1, senderIDs: ["b"], highlightedByCurrentUser: false)],
            replyDetail: .init(eventID: "$parent", senderID: "b", senderDisplayName: nil, body: "parent"),
            readByUserIds: ["b"])
        try Data().write(to: root)
        #expect(await archive.record([row], room: "r", account: "a") == false)
        try FileManager.default.removeItem(at: root)
        #expect(await archive.record([row], room: "r", account: "a"))
        let items = ["video", "audio", "file", "video"]
        #expect(await archive.record([row], room: "r", account: "a", missingOnly: true, galleryKeys: ["$event": items]))
        // A later lightweight timeline update must not detach the originals.
        #expect(await archive.record([row], room: "r", account: "a"))
        let saved = try await archive.history(account: "a", day: date).rows.first
        #expect(saved?.galleryAttachments == items.map { ContentArchive.hash($0) + ".media" })
        #expect(saved?.attachment == saved?.galleryAttachments?.first)
        #expect(saved?.readers == ["b"])
        #expect(saved?.replyTo == "$parent")
        #expect(saved?.reactionSenders == ["👍": ["b"]])
        row.kind = .redacted
        #expect(await archive.record([row], room: "r", account: "a"))
        let removed = try await archive.history(account: "a", day: date).deleted.first
        #expect(removed?.galleryAttachments == nil && removed?.attachment == nil)
        #expect(removed?.body == "" && removed?.readers == nil && removed?.reactionSenders == nil)
    }

    @Test func fetchAllAwaitsDurableFileAndRejectsTruncation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let prefs = try archiveDefaults(suite)
        prefs.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: prefs)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "file")
        try Data([1, 2, 3]).write(to: source)
        await #expect(throws: CocoaError.self) {
            try await archive.retainHistoryFile("source", account: "a", source: source, expectedSize: 4)
        }
        #expect(await archive.hasHistoryFile("source", account: "a", expectedSize: 4) == false)
        try await archive.retainHistoryFile("source", account: "a", source: source, expectedSize: 3)
        try FileManager.default.removeItem(at: source)
        #expect(await archive.hasHistoryFile("source", account: "a", expectedSize: 3))
        #expect(await archive.hasHistoryFile("source", account: "b", expectedSize: 3) == false)
    }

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

    @Test func localMediaManagementIsAccountScoped() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let defaults = try archiveDefaults(suite)
        defaults.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: defaults)
        let account = "@one:example.org"
        let other = "@two:example.org"
        let keys = MediaService.compatibleLocalKeys("mxc://example.org/older-image", nil)
        try #require(keys.count == 2)
        let key = keys[1]
        await archive.save(key, account: account, data: Data([1, 2, 3]))
        await archive.save(key, account: other, data: Data([4]))
        let files = try await archive.localMediaFiles(account: account)
        #expect(files.count == 1)
        let file = try #require(files.first)
        #expect(file.bytes == 3)
        #expect(await archive.readLocalMedia(keys, account: account) == Data([1, 2, 3]))
        #expect(await archive.localMediaURL(key, account: account, expectedSize: 3) != nil)
        #expect(await archive.localMediaURL(key, account: account, expectedSize: 4) == nil)
        #expect(try await !archive.removeLocalMedia(id: "../image", account: account))
        #expect(try await archive.removeLocalMedia(id: file.id, account: account))
        #expect(try await archive.localMediaFiles(account: account).isEmpty)
        #expect(try await archive.localMediaFiles(account: other).map(\.bytes) == [1])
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

    @Test func gallerySurvivesPartialWriterButNotRedaction() {
        let date = Date.now
        var rich = ContentArchive.Entry(room: "r", sender: "a", body: "gallery", timestamp: date,
            edited: false, redacted: false, attachment: "first", galleryAttachments: ["first", "second"])
        var partial = rich
        partial.attachment = nil
        partial.galleryAttachments = nil
        partial.observedAt = date
        partial.readers = ["reader"]
        for (a,b) in [(rich,partial), (partial,rich)] {
            let merged = ContentArchive.Entry.preferred(a,b)
            #expect(merged.galleryAttachments == rich.galleryAttachments)
            #expect(merged.readers == partial.readers)
        }
        rich = .init(room: "r", sender: "a", body: "", timestamp: date, edited: false, redacted: true, attachment: nil)
        #expect(ContentArchive.Entry.preferred(rich, partial).redacted)
    }

    @Test func twoWritersConvergeDuringConcurrentSync() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suites = [UUID().uuidString, UUID().uuidString]
        defer {
            try? FileManager.default.removeItem(at: root)
            for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        }
        func device(_ suite: String) throws -> ContentArchive {
            let settings = try archiveDefaults(suite)
            settings.set(false, forKey: ContentArchive.driveKey)
            return ContentArchive(root: root, defaults: settings)
        }
        let a = try device(suites[0]), b = try device(suites[1])
        let now = Date.now
        let original = TimelineMessage(id: "$removed", senderID: "a", body: "before", timestamp: now, isOutgoing: true)
        let deletion = TimelineMessage(id: "$removed", senderID: "a", body: "", timestamp: now,
                                       isOutgoing: true, kind: .redacted)
        let one = TimelineMessage(id: "$one", senderID: "a", body: "one", timestamp: now, isOutgoing: true)
        let two = TimelineMessage(id: "$two", senderID: "b", body: "two", timestamp: now, isOutgoing: false)
        async let first = a.record([one, deletion], room: "r", account: "a", observed: now)
        async let second = b.record([two, original], room: "r", account: "a", observed: now.addingTimeInterval(30))
        let results = await [first, second]
        #expect(results == [true, true])
        for device in [a, b] {
            let result = try await device.history(account: "a", day: now)
            #expect(!result.incomplete)
            #expect(result.rows.map(\.body).sorted() == ["one", "two"])
            #expect(result.deleted.map(\.body) == [""])
        }
    }

    @Test func concurrentReplicasOrderEditsSeparatelyFromReceipts() throws {
        let date = Date(timeIntervalSince1970: 100)
        func make(_ body: String, _ edit: UInt64, _ time: Double, _ readers: [String]) -> ContentArchive.Entry {
            let observed = date.addingTimeInterval(time)
            return .init(room: "room", sender: "sender", body: body, timestamp: date, edited: true,
                         redacted: false, attachment: nil, observedAt: observed, editTimestampMS: edit,
                         relationsObservedAt: observed, reactionSenders: readers.isEmpty ? [:] : ["+": readers], readers: readers)
        }
        let a = make("new", 300, 1, ["a"])
        let b = make("stale", 200, 2, [])
        let c = make("new", 300, 2, ["c"])
        for (first, second) in [(a,b),(b,a)] {
            let local = try JSONEncoder().encode(["$id": first])
            let remote = try JSONEncoder().encode(["$id": second])
            let data = try ContentArchive.merged(local: local, remote: remote)
            let result = try JSONDecoder().decode([String: ContentArchive.Entry].self, from: data)["$id"]
            #expect(result?.body == "new")
            #expect(result?.readers == [])
            #expect(result?.reactionSenders == [:])
        }
        let tie = make("new", 300, 2, ["d"])
        #expect(ContentArchive.Entry.preferred(c, tie) == ContentArchive.Entry.preferred(tie, c))
        let third = make("newest", 400, 1, ["z"])
        let merge = ContentArchive.Entry.preferred
        let left = merge(merge(third, c), tie)
        let right = merge(third, merge(c, tie))
        #expect(left == right)
        #expect(left.body == "newest")
    }

    @Test func repeatedEmptySnapshotOutranksIntermediateReplicaReaction() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let prefs = try archiveDefaults(suite)
        let archive = ContentArchive(root: root, defaults: prefs, mirror: { _, _ in .queued })
        let now = Date.now
        let row = TimelineMessage(id: "$event", senderID: "b", body: "same", timestamp: now, isOutgoing: false)
        for offset in [0.0, 20.0] {
            await archive.record([row], room: "r", account: "a", observed: now.addingTimeInterval(offset))
        }
        await archive.flush(account: "a")
        let directory = root.appending(path: ContentArchive.hash("a"))
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let rows = try JSONDecoder().decode([String: ContentArchive.Entry].self, from: Data(contentsOf: file))
        let current = try #require(rows["$event"])
        var stale = current
        stale.relationsObservedAt = now.addingTimeInterval(10)
        stale.reactionSenders = ["+": ["other"]]
        stale.readers = ["other"]
        for (a,b) in [(current, stale), (stale, current)] {
            let merged = ContentArchive.Entry.preferred(a,b)
            #expect(merged.reactionSenders == [:] && merged.readers == [])
        }
    }

    @Test func delayedHistoryWriteCannotRevertLiveUpdate() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let prefs = try archiveDefaults(suite)
        prefs.set(false, forKey: ContentArchive.driveKey)
        let archive = ContentArchive(root: root, defaults: prefs)
        let now = Date.now
        var row = TimelineMessage(id: "$event", senderID: "a", body: "current", timestamp: now,
                                  isOutgoing: false, isEdited: true, readByUserIds: ["b"])
        row.editTimestampMS = 300
        await archive.record([row], room: "r", account: "a", observed: now)
        row.editTimestampMS = 200
        row.body = "stale"
        row.readByUserIds = []
        await archive.record([row], room: "r", account: "a", observed: now.addingTimeInterval(-5))
        let saved = try await archive.history(account: "a", day: now).rows.first
        #expect(saved?.body == "current")
        #expect(saved?.readers == ["b"])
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
