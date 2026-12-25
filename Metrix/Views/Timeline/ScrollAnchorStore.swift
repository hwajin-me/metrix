// Copyright 2026 Link Dupont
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

import RelayInterface
import SwiftUI

/// A saved scroll position for a room's timeline, anchored to an event ID.
struct ScrollAnchor: Equatable {
    /// The event ID of the message nearest the top of the visible area.
    let eventId: String
    /// Whether the user was scrolled near the bottom (live edge) when leaving.
    let isNearBottom: Bool
    let updated: Date
    var offset: CGFloat? = nil
    /// Nearby stable server event IDs (`$...`) to fall back to if `eventId` is
    /// removed, redacted out of the loaded window, or missing after eviction.
    var fallbackEventIds: [String] = []

    /// Chooses the newer anchor between the in-memory cache and archived copy.
    /// If the archived anchor wins with the same event ID, keep the local pixel
    /// offset and fallback IDs that the archive snapshot does not store.
    static func resolve(cached: ScrollAnchor?, archived: ScrollAnchor?) -> ScrollAnchor? {
        switch (cached, archived) {
        case (nil, nil):
            return nil
        case (let cached?, nil):
            return cached
        case (nil, let archived?):
            return archived
        case (let cached?, let archived?):
            if archived.updated > cached.updated {
                if archived.eventId == cached.eventId, !archived.isNearBottom {
                    var merged = archived
                    if merged.offset == nil { merged.offset = cached.offset }
                    if merged.fallbackEventIds.isEmpty { merged.fallbackEventIds = cached.fallbackEventIds }
                    return merged
                }
                return archived
            }
            return cached
        }
    }

    enum InitialRestorePlan: Equatable {
        case none
        case saved(primaryEventId: String, offset: CGFloat?, fallbackEventIds: [String])
        case fullyReadFallback
    }

    static func resolveInitialPlan(
        saved: ScrollAnchor?,
        messages: [TimelineMessage],
        userHasScrolled: Bool
    ) -> InitialRestorePlan {
        guard !userHasScrolled else { return .none }
        guard let saved else { return .fullyReadFallback }
        guard let target = saved.resolvedTarget(in: messages) else { return .none }
        let remainingFallbacks = saved.fallbackEventIds.filter { $0 != target.eventId }
        return .saved(primaryEventId: target.eventId, offset: target.offset, fallbackEventIds: remainingFallbacks)
    }

    /// Resolves which event ID to restore inside `messages`. Returns `nil` when
    /// anchored at the live bottom edge. Prefers `eventId`, falls back to the
    /// first surviving ID in `fallbackEventIds` already present in `messages`,
    /// and otherwise returns `eventId` so the caller can focus it from history.
    func resolvedTarget(in messages: [TimelineMessage]) -> (eventId: String, offset: CGFloat?)? {
        guard !isNearBottom else { return nil }
        if messages.contains(where: { $0.eventID == eventId }) {
            return (eventId, offset)
        }
        for fallback in fallbackEventIds where messages.contains(where: { $0.eventID == fallback }) {
            return (fallback, nil)
        }
        return (eventId, offset)
    }
}

/// Caches scroll anchors per room so scroll position survives room switches.
///
/// When the user navigates away from a room, the ``TimelineView`` is destroyed
/// (due to its `.id(selectedRoomId)` modifier) and the `NSTableView` is torn
/// down, losing scroll position. ``ScrollAnchorStore`` saves the event ID of
/// the top-visible message so the timeline can scroll back to it when the user
/// returns.
///
/// This cache is local to the session. Content Archive persists reading
/// positions and synchronizes them through iCloud Drive when enabled.
@MainActor
final class ScrollAnchorStore {
    private struct Key: Hashable {
        let account: String
        let roomId: String
    }
    private var anchors: [Key: ScrollAnchor] = [:]

    func save(account: String, roomId: String, anchor: ScrollAnchor) {
        anchors[Key(account: account, roomId: roomId)] = anchor
    }

    func anchor(account: String, roomId: String) -> ScrollAnchor? {
        anchors[Key(account: account, roomId: roomId)]
    }

    func removeAccount(_ account: String) {
        anchors = anchors.filter { $0.key.account != account }
    }

    func removeAll() {
        anchors.removeAll()
    }
}

// MARK: - Environment Key

private struct ScrollAnchorStoreKey: EnvironmentKey {
    static let defaultValue = ScrollAnchorStore()
}

extension EnvironmentValues {
    /// The shared scroll anchor store used to preserve scroll position across room switches.
    var scrollAnchorStore: ScrollAnchorStore {
        get { self[ScrollAnchorStoreKey.self] }
        set { self[ScrollAnchorStoreKey.self] = newValue }
    }
}
