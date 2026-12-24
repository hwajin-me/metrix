import CryptoKit
import Foundation
import RelayInterface

/// Plain user content only. SDK databases, session keys and media source JSON
/// never enter this tree. Keep archive I/O off the UI and SDK sync paths.
public actor ContentArchive {
    public static let shared = ContentArchive()
    public static let enabledKey = "archive.enabled"
    public static let driveKey = "archive.drive"
    public static let optimizeKey = "archive.optimizePhone"
    public static func chooseCurrentDrive() {
        UserDefaults.standard.removeObject(forKey: "archive.drive.identity")
    }
    private let root: URL
    private let defaults: UserDefaults
    private let writer: String
    typealias Mirror = @Sendable ([URL], Bool) async -> Status
    private let mirror: Mirror
    private var scheduled: [String: Task<Void, Never>] = [:]
    private(set) var retryCount: [String: Int] = [:]
    private var failedWrites: [String: Set<URL>] = [:]
    private var pending: [String: Set<URL>] = [:]

    init(root: URL = URL.applicationSupportDirectory.appending(path: "ContentArchive-v1"),
         defaults: UserDefaults = .standard, mirror: Mirror? = nil) {
        self.mirror = mirror ?? { files, optimize in
            await DriveArchive.shared.mirror(files, optimize: optimize)
        }
        self.root = root
        self.defaults = defaults
        let key = "archive.writer"
        writer = defaults.string(forKey: key) ?? UUID().uuidString
        defaults.set(writer, forKey: key)
    }

    static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private var enabled: Bool { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
    private var drive: Bool { enabled && (defaults.object(forKey: Self.driveKey) as? Bool ?? true) }
    private func folder(_ account: String) -> URL { root.appending(path: Self.hash(account)) }
    private func media(_ key: String, _ account: String) -> URL {
        folder(account).appending(path: Self.hash(key) + ".media")
    }

    private func rule(_ kind: Category, _ account: String) -> Policy {
        Policy(kind, owner: Self.hash(account), defaults: defaults)
    }

    private func snapshotFile(_ kind: Category, account: String, room: String?) -> URL {
        folder(account).appending(path: Self.hash(room ?? account) + "." + kind.rawValue)
    }

    func store(_ value: Snapshot, kind: Category, account: String, room: String? = nil) {
        guard enabled, !account.isEmpty, rule(kind, account).enabled, !Task.isCancelled else { return }
        let url = snapshotFile(kind, account: account, room: room)
        do {
            try FileManager.default.createDirectory(at: folder(account), withIntermediateDirectories: true)
            if let data = try? Data(contentsOf: url), let old = try? JSONDecoder().decode(Snapshot.self, from: data) {
                guard old.updated < value.updated else { return }
                if kind != .position, old.name == value.name, old.avatar == value.avatar, old.spaces == value.spaces { return }
            }
            try JSONEncoder().encode(value).write(to: url, options: .atomic)
            failedWrites[account]?.remove(url)
            changed(url, account: account)
        } catch { failedWrites[account, default: []].insert(url) }
    }

    public func savePosition(account: String, room: String, event: String, atBottom: Bool, date: Date) {
        guard !room.isEmpty, event.hasPrefix("$") else { return }
        store(Snapshot(updated: date, event: event, atBottom: atBottom), kind: .position, account: account, room: room)
    }

    public func snapshot(_ kind: Category, account: String, room: String? = nil) async -> Snapshot? {
        let policy = rule(kind, account)
        guard enabled, policy.enabled, !account.isEmpty, kind != .messages, kind != .media else { return nil }
        let file = snapshotFile(kind, account: account, room: room)
        func local() -> Snapshot? {
            guard !policy.expired(file), let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONDecoder().decode(Snapshot.self, from: data)
        }
        if drive, policy.drive, let directory = await DriveArchive.reader.historyDirectory(for: folder(account)) {
            let remote = directory.appending(path: file.lastPathComponent)
            if !policy.expired(remote), let data = try? await DriveArchive.reader.readHistory(remote),
               let item = try? JSONDecoder().decode(Snapshot.self, from: data),
               !Task.isCancelled, enabled, drive, rule(kind, account).drive, rule(kind, account).enabled,
               item.updated > (local()?.updated ?? .distantPast) {
                do {
                    try FileManager.default.createDirectory(at: folder(account), withIntermediateDirectories: true)
                    try data.write(to: file, options: .atomic)
                    try FileManager.default.setAttributes([.modificationDate: item.updated], ofItemAtPath: file.path)
                    failedWrites[account]?.remove(file)
                } catch { failedWrites[account, default: []].insert(file) }
                return item
            }
        }
        return enabled && rule(kind, account).enabled ? local() : nil
    }

    public func localBytes(account: String) throws -> [Category: Int64] {
        var totals: [Category: Int64] = [:]
        let directory = folder(account)
        guard FileManager.default.fileExists(atPath: directory.path) else { return totals }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles)
        for file in files {
            try Task.checkCancellation()
            guard let category = Category(rawValue: file.pathExtension) else { continue }
            totals[category, default: 0] += Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        return totals
    }

    /// A memory hit also counts as use. Recreate an evicted file directly from
    /// the cache and avoid repeated timestamp writes during rapid scrolling.
    func reused(_ key: String, account: String, data: Data) {
        guard enabled, !account.isEmpty, rule(.media, account).enabled, !Task.isCancelled else { return }
        let file = media(key, account)
        guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
            save(key, account: account, data: data)
            return
        }
        if Date().timeIntervalSince(modified) >= 60 {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        }
    }

    /// The final timestamp check and unlink share the actor that serves reads.
    /// Never trust metadata cached on a URL from the earlier directory scan.
    func finishEviction(_ file: URL, modified: Date) throws {
        guard drive, !Task.isCancelled, defaults.object(forKey: Self.optimizeKey) as? Bool != false,
              file.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              Self.policy(file, defaults: defaults)?.canOffload(modified) == true else { return }
        let fresh = URL(fileURLWithPath: file.path)
        guard try fresh.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == modified else { return }
        try FileManager.default.removeItem(at: fresh)
    }

    func lookup(_ key: String, account: String, waitForDrive: Bool = false) async -> URL? {
        guard enabled, !account.isEmpty, rule(.media, account).enabled, !Task.isCancelled else { return nil }
        let file = media(key, account)
        let policy = rule(.media, account)
        guard !policy.expired(file) else { return nil }
        if !FileManager.default.fileExists(atPath: file.path) {
            guard drive, policy.drive else { return nil }
            await DriveArchive.reader.restore(file, waitForDrive: waitForDrive)
        }
        guard enabled, rule(.media, account).enabled, !Task.isCancelled, FileManager.default.fileExists(atPath: file.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return file
    }

    /// Quick Look and sharing require an extension and a disposable file.
    func preview(_ key: String, account: String, filename: String, waitForDrive: Bool = false,
                 expectedSize: UInt64? = nil) async -> URL? {
        guard let original = await lookup(key, account: account, waitForDrive: waitForDrive) else { return nil }
        guard let size = try? original.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              MatrixService.attachmentSizeMatches(actual: size, expected: expectedSize) else { return nil }
        let suffix = (filename as NSString).pathExtension
        var url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        if !suffix.isEmpty, suffix.count <= 32, suffix.allSatisfy({ $0.isLetter || $0.isNumber }) {
            url.appendPathExtension(suffix)
        }
        do {
            try FileManager.default.copyItem(at: original, to: url)
            return url
        } catch { return nil }
    }

    func read(_ key: String, account: String, waitForDrive: Bool = false) async -> Data? {
        guard let file = await lookup(key, account: account, waitForDrive: waitForDrive),
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= MediaDownloadLimits.contentBytes else { return nil }
        return try? Data(contentsOf: file, options: .mappedIfSafe)
    }

    func save(_ key: String, account: String, data: Data? = nil, source: URL? = nil,
              replacingExisting: Bool = false) {
        guard enabled, !account.isEmpty, rule(.media, account).enabled, !Task.isCancelled else { return }
        let file = media(key, account)
        do {
            try FileManager.default.createDirectory(at: folder(account), withIntermediateDirectories: true)
            if replacingExisting {
                if let data {
                    try data.write(to: file, options: .atomic)
                } else if let source, FileManager.default.fileExists(atPath: file.path) {
                    let staged = folder(account).appending(path: "." + UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: staged) }
                    try FileManager.default.copyItem(at: source, to: staged)
                    _ = try FileManager.default.replaceItemAt(file, withItemAt: staged)
                } else if let source {
                    try Self.copy(source, to: file)
                }
            } else if !FileManager.default.fileExists(atPath: file.path) {
                if let data { try data.write(to: file, options: .atomic) }
                else if let source { try Self.copy(source, to: file) }
                else { return }
            }
            // A copied SDK file can carry a modification date from the server.
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            failedWrites[account]?.remove(file)
            changed(file, account: account)
        } catch { failedWrites[account, default: []].insert(file) }
    }

    /// Stage in the same directory so an interrupted large copy is never a hit.
    static func copy(_ source: URL, to file: URL) throws {
        let manager = FileManager.default
        let temp = file.deletingLastPathComponent().appending(path: "." + UUID().uuidString)
        defer { try? manager.removeItem(at: temp) }
        try manager.copyItem(at: source, to: temp)
        try manager.moveItem(at: temp, to: file)
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let room, sender, body: String
        public let timestamp: Date
        let edited, redacted: Bool
        let attachment: String?
        // Missing in older archives. Keep unknown distinct from a verified zero.
        public var received: Bool?
        public var highlighted: Bool?
        // Older archives lack this field. An observed edit outranks an original,
        // and a redaction always wins regardless of clock skew or merge order.
        var observedAt: Date?

        func sameContent(as other: Entry) -> Bool {
            var copy = self
            copy.observedAt = other.observedAt
            return copy == other
        }

        static func preferred(_ a: Entry, _ b: Entry) -> Entry {
            if a.redacted != b.redacted { return a.redacted ? a : b }
            if a.edited != b.edited { return a.edited ? a : b }
            if a.observedAt != b.observedAt {
                return (a.observedAt ?? .distantPast) > (b.observedAt ?? .distantPast) ? a : b
            }
            return a.body >= b.body ? a : b
        }
    }

    static func merged(local: Data, remote: Data) throws -> Data {
        let decoder = JSONDecoder()
        var rows = try decoder.decode([String: Entry].self, from: local)
        let other = try decoder.decode([String: Entry].self, from: remote)
        rows.merge(other, uniquingKeysWith: Entry.preferred)
        return try JSONEncoder().encode(rows)
    }

    /// Separate writers avoid overwriting another device's partial history.
    /// Merge by event ID so pagination never truncates an earlier snapshot.
    func record(_ messages: [TimelineMessage], room: String, account: String) {
        guard enabled, rule(.messages, account).enabled, !account.isEmpty, !messages.isEmpty else { return }
        let days = Dictionary(grouping: messages.filter { $0.eventID.hasPrefix("$") && $0.kind != .encrypted }) {
            Int($0.timestamp.timeIntervalSince1970 / 86400)
        }
        let prefix = Self.hash(room) + "-" + writer
        for (day, rows) in days {
            let file = folder(account).appending(path: "\(prefix)-\(day).json")
            guard !rule(.messages, account).expired(file) else { continue }
            do {
                try FileManager.default.createDirectory(at: folder(account), withIntermediateDirectories: true)
                var entries: [String: Entry] = [:]
                if FileManager.default.fileExists(atPath: file.path) {
                    entries = try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))
                }
                var dirty = false
                for row in rows {
                    let old = entries[row.eventID]
                    let deleted = row.kind == .redacted
                    if old?.redacted == true || (!deleted && old?.edited == true && !row.isEdited) { continue }
                    let name = row.mediaInfo.map { Self.hash(MediaService.mediaKey($0.mxcURL, $0.mediaSourceJSON)) + ".media" }
                    var entry = Entry(room: room, sender: row.senderID, body: deleted ? "" : row.body,
                                      timestamp: row.timestamp, edited: row.isEdited, redacted: deleted,
                                      attachment: deleted ? nil : name)
                    switch row.kind {
                    case .text, .emote, .notice, .image, .video, .audio, .file, .location, .sticker, .poll, .liveLocation:
                        entry.received = !row.isOutgoing && row.senderID != account
                    default: entry.received = false
                    }
                    entry.highlighted = entry.received == true && row.isHighlighted
                    if old.map({ !entry.sameContent(as: $0) }) ?? true {
                        entry.observedAt = Date()
                        entries[row.eventID] = entry
                        dirty = true
                    }
                }
                if dirty {
                    try JSONEncoder().encode(entries).write(to: file, options: .atomic)
                    changed(file, account: account)
                }
                failedWrites[account]?.remove(file)
            } catch { failedWrites[account, default: []].insert(file) }
        }
    }

    public struct History: Sendable {
        public let rows: [Entry]
        public let incomplete: Bool
    }

    /// A missing shard should not hide the rest of the day. Process both
    /// replicas even when a restored device has inherited the same writer ID.
    public func history(account: String, day: Date) async throws -> History {
        let policy = rule(.messages, account)
        guard enabled, policy.enabled, !account.isEmpty, let interval = Calendar.current.dateInterval(of: .day, for: day)
        else { return History(rows: [], incomplete: false) }
        let start = Int(interval.start.timeIntervalSince1970 / 86400)
        let end = Int((interval.end.timeIntervalSince1970 - 1) / 86400)
        let suffixes = (start...end).map { "-\($0).json" }
        let local = folder(account)
        let cloud = drive && policy.drive ? await DriveArchive.reader.historyDirectory(for: local) : nil
        var incomplete = drive && policy.drive && cloud == nil
        var entries: [String: Entry] = [:]
        for directory in [local, cloud].compactMap({ $0 }) {
            let files: [URL]
            do {
                files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            } catch CocoaError.fileReadNoSuchFile { continue }
            catch { incomplete = true; continue }
            for file in files {
                try Task.checkCancellation()
                let name = file.lastPathComponent
                // A cloud-only document may appear as .<filename>.icloud.
                let placeholder = directory != local && name.hasPrefix(".") && name.hasSuffix(".icloud")
                let logicalName = placeholder ? String(name.dropFirst().dropLast(".icloud".count)) : name
                guard suffixes.contains(where: { logicalName.hasSuffix($0) }), !policy.expired(directory.appending(path: logicalName)) else { continue }
                do {
                    let data: Data
                    if directory == local { data = try Data(contentsOf: file) }
                    else { data = try await DriveArchive.reader.readHistory(directory.appending(path: logicalName)) }
                    let rows = try JSONDecoder().decode([String: Entry].self, from: data)
                    for (id, row) in rows where row.timestamp >= interval.start && row.timestamp < interval.end {
                        entries[id] = entries[id].map { Entry.preferred($0, row) } ?? row
                    }
                } catch {
                    try Task.checkCancellation()
                    incomplete = true
                }
            }
        }
        try Task.checkCancellation()
        return History(rows: entries.values.filter { !$0.redacted }.sorted { $0.timestamp > $1.timestamp },
                       incomplete: incomplete)
    }

    private func changed(_ file: URL, account: String) {
        guard drive, Self.policy(file, defaults: defaults)?.drive == true else { return }
        pending[account, default: []].insert(file)
        // A fresh write starts a new batch after the previous one exhausted
        // its retries. Do not let a busy room continually reset active backoff.
        if scheduled[account] == nil, !flushing.contains(account) {
            retryCount[account] = nil
            schedule(account, delay: 5)
        }
    }

    private var flushing = Set<String>()

    private func schedule(_ account: String, delay: Int) {
        guard scheduled[account] == nil else { return }
        scheduled[account] = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.flush(account: account, timer: true)
        }
    }

    func flush(account: String, timer: Bool = false) async {
        guard !Task.isCancelled else { return }
        let task = scheduled.removeValue(forKey: account)
        if !timer { task?.cancel() }
        guard flushing.insert(account).inserted else { return }
        defer { flushing.remove(account) }
        let files = pending.removeValue(forKey: account) ?? []
        guard drive, !files.isEmpty else { return }
        let result = await mirror(Array(files), false)
        let newWrites = pending[account]?.isEmpty == false
        if result == .queued {
            retryCount[account] = nil
            if newWrites { schedule(account, delay: 5) }
        } else if drive {
            lastCheck[account] = nil
            pending[account, default: []].formUnion(files)
            let attempt = retryCount[account, default: 0]
            if attempt < 3 {
                retryCount[account] = attempt + 1
                schedule(account, delay: 15 << attempt)
            } else if newWrites {
                retryCount[account] = nil
                schedule(account, delay: 5)
            }
        }
    }

    private var lastCheck: [String: Date] = [:]
    private var checking = Set<String>()

    @discardableResult
    func maintain(account: String) async -> Bool {
        guard Date().timeIntervalSince(lastCheck[account] ?? .distantPast) >= Self.interval(defaults),
              checking.insert(account).inserted else { return false }
        defer { checking.remove(account) }
        let status = await reconcile(account: account)
        if status == .queued || status == .local { lastCheck[account] = Date() }
        return true
    }

    public enum Status: Sendable { case local, unavailable, queued, incomplete }
    public func reconcile(account: String) async -> Status {
        guard enabled, !account.isEmpty else { return .local }
        let directory = folder(account)
        if !drive && !FileManager.default.fileExists(atPath: directory.path) {
            return failedWrites[account]?.isEmpty == false ? .incomplete : .local
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            var files: [URL] = []
            for url in urls {
                try Task.checkCancellation()
                guard let policy = Self.policy(url, defaults: defaults), policy.enabled else { continue }
                if policy.expired(url) {
                    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isRegularFile == true, info.isSymbolicLink == false else { continue }
                    try FileManager.default.removeItem(at: url)
                    pending[account]?.remove(url)
                    failedWrites[account]?.remove(url)
                } else if policy.drive { files.append(url) }
            }
            guard drive else { return failedWrites[account]?.isEmpty == false ? .incomplete : .local }
            if Category.allCases.contains(where: { rule($0, account).archiveDays > 0 && rule($0, account).drive }),
               defaults === UserDefaults.standard {
                try await DriveArchive.shared.expire(owner: directory.lastPathComponent)
            }
            let optimize = defaults.object(forKey: Self.optimizeKey) as? Bool ?? true
            let status = await mirror(files, optimize)
            if status == .queued {
                retryCount[account] = nil
            } else {
                lastCheck[account] = nil
            }
            return failedWrites[account]?.isEmpty == false ? .incomplete : status
        } catch { return .incomplete }
    }
}

private actor DriveArchive {
    static let shared = DriveArchive()
    // Coordinated writes and large copies must not serialize interactive reads.
    static let reader = DriveArchive()
    private let manager = FileManager.default
    // An Apple Account change must not silently publish an existing archive
    // to a different Drive. Re-enable explicitly to bind a new account.
    private let identityKey = "archive.drive.identity"
    private func container() -> URL? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: ContentArchive.driveKey) as? Bool != false,
              defaults.object(forKey: ContentArchive.enabledKey) as? Bool != false,
              let identity = manager.ubiquityIdentityToken else { return nil }
        if let previous = defaults.data(forKey: identityKey) {
            guard let reader = try? NSKeyedUnarchiver(forReadingFrom: previous) else { return nil }
            reader.requiresSecureCoding = false
            defer { reader.finishDecoding() }
            guard let token = reader.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? NSObject,
                  token.isEqual(identity) else {
                defaults.set(false, forKey: ContentArchive.driveKey)
                return nil
            }
        } else {
            guard let encoded = try? NSKeyedArchiver.archivedData(withRootObject: identity, requiringSecureCoding: false) else { return nil }
            defaults.set(encoded, forKey: identityKey)
        }
        return manager.url(forUbiquityContainerIdentifier: nil)?.appending(path: "ContentArchive-v1")
    }

    private func destination(_ file: URL, in root: URL) -> URL {
        root.appending(path: file.deletingLastPathComponent().lastPathComponent).appending(path: file.lastPathComponent)
    }

    /// Only remove archive items covered by a finite policy explicitly
    /// selected for this Matrix account. Recheck after file coordination.
    func expire(owner: String) throws {
        guard let root = container(), let identity = manager.ubiquityIdentityToken else { return }
        let folder = root.appending(path: owner)
        guard manager.fileExists(atPath: folder.path) else { return }
        for item in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            try Task.checkCancellation()
            let name = item.lastPathComponent
            let file = name.hasPrefix(".") && name.hasSuffix(".icloud")
                ? folder.appending(path: String(name.dropFirst().dropLast(7))) : item
            guard let policy = ContentArchive.policy(file), policy.drive, policy.expired(file) else { continue }
            var error: NSError?
            var deletionError: Error?
            NSFileCoordinator().coordinate(writingItemAt: file, options: .forDeleting, error: &error) { url in
                guard identity.isEqual(manager.ubiquityIdentityToken), container() == root,
                      let current = ContentArchive.policy(url), current.drive, current.expired(url),
                      let state = try? url.resourceValues(forKeys: [.ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemIsUploadedKey, .isRegularFileKey, .isSymbolicLinkKey]),
                      state.isRegularFile == true, state.isSymbolicLink == false,
                      state.ubiquitousItemHasUnresolvedConflicts == false, state.ubiquitousItemIsUploaded == true else { return }
                do { try manager.removeItem(at: url) } catch { deletionError = error }
            }
            if let failure = error ?? deletionError as NSError? { throw failure }
        }
    }

    func historyDirectory(for local: URL) -> URL? {
        container()?.appending(path: local.lastPathComponent)
    }

    func readHistory(_ file: URL) async throws -> Data {
        guard let root = container(), file.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path
        else { throw CocoaError(.fileReadNoPermission) }
        if try file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus == .notDownloaded {
            try manager.startDownloadingUbiquitousItem(at: file)
            // Queue all message shards promptly. A small profile or reading
            // position gets a short chance to arrive on the first visit.
            guard file.pathExtension != "json" else { throw CocoaError(.fileReadUnknown) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while try URL(fileURLWithPath: file.path).resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus != .current {
                guard ContinuousClock.now < deadline else { throw CocoaError(.fileReadUnknown) }
                try await Task.sleep(for: .milliseconds(150))
            }
            guard container() == root else { throw CocoaError(.fileReadNoPermission) }
        }
        var error: NSError?
        var bytes: Data?
        NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &error) { url in
            bytes = try? Data(contentsOf: url)
        }
        if let error { throw error }
        guard let bytes else { throw CocoaError(.fileReadUnknown) }
        return bytes
    }

    func restore(_ file: URL, waitForDrive: Bool) async {
        guard let root = container(), let identity = manager.ubiquityIdentityToken, !Task.isCancelled else { return }
        let remote = destination(file, in: root)
        guard let policy = ContentArchive.policy(remote), policy.enabled, policy.drive, !policy.expired(remote) else { return }
        do {
            let initial = try remote.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            if initial.ubiquitousItemDownloadingStatus == .notDownloaded {
                try manager.startDownloadingUbiquitousItem(at: remote)
                // Let the SDK try its local cache promptly. If that also fails,
                // keep waiting for the already-started transfer, cancellably.
                let deadline = ContinuousClock.now.advanced(by: .seconds(waitForDrive ? 120 : 1))
                while true {
                    try Task.checkCancellation()
                    let fresh = URL(fileURLWithPath: remote.path)
                    let info = try fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey,
                                                                   .ubiquitousItemDownloadingErrorKey])
                    if info.ubiquitousItemDownloadingStatus == .current { break }
                    guard info.ubiquitousItemDownloadingError == nil, ContinuousClock.now < deadline,
                          identity.isEqual(manager.ubiquityIdentityToken) else { return }
                    try await Task.sleep(for: .milliseconds(waitForDrive ? 500 : 200))
                }
            }
        } catch { return }
        guard !Task.isCancelled, identity.isEqual(manager.ubiquityIdentityToken), container() == root else { return }
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: remote, options: [], error: &error) { url in
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({
                $0.isRegularFile == true && $0.isSymbolicLink == false
            }) == true else { return }
            try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? ContentArchive.copy(url, to: file)
        }
    }

    @discardableResult
    func mirror(_ files: [URL], optimize: Bool) async -> ContentArchive.Status {
        guard let root = container() else { return .unavailable }
        guard let identity = manager.ubiquityIdentityToken else { return .unavailable }
        var result = ContentArchive.Status.queued
        for file in files {
            await Task.yield()
            guard !Task.isCancelled, identity.isEqual(manager.ubiquityIdentityToken),
                  UserDefaults.standard.object(forKey: ContentArchive.driveKey) as? Bool != false,
                  UserDefaults.standard.object(forKey: ContentArchive.enabledKey) as? Bool != false else { return .incomplete }
            guard let policy = ContentArchive.policy(file), policy.enabled, policy.drive,
                  !policy.expired(file), manager.fileExists(atPath: file.path) else { continue }
            let remote = destination(file, in: root)
            do {
                try manager.createDirectory(at: remote.deletingLastPathComponent(), withIntermediateDirectories: true)
                let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                let placeholder = remote.deletingLastPathComponent().appending(path: "." + remote.lastPathComponent + ".icloud")
                let exists = manager.fileExists(atPath: remote.path) || manager.fileExists(atPath: placeholder.path)
                let media = file.pathExtension == "media"
                if exists && media {
                    let state = try remote.resourceValues(forKeys: [.ubiquitousItemUploadingErrorKey, .ubiquitousItemHasUnresolvedConflictsKey])
                    guard state.ubiquitousItemUploadingError == nil, state.ubiquitousItemHasUnresolvedConflicts != true else {
                        result = .incomplete
                        continue
                    }
                    guard optimize, let modified, policy.canOffload(modified) else { continue }
                    try await evict(file, remote: remote, modified: modified)
                    continue
                }
                if exists {
                    let state = try remote.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey,
                        .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemUploadingErrorKey, .contentModificationDateKey])
                    if state.ubiquitousItemHasUnresolvedConflicts == true || state.ubiquitousItemUploadingError != nil {
                        result = .incomplete
                        continue
                    }
                    if let modified, state.contentModificationDate == modified {
                        if optimize, policy.canOffload(modified) { try await evict(file, remote: remote, modified: modified) }
                        continue
                    }
                    if state.ubiquitousItemDownloadingStatus == .notDownloaded {
                        try manager.startDownloadingUbiquitousItem(at: remote)
                        result = .incomplete
                        continue
                    }
                }
                var error: NSError?
                var written = false
                NSFileCoordinator().coordinate(writingItemAt: remote, options: [], error: &error) { url in
                    do {
                        if media { try ContentArchive.copy(file, to: url) }
                        else {
                            let local = try Data(contentsOf: file)
                            // Recheck inside coordination: another device may have
                            // supplied a replica since the directory was enumerated.
                            let bytes: Data
                            if exists || manager.fileExists(atPath: url.path) {
                                let prior = try Data(contentsOf: url)
                                if file.pathExtension == "json" {
                                    let combined = try ContentArchive.merged(local: local, remote: prior)
                                    let rows = try JSONDecoder().decode([String: ContentArchive.Entry].self, from: combined)
                                    bytes = try JSONDecoder().decode([String: ContentArchive.Entry].self, from: local) == rows ? local : combined
                                } else {
                                    let old = try JSONDecoder().decode(ContentArchive.Snapshot.self, from: prior)
                                    let new = try JSONDecoder().decode(ContentArchive.Snapshot.self, from: local)
                                    guard new.updated > old.updated else { written = true; return }
                                    bytes = local
                                }
                            } else {
                                bytes = local
                            }
                            try bytes.write(to: url, options: .atomic)
                            if let modified { try manager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
                        }
                        written = true
                    } catch { return }
                }
                if !written || error != nil { result = .incomplete }
            } catch { result = .incomplete }
        }
        return result
    }

    private func evict(_ file: URL, remote: URL, modified: Date) async throws {
        let info = try remote.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey, .ubiquitousItemHasUnresolvedConflictsKey,
                                                       .ubiquitousItemDownloadingStatusKey, .ubiquitousItemUploadingErrorKey])
        guard info.ubiquitousItemIsUploaded == true, info.ubiquitousItemHasUnresolvedConflicts == false,
              info.ubiquitousItemDownloadingStatus == .current, info.ubiquitousItemUploadingError == nil else { return }
        var error: NSError?
        var identical = false
        NSFileCoordinator().coordinate(readingItemAt: remote, options: [], error: &error) { url in
            identical = manager.contentsEqual(atPath: file.path, andPath: url.path)
        }
        guard error == nil, identical,
              try URL(fileURLWithPath: file.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == modified else { return }
        guard !Task.isCancelled, ContentArchive.policy(file)?.canOffload(modified) == true,
              UserDefaults.standard.object(forKey: ContentArchive.optimizeKey) as? Bool != false,
              let root = container(), destination(file, in: root) == remote else { return }
        try manager.evictUbiquitousItem(at: remote)
        try await ContentArchive.shared.finishEviction(file, modified: modified)
    }
}
