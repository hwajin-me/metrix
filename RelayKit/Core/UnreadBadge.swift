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
        /// Messages the app is certain were read.
        var read: [String: [String]]?
        /// What the extension counted and the app has not seen since.
        var pending: [String: [Pushed]]?
        struct Pushed: Codable { let id: String, at: Date }

        mutating func add(_ roomId: String, eventId: String, serverUnread: Int?, now: Date = .now) -> Int {
            guard !eventId.isEmpty else { return max(0, (counts ?? [:]).values.reduce(0, &+)) }
            var counts = self.counts ?? [:]
            if events[roomId, default: []].contains(eventId) {
                return max(0, counts.values.reduce(0, &+))
            }
            events[roomId, default: []].append(eventId)
            events[roomId] = Array(events[roomId, default: []].suffix(256))
            counts[roomId] = min(counts[roomId] ?? 0, Int.max - 1) + 1
            pending = (pending ?? [:]).merging([roomId: [Pushed(id: eventId, at: now)]]) { ($0 + $1).suffix(256) }
            self.counts = counts
            return max(0, counts.values.reduce(0, &+))
        }

        /// Having the message is not enough: its room's count comes later.
        func isRead(_ roomId: String, eventId: String) -> Bool {
            read?[roomId]?.contains(eventId) == true && (counts?[roomId] ?? 0) == 0
        }

        /// Takes the app's own counts. A room read keeps its latest events:
        /// a push for one of them may still be on its way, and would count a
        /// message already read.
        /// `readEventIDs` names every room with nothing unread. A room with a
        /// message that the app cannot know of yet, not having it nor an
        /// answer of the server since, keeps the higher count.
        mutating func replace(counts: [String: UInt], countedEventIDs: [String: [String]],
                              readEventIDs: [String: [String]] = [:], answered: Date? = nil) {
            var counts = counts
            for (room, pushed) in pending ?? [:] {
                // The sync brings only the latest of a room: those before it came too.
                let seen = pushed.lastIndex { countedEventIDs[room]?.contains($0.id) == true } ?? -1
                let left = pushed.dropFirst(seen + 1).filter { pushed in answered.map { pushed.at >= $0 } ?? true }
                pending?[room] = left.isEmpty ? nil : left
                if !left.isEmpty { counts[room] = max(counts[room] ?? 0, UInt(max(0, self.counts?[room] ?? 0))) }
            }
            var read: [String: [String]] = [:]
            for (room, ids) in readEventIDs {
                let known = self.read?[room] ?? []
                let all = known + ids.filter { !known.contains($0) }
                if !all.isEmpty { read[room] = Array(all.suffix(16)) }
            }
            self.read = read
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

        /// Read on this device.
        mutating func markRead(_ room: String) {
            counts?[room] = nil
            pending?[room] = nil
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
    nonisolated public static func store(_ counts: [String: UInt], countedEventIDs: [String: [String]] = [:],
                                         readEventIDs: [String: [String]] = [:], answered: Date? = nil) {
        _ = access(write: true) {
            $0.replace(counts: counts, countedEventIDs: countedEventIDs, readEventIDs: readEventIDs, answered: answered)
        }
    }

    nonisolated public static func markRead(_ roomId: String) {
        _ = access(write: true) { $0.markRead(roomId) }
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
