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
import Observation
import RelayInterface

/// Coordinates bounded, deduplicated backward-history prefetch for one active
/// conversation viewport. Pauses automatic prefetch after repeated no-progress
/// responses without marking true SDK history start, and stops permanently only
/// when the SDK reports `hasReachedStart`.
@Observable
@MainActor
final class TimelineHistoryPrefetcher {
    struct ViewportSnapshot: Equatable {
        let distanceToTop: CGFloat
        let viewportHeight: CGFloat
        let topVisibleRowIndex: Int?
        let rowCount: Int
        let hasReachedStart: Bool
        let isLive: Bool
        let isNearBottom: Bool
    }

    private struct RequestKey: Equatable {
        let account: String
        let roomId: String
        let focus: TimelineFocusState
        let oldestID: String?
        let count: Int
    }

    static let maxBurstPages = 3
    static let maxNoProgress = 3
    static let rowLeadThreshold = 25
    static let initialBufferRows = 45

    private(set) var account: String?
    private(set) var roomId: String?
    private(set) var focus: TimelineFocusState = .live
    private(set) var isActive = false
    private(set) var burstCount = 0
    private(set) var noProgressCount = 0
    private(set) var hasReachedStart = false
    private(set) var isPausedForNoProgress = false
    var isExhausted: Bool { hasReachedStart }

    @ObservationIgnored private var inFlightKey: RequestKey?
    @ObservationIgnored private var inFlightTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt = 0

    var isPrefetching: Bool { inFlightTask != nil }

    func configure(
        account newAccount: String?,
        roomId newRoomId: String?,
        focus newFocus: TimelineFocusState = .live,
        active: Bool
    ) {
        if account != newAccount || roomId != newRoomId || focus != newFocus {
            cancel()
            account = newAccount
            roomId = newRoomId
            focus = newFocus
            burstCount = 0
            noProgressCount = 0
            hasReachedStart = false
            isPausedForNoProgress = false
            generation &+= 1
        } else if !isActive && active {
            burstCount = 0
            noProgressCount = 0
            isPausedForNoProgress = false
        }
        isActive = active
        if !active {
            cancel()
            burstCount = 0
        }
    }

    func noteUserScroll() {
        guard !hasReachedStart else { return }
        burstCount = 0
        noProgressCount = 0
        isPausedForNoProgress = false
    }

    func noteConnectivityRestored() {
        guard !hasReachedStart else { return }
        burstCount = 0
        noProgressCount = 0
        isPausedForNoProgress = false
    }

    func syncHasReachedStart(_ reached: Bool) {
        hasReachedStart = reached
        if reached {
            isPausedForNoProgress = false
            noProgressCount = 0
        }
    }

    func cancel() {
        inFlightTask?.cancel()
        inFlightTask = nil
        inFlightKey = nil
        generation &+= 1
    }

    func shouldPrefetch(_ snapshot: ViewportSnapshot) -> Bool {
        guard isActive, account != nil, roomId != nil,
              !hasReachedStart, !isPausedForNoProgress, !snapshot.hasReachedStart,
              snapshot.rowCount > 0,
              burstCount < Self.maxBurstPages else { return false }
        let leadDistance = max(CGFloat(1_500), snapshot.viewportHeight * 3)
        if snapshot.distanceToTop < leadDistance { return true }
        if let topIndex = snapshot.topVisibleRowIndex, topIndex <= Self.rowLeadThreshold {
            return true
        }
        if snapshot.rowCount < Self.initialBufferRows { return true }
        return false
    }

    @discardableResult
    func requestIfNeeded(
        snapshot: ViewportSnapshot,
        focus requestFocus: TimelineFocusState,
        currentState: @escaping @MainActor () -> (count: Int, oldestID: String?, hasReachedStart: Bool),
        fetch: @escaping @MainActor () async -> Void
    ) -> Bool {
        if requestFocus != focus {
            configure(account: account, roomId: roomId, focus: requestFocus, active: isActive)
        }
        guard shouldPrefetch(snapshot), let account, let roomId else { return false }
        let before = currentState()
        guard !before.hasReachedStart else {
            hasReachedStart = true
            isPausedForNoProgress = false
            return false
        }
        let key = RequestKey(account: account, roomId: roomId, focus: requestFocus,
                             oldestID: before.oldestID, count: before.count)
        guard inFlightTask == nil || inFlightKey != key else { return false }
        guard inFlightTask == nil else { return false }

        inFlightKey = key
        let requestGeneration = generation
        let requestAccount = account
        let requestRoomId = roomId
        burstCount += 1

        inFlightTask = Task { @MainActor [weak self] in
            await fetch()
            guard let self,
                  self.generation == requestGeneration,
                  self.account == requestAccount,
                  self.roomId == requestRoomId,
                  self.focus == requestFocus else { return }
            self.inFlightTask = nil
            self.inFlightKey = nil

            let after = currentState()
            if after.hasReachedStart {
                self.hasReachedStart = true
                self.isPausedForNoProgress = false
                self.noProgressCount = 0
                return
            }
            if after.count > before.count || after.oldestID != before.oldestID {
                self.noProgressCount = 0
                self.isPausedForNoProgress = false
            } else {
                self.noProgressCount += 1
                if self.noProgressCount >= Self.maxNoProgress {
                    self.isPausedForNoProgress = true
                }
            }
        }
        return true
    }

    @discardableResult
    func requestManualPagination(
        focus requestFocus: TimelineFocusState,
        currentState: @escaping @MainActor () -> (count: Int, oldestID: String?, hasReachedStart: Bool),
        fetch: @escaping @MainActor () async -> Void
    ) -> Bool {
        guard isActive, let account, let roomId, inFlightTask == nil else { return false }
        if requestFocus != focus {
            configure(account: account, roomId: roomId, focus: requestFocus, active: isActive)
        }
        let before = currentState()
        guard !before.hasReachedStart else {
            hasReachedStart = true
            isPausedForNoProgress = false
            return false
        }
        isPausedForNoProgress = false
        noProgressCount = 0
        burstCount = 0

        let key = RequestKey(account: account, roomId: roomId, focus: requestFocus,
                             oldestID: before.oldestID, count: before.count)
        inFlightKey = key
        let requestGeneration = generation
        let requestAccount = account
        let requestRoomId = roomId

        inFlightTask = Task { @MainActor [weak self] in
            await fetch()
            guard let self,
                  self.generation == requestGeneration,
                  self.account == requestAccount,
                  self.roomId == requestRoomId,
                  self.focus == requestFocus else { return }
            self.inFlightTask = nil
            self.inFlightKey = nil

            let after = currentState()
            if after.hasReachedStart {
                self.hasReachedStart = true
                self.isPausedForNoProgress = false
                self.noProgressCount = 0
            } else if after.count > before.count || after.oldestID != before.oldestID {
                self.noProgressCount = 0
                self.isPausedForNoProgress = false
            } else {
                self.noProgressCount = Self.maxNoProgress
                self.isPausedForNoProgress = true
            }
        }
        return true
    }
}

/// Device-local resource policy. The room history itself is account scoped.
enum ConversationPreloadRule: String, CaseIterable {
    case off, recent, recentThenVisible, visibleFirst

    static let key = "timeline.preloadRule"
    static let countKey = "timeline.preloadCount"
    static let counts = 1...4
    static let defaultCount = 3
    #if os(iOS)
    static let standard = Self.recentThenVisible
    #else
    static let standard = Self.recent
    #endif

    var usesVisibleRooms: Bool { self == .recentThenVisible || self == .visibleFirst }

    var label: String {
        switch self {
        case .off: String(localized: "Off")
        case .recent: String(localized: "Recent Chats Only")
        case .recentThenVisible: String(localized: "Recent Chats, Then Visible")
        case .visibleFirst: String(localized: "Visible Chats, Then Recent")
        }
    }
}

enum ConversationPrefetchPlanner {
    static func candidates(
        visibleInOrder: [String],
        priorRooms: [String],
        validRooms: Set<String>,
        activeRoomId: String?,
        exhausted: Set<String> = [],
        limit: Int = 4,
        rule: ConversationPreloadRule = .visibleFirst
    ) -> [String] {
        guard rule != .off, limit > 0 else { return [] }
        let count = min(limit, ConversationPreloadRule.counts.upperBound)
        var seen = Set<String>()
        var result: [String] = []
        let first = rule == .visibleFirst ? visibleInOrder : priorRooms
        let second = rule == .visibleFirst ? priorRooms : (rule.usesVisibleRooms ? visibleInOrder : [])
        for source in [first, second] {
            for id in source where id != activeRoomId && validRooms.contains(id)
                && !exhausted.contains(id) && seen.insert(id).inserted {
                result.append(id)
                if result.count == count { return result }
            }
        }
        return result
    }
}

/// Stable identity tying a mounted SwiftUI timeline subtree to both its room
/// ID and the backing view-model instance so external eviction replaces it.
struct MountedTimelineIdentity: Hashable {
    let roomId: String
    let modelID: ObjectIdentifier
}

/// Retains a bounded LRU set of mounted conversations with insertion-stable
/// ordering for SwiftUI `ForEach`, pausing inactive rooms and clearing cleanly
/// on account transitions.
@Observable
@MainActor
final class MountedConversationPool {
    struct ReconciliationResult: Equatable {
        let evicted: [String]
        let needsModelAccess: Bool
    }

    let capacity: Int
    private(set) var account: String?
    private(set) var mountedIDs: [String] = []
    private(set) var accessOrder: [String] = []
    private(set) var activeID: String?

    init(capacity: Int = 4) {
        self.capacity = max(1, capacity)
    }

    @discardableResult
    func syncAccount(_ newAccount: String?) -> [String] {
        guard account != newAccount else { return [] }
        let evicted = mountedIDs
        mountedIDs.removeAll()
        accessOrder.removeAll()
        activeID = nil
        account = newAccount
        return evicted
    }

    @discardableResult
    func remove(_ roomIds: Set<String>) -> [String] {
        guard !roomIds.isEmpty else { return [] }
        let removed = mountedIDs.filter { roomIds.contains($0) }
        guard !removed.isEmpty else { return [] }
        let removedSet = Set(removed)
        mountedIDs.removeAll { removedSet.contains($0) }
        accessOrder.removeAll { removedSet.contains($0) }
        if let activeID, removedSet.contains(activeID) {
            self.activeID = nil
        }
        return removed
    }

    @discardableResult
    func reconcile(
        activeRoomId: String?,
        validRooms: Set<String>,
        staleRooms: Set<String>,
        hasMountedModel: Bool
    ) -> ReconciliationResult {
        let previousActiveID = activeID
        var evicted = remove(staleRooms)
        let activateEvicted = activate(activeRoomId, validRooms: validRooms)
        for id in activateEvicted where !evicted.contains(id) {
            evicted.append(id)
        }
        let isValidActive = activeRoomId.map { validRooms.contains($0) } ?? false
        let needsAccess = isValidActive && (
            previousActiveID != activeRoomId
            || !hasMountedModel
            || (activeRoomId.map { staleRooms.contains($0) } ?? false)
        )
        return ReconciliationResult(evicted: evicted, needsModelAccess: needsAccess)
    }

    @discardableResult
    func activate(_ roomId: String?, validRooms: Set<String>) -> [String] {
        var evicted: [String] = []
        let invalid = mountedIDs.filter { !validRooms.contains($0) }
        if !invalid.isEmpty {
            let invalidSet = Set(invalid)
            mountedIDs.removeAll { invalidSet.contains($0) }
            accessOrder.removeAll { invalidSet.contains($0) }
            evicted.append(contentsOf: invalid)
        }

        guard let roomId, validRooms.contains(roomId) else {
            activeID = nil
            return evicted
        }

        activeID = roomId
        accessOrder.removeAll { $0 == roomId }
        accessOrder.append(roomId)
        if !mountedIDs.contains(roomId) {
            mountedIDs.append(roomId)
        }

        while mountedIDs.count > capacity {
            guard let victim = accessOrder.first(where: { $0 != activeID && mountedIDs.contains($0) }) else {
                break
            }
            mountedIDs.removeAll { $0 == victim }
            accessOrder.removeAll { $0 == victim }
            evicted.append(victim)
        }
        return evicted
    }

    @discardableResult
    func evictInactive() -> [String] {
        let evicted = mountedIDs.filter { $0 != activeID }
        if let activeID, mountedIDs.contains(activeID) {
            mountedIDs = [activeID]
            accessOrder = [activeID]
        } else {
            mountedIDs.removeAll()
            accessOrder.removeAll()
        }
        return evicted
    }

    func priorRoomIDs(excluding: Set<String> = [], limit: Int = 4) -> [String] {
        guard limit > 0 else { return [] }
        var result: [String] = []
        for id in accessOrder.reversed() where !excluding.contains(id) {
            result.append(id)
            if result.count == limit { break }
        }
        return result
    }
}

/// Defers UIKit-originated SwiftUI state updates and drops callbacks that
/// become stale because their controller was deactivated, detached, or
/// reattached to a different owner before delivery.
@MainActor
final class TimelineActivationGate {
    private(set) var isActive = false
    private(set) var ownerToken: UUID?
    private(set) var generation: UInt = 0

    func attach(owner: UUID) {
        ownerToken = owner
        generation &+= 1
    }

    func detach(owner: UUID) {
        guard ownerToken == owner else { return }
        isActive = false
        ownerToken = nil
        generation &+= 1
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        generation &+= 1
    }

    func scheduleIfActive(_ action: @escaping @MainActor () -> Void) {
        guard isActive, let owner = ownerToken else { return }
        let expectedGeneration = generation
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.isActive,
                  self.ownerToken == owner,
                  self.generation == expectedGeneration else { return }
            action()
        }
    }
}
