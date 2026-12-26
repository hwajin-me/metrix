import CryptoKit
import Darwin
import Foundation
import UserNotifications

/// The sync client and the service extension can finish the same event in
/// either order. Keep a bounded 64 KiB table, scoped by account + room + event.
/// Slot replacement or unavailable storage can allow another alert, never
/// silence an unrelated one. No content or raw identifiers are persisted.
nonisolated enum MessageDelivery {
    static let lifetime: Double = 120
    static let slots = 2048
    static let stride = 32

    enum Decision: Sendable, Equatable {
        case first, upgrade, duplicate
    }

    /// Generic fallbacks must not carry an account ID or become actionable.
    static func token(owner: String, room: String, event: String) -> String {
        Data(digest(owner: owner, room: room, event: event).prefix(24)).base64EncodedString()
    }

    private static func digest(owner: String, room: String, event: String) -> [UInt8] {
        Array(SHA256.hash(data: Data([owner, room, event].joined(separator: "\0").utf8)))
    }

    static let provisionalKey = "metrixProvisionalReceipt"

    /// Remove only the placeholder for this specific event, not other unread
    /// messages from the same conversation.
    static func removeProvisional(owner: String, room: String, event: String) async -> Bool {
        let key = token(owner: owner, room: room, event: event)
        let center = UNUserNotificationCenter.current()
        let ids = await center.deliveredNotifications().compactMap { notification -> String? in
            let info = notification.request.content.userInfo
            return info[provisionalKey] as? String == key ? notification.request.identifier : nil
        }
        guard !ids.isEmpty else { return false }
        center.removeDeliveredNotifications(withIdentifiers: ids)
        return true
    }

    private static let writer = DispatchQueue(label: "Metrix.NotificationReceipts", qos: .userInitiated)

    static func claimFromSync(owner: String, room: String, event: String,
                              directory: URL?, record: Bool = true,
                              now suppliedTime: Double? = nil) async -> Bool {
        await reserveFromSync(owner: owner, room: room, event: event, directory: directory,
                              provisional: false, record: record, now: suppliedTime) != .duplicate
    }

    static func reserveFromSync(owner: String, room: String, event: String, directory: URL?,
                                provisional: Bool, record: Bool = true, now: Double? = nil) async -> Decision {
        await withCheckedContinuation { continuation in
            writer.async {
                continuation.resume(returning: reserve(owner: owner, room: room, event: event, directory: directory,
                                                       provisional: provisional, record: record, now: now))
            }
        }
    }

    static func claim(owner: String?, room: String, event: String?, directory: URL?,
                      record: Bool = true, now: Double? = nil) -> Bool {
        reserve(owner: owner, room: room, event: event, directory: directory,
                provisional: false, record: record, now: now) != .duplicate
    }

    /// A provisional alert and its decrypted replacement share one slot and
    /// one lock. The timestamp sign marks provisional entries in the v1 table.
    static func reserve(owner: String?, room: String, event: String?, directory: URL?,
                        provisional: Bool, record: Bool = true, now suppliedTime: Double? = nil) -> Decision {
        guard let owner, !owner.isEmpty, !room.isEmpty, let event, !event.isEmpty,
              let directory else { return .first }
        let digest = digest(owner: owner, room: room, event: event)
        let start = (Int(digest[0]) << 8 | Int(digest[1])) % slots
        let path = directory.appendingPathComponent("alert-receipts-v1").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return .first }
        defer { close(fd) }
        // Allow a concurrent writer to finish, but never wait indefinitely
        // on a suspended process or outlive an extension deadline.
        var retries = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, retries < 10 else { return .first }
            retries += 1
            usleep(1_000)
        }
        defer { flock(fd, LOCK_UN) }
        // Sample after locking. A task that started earlier may finish second.
        let now = suppliedTime ?? Date.now.timeIntervalSince1970
        var existing = [UInt8](repeating: 0, count: stride)
        var choice: (offset: off_t, age: Double)?
        var decision = Decision.first
        // Probe a small bounded neighborhood before evicting a live receipt.
        for index in 0..<4 {
            let offset = off_t(((start + index) % slots) * stride)
            let bytes = existing.withUnsafeMutableBytes { pread(fd, $0.baseAddress, stride, offset) }
            let stamp = existing.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: Double.self) }
            let age = now - abs(stamp)
            let live = bytes == stride && age >= 0 && age < lifetime
            if live, existing.prefix(24).elementsEqual(digest.prefix(24)) {
                guard stamp.sign == .minus, !provisional else { return .duplicate }
                decision = .upgrade
                choice = (offset, age)
                break
            }
            let priority = live ? age : Double.infinity
            if choice == nil || priority > (choice?.age ?? 0) { choice = (offset, priority) }
        }
        guard record, let offset = choice?.offset else { return decision }
        existing.replaceSubrange(0..<24, with: digest.prefix(24))
        withUnsafeBytes(of: provisional ? -now : now) { existing.replaceSubrange(24..<stride, with: $0) }
        _ = existing.withUnsafeBytes { pwrite(fd, $0.baseAddress, stride, offset) }
        return decision
    }
}
