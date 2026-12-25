import Foundation
import RelayInterface
import SQLite3

/// Separate from the mirrored archive. Store observed bodies only, never
/// credentials, media, formatted HTML, encryption state or attachment URLs.
public actor MessageRevisions {
    public static let shared = MessageRevisions()
    public static func key(_ owner: String) -> String { "revisions.v1." + ContentArchive.hash(owner) }
    public struct Version: Identifiable, Sendable {
        public let id: Int64
        public let date: Date
        public let body: String
        public let state: Int
    }
    /// What was seen before a sign-out can still be on its way here.
    private var forgotten: [String: Date] = [:]
    private func isForgotten(_ account: String, seen: Date) -> Bool { forgotten[account].map { seen <= $0 } ?? false }
    private let root: URL
    private let defaults: UserDefaults
    init(root: URL = URL.applicationSupportDirectory.appending(path: "LocalRevisions"), defaults: UserDefaults = .standard) {
        self.root = root
        self.defaults = defaults
    }

    private func file(_ account: String) -> URL { root.appending(path: ContentArchive.hash(account) + ".sqlite") }

    private func database(_ account: String, _ run: (OpaquePointer) throws -> Void) throws {
        guard !account.isEmpty else { return }
        var folder = root
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let path = file(account).path
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open(path, &handle) == SQLITE_OK, let db = handle else { throw CocoaError(.fileWriteUnknown) }
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
        #endif
        try exec(db, """
        PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS versions(id INTEGER PRIMARY KEY, room TEXT, event TEXT, seen REAL, state INTEGER, body TEXT);
        CREATE INDEX IF NOT EXISTS by_message ON versions(room,event,id);
        CREATE INDEX IF NOT EXISTS by_time ON versions(seen);
        CREATE TABLE IF NOT EXISTS replacements(
          id INTEGER PRIMARY KEY, room TEXT, event TEXT, revision TEXT, seen REAL, body TEXT,
          UNIQUE(room,event,revision));
        CREATE INDEX IF NOT EXISTS replacements_by_time ON replacements(seen);
        """)
        try run(db)
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
    private func bind(_ statement: OpaquePointer, _ index: Int32, _ text: String) throws {
        let status = text.withCString {
            sqlite3_bind_text(statement, index, $0, Int32(text.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard status == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
    private func prune(_ db: OpaquePointer, account: String, now: Date) throws {
        let days = defaults.object(forKey: Self.key(account) + ".days") as? Int ?? 30
        if days > 0 {
            let cutoff = now.timeIntervalSince1970 - Double(days) * 86_400
            try exec(db, "DELETE FROM versions WHERE seen < \(cutoff); DELETE FROM replacements WHERE seen < \(cutoff)")
        }
    }
    public func maintain(account: String, erase: Bool = false) throws {
        try database(account) { db in
            if erase { try exec(db, "DELETE FROM versions; DELETE FROM replacements") }
            else { try prune(db, account: account, now: .now) }
        }
    }

    /// At sign-out. Nobody is there to be told of a failure then: the
    /// settings say so after the next sign-in.
    func forget(account: String, now: Date = .now) {
        forgotten[account] = now
        guard FileManager.default.fileExists(atPath: file(account).path) else { return }
        do { try maintain(account: account, erase: true) }
        catch { defaults.set(true, forKey: Self.key(account) + ".failed") }
    }

    func record(_ rows: [TimelineMessage], room: String, account: String, now: Date = .now) throws {
        guard defaults.bool(forKey: Self.key(account)), !rows.isEmpty, !isForgotten(account, seen: now) else { return }
        try database(account) { db in
            try exec(db, "BEGIN IMMEDIATE")
            try prune(db, account: account, now: now)
            var statement: OpaquePointer?
            let sql = """
            INSERT INTO versions(room,event,seen,state,body)
            SELECT ?1,?2,?3,?4,?5 WHERE NOT EXISTS (
              SELECT 1 FROM (SELECT state,body,seen FROM versions WHERE room=?1 AND event=?2 ORDER BY id DESC LIMIT 1)
              WHERE state > ?4 OR (state=?4 AND (body=?5 OR seen>?3)))
            """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw CocoaError(.fileWriteUnknown) }
            defer { sqlite3_finalize(statement) }
            try bind(statement, 1, room)
            sqlite3_bind_double(statement, 3, now.timeIntervalSince1970)
            for row in rows where row.eventID.hasPrefix("$") && row.kind != .encrypted {
                let state: Int32 = row.kind == .redacted ? 2 : row.isEdited ? 1 : 0
                sqlite3_reset(statement)
                try bind(statement, 2, row.eventID)
                sqlite3_bind_int(statement, 4, state)
                try bind(statement, 5, state == 2 ? "" : row.body)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
            guard defaults.bool(forKey: Self.key(account)) else { return }
            try exec(db, "COMMIT")
        }
    }

    /// Imported edits have a server event ID and timestamp. They must never
    /// become the last observed state used by the live deduplication query.
    func importEdits(_ edits: [(id: String, date: Date, body: String)], account: String,
                     room: String, event: String, now: Date = .now) throws {
        guard !edits.isEmpty, defaults.bool(forKey: Self.key(account)), !isForgotten(account, seen: now) else { return }
        try database(account) { db in
            try exec(db, "BEGIN IMMEDIATE")
            var statement: OpaquePointer?
            let sql = "INSERT OR IGNORE INTO replacements(room,event,revision,seen,body) VALUES(?,?,?,?,?)"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw CocoaError(.fileWriteUnknown)
            }
            defer { sqlite3_finalize(statement) }
            try bind(statement, 1, room)
            try bind(statement, 2, event)
            for edit in edits {
                try Task.checkCancellation()
                sqlite3_reset(statement)
                try bind(statement, 3, edit.id)
                sqlite3_bind_double(statement, 4, min(edit.date, now).timeIntervalSince1970)
                try bind(statement, 5, edit.body)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
            try prune(db, account: account, now: now)
            guard defaults.bool(forKey: Self.key(account)) else { return }
            try exec(db, "COMMIT")
        }
    }

    public func load(account: String, room: String, event: String, now: Date = .now) throws -> [Version] {
        var out = [Version]()
        try database(account) { db in
            try prune(db, account: account, now: now)
            var statement: OpaquePointer?
            let sql = """
            SELECT id,seen,state,body FROM versions WHERE room=?1 AND event=?2
            UNION ALL
            SELECT -r.id,r.seen,(r.revision!=r.event),r.body FROM replacements r WHERE r.room=?1 AND r.event=?2
              AND (SELECT count(*) FROM versions v WHERE v.room=r.room AND v.event=r.event
                   AND v.state=(r.revision!=r.event) AND v.body=r.body)
                <= (SELECT count(*) FROM replacements n WHERE n.room=r.room AND n.event=r.event
                   AND (n.revision!=n.event)=(r.revision!=r.event) AND n.body=r.body AND (n.seen>r.seen OR (n.seen=r.seen AND n.id>r.id)))
            ORDER BY seen DESC,id DESC
            """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw CocoaError(.fileReadUnknown) }
            defer { sqlite3_finalize(statement) }
            try bind(statement, 1, room)
            try bind(statement, 2, event)
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
                let bytes = UnsafeBufferPointer(start: sqlite3_column_text(statement, 3), count: Int(sqlite3_column_bytes(statement, 3)))
                out.append(Version(id: sqlite3_column_int64(statement, 0), date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                                   body: String(decoding: bytes, as: UTF8.self), state: Int(sqlite3_column_int(statement, 2))))
            }
        }
        return out
    }
}
