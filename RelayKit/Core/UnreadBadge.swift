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

    nonisolated struct State: Codable {
        var counts: [String: Int]?
        var events: [String: [String]] = [:]
        mutating func add(_ roomId: String, eventId: String, serverUnread: Int?) -> Int {
            guard !eventId.isEmpty else { return max(0, (counts ?? [:]).values.reduce(0, &+)) }
            var counts = self.counts ?? [:]
            if events[roomId, default: []].contains(eventId) {
                return max(0, counts.values.reduce(0, &+))
            }
            events[roomId, default: []].append(eventId)
            events[roomId] = Array(events[roomId, default: []].suffix(256))
            counts[roomId] = min(counts[roomId] ?? 0, Int.max - 1) + 1
            self.counts = counts
            return max(0, counts.values.reduce(0, &+))
        }

        /// Whether the app has this message and counts nothing unread in its room.
        func isRead(_ roomId: String, eventId: String) -> Bool {
            guard let counts, events[roomId]?.contains(eventId) == true else { return false }
            return (counts[roomId] ?? 0) == 0
        }

        /// Takes the app's own counts. A room read keeps its latest events:
        /// a push for one of them may still be on its way, and would count a
        /// message already read.
        mutating func replace(counts: [String: UInt], countedEventIDs: [String: [String]]) {
            for (room, ids) in countedEventIDs {
                var known = events[room, default: []]
                for id in ids where !known.contains(id) { known.append(id) }
                events[room] = known
            }
            for (room, known) in events {
                events[room] = Array(known.suffix((counts[room] ?? 0) > 0 ? 256 : 16))
            }
            self.counts = counts.filter { $0.value > 0 }.mapValues { Int(clamping: $0) }
        }
    }

    /// Serializes readers and writers across the app and extension.
    nonisolated private static func access<T>(write: Bool, _ body: (inout State) -> T) -> T? {
        guard let directory = AppGroup.containerURL else { return nil }
        let lockURL = directory.appendingPathComponent("badge-unread.lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { return nil }
        defer { flock(descriptor, LOCK_UN) }
        let url = directory.appendingPathComponent("badge-unread.plist")
        var state = State()
        if FileManager.default.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url) {
                state = (try? PropertyListDecoder().decode(State.self, from: data))
                    ?? State(counts: try? PropertyListDecoder().decode([String: Int].self, from: data))
            }
        } else {
            state.counts = defaults?.dictionary(forKey: key) as? [String: Int]
        }
        let result = body(&state)
        if write {
            guard let data = try? PropertyListEncoder().encode(state) else { return nil }
            do { try data.write(to: url, options: .atomic) } catch { return nil }
        }
        return result
    }

    /// Records the unread messages the app counts, by room ID.
    nonisolated public static func store(_ counts: [String: UInt], countedEventIDs: [String: [String]] = [:]) {
        _ = access(write: true) { $0.replace(counts: counts, countedEventIDs: countedEventIDs) }
    }

    /// Forgets everything, on sign-out.
    nonisolated public static func clear() {
        _ = access(write: true) { $0 = State(counts: [:]) }
    }

    nonisolated public static var current: Int? {
        access(write: false) { counts in
            counts.counts.map { max(0, $0.values.reduce(0, &+)) }
        } ?? nil
    }

    /// Whether a message was read before its push came.
    nonisolated public static func isRead(_ roomId: String, eventId: String) -> Bool {
        access(write: false) { $0.isRead(roomId, eventId: eventId) } ?? false
    }

    /// Adds one message while holding the shared lock.
    nonisolated public static func adding(_ roomId: String, eventId: String, serverUnread: Int?) -> Int {
        access(write: true) { stored in
            stored.add(roomId, eventId: eventId, serverUnread: serverUnread)
        } ?? 0
    }
}
