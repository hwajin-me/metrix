import CryptoKit
import Foundation

/// Device-only thumbnails for the notification extension. No names or IDs in paths.
nonisolated enum NotificationArtwork {
    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func folder(_ root: URL, owner: String) -> URL {
        root.appending(path: "NotificationIcons", directoryHint: .isDirectory)
            .appending(path: digest(owner), directoryHint: .isDirectory)
    }

    static func url(_ root: URL, owner: String, room: String) -> URL {
        folder(root, owner: owner).appending(path: digest(room) + ".png")
    }

    static func read(_ root: URL?, owner: String, room: String) -> Data? {
        guard let root, !owner.isEmpty, !room.isEmpty else { return nil }
        return try? Data(contentsOf: url(root, owner: owner, room: room))
    }

    static func set(_ data: Data?, root: URL?, owner: String, room: String) {
        guard let root, !owner.isEmpty, !room.isEmpty else { return }
        let file = url(root, owner: owner, room: room)
        guard let data else { try? FileManager.default.removeItem(at: file); return }
        var directory = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            // A previous icon must not outlive an unsuccessful replacement.
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func forget(_ root: URL?, owner: String) {
        guard let root, !owner.isEmpty else { return }
        try? FileManager.default.removeItem(at: folder(root, owner: owner))
    }
}
