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

import Foundation
import RelayInterface
import os

private let logger = Logger(subsystem: "RelayKit", category: "SpaceList")

/// Maintains the list of joined spaces and the space-to-room membership graph
/// using the SDK's reactive `SpaceService`.
///
/// ``SpaceListManager`` subscribes to `SpaceService.subscribeToTopLevelJoinedSpaces()`
/// for space list diffs and `SpaceService.subscribeToSpaceFilters()` for the
/// descendant room mapping. The room list manager uses ``spaceDescendants`` to
/// populate each room's `parentSpaceIds`.
@Observable
@MainActor
final class SpaceListManager {
    /// The current list of top-level joined spaces as UI-facing summaries.
    private(set) var spaces: [RelayInterface.RoomSummary] = []

    /// A mapping from space ID to the set of descendant room IDs.
    ///
    /// Built from the SDK's ``SpaceFilter`` data. Top-level spaces (level 0)
    /// contain direct descendants, while level-1 sub-spaces contain all
    /// remaining descendants recursively.
    private(set) var spaceDescendants: [String: Set<String>] = [:]

    // Room snapshots change much more frequently than the Space graph.
    private(set) var parentsByRoom: [String: Set<String>] = [:]

    /// Callback invoked when ``spaceDescendants`` changes.
    ///
    /// The ``MatrixService`` uses this to re-apply `parentSpaceIds` to rooms
    /// whenever the space-to-room mapping is updated.
    var onDescendantsChanged: (() -> Void)?

    /// Internal space room data received from SDK diffs.
    private var spaceRooms: [SpaceRoom] = []

    /// The space filters received from the SDK, used to build ``spaceDescendants``.
    private var spaceFilters: [SpaceFilter] = []

    private var departedSpaces: Set<String> = []

    private var spaceService: SpaceService?
    /// Counts starts and resets, so a start that was overtaken while it waited
    /// leaves nothing behind.
    private var generation = 0
    private var spacesHandle: TaskHandle?
    private var filtersHandle: TaskHandle?
    private var spacesTask: Task<Void, Never>?
    private var filtersTask: Task<Void, Never>?

    /// Starts observing the space service for joined spaces and space filters.
    ///
    /// - Parameter client: The authenticated SDK client proxy.
    func start(client: ClientProxy) async {
        generation &+= 1
        let current = generation
        // A start again (a rebuilt sync) replaces the last one's listeners
        // rather than running beside them.
        spacesTask?.cancel()
        filtersTask?.cancel()
        spacesTask = nil
        filtersTask = nil
        spacesHandle = nil
        filtersHandle = nil
        let service = await client.spaceService()
        guard current == generation else { return }
        spaceService = service

        // Fetch both independent snapshots concurrently. Publish them together.
        async let joined = service.topLevelJoinedSpaces()
        async let filters = service.spaceFilters()
        let (initialSpaces, initialFilters) = await (joined, filters)
        guard !Task.isCancelled, current == generation else { return }
        spaceRooms = initialSpaces
        spaceFilters = initialFilters

        // Build descendants first, then space summaries (which includes sub-spaces
        // extracted from the filter data)
        rebuildSpaceDescendants()

        // Subscribe to joined spaces updates
        let (spacesStream, spacesContinuation) = AsyncStream<[SpaceListUpdate]>.makeStream()
        let spacesListener = SDKListener<[SpaceListUpdate]> { updates in
            spacesContinuation.yield(updates)
        }
        let spacesSubscription = await service.subscribeToTopLevelJoinedSpaces(listener: spacesListener)
        guard current == generation else { return }
        spacesHandle = spacesSubscription

        spacesTask = Task { [weak self] in
            for await updates in spacesStream {
                guard let self, !Task.isCancelled else { break }
                self.applySpaceUpdates(updates)
            }
        }

        // Subscribe to space filter updates
        let (filtersStream, filtersContinuation) = AsyncStream<[SpaceFilterUpdate]>.makeStream()
        let filtersListener = SDKListener<[SpaceFilterUpdate]> { updates in
            filtersContinuation.yield(updates)
        }
        let filtersSubscription = await service.subscribeToSpaceFilters(listener: filtersListener)
        guard current == generation else { return }
        filtersHandle = filtersSubscription

        filtersTask = Task { [weak self] in
            for await updates in filtersStream {
                guard let self, !Task.isCancelled else { break }
                self.applyFilterUpdates(updates)
            }
        }

        logger.info("Started with \(initialSpaces.count) spaces and \(initialFilters.count) filters, \(self.spaceDescendants.count) descendant entries")
    }

    /// Stops all subscriptions and clears state.
    func reset() {
        generation &+= 1
        spacesTask?.cancel()
        spacesTask = nil
        filtersTask?.cancel()
        filtersTask = nil
        spacesHandle = nil
        filtersHandle = nil
        spaceService = nil
        spaceRooms = []
        spaceFilters = []
        departedSpaces = []
        spaces = []
        spaceDescendants = [:]
        parentsByRoom = [:]
    }

    // MARK: - Space List Updates

    private func applySpaceUpdates(_ updates: [SpaceListUpdate]) {
        let operations = updates.map(Self.spaceUpdateToOperation)
        spaceRooms = DiffEngine.applyBatch(operations, to: spaceRooms)
        rebuildSpaceSummaries()
    }

    // MARK: - Space Filter Updates

    private func applyFilterUpdates(_ updates: [SpaceFilterUpdate]) {
        let operations = updates.map(Self.filterUpdateToOperation)
        spaceFilters = DiffEngine.applyBatch(operations, to: spaceFilters)
        rebuildSpaceDescendants()
    }

    // MARK: - SDK-to-DiffOperation Conversion

    private static func spaceUpdateToOperation(_ update: SpaceListUpdate) -> DiffOperation<SpaceRoom> {
        switch update {
        case .append(let values): .append(values)
        case .clear: .clear
        case .pushFront(let value): .pushFront(value)
        case .pushBack(let value): .pushBack(value)
        case .popFront: .popFront
        case .popBack: .popBack
        case .insert(let index, let value): .insert(Int(index), value)
        case .set(let index, let value): .set(Int(index), value)
        case .remove(let index): .remove(Int(index))
        case .truncate(let length): .truncate(Int(length))
        case .reset(let values): .reset(values)
        }
    }

    private static func filterUpdateToOperation(_ update: SpaceFilterUpdate) -> DiffOperation<SpaceFilter> {
        switch update {
        case .append(let values): .append(values)
        case .clear: .clear
        case .pushFront(let value): .pushFront(value)
        case .pushBack(let value): .pushBack(value)
        case .popFront: .popFront
        case .popBack: .popBack
        case .insert(let index, let value): .insert(Int(index), value)
        case .set(let index, let value): .set(Int(index), value)
        case .remove(let index): .remove(Int(index))
        case .truncate(let length): .truncate(Int(length))
        case .reset(let values): .reset(values)
        }
    }

    // MARK: - Rebuild

    /// Converts the SDK `SpaceRoom` list into UI-facing `RoomSummary` objects.
    private func rebuildSpaceSummaries() {
        // Start with top-level spaces from topLevelJoinedSpaces()
        var seen = Set<String>()
        var allSpaces: [RelayInterface.RoomSummary] = []

        for spaceRoom in spaceRooms {
            if seen.insert(spaceRoom.roomId).inserted {
                allSpaces.append(makeSpaceSummary(from: spaceRoom))
            }
        }

        // Add joined sub-spaces from level-1 space filters
        // (topLevelJoinedSpaces() only returns top-level spaces, not nested ones)
        for filter in spaceFilters where filter.level > 0 {
            let spaceRoom = filter.spaceRoom
            guard spaceRoom.state == .joined else { continue }
            if seen.insert(spaceRoom.roomId).inserted {
                allSpaces.append(makeSpaceSummary(from: spaceRoom))
            }
        }

        // Keep SDK positions intact until both streams remove the space.
        let present = Set(spaceRooms.map(\.roomId) + spaceFilters.map { $0.spaceRoom.roomId })
        departedSpaces.formIntersection(present)
        spaces = allSpaces.filter { !departedSpaces.contains($0.id) }
        // Re-apply parentSpaceIds so new spaces get their parent mappings
        onDescendantsChanged?()
    }

    private func makeSpaceSummary(from spaceRoom: SpaceRoom) -> RelayInterface.RoomSummary {
        RelayInterface.RoomSummary(
            id: spaceRoom.roomId,
            name: spaceRoom.displayName,
            avatarURL: spaceRoom.avatarUrl,
            canonicalAlias: spaceRoom.canonicalAlias,
            isSpace: true
        )
    }

    /// Builds the space-ID-to-descendant-room-IDs mapping from space filters.
    ///
    /// The SDK delivers space filters at two levels:
    /// - **Level 0**: Top-level spaces with their direct children (rooms and sub-spaces).
    /// - **Level 1**: Sub-spaces with all their descendants recursively.
    ///
    /// To enable filtering by top-level space, this method merges level-1 descendants
    /// up into their parent top-level space's entry. It does this by checking which
    /// level-1 sub-space IDs appear as direct children (level-0 descendants) of each
    /// top-level space.
    private func rebuildSpaceDescendants() {
        // Separate filters by level
        var topLevel: [String: Set<String>] = [:]     // level 0: spaceId -> direct child IDs
        var subLevel: [String: Set<String>] = [:]     // level 1: subSpaceId -> recursive descendant IDs

        for filter in spaceFilters {
            let spaceId = filter.spaceRoom.roomId
            let descendantSet = Set(filter.descendants)
            if filter.level == 0 {
                topLevel[spaceId, default: []].formUnion(descendantSet)
            } else {
                subLevel[spaceId, default: []].formUnion(descendantSet)
            }
        }

        // For each top-level space, merge in descendants from any sub-spaces
        // that appear as its direct children.
        var merged: [String: Set<String>] = [:]
        for (spaceId, directChildren) in topLevel {
            var allDescendants = directChildren
            for childId in directChildren {
                if let subDescendants = subLevel[childId] {
                    allDescendants.formUnion(subDescendants)
                }
            }
            merged[spaceId] = allDescendants
        }

        // Add each sub-space as its own entry so rooms can be filtered by
        // sub-space ID (when a sub-space is selected in the rail).
        for (subSpaceId, descendants) in subLevel {
            merged[subSpaceId, default: []].formUnion(descendants)
        }

        merged = merged.filter { !departedSpaces.contains($0.key) }
        for spaceId in merged.keys {
            merged[spaceId]?.subtract(departedSpaces)
        }

        if spaceDescendants != merged {
            parentsByRoom = Self.parentIndex(for: merged)
            spaceDescendants = merged
        }
        logger.debug("rebuildSpaceDescendants: \(topLevel.count) top-level, \(subLevel.count) sub-level, \(merged.count) merged entries")

        // Rebuild the full space list since sub-spaces come from filter data
        rebuildSpaceSummaries()
    }

    nonisolated static func parentIndex(for descendants: [String: Set<String>]) -> [String: Set<String>] {
        var parents: [String: Set<String>] = [:]
        for (space, children) in descendants {
            for child in children { parents[child, default: []].insert(space) }
        }
        return parents
    }

    /// Eagerly removes spaces from the list after a leave operation.
    ///
    /// The SDK will eventually deliver a diff that removes these spaces, but
    /// calling this immediately after leaving avoids a visible delay.
    func removeSpaces(ids: Set<String>) {
        departedSpaces.formUnion(ids)
        rebuildSpaceDescendants()
    }
}
