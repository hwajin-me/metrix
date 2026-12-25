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
import os

/// The devices currently in a call, as announced by their
/// `org.matrix.msc3401.call.member` state events.
///
/// Call media keys are addressed to exactly these devices. Addressing them to
/// a user's `*` instead makes the SDK encrypt for every device of that user it
/// knows — its widget path uses `CollectStrategy::AllDevices`, bypassing the
/// identity-based strategy Metrix sets for room keys — so a device added with a
/// stolen password would receive the key without ever appearing in the call.
///
/// Fed by the widget driver, which pushes the room's current memberships when
/// the widget starts and every change after that. Nothing here reads the
/// network or holds a token that could expire mid-call.
nonisolated struct CallMembershipTracker {
    struct Member: Equatable {
        let userId: String
        let deviceId: String
        /// When the membership lapses if not renewed; `nil` when the event
        /// advertises no expiry.
        let expiresAt: Date?
    }

    /// Current members, keyed by the state key of the event that announced
    /// them. One state key can carry several devices in the legacy format.
    private(set) var membersByStateKey: [String: [Member]] = [:]

    /// Users known not to be joined in the room. The server keeps the call
    /// events of someone it removed, and they cannot withdraw them any more.
    private var outside: Set<String> = []
    private var removed: Set<String> = []

    /// Applies one state event. Returns whether the membership changed.
    ///
    /// Events of other types are ignored. An empty content is a departure.
    @discardableResult
    mutating func apply(event: [String: Any]) -> Bool {
        if (event["type"] as? String) == "m.room.member" { return apply(roomMember: event) }
        guard (event["type"] as? String) == CallEncryptionService.callMemberEventType,
              let stateKey = event["state_key"] as? String,
              let sender = event["sender"] as? String,
              // A member may only announce, or withdraw, their own devices:
              // the state key is the sender's user ID or starts with it.
              stateKey == sender || stateKey.hasPrefix("_\(sender)_")
        else { return false }

        let content = event["content"] as? [String: Any] ?? [:]
        let originTs = Self.milliseconds(event["origin_server_ts"])
        let members = Self.members(sender: sender, content: content, originTs: originTs)

        let previous = membersByStateKey[stateKey] ?? []
        if members.isEmpty {
            membersByStateKey[stateKey] = nil
        } else {
            membersByStateKey[stateKey] = members
        }
        return previous != members && !outside.contains(sender)
    }

    private mutating func apply(roomMember event: [String: Any]) -> Bool {
        guard let user = event["state_key"] as? String,
              let membership = (event["content"] as? [String: Any])?["membership"] as? String else { return false }
        if membership == "join" { joins[user, default: 0] += 1 }
        return setJoined(membership == "join", user: user)
    }

    /// Someone who leaves the room leaves the call. What they announce while
    /// outside is kept, but counts only once they are joined: the two events
    /// may come in either order.
    @discardableResult
    mutating func setJoined(_ joined: Bool, user: String) -> Bool {
        let announced = membersByStateKey.filter { $0.value.contains { $0.userId == user } }
        if joined { return outside.remove(user) != nil && !announced.isEmpty }
        for key in announced.keys { membersByStateKey[key] = nil }
        guard outside.insert(user).inserted else { return false }
        removed.insert(user)
        return !announced.isEmpty
    }

    /// How often each user was seen to join. Taken before a look-up and given
    /// to ``lookedUpOutside(_:joinsBefore:)`` with its answer.
    private(set) var joins: [String: Int] = [:]

    /// A look-up said `user` is not in the room. No longer so if they have
    /// joined since it began.
    @discardableResult
    mutating func lookedUpOutside(_ user: String, joinsBefore: [String: Int]) -> Bool {
        guard joins[user] == joinsBefore[user] else { return false }
        return setJoined(false, user: user)
    }

    /// Who has left the room since this was last asked, in the call or not.
    mutating func takeRemoved() -> Set<String> {
        defer { removed = [] }
        return removed
    }

    func isOutside(_ user: String) -> Bool { outside.contains(user) }

    /// Who, among the senders of `events`, announces a device in the call
    /// although they are on record as outside the room. The widget driver may
    /// not say that they came back, so they are looked up again.
    func returning(in events: [[String: Any]]) -> Set<String> {
        Set(events.compactMap { event in
            guard let sender = event["sender"] as? String, outside.contains(sender),
                  let key = event["state_key"] as? String, membersByStateKey[key] != nil else { return nil }
            return sender
        })
    }

    /// Splits `targets` by whether each user is joined in the room. The widget
    /// driver starts with the memberships the store has, which for most rooms
    /// are those of recent senders only.
    ///
    /// The SDK may ask the server for the room's whole member list first, so
    /// all look-ups run at once and share one `limit`. Those not answered by
    /// then are `unknown`; `late` is given the answers that come after it.
    static func joined(
        _ targets: [String: [String]], within limit: Duration = .seconds(3),
        isJoined: @escaping @Sendable (String) async throws -> Bool,
        late: @escaping @Sendable (_ user: String, _ joined: Bool) -> Void = { _, _ in }
    ) async -> (targets: [String: [String]], outside: Set<String>, unknown: Set<String>) {
        struct Answers { var known: [String: Bool] = [:]; var waiting: Int; var closed = false }
        let answers = OSAllocatedUnfairLock(initialState: Answers(waiting: targets.count))
        let (finished, continuation) = AsyncStream.makeStream(of: Void.self)
        if targets.isEmpty { continuation.finish() }
        // Not a task group: it would wait for a look-up that never ends.
        for user in targets.keys {
            Task.detached {
                let joined = try? await isJoined(user)
                let (isLate, isLast) = answers.withLock { a in
                    a.waiting -= 1
                    if !a.closed { a.known[user] = joined }
                    return (a.closed, a.waiting == 0)
                }
                if isLate, let joined { late(user, joined) }
                if isLast { continuation.finish() }
            }
        }
        let timer = Task.detached {
            try? await Task.sleep(for: limit)
            continuation.finish()
        }
        for await _ in finished {}
        timer.cancel()
        let known = answers.withLock { a in
            a.closed = true
            return a.known
        }
        return (targets.filter { known[$0.key] == true },
                Set(targets.keys.filter { known[$0] == false }),
                Set(targets.keys.filter { known[$0] == nil }))
    }

    /// Applies a batch, as delivered by the widget driver's `update_state`.
    @discardableResult
    mutating func apply(events: [[String: Any]]) -> Bool {
        var changed = false
        for event in events where apply(event: event) {
            changed = true
        }
        return changed
    }

    /// The devices to send this device's key to: every live member other than
    /// this device itself — including the user's own other devices in the
    /// call, which need the key as much as anyone.
    func targets(ownUserId: String, ownDeviceId: String, now: Date = .now) -> [String: [String]] {
        var byUser: [String: Set<String>] = [:]
        for member in membersByStateKey.values.joined() where !outside.contains(member.userId) {
            if member.userId == ownUserId, member.deviceId == ownDeviceId { continue }
            if let expiresAt = member.expiresAt, expiresAt <= now { continue }
            byUser[member.userId, default: []].insert(member.deviceId)
        }
        return byUser.mapValues { $0.sorted() }
    }

    // MARK: - Parsing

    /// Both formats in circulation: one device per event (`device_id` at the
    /// top level, what Element X and Metrix publish) and the legacy per-user
    /// event listing a `memberships` array.
    ///
    /// The user is always the event's sender, never a field of the content:
    /// state events can only be sent as oneself, so a member can only direct
    /// keys to their own devices.
    private static func members(sender: String, content: [String: Any], originTs: Double?) -> [Member] {
        // This session publishes the default room call. Legacy entries may
        // omit these fields, but explicit values must match this session.
        func matches(_ fields: [String: Any]) -> Bool {
            (fields["application"] == nil || fields["application"] as? String == "m.call") &&
            (fields["scope"] == nil || fields["scope"] as? String == "m.room") &&
            (fields["call_id"] == nil || fields["call_id"] as? String == "")
        }
        guard matches(content) else { return [] }
        if let deviceId = content["device_id"] as? String, !deviceId.isEmpty {
            return [member(sender: sender, deviceId: deviceId, fields: content, originTs: originTs)]
        }
        if let memberships = content["memberships"] as? [[String: Any]] {
            return memberships.compactMap { entry in
                guard matches(entry), let deviceId = entry["device_id"] as? String, !deviceId.isEmpty else { return nil }
                return member(sender: sender, deviceId: deviceId, fields: entry, originTs: originTs)
            }
        }
        return []
    }

    private static func member(
        sender: String, deviceId: String, fields: [String: Any], originTs: Double?
    ) -> Member {
        var expiresAt: Date?
        if let lifetime = milliseconds(fields["expires"]),
           let start = milliseconds(fields["created_ts"]) ?? originTs {
            expiresAt = Date(timeIntervalSince1970: (start + lifetime) / 1000)
        }
        return Member(userId: sender, deviceId: deviceId, expiresAt: expiresAt)
    }

    private static func milliseconds(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue
        case let int as Int: Double(int)
        case let double as Double: double
        default: nil
        }
    }
}
