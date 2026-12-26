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
import RelayInterface
import Testing
@testable import Metrix

@MainActor
struct TimelinePrefetchAndPositionTests {
    private func snapshot(
        distanceToTop: CGFloat = 4_000,
        viewportHeight: CGFloat = 800,
        topVisibleRowIndex: Int? = 80,
        rowCount: Int = 120,
        hasReachedStart: Bool = false,
        isLive: Bool = true,
        isNearBottom: Bool = false
    ) -> TimelineHistoryPrefetcher.ViewportSnapshot {
        .init(
            distanceToTop: distanceToTop,
            viewportHeight: viewportHeight,
            topVisibleRowIndex: topVisibleRowIndex,
            rowCount: rowCount,
            hasReachedStart: hasReachedStart,
            isLive: isLive,
            isNearBottom: isNearBottom
        )
    }

    @Test func prefetcherTriggersNearViewportAndRespectsBounds() async {
        let prefetcher = TimelineHistoryPrefetcher()
        prefetcher.configure(account: "@me:test", roomId: "!r1:test", active: true)
        #expect(!prefetcher.shouldPrefetch(snapshot()))
        #expect(prefetcher.shouldPrefetch(snapshot(distanceToTop: 1_200)))
        #expect(prefetcher.shouldPrefetch(snapshot(topVisibleRowIndex: 20)))
        #expect(prefetcher.shouldPrefetch(snapshot(rowCount: 30)))

        var count = 50
        var oldest = "$50"
        var fetches = 0
        let first = prefetcher.requestIfNeeded(
            snapshot: snapshot(distanceToTop: 500, rowCount: count),
            focus: .live,
            currentState: { (count, oldest, false) },
            fetch: {
                fetches += 1
                count += 20
                oldest = "$30"
            }
        )
        #expect(first)
        // Duplicate while in flight is rejected.
        let duplicate = prefetcher.requestIfNeeded(
            snapshot: snapshot(distanceToTop: 500, rowCount: count),
            focus: .live,
            currentState: { (count, oldest, false) },
            fetch: { fetches += 1 }
        )
        #expect(!duplicate)
        await Task.yield()
        await Task.yield()
        #expect(fetches == 1)

        // Second page within burst succeeds.
        let second = prefetcher.requestIfNeeded(
            snapshot: snapshot(distanceToTop: 500, rowCount: count),
            focus: .live,
            currentState: { (count, oldest, false) },
            fetch: {
                fetches += 1
                count += 20
                oldest = "$10"
            }
        )
        #expect(second)
        await Task.yield()
        await Task.yield()
        #expect(fetches == 2)

        // Third request succeeds; fourth request in same burst is bounded until user scrolls.
        let third = prefetcher.requestIfNeeded(
            snapshot: snapshot(distanceToTop: 500, rowCount: count),
            focus: .live,
            currentState: { (count, oldest, false) },
            fetch: { fetches += 1 }
        )
        #expect(third)
        await Task.yield()
        await Task.yield()
        #expect(fetches == 3)
        #expect(!prefetcher.shouldPrefetch(snapshot(distanceToTop: 500, rowCount: count)))
        prefetcher.noteUserScroll()
        #expect(prefetcher.shouldPrefetch(snapshot(distanceToTop: 500, rowCount: count)))
    }

    @Test func prefetcherDistinguishesNoProgressPauseFromTrueStartAndRecovers() async {
        let prefetcher = TimelineHistoryPrefetcher()
        prefetcher.configure(account: "@a:test", roomId: "!r1:test", focus: .live, active: false)
        #expect(!prefetcher.shouldPrefetch(snapshot(distanceToTop: 100)))

        prefetcher.configure(account: "@a:test", roomId: "!r1:test", focus: .live, active: true)
        var reached = false
        let req = prefetcher.requestIfNeeded(
            snapshot: snapshot(distanceToTop: 100),
            focus: .live,
            currentState: { (50, "$1", reached) },
            fetch: { reached = true }
        )
        #expect(req)
        await Task.yield()
        await Task.yield()
        #expect(prefetcher.hasReachedStart)
        #expect(prefetcher.isExhausted)
        #expect(!prefetcher.isPausedForNoProgress)
        #expect(!prefetcher.shouldPrefetch(snapshot(distanceToTop: 100)))

        // User scroll or connectivity restore must not clear true SDK start.
        prefetcher.noteUserScroll()
        prefetcher.noteConnectivityRestored()
        #expect(prefetcher.hasReachedStart)
        #expect(!prefetcher.shouldPrefetch(snapshot(distanceToTop: 100)))

        // Re-activation preserves true SDK start as well.
        prefetcher.configure(account: "@a:test", roomId: "!r1:test", focus: .live, active: false)
        prefetcher.configure(account: "@a:test", roomId: "!r1:test", focus: .live, active: true)
        #expect(prefetcher.hasReachedStart)

        // Focus change resets start/pause state for the focused timeline.
        prefetcher.configure(account: "@a:test", roomId: "!r1:test", focus: .focusedOnEvent("$42"), active: true)
        #expect(!prefetcher.hasReachedStart)
        #expect(!prefetcher.isPausedForNoProgress)

        // Account transition resets exhaustion state for the new account.
        prefetcher.configure(account: "@b:test", roomId: "!r1:test", focus: .live, active: true)
        #expect(!prefetcher.isExhausted)
        #expect(prefetcher.shouldPrefetch(snapshot(distanceToTop: 100)))

        // Repeated no-progress pauses auto-prefetch WITHOUT marking true SDK start.
        for _ in 0..<TimelineHistoryPrefetcher.maxNoProgress {
            let started = prefetcher.requestIfNeeded(
                snapshot: snapshot(distanceToTop: 100),
                focus: .live,
                currentState: { (50, "$1", false) },
                fetch: {}
            )
            #expect(started)
            await Task.yield()
            await Task.yield()
        }
        #expect(prefetcher.isPausedForNoProgress)
        #expect(!prefetcher.hasReachedStart)
        #expect(!prefetcher.isExhausted)
        #expect(!prefetcher.shouldPrefetch(snapshot(distanceToTop: 100)))

        // Connectivity restore clears the temporary no-progress pause.
        prefetcher.noteConnectivityRestored()
        #expect(!prefetcher.isPausedForNoProgress)
        #expect(prefetcher.shouldPrefetch(snapshot(distanceToTop: 100)))

        // Pause again, then verify user scroll clears it.
        for _ in 0..<TimelineHistoryPrefetcher.maxNoProgress {
            _ = prefetcher.requestIfNeeded(
                snapshot: snapshot(distanceToTop: 100),
                focus: .live,
                currentState: { (50, "$1", false) },
                fetch: {}
            )
            await Task.yield()
            await Task.yield()
        }
        #expect(prefetcher.isPausedForNoProgress)
        prefetcher.noteUserScroll()
        #expect(!prefetcher.isPausedForNoProgress)

        // Pause again, then verify re-activation clears pause when start not reached.
        for _ in 0..<TimelineHistoryPrefetcher.maxNoProgress {
            _ = prefetcher.requestIfNeeded(
                snapshot: snapshot(distanceToTop: 100),
                focus: .live,
                currentState: { (50, "$1", false) },
                fetch: {}
            )
            await Task.yield()
            await Task.yield()
        }
        #expect(prefetcher.isPausedForNoProgress)
        prefetcher.configure(account: "@b:test", roomId: "!r1:test", focus: .live, active: false)
        prefetcher.configure(account: "@b:test", roomId: "!r1:test", focus: .live, active: true)
        #expect(!prefetcher.isPausedForNoProgress)

        // Manual pagination runs one bounded attempt even when paused, and
        // re-pauses after no-progress until next explicit trigger.
        for _ in 0..<TimelineHistoryPrefetcher.maxNoProgress {
            _ = prefetcher.requestIfNeeded(
                snapshot: snapshot(distanceToTop: 100),
                focus: .live,
                currentState: { (50, "$1", false) },
                fetch: {}
            )
            await Task.yield()
            await Task.yield()
        }
        #expect(prefetcher.isPausedForNoProgress)
        var manualCalls = 0
        let manualStarted = prefetcher.requestManualPagination(
            focus: .live,
            currentState: { (50, "$1", false) },
            fetch: { manualCalls += 1 }
        )
        #expect(manualStarted)
        await Task.yield()
        await Task.yield()
        #expect(manualCalls == 1)
        #expect(prefetcher.isPausedForNoProgress)
        #expect(!prefetcher.hasReachedStart)

        // Manual pagination stops permanently when SDK reports start reached.
        reached = false
        let manualToStart = prefetcher.requestManualPagination(
            focus: .live,
            currentState: { (50, "$1", reached) },
            fetch: { manualCalls += 1; reached = true }
        )
        #expect(manualToStart)
        await Task.yield()
        await Task.yield()
        #expect(prefetcher.hasReachedStart)
        #expect(!prefetcher.isPausedForNoProgress)
        let manualAfterStart = prefetcher.requestManualPagination(
            focus: .live,
            currentState: { (50, "$1", true) },
            fetch: { manualCalls += 1 }
        )
        #expect(!manualAfterStart)
        #expect(manualCalls == 2)
    }

    @Test func conversationPrefetchPlannerOrdersDedupesAndCaps() {
        let result = ConversationPrefetchPlanner.candidates(
            visibleInOrder: ["active", "v1", "v2", "v1", "invalid"],
            priorRooms: ["p1", "v2", "exhausted", "p2", "p3"],
            validRooms: ["active", "v1", "v2", "p1", "p2", "p3", "exhausted"],
            activeRoomId: "active",
            exhausted: ["exhausted"],
            limit: 4
        )
        #expect(result == ["v1", "v2", "p1", "p2"])
        #expect(ConversationPrefetchPlanner.candidates(
            visibleInOrder: ["v1"],
            priorRooms: [],
            validRooms: ["v1"],
            activeRoomId: nil,
            limit: 0
        ).isEmpty)
    }

    @Test func preloadRulesRespectPriorityMembershipAndDeviceLimit() {
        func planned(_ rule: ConversationPreloadRule, _ limit: Int = 3) -> [String] {
            ConversationPrefetchPlanner.candidates(
                visibleInOrder: ["active", "visible", "shared", "another", "last"],
                priorRooms: ["left", "recent", "active", "shared", "recent"],
                validRooms: ["active", "recent", "shared", "visible", "another", "last"],
                activeRoomId: "active", limit: limit, rule: rule
            )
        }
        #expect(planned(.off).isEmpty)
        #expect(planned(.recent) == ["recent", "shared"])
        #expect(planned(.recentThenVisible) == ["recent", "shared", "visible"])
        #expect(planned(.visibleFirst) == ["visible", "shared", "another"])
        #expect(planned(.recent, 1) == ["recent"])
        #expect(planned(.recentThenVisible, 100) == ["recent", "shared", "visible", "another"])
        #expect(planned(.recent, -1).isEmpty)
    }

    @Test func recentPreloadsAreScopedToTheAccountAndSurviveReopening() throws {
        let suite = "ConversationPreloadTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        RecentRooms.note("a", account: "first", defaults: defaults)
        RecentRooms.note("other", account: "second", defaults: defaults)
        RecentRooms.note("b", account: "first", defaults: defaults)
        RecentRooms.note("a", account: "first", defaults: defaults)
        RecentRooms.note("a", account: "first", defaults: defaults)
        let reopened = try #require(UserDefaults(suiteName: suite))
        #expect(RecentRooms.ids(account: "first", defaults: reopened) == ["a", "b"])
        #expect(RecentRooms.ids(account: "second", defaults: reopened) == ["other"])
        #expect(RecentRooms.ids(account: nil, defaults: reopened).isEmpty)
        RecentRooms.forget(account: "first", defaults: reopened)
        #expect(RecentRooms.ids(account: "first", defaults: reopened).isEmpty)
        #expect(RecentRooms.ids(account: "second", defaults: reopened) == ["other"])
    }

    @Test func scrollingStopsVisiblePreparationWithoutDroppingRecents() {
        let list = VisibleConversations()
        list.order = ["z", "a", "b"]
        let first = UUID()
        list.update(first, roomID: "z")
        list.update(UUID(), roomID: "a")
        list.update(UUID(), roomID: "a")
        #expect(list.candidates == ["z", "a"])
        list.scrolling = true
        #expect(list.candidates.isEmpty)
        let ids = ConversationPrefetchPlanner.candidates(
            visibleInOrder: list.candidates, priorRooms: ["r"], validRooms: ["r", "a", "z"],
            activeRoomId: nil, rule: .recentThenVisible
        )
        #expect(ids == ["r"])
        list.update(first, roomID: nil)
        list.scrolling = false
        #expect(list.candidates == ["a"])
    }

    @Test func mountedConversationPoolRespectsCapacityOrderAndAccountReset() {
        let pool = MountedConversationPool(capacity: 3)
        #expect(pool.syncAccount("@a:test").isEmpty)

        let valid: Set<String> = ["r1", "r2", "r3", "r4", "r5"]
        #expect(pool.activate("r1", validRooms: valid).isEmpty)
        #expect(pool.activate("r2", validRooms: valid).isEmpty)
        #expect(pool.activate("r3", validRooms: valid).isEmpty)
        #expect(pool.mountedIDs == ["r1", "r2", "r3"])

        // Touching r1 makes r2 the least recently used.
        #expect(pool.activate("r1", validRooms: valid).isEmpty)
        let evicted = pool.activate("r4", validRooms: valid)
        #expect(evicted == ["r2"])
        #expect(pool.mountedIDs == ["r1", "r3", "r4"])
        #expect(pool.priorRoomIDs(excluding: ["r4"], limit: 3) == ["r1", "r3"])

        // Closing detail (nil) keeps valid rooms mounted and paused.
        #expect(pool.activate(nil, validRooms: valid).isEmpty)
        #expect(pool.activeID == nil)
        #expect(pool.mountedIDs == ["r1", "r3", "r4"])

        // Pruning removed rooms drops them cleanly.
        #expect(pool.activate("r1", validRooms: ["r1", "r4"]) == ["r3"])
        #expect(pool.mountedIDs == ["r1", "r4"])

        // Account switch evicts everything.
        #expect(Set(pool.syncAccount("@b:test")) == ["r1", "r4"])
        #expect(pool.mountedIDs.isEmpty)
        #expect(pool.activeID == nil)
    }

    @Test func mountedConversationPoolReconcilesRevisitsAndExternalEviction() {
        let pool = MountedConversationPool(capacity: 3)
        _ = pool.syncAccount("@a:test")
        let valid: Set<String> = ["r1", "r2", "r3", "r4"]

        let open1 = pool.reconcile(activeRoomId: "r1", validRooms: valid, staleRooms: [], hasMountedModel: false)
        #expect(open1 == .init(evicted: [], needsModelAccess: true))
        _ = pool.reconcile(activeRoomId: "r2", validRooms: valid, staleRooms: [], hasMountedModel: false)
        _ = pool.reconcile(activeRoomId: "r3", validRooms: valid, staleRooms: [], hasMountedModel: false)

        // Revisiting mounted r1 requires model access (to touch LRU/resubscribe) and moves r1 to MRU.
        let revisit = pool.reconcile(activeRoomId: "r1", validRooms: valid, staleRooms: [], hasMountedModel: true)
        #expect(revisit == .init(evicted: [], needsModelAccess: true))
        let open4 = pool.reconcile(activeRoomId: "r4", validRooms: valid, staleRooms: [], hasMountedModel: false)
        #expect(open4 == .init(evicted: ["r2"], needsModelAccess: true))
        #expect(pool.mountedIDs == ["r1", "r3", "r4"])

        // External eviction of active r4 and inactive r3 drops both and demands fresh model access for r4.
        let external = pool.reconcile(activeRoomId: "r4", validRooms: valid, staleRooms: ["r3", "r4"], hasMountedModel: true)
        #expect(Set(external.evicted) == ["r3", "r4"])
        #expect(external.needsModelAccess)
        #expect(pool.mountedIDs == ["r1", "r4"])

        // Combined flow (activeRoomId nil) keeps surviving rooms and prunes stale ones.
        let combined = pool.reconcile(activeRoomId: nil, validRooms: valid, staleRooms: ["r1"], hasMountedModel: false)
        #expect(combined == .init(evicted: ["r1"], needsModelAccess: false))
        #expect(pool.mountedIDs == ["r4"])

        // MountedTimelineIdentity differentiates a replacement VM for the same room.
        final class DummyModel {}
        let firstModel = DummyModel()
        let secondModel = DummyModel()
        let id1 = MountedTimelineIdentity(roomId: "r4", modelID: ObjectIdentifier(firstModel))
        let id2 = MountedTimelineIdentity(roomId: "r4", modelID: ObjectIdentifier(secondModel))
        #expect(id1 != id2)
        #expect(id1 == MountedTimelineIdentity(roomId: "r4", modelID: ObjectIdentifier(firstModel)))
    }

    @Test func scrollAnchorInitialPlanHandlesFullyReadFallbackAndUserScroll() {
        let now = Date.now
        let msg = TimelineMessage(id: "$10", senderID: "@a:test", body: "hi", timestamp: now, isOutgoing: false)
        let savedMid = ScrollAnchor(eventId: "$10", isNearBottom: false, updated: now, offset: 18, fallbackEventIds: ["$10", "$11"])
        let savedBottom = ScrollAnchor(eventId: "$10", isNearBottom: true, updated: now)

        #expect(ScrollAnchor.resolveInitialPlan(saved: nil, messages: [msg], userHasScrolled: false) == .fullyReadFallback)
        #expect(ScrollAnchor.resolveInitialPlan(saved: savedBottom, messages: [msg], userHasScrolled: false) == .none)
        #expect(ScrollAnchor.resolveInitialPlan(saved: savedMid, messages: [msg], userHasScrolled: false)
                == .saved(primaryEventId: "$10", offset: 18, fallbackEventIds: ["$11"]))
        #expect(ScrollAnchor.resolveInitialPlan(saved: nil, messages: [msg], userHasScrolled: true) == .none)
        #expect(ScrollAnchor.resolveInitialPlan(saved: savedMid, messages: [msg], userHasScrolled: true) == .none)
    }

    @Test func activationGateDefersAndDropsStaleCallbacks() async {
        let gate = TimelineActivationGate()
        let ownerA = UUID()
        let ownerB = UUID()
        var fired = 0

        gate.attach(owner: ownerA)
        gate.setActive(true)
        gate.scheduleIfActive { fired += 1 }
        // Must NOT fire synchronously.
        #expect(fired == 0)

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(fired == 1)

        // Deactivation before delivery drops the callback.
        gate.scheduleIfActive { fired += 1 }
        gate.setActive(false)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(fired == 1)

        // Detach before delivery drops the callback.
        gate.setActive(true)
        gate.scheduleIfActive { fired += 1 }
        gate.detach(owner: ownerA)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(fired == 1)

        // Reattaching to a different owner invalidates pending callbacks.
        gate.attach(owner: ownerA)
        gate.setActive(true)
        gate.scheduleIfActive { fired += 1 }
        gate.attach(owner: ownerB)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(fired == 1)
    }

    @Test func scrollAnchorResolveAndFallbackSelection() {
        let now = Date.now
        let cached = ScrollAnchor(eventId: "$10", isNearBottom: false, updated: now, offset: 42, fallbackEventIds: ["$11", "$12"])
        let olderArchived = ScrollAnchor(eventId: "$9", isNearBottom: false, updated: now.addingTimeInterval(-10))
        #expect(ScrollAnchor.resolve(cached: cached, archived: olderArchived) == cached)

        let newerSameEvent = ScrollAnchor(eventId: "$10", isNearBottom: false, updated: now.addingTimeInterval(10))
        let merged = ScrollAnchor.resolve(cached: cached, archived: newerSameEvent)
        #expect(merged?.offset == 42)
        #expect(merged?.fallbackEventIds == ["$11", "$12"])

        let bottomAnchor = ScrollAnchor(eventId: "$99", isNearBottom: true, updated: now)
        #expect(bottomAnchor.resolvedTarget(in: []) == nil)

        let msg12 = TimelineMessage(id: "$12", senderID: "@a:test", body: "fallback", timestamp: now, isOutgoing: false)
        let msg10 = TimelineMessage(id: "$10", senderID: "@a:test", body: "primary", timestamp: now, isOutgoing: false)
        let resolvedFallback = cached.resolvedTarget(in: [msg12])
        #expect(resolvedFallback?.eventId == "$12")
        #expect(resolvedFallback?.offset == nil)

        let resolvedPrimary = cached.resolvedTarget(in: [msg10, msg12])
        #expect(resolvedPrimary?.eventId == "$10")
        #expect(resolvedPrimary?.offset == 42)

        let unresolved = cached.resolvedTarget(in: [])
        #expect(unresolved?.eventId == "$10")
        #expect(unresolved?.offset == 42)

        let store = ScrollAnchorStore()
        store.save(account: "@a:test", roomId: "!r1:test", anchor: cached)
        store.save(account: "@b:test", roomId: "!r1:test", anchor: bottomAnchor)
        store.removeAccount("@a:test")
        #expect(store.anchor(account: "@a:test", roomId: "!r1:test") == nil)
        #expect(store.anchor(account: "@b:test", roomId: "!r1:test") == bottomAnchor)
        store.removeAll()
        #expect(store.anchor(account: "@b:test", roomId: "!r1:test") == nil)
    }

    @Test func inAppMessageRedactionFlagTracksPreviewLimit() {
        let original = InAppMessage(
            roomId: "!r1:test",
            title: "Alice",
            body: "Secret message",
            pictureName: "Alice",
            isMention: false
        )
        #expect(!original.isContentRedacted)
        #expect(!original.limited(to: .nameAndMessage).isContentRedacted)
        #expect(original.limited(to: .nameOnly).isContentRedacted)
        #expect(original.limited(to: .nothing).isContentRedacted)
        #expect(original.limited(to: .nameOnly).body == "New message")
    }
}
