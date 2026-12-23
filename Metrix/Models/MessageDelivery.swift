import CryptoKit
import Darwin
import Foundation

/// The sync client and the service extension can finish the same event in
/// either order. Keep a bounded 64 KiB table, scoped by account + room + event.
/// Slot replacement or unavailable storage can allow another alert, never
/// silence an unrelated one. No content or raw identifiers are persisted.
nonisolated enum MessageDelivery {
    static let lifetime: Double = 120
    static let slots = 2048
    static let stride = 32

    private static let writer = DispatchQueue(label: "Metrix.NotificationReceipts", qos: .userInitiated)

    static func claimFromSync(owner: String, room: String, event: String,
                              directory: URL?) async -> Bool {
        await withCheckedContinuation { continuation in
            writer.async {
                continuation.resume(returning: claim(owner: owner, room: room, event: event, directory: directory))
            }
        }
    }

    static func claim(owner: String?, room: String, event: String?, directory: URL?,
                      now suppliedTime: Double? = nil) -> Bool {
        guard let owner, !owner.isEmpty, !room.isEmpty, let event, !event.isEmpty,
              let directory else { return true }
        let digest = Array(SHA256.hash(data: Data([owner, room, event].joined(separator: "\0").utf8)))
        let offset = off_t(((Int(digest[0]) << 8 | Int(digest[1])) % slots) * stride)
        let path = directory.appendingPathComponent("alert-receipts-v1").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        // Allow a concurrent writer to finish, but never wait indefinitely
        // on a suspended process or outlive an extension deadline.
        var retries = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, retries < 10 else { return true }
            retries += 1
            usleep(1_000)
        }
        defer { flock(fd, LOCK_UN) }
        // Sample after locking. A task that started earlier may finish second.
        let now = suppliedTime ?? Date.now.timeIntervalSince1970
        var record = [UInt8](repeating: 0, count: stride)
        let bytes = record.withUnsafeMutableBytes { pread(fd, $0.baseAddress, stride, offset) }
        if bytes == stride, record.prefix(24).elementsEqual(digest.prefix(24)) {
            let previous = record.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: Double.self) }
            if now >= previous && now - previous < lifetime { return false }
        }
        record.replaceSubrange(0..<24, with: digest.prefix(24))
        withUnsafeBytes(of: now) { record.replaceSubrange(24..<stride, with: $0) }
        _ = record.withUnsafeBytes { pwrite(fd, $0.baseAddress, stride, offset) }
        return true
    }
}
