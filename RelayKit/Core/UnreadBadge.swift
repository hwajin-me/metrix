// Copyright 2026 Denis Florent Media Group SRL
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation
import Darwin

/// The unread messages the iOS icon badge counts, conversation by
/// conversation, kept in the app group.
///
/// The homeserver's own count takes in what it cannot read — reactions and
/// edits in encrypted rooms among them — so the badge would count messages
/// the app shows as read. The app writes the messages it counts; the
/// notification service extension adds each new one it shows.
public enum UnreadBadge: Sendable {
    nonisolated private static let key = "badge.unreadMessages"

    nonisolated private static var defaults: UserDefaults? { UserDefaults(suiteName: AppGroup.identifier) }

    /// Serializes readers and writers across the app and extension.
    nonisolated private static func access<T>(write: Bool, _ body: (inout [String: Int]?) -> T) -> T? {
        guard let directory = AppGroup.containerURL else { return nil }
        let lockURL = directory.appendingPathComponent("badge-unread.lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { return nil }
        defer { flock(descriptor, LOCK_UN) }
        let url = directory.appendingPathComponent("badge-unread.plist")
        var counts: [String: Int]?
        if FileManager.default.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url) {
                counts = try? PropertyListDecoder().decode([String: Int].self, from: data)
            }
        } else {
            counts = defaults?.dictionary(forKey: key) as? [String: Int]
        }
        let result = body(&counts)
        if write, let counts {
            guard let data = try? PropertyListEncoder().encode(counts) else { return nil }
            do { try data.write(to: url, options: .atomic) } catch { return nil }
        }
        return result
    }

    /// Records the unread messages the app counts, by room ID.
    nonisolated public static func store(_ counts: [String: UInt]) {
        _ = access(write: true) { stored in
            stored = counts.filter { $0.value > 0 }.mapValues { Int(clamping: $0) }
        }
    }

    nonisolated public static var current: Int? {
        access(write: false) { counts in
            counts.map { max(0, $0.values.reduce(0, &+)) }
        } ?? nil
    }

    /// Adds one message while holding the shared lock.
    nonisolated public static func adding(_ roomId: String, serverUnread: Int?) -> Int {
        access(write: true) { stored in
            var counts = stored ?? [:]
            if serverUnread == 1 { counts = counts.filter { $0.key == roomId } }
            counts[roomId] = min(counts[roomId] ?? 0, Int.max - 1) + 1
            stored = counts
            return max(0, counts.values.reduce(0, &+))
        } ?? 0
    }
}
