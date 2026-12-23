import Foundation

extension ContentArchive {
    public enum Category: String, Sendable, CaseIterable {
        case profile, spaces, position
        case messages = "json"
        case media
    }

    public static let periods = [0, 1, 7, 14, 30, 60, 90, 180, 365]

    public static func preference(_ category: Category, account: String, field: String) -> String {
        "archive.v2.\(hash(account)).\(category.rawValue).\(field)"
    }

    /// Separate the lifetime of the archive from the time a verified copy
    /// should stay downloaded. Zero means no automatic removal.
    struct Policy: Sendable {
        let enabled: Bool
        let drive: Bool
        let cacheDays: Int
        let archiveDays: Int

        init(_ category: Category, owner: String, defaults: UserDefaults = .standard) {
            let prefix = "archive.v2.\(owner).\(category.rawValue)."
            enabled = defaults.object(forKey: prefix + "enabled") as? Bool ?? true
            drive = defaults.object(forKey: prefix + "drive") as? Bool ?? true
            #if os(iOS)
            let initial = 30
            #else
            let initial = 0
            #endif
            let days = defaults.object(forKey: prefix + "cache") as? Int ?? initial
            cacheDays = periods.contains(days) ? days : 0
            let life = defaults.integer(forKey: prefix + "retention")
            archiveDays = periods.contains(life) ? life : 0
        }

        func canOffload(_ date: Date, now: Date = Date()) -> Bool {
            enabled && drive && cacheDays > 0 && date <= now.addingTimeInterval(-Double(cacheDays) * 86400)
        }

        func expired(_ url: URL, now: Date = Date()) -> Bool {
            guard enabled, archiveDays > 0, ContentArchive.ownsName(url) else { return false }
            let boundary = now.addingTimeInterval(-Double(archiveDays) * 86400)
            if url.pathExtension == "json" {
                guard let suffix = url.deletingPathExtension().lastPathComponent.split(separator: "-").last,
                      let day = Int(suffix), day >= 0 else { return false }
                return (Double(day) + 1) * 86400 <= boundary.timeIntervalSince1970
            }
            guard let date = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
            return date <= boundary
        }
    }

    /// Never apply destructive retention to unrelated files or directories
    /// that happen to have the same extension.
    static func ownsName(_ url: URL) -> Bool {
        guard let category = Category(rawValue: url.pathExtension) else { return false }
        let stem = url.deletingPathExtension().lastPathComponent
        let digest = stem.prefix(64)
        guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return false }
        if category != .messages { return stem.count == 64 }
        let rest = stem.dropFirst(64)
        guard rest.first == "-", rest.count > 38, rest.dropFirst(37).first == "-",
              UUID(uuidString: String(rest.dropFirst().prefix(36))) != nil else { return false }
        return rest.dropFirst(38).allSatisfy { $0.isNumber && $0.isASCII }
    }

    static func policy(_ file: URL, defaults: UserDefaults = .standard) -> Policy? {
        guard ownsName(file), let category = Category(rawValue: file.pathExtension) else { return nil }
        return Policy(category, owner: file.deletingLastPathComponent().lastPathComponent, defaults: defaults)
    }

    public struct Space: Codable, Sendable, Equatable {
        public let id, name: String
        public let topic, avatar: String?
        public let rooms: [String]
    }

    public struct Snapshot: Codable, Sendable, Equatable {
        public let updated: Date
        public var name: String?
        public var avatar: String?
        public var spaces: [Space]?
        public var event: String?
        public var atBottom: Bool?
    }
}

extension ContentArchive {
    public static let maintenanceKey = "archive.maintenanceMinutes"
    public static let avatarDaysKey = "archive.avatarDays"
    public static let avatarLimitKey = "archive.avatarMiB"
    public static let avatarLimits = [32, 64, 128, 256, 512]
    public static let intervals = [15, 30, 60, 180, 360, 720, 1440]

    static func interval(_ defaults: UserDefaults) -> TimeInterval {
        let value = defaults.integer(forKey: maintenanceKey)
        return Double(intervals.contains(value) ? value : 60) * 60
    }
}

/// Bound avatar storage without repeatedly walking the folder on every write.
/// Charge overwrites conservatively, then refresh the measured size at the limit.
actor AvatarCacheBudget {
    private var remaining = 0

    func charge(_ bytes: Int, in directory: URL, force: Bool = false) {
        remaining -= bytes
        guard force || remaining <= 0 else { return }
        let configured = UserDefaults.standard.integer(forKey: ContentArchive.avatarLimitKey)
        let cap = (ContentArchive.avatarLimits.contains(configured) ? configured : 256) * 1024 * 1024
        let total = Self.trim(directory, limit: cap, expiry: Self.expiry(), reserve: cap / 10)
        remaining = max(0, cap - total)
    }

    static func expiry() -> Date? {
        let days = UserDefaults.standard.integer(forKey: ContentArchive.avatarDaysKey)
        guard days > 0, ContentArchive.periods.contains(days) else { return nil }
        return Date().addingTimeInterval(-Double(days) * 86400)
    }

    static func trim(_ directory: URL, limit: Int, expiry: Date?, reserve: Int = 0) -> Int {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                                        options: .skipsHiddenFiles) else { return limit }
        var files: [(url: URL, size: Int, date: Date)] = urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let date = values.contentModificationDate, let size = values.fileSize else { return nil }
            return (url, size, date)
        }
        var total = files.reduce(0) { $0 + $1.size }
        guard total > limit || expiry != nil else { return total }
        let target = total > limit ? max(0, limit - reserve) : limit
        files.sort { $0.date < $1.date }
        for file in files {
            guard total > target || file.date < (expiry ?? .distantPast) else { break }
            guard let fresh = try? URL(fileURLWithPath: file.url.path).resourceValues(forKeys: [.contentModificationDateKey]),
                  fresh.contentModificationDate == file.date else { continue }
            do {
                try FileManager.default.removeItem(at: file.url)
                total -= file.size
            } catch { continue }
        }
        return total
    }
}
