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

import CryptoKit
import Foundation

/// Fetches the history of the rooms, a little at a time, so that what the
/// SDK keeps, and its search index, reach back further than what was opened.
///
/// A room with new messages is visited first, which also fills a gap the
/// sync left when more came than it brings. The rest are visited in their
/// list's order, newest activity first, again every few minutes, until each
/// reaches its start. With ``fetchesFaster`` on, while the app is open, it
/// fetches several rooms at once and more of each.
@Observable
@MainActor
public final class HistoryFetcher {
    /// Status for the settings: what is fetched, and what is left.
    public struct Progress: Equatable, Sendable {
        public var rooms = 0
        public var roomsComplete = 0
        public var roomsDeferred = 0
        public var eventsFetched = 0
        public var current: String?
        public fileprivate(set) var currentRoomID: String?
        public var lastPass: Date?
        public var roomsRemaining: Int { max(0, rooms - roomsComplete) }
        public fileprivate(set) var inventoryVerified = false
        public fileprivate(set) var serverInventoryUnavailable = false
        fileprivate var serverInventoryVerified = false
        public var isComplete: Bool {
            inventoryVerified && roomsRemaining == 0 && (rooms > 0 || serverInventoryVerified)
        }
    }

    public private(set) var progress = Progress()
    @ObservationIgnored private var visiting: [Room] = []
    public private(set) var isRunning = false
    public private(set) var isPaused = false
    public private(set) var needsFullFetch = false
    @ObservationIgnored private var coveredInventory = Set<String>()
    @ObservationIgnored private var coveredLeft = Set<String>()
    @ObservationIgnored private var revisitLast = Set<String>()

    public static let fasterKey = "history.fetchFaster"
    /// More rooms at once, and more of each, while the app is open.
    public var fetchesFaster = UserDefaults.standard.bool(forKey: HistoryFetcher.fasterKey) {
        didSet {
            UserDefaults.standard.set(fetchesFaster, forKey: Self.fasterKey)
            wake()
        }
    }
    /// Set by the app: whether it is in front. Fetching faster holds only
    /// then; on iOS, fetching at all, as the store is paused behind it.
    public var isForeground = true {
        didSet {
            guard isForeground != oldValue else { return }
            #if os(iOS)
            if isForeground { resume() } else if !isBoosted { pause() }
            #else
            if isForeground { wake() }
            #endif
        }
    }

    /// Set by the service: Low Data Mode, or a hot device. Nothing is fetched
    /// by itself then, and nothing wakes to look; a fetch asked for goes on.
    public internal(set) var isHeld = false {
        didSet {
            guard isHeld != oldValue, !isBoosted else { return }
            if isHeld { return pause() }
            #if os(iOS)
            guard isForeground else { return }
            #endif
            resume()
        }
    }

    /// Set while iOS gives the app time in the background to fetch: it then
    /// fetches as when open, and faster.
    public private(set) var isBoosted = false
    /// Boosted fetches under way: two background tasks may overlap.
    @ObservationIgnored private var boosts = 0

    /// How long one room's fetch may take: one the server never answers must
    /// not hold up every room after it.
    static let visitDeadline: Duration = .seconds(90)
    /// Consecutive failures before a room waits for the next timed retry.
    static let mostFailures = 3
    /// Rooms that failed, and how often in a row.
    @ObservationIgnored private var failures: [String: Int] = [:]
    @ObservationIgnored private var retryAfter: [String: ContinuousClock.Instant] = [:]
    /// Since when rooms with progress are not in the list.
    @ObservationIgnored private var absentSince: [String: ContinuousClock.Instant] = [:]
    static let settling: Duration = .seconds(300)
    /// The same for visits after new activity.
    @ObservationIgnored private var freshFailures: [String: Int] = [:]
    /// Rooms whose fetch, given up on, still runs in the SDK: none is
    /// started over it.
    @ObservationIgnored private var lastPage: [String: ContinuousClock.Instant] = [:]
    func notePage(in room: String) {
        if inFlight[room] != nil && !Task.isCancelled { lastPage[room] = .now }
    }

    @ObservationIgnored private var inFlight: [String: UUID] = [:]
    @ObservationIgnored private(set) var verifiedRooms = Set<String>()

    func coversVerifiedRooms(_ scanned: Set<String>) -> Bool {
        progress.isComplete && verifiedRooms.count == progress.rooms && verifiedRooms.isSubset(of: scanned)
    }

    /// Rooms of the current account whose start was reached.
    @ObservationIgnored private var complete: Set<String> = []
    @ObservationIgnored private var account: String?
    @ObservationIgnored private var accountGeneration = UUID()
    /// Rooms with new activity, and when they last had it.
    @ObservationIgnored private var active: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var lastSaveTime = ContinuousClock.now
    /// What was last written: nothing is written while nothing changed.
    @ObservationIgnored private var lastWritten: Stored?
    @ObservationIgnored private var passRequested = false
    @ObservationIgnored private var recheckCompletedRooms = false
    @ObservationIgnored private var inventoryRequestID: UUID?
    @ObservationIgnored private var verifyServerInventoryAtCompletion = false
    @ObservationIgnored private var nextInventoryRetry: ContinuousClock.Instant?
    @ObservationIgnored private var requiredJoinedRoomIDs: Set<String> = []
    /// Which loop is current: a stopped one, still finishing a fetch, must
    /// not write into the next account's progress.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var nap: CheckedContinuation<Void, Never>?

    struct Room {
        let id: String
        let name: String
    }

    @ObservationIgnored private let rooms: @MainActor () -> [Room]
    @ObservationIgnored private let joinedRoomIDs: (@MainActor () async -> Set<String>?)?
    @ObservationIgnored private let retryInterval: Duration
    @ObservationIgnored private let canFetch: @MainActor () -> Bool
    @ObservationIgnored private let paginate: @MainActor (String, Int) async -> Bool?
    /// How far back each room has been fetched, in events.
    @ObservationIgnored private var depth: [String: Int] = [:]

    /// How often the rooms are gone through again.
    static let passInterval: Duration = .seconds(600)
    /// Older versions counted rooms at this depth as complete, even with more history.
    private static let legacyDepthLimit = 5_000

    /// - Parameter paginate: Fetches a room's history back to the given number
    ///   of events: true once its start is reached, nil when it cannot be had.
    ///   What was fetched before comes from what the SDK keeps.
    init(
        rooms: @escaping @MainActor () -> [Room],
        retryInterval: Duration = HistoryFetcher.passInterval,
        joinedRoomIDs: (@MainActor () async -> Set<String>?)? = nil,
        canFetch: @escaping @MainActor () -> Bool,
        paginate: @escaping @MainActor (String, Int) async -> Bool?
    ) {
        self.rooms = rooms
        self.joinedRoomIDs = joinedRoomIDs
        self.retryInterval = retryInterval
        self.canFetch = canFetch
        self.paginate = paginate
    }

    /// Starts for the signed-in account, or stops when there is none.
    func begin(account: String?) {
        // The same account again, as when its client is rebuilt: its progress
        // so far is kept, and fetching goes on if it may.
        if let account, account == self.account {
            #if os(iOS)
            guard isForeground else { return }
            #endif
            resume()
            return
        }
        stop()
        self.account = account
        guard let account else { return }
        let stored = Self.stored(for: account)
        lastWritten = stored
        isPaused = stored.paused == true
        needsFullFetch = stored.fullFetchComplete != true || stored.coveredInventory == nil
        coveredInventory = Set(stored.coveredInventory ?? [])
        coveredLeft = Set(stored.coveredLeft ?? [])
        complete = Set(stored.complete.filter {
            stored.checkedRoomStart == true || (stored.depth[$0] ?? 0) < Self.legacyDepthLimit
        })
        depth = stored.depth
        progress = Progress()
        #if os(iOS)
        guard isForeground else { return }
        #endif
        resume()
    }

    func stop() {
        accountGeneration = UUID()
        checkpointID = nil
        inFlight.removeAll()
        lastPage.removeAll()
        verifiedRooms.removeAll()
        coveredInventory.removeAll()
        coveredLeft.removeAll()
        revisitLast.removeAll()
        isPaused = false
        needsFullFetch = false
        pause()
        account = nil
        active = [:]
        failures = [:]
        retryAfter = [:]
        freshFailures = [:]
        absentSince = [:]
        recheckCompletedRooms = false
        inventoryRequestID = nil
        verifyServerInventoryAtCompletion = false
        nextInventoryRetry = nil
        requiredJoinedRoomIDs = []
    }

    /// Clears markers when the timeline cache is discarded.
    func resetProgress() {
        let previousAccount = account
        stop()
        complete = []
        depth = [:]
        progress = Progress()
        lastWritten = nil
        passRequested = true
        if let previousAccount { Self.forget(account: previousAccount) }
    }

    /// Fetches until `deadline`, every room left is done, or the caller is
    /// cancelled, as in time iOS gave the app in the background. `report`
    /// hears of the progress about once a second. One nobody asked for ends
    /// while fetching is held.
    public func fetchBoosted(
        until deadline: ContinuousClock.Instant, unasked: Bool = false, report: (Progress) -> Void = { _ in }
    ) async {
        guard !isPaused, !(unasked && isHeld), let boostedAccount = account else { return }
        let boostedGeneration = accountGeneration
        boosts += 1
        isBoosted = true
        defer {
            boosts -= 1
            if boosts == 0 {
                isBoosted = false
                if accountGeneration == boostedGeneration { persist() }
                #if os(iOS)
                if accountGeneration == boostedGeneration, !isForeground { pause() }
                #endif
                if accountGeneration == boostedGeneration, isHeld { pause() }
            }
        }
        resume()
        retryDeferredRooms()
        let started = ContinuousClock.now
        while !Task.isCancelled, !isPaused, !(unasked && isHeld), account == boostedAccount, accountGeneration == boostedGeneration, ContinuousClock.now < deadline {
            report(progress)
            if progress.isComplete { break }
            if (!recheckCompletedRooms
                && (progress.roomsDeferred > 0 || progress.serverInventoryUnavailable)
                && progress.roomsRemaining == progress.roomsDeferred) {
                // Rooms still busy are caught up later, not waited for long.
                if active.isEmpty || ContinuousClock.now - started > .seconds(60) { break }
            } else if progress.rooms == 0, ContinuousClock.now - started > .seconds(20) {
                break  // Nothing to fetch from.
            }
            try? await Task.sleep(for: .seconds(1))
        }
        if account == boostedAccount, accountGeneration == boostedGeneration, !Task.isCancelled { report(progress) }
    }

    /// Stops fetching, a fetch under way included, and keeps the account.
    private func pause() {
        generation &+= 1
        loop?.cancel()
        loop = nil
        wake()
        isRunning = false
        visiting.removeAll()
        progress.current = nil
        progress.currentRoomID = nil
    }

    private func resume() {
        guard !isPaused, !isHeld || isBoosted, account != nil, loop == nil else { return }
        generation &+= 1
        let current = generation
        loop = Task { [weak self] in await self?.run(generation: current) }
    }

    /// Stops fetching immediately before encrypted stores are paused.
    func pauseForSuspension() {
        pause()
    }

    /// Only an explicit restart clears a user pause.
    public func pauseManualFetch() {
        guard account != nil else { return }
        isPaused = true
        needsFullFetch = true
        pause()
        persist()
    }

    func noteJoinedInventory(_ ids: Set<String>) {
        noteInventory(ids, joinedOnly: true)
    }

    private func noteInventory(_ ids: Set<String>, joinedOnly: Bool) {
        guard account != nil, !needsFullFetch,
              !ids.isSubset(of: coveredInventory) || (joinedOnly && !ids.isDisjoint(with: coveredLeft)) else { return }
        needsFullFetch = true
        persist()
    }

    func recordFullFetch(success: Bool, joined: Set<String>? = nil) {
        guard account != nil else { return }
        needsFullFetch = !success || isPaused || !progress.isComplete
        if !needsFullFetch {
            coveredInventory = verifiedRooms
            coveredLeft = joined.map { verifiedRooms.subtracting($0) } ?? []
        }
        persist()
    }

    public func fetchNow() {
        guard account != nil else { return }
        isPaused = false
        recheckCompletedRooms = true
        inventoryRequestID = joinedRoomIDs == nil ? nil : UUID()
        verifyServerInventoryAtCompletion = joinedRoomIDs != nil
        nextInventoryRetry = nil
        progress.inventoryVerified = false
        progress.serverInventoryVerified = false
        progress.serverInventoryUnavailable = false
        resume()
        retryDeferredRooms()
    }

    private func retryDeferredRooms() {
        failures = [:]
        retryAfter = [:]
        refreshCounts(Set(rooms().map(\.id)).union(requiredJoinedRoomIDs))
        requestPass()
    }

    func requestPass() {
        passRequested = true
        wake()
    }

    /// A room with new activity: visited once it has been quiet a while, so
    /// a gap the sync left in it is filled, without asking the server for
    /// history while its messages are still coming in.
    func noteActivity(in roomId: String) {
        // Kept while paused too, for when fetching goes on.
        guard account != nil else { return }
        active[roomId] = .now
    }

    /// How long a room is left quiet before its gap is looked at.
    static let quietBeforeVisit: Duration = .seconds(30)

    /// A room that had new activity and has since been quiet.
    private func quietRoom() -> String? {
        let settled = ContinuousClock.now - Self.quietBeforeVisit
        guard let room = active.first(where: { $0.value <= settled })?.key else { return nil }
        active[room] = nil
        return room
    }

    // MARK: - Storage

    /// What is kept of an account's progress: in a file of its own, not the
    /// app's settings, which it would make large and write to every few
    /// seconds, and which tell everything that reads them each time.
    nonisolated struct Stored: Codable, Equatable, Sendable {
        var complete: [String] = []
        var depth: [String: Int] = [:]
        var checkedRoomStart: Bool?
        var paused: Bool?
        var fullFetchComplete: Bool?
        var coveredInventory: [String]?
        var coveredLeft: [String]?
    }

    static func file(for account: String) -> URL? {
        let name = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "History", directoryHint: .isDirectory)
            .appending(path: name + ".json")
    }

    static func stored(for account: String) -> Stored {
        guard let file = file(for: account), let data = try? Data(contentsOf: file),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return Stored() }
        return stored
    }

    /// Forgets an account's progress, as for one signed out of.
    static func forget(account: String) {
        if let file = file(for: account) { try? FileManager.default.removeItem(at: file) }
    }

    private var isFast: Bool { (fetchesFaster && isForeground) || isBoosted }

    private func run(generation current: Int) async {
        var nextPass = ContinuousClock.now
        while !Task.isCancelled, current == generation {
            guard canFetch() else {
                isRunning = false
                await sleep(.seconds(5))
                continue
            }
            let due = min(nextPass, retryAfter.values.min() ?? nextPass, nextInventoryRetry ?? nextPass)
            guard passRequested || ContinuousClock.now >= due else {
                if let roomId = quietRoom() {
                    await visit(roomId, fresh: true, generation: current)
                    continue
                }
                isRunning = false
                // Back for the rooms that had activity, once they are quiet.
                let timeToPass = due - ContinuousClock.now
                let wait = active.isEmpty ? timeToPass : min(timeToPass, .seconds(10))
                await sleep(wait)
                continue
            }
            passRequested = false
            // Cut short, as when the sync stops, it goes on once it can.
            guard await pass(generation: current), current == generation else { continue }
            progress.lastPass = .now
            // Keep collecting history while there are rooms ready to page.
            let hasWork = progress.roomsRemaining > progress.roomsDeferred
            nextPass = ContinuousClock.now + (hasWork ? .seconds(1) : Self.passInterval)
        }
        if current == generation { isRunning = false }
    }

    /// Goes through the rooms not yet complete, newest activity first.
    /// - Returns: Whether every room was gone through.
    private func pass(generation current: Int) async -> Bool {
        isRunning = true
        progress.inventoryVerified = false
        defer { if current == generation { progress.current = nil } }
        if let request = inventoryRequestID, let joinedRoomIDs,
           nextInventoryRetry.map({ $0 <= .now }) ?? true {
            let serverRooms = await joinedRoomIDs()
            guard current == generation, !Task.isCancelled, inventoryRequestID == request else { return false }
            progress.serverInventoryUnavailable = serverRooms == nil
            if let serverRooms {
                requiredJoinedRoomIDs = serverRooms
                progress.serverInventoryVerified = true
                inventoryRequestID = nil
                nextInventoryRetry = nil
            } else {
                nextInventoryRetry = .now + .seconds(30)
            }
        }
        let known = rooms()
        let knownIDs = Set(known.map(\.id))
        let missingFromSync = requiredJoinedRoomIDs.subtracting(knownIDs)
        let inventory = known + missingFromSync.sorted().map { Room(id: $0, name: $0) }
        let present = knownIDs.union(requiredJoinedRoomIDs)
        noteInventory(present, joinedOnly: false)
        let now = ContinuousClock.now
        for (id, deadline) in retryAfter where deadline <= now || !present.contains(id) {
            retryAfter[id] = nil
            failures[id] = nil
        }
        // Only once gone for a while: after a launch or a reconnect the rooms
        // are still coming in, and those not there yet would start over.
        let missing = complete.union(depth.keys).subtracting(present)
        absentSince = absentSince.filter { missing.contains($0.key) }
        for id in missing {
            guard let since = absentSince[id] else {
                absentSince[id] = .now
                continue
            }
            guard ContinuousClock.now - since > Self.settling else { continue }
            absentSince[id] = nil
            complete.remove(id)
            depth[id] = nil
        }
        if recheckCompletedRooms {
            // Imports can add old events to a room after its start was reached.
            // Recheck from a fresh visit without clearing SDK caches or the index.
            revisitLast = complete
            for roomId in complete { depth[roomId] = nil }
            complete.removeAll()
            recheckCompletedRooms = false
        }
        refreshCounts(present)
        var queued = Set<String>()
        var todo = inventory.filter { !complete.contains($0.id) && retryAfter[$0.id] == nil && queued.insert($0.id).inserted }
        if !revisitLast.isEmpty {
            // On a time-limited retry visit unfinished rooms before revalidating
            // those which had already reached their beginning.
            todo = todo.filter { !revisitLast.contains($0.id) } + todo.filter { revisitLast.contains($0.id) }
            revisitLast.removeAll()
        }
        var index = 0
        while index < todo.count, !Task.isCancelled, current == generation, canFetch() {
            // Give at most one fresh gap priority per inventory batch.
            if let roomId = quietRoom() {
                await visit(roomId, fresh: true, generation: current)
                guard current == generation, !Task.isCancelled, canFetch() else { return false }
            }
            // Two at most: more would compete with the sync for the server.
            let width = isFast ? 2 : 1
            let batch = todo[index ..< min(todo.count, index + width)]
            let previousComplete = complete.count
            let previousDeferred = retryAfter.count
            index += batch.count
            guard current == generation else { return false }
            // Side by side: each waits on the network, not on the others.
            let visits = batch.map { room in
                let (id, name) = (room.id, room.name)
                return Task { @MainActor [weak self] in
                    guard let self else { return }
                    // Drain these retained timelines while they make progress.
                    // Time-slice very deep rooms so a pair cannot starve the rest.
                    let sliceEnd = ContinuousClock.now + .seconds(60)
                    repeat {
                        let before = self.depth[id] ?? 0
                        await self.visit(id, name: name, generation: current)
                        guard self.isBoosted, !Task.isCancelled, self.generation == current,
                              !self.complete.contains(id), (self.depth[id] ?? 0) > before,
                              !self.recheckCompletedRooms, self.active.isEmpty,
                              !ProcessInfo.processInfo.isLowPowerModeEnabled else { break }
                        await Task.yield()
                    } while ContinuousClock.now < sliceEnd
                }
            }
            await withTaskCancellationHandler {
                for visit in visits { await visit.value }
            } onCancel: {
                for visit in visits { visit.cancel() }
            }
            guard current == generation else { return false }
            // Only the current batch mutates these sets during its visits.
            // Reconcile against the complete inventory at the pass boundaries.
            if !recheckCompletedRooms {
                progress.roomsComplete += complete.count - previousComplete
                progress.roomsDeferred = max(0, progress.roomsDeferred + retryAfter.count - previousDeferred)
            }
            // Kept as it goes, as iOS may end the app before a pass ends, but
            // not after every room.
            if ContinuousClock.now - lastSaveTime > .seconds(10) { checkpointInBackground() }
            // Gently, and a little even when asked to hurry: the sync and the
            // user come first.
            guard index < todo.count, !recheckCompletedRooms else { break }
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            await sleep(lowPower ? .seconds(10) : isFast ? .milliseconds(300) : .milliseconds(1500))
        }
        guard current == generation else { return false }
        let finished = index >= todo.count && !Task.isCancelled && canFetch()
        if finished, !recheckCompletedRooms {
            // New rooms or spaces may have synced while pagination was running.
            var latest = Set(rooms().map(\.id)).union(requiredJoinedRoomIDs)
            refreshCounts(latest)
            // A room can leave before the SDK ever materializes it. Recheck
            // once when blocked, then back off instead of waiting for pagination
            // that can no longer succeed or polling after every ordinary page.
            let missingRequired = !missingFromSync.isSubset(of: complete)
            let blocked = progress.roomsRemaining > 0 && progress.roomsRemaining == progress.roomsDeferred
            if latest == present, progress.roomsRemaining == 0 || missingRequired || blocked,
               verifyServerInventoryAtCompletion, inventoryRequestID == nil, let joinedRoomIDs,
               (progress.roomsRemaining == 0 && !progress.serverInventoryUnavailable) || (nextInventoryRetry.map({ $0 <= .now }) ?? true) {
                let serverRooms = await joinedRoomIDs()
                guard current == generation, !Task.isCancelled, !recheckCompletedRooms else { return false }
                progress.serverInventoryUnavailable = serverRooms == nil
                if let serverRooms {
                    requiredJoinedRoomIDs = serverRooms
                    latest = Set(rooms().map(\.id)).union(serverRooms)
                    refreshCounts(latest)
                    let waiting = latest == present && progress.roomsRemaining > 0
                    nextInventoryRetry = waiting ? .now + .seconds(15) : nil
                    verifyServerInventoryAtCompletion = latest != present || waiting
                } else {
                    nextInventoryRetry = .now + .seconds(30)
                }
            }
            if latest != present {
                requestPass()
            } else if inventoryRequestID == nil, !verifyServerInventoryAtCompletion {
                progress.inventoryVerified = true
                if progress.isComplete {
                    verifiedRooms = latest
                    requiredJoinedRoomIDs = []
                }
            }
        }
        persist()
        return finished
    }

    /// Fetches a room further back than before; `fresh` only its newest,
    /// for what just came in.
    private func visit(_ roomId: String, name: String? = nil, fresh: Bool = false, generation current: Int) async {
        guard !Task.isCancelled, current == generation, canFetch() else { return }
        isRunning = true
        if let name {
            visiting.append(Room(id: roomId, name: name))
            progress.current = name
            progress.currentRoomID = roomId
        }
        defer {
            if name != nil, current == generation {
                visiting.removeAll { $0.id == roomId }
                progress.current = visiting.last?.name
                progress.currentRoomID = visiting.last?.id
            }
        }
        let reached = depth[roomId] ?? 0
        let target = fresh ? 50 : reached + (isFast ? 500 : 100)
        // nil: given up waiting, or it failed; nil inside: still running from before.
        guard let answer = await paginate(roomId, target, within: Self.visitDeadline) else {
            // Offline meanwhile: not the room's fault.
            if !Task.isCancelled, current == generation, !fresh, canFetch() {
                failures[roomId, default: 0] += 1
                if failures[roomId, default: 0] >= Self.mostFailures {
                    retryAfter[roomId] = .now + retryInterval
                }
            }
            if fresh, !Task.isCancelled { visitAgain(roomId, generation: current) }
            // Given up on, it may still run in the SDK: the next room waits a
            // little rather than piling up beside it.
            if inFlight[roomId] != nil { try? await Task.sleep(for: .seconds(5)) }
            return
        }
        guard let reachedStart = answer else {
            // Not asked at all: no failure of this visit.
            if fresh, current == generation, account != nil, active[roomId] == nil { active[roomId] = .now }
            return
        }
        guard current == generation, !Task.isCancelled else { return }
        failures[roomId] = nil
        if fresh { freshFailures[roomId] = nil }
        if target > reached {
            progress.eventsFetched += target - reached
            depth[roomId] = target
        }
        if reachedStart {
            retryAfter[roomId] = nil
            complete.insert(roomId)
        }
        if fresh, ContinuousClock.now - lastSaveTime > .seconds(10) { checkpointInBackground() }
    }

    /// The gap the sync left is still there, and a room already complete has
    /// no other visit coming: looked at again, a few times.
    private func visitAgain(_ roomId: String, generation current: Int) {
        guard account != nil, current == generation else { return }
        // Offline is not the room's fault.
        if canFetch() { freshFailures[roomId, default: 0] += 1 }
        guard (freshFailures[roomId] ?? 0) < Self.mostFailures else {
            freshFailures[roomId] = nil
            complete.remove(roomId)
            retryAfter[roomId] = .now + retryInterval
            refreshCounts(Set(rooms().map(\.id)).union(requiredJoinedRoomIDs))
            return
        }
        if active[roomId] == nil { active[roomId] = .now }
    }

    /// Counts against the account inventory, set at once: each change redraws
    /// the settings that show them.
    private func refreshCounts(_ inventory: Set<String>) {
        var next = progress
        next.rooms = inventory.count
        // A deferred room still has missing history.
        let setAside = inventory.intersection(retryAfter.keys)
        next.roomsComplete = recheckCompletedRooms ? 0 : complete.reduce(into: 0) {
            if inventory.contains($1) { $0 += 1 }
        }
        next.roomsDeferred = setAside.filter { !complete.contains($0) }.count
        if next != progress { progress = next }
    }

    @ObservationIgnored private var checkpointID: UUID?

    // Stage large periodic saves off the main actor. Only the current account
    // may publish the staged file; a stop or a final save supersedes it.
    private func checkpointInBackground() {
        guard checkpointID == nil, let account, let file = Self.file(for: account) else { return }
        let ticket = UUID()
        checkpointID = ticket
        lastSaveTime = .now
        let done = complete, depths = depth, inventory = coveredInventory, left = coveredLeft
        let paused = isPaused, verified = !needsFullFetch
        let temporary = file.deletingLastPathComponent().appending(path: "." + ticket.uuidString)
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) { () -> Stored? in
                let value = Stored(complete: done.sorted(), depth: depths, checkedRoomStart: true,
                                   paused: paused, fullFetchComplete: verified, coveredInventory: inventory.sorted(), coveredLeft: left.sorted())
                do {
                    try FileManager.default.createDirectory(at: temporary.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try JSONEncoder().encode(value).write(to: temporary)
                    return value
                } catch { return nil }
            }.value
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let self, self.checkpointID == ticket, self.account == account else { return }
            self.checkpointID = nil
            guard let snapshot else { return }
            do {
                if FileManager.default.fileExists(atPath: file.path) {
                    _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary)
                } else { try FileManager.default.moveItem(at: temporary, to: file) }
                self.lastWritten = snapshot
            } catch { return }
        }
    }

    private func persist() {
        checkpointID = nil
        lastSaveTime = .now
        guard let account, let file = Self.file(for: account) else { return }
        let stored = Stored(complete: complete.sorted(), depth: depth, checkedRoomStart: true,
                            paused: isPaused, fullFetchComplete: !needsFullFetch, coveredInventory: coveredInventory.sorted(), coveredLeft: coveredLeft.sorted())
        guard stored != lastWritten, let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? data.write(to: file, options: .atomic)) != nil { lastWritten = stored }
    }

    /// `paginate`, given up on after `limit` or when the caller is
    /// cancelled. The SDK's call cannot be cancelled and goes on by itself;
    /// only the wait for it ends, and the room is not fetched again until it
    /// has. - Returns: nil when it failed or was given up on, `.some(nil)`
    /// when one from before still runs.
    private func paginate(_ roomId: String, _ target: Int, within limit: Duration) async -> Bool?? {
        guard inFlight[roomId] == nil else { return .some(nil) }
        let ticket = UUID()
        inFlight[roomId] = ticket
        let race = PaginationRace()
        let paginate = self.paginate
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                race.hold(continuation)
                race.operation = Task { @MainActor [weak self] in
                    guard self?.inFlight[roomId] == ticket else { race.give(nil); return }
                    let result = await paginate(roomId, target)
                    if self?.inFlight[roomId] == ticket {
                        self?.inFlight[roomId] = nil
                        self?.lastPage[roomId] = nil
                    }
                    // It failed: told apart from one still running.
                    race.give(result.map { .some(.some($0)) } ?? nil)
                }
                race.timer = Task { @MainActor [weak self] in
                    // Rebuilding an evicted timeline may span many successful pages.
                    // Bound inactivity separately from the total time for a visit.
                    let hardStop = ContinuousClock.now + .seconds(600)
                    var due = min(hardStop, ContinuousClock.now + limit)
                    while !Task.isCancelled {
                        do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
                        guard self?.inFlight[roomId] == ticket, let last = self?.lastPage[roomId] else { break }
                        due = min(hardStop, last + limit)
                        if due <= .now { break }
                    }
                    if !Task.isCancelled { race.give(nil) }
                }
            }
        } onCancel: {
            Task { @MainActor in race.give(nil) }
        }
    }

    /// Which nap a timer is for: an old timer must not end a newer nap.
    @ObservationIgnored private var napCount = 0
    @ObservationIgnored private var napTimer: Task<Void, Never>?

    private func sleep(_ duration: Duration) async {
        // A stopped loop naps no more: its nap would take the next one's place.
        guard !Task.isCancelled else { return }
        napCount &+= 1
        let count = napCount
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Only one nap at a time: one before it is not left waiting.
                wake()
                nap = continuation
                napTimer = Task { [weak self] in
                    try? await Task.sleep(for: duration)
                    self?.wake(nap: count)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wake(nap: count) }
        }
    }

    /// Ends the current nap, or only the given one.
    private func wake(nap count: Int? = nil) {
        guard let nap, count == nil || count == napCount else { return }
        self.nap = nil
        // Its timer is not left sleeping for nothing.
        if count == nil { napTimer?.cancel() }
        napTimer = nil
        nap.resume()
    }
}

/// A fetch against its deadline: the first answer wins, once, and the
/// deadline's timer is not left sleeping after it.
@MainActor
private final class PaginationRace {
    private var continuation: CheckedContinuation<Bool??, Never>?
    private var answered = false
    var timer: Task<Void, Never>?
    var operation: Task<Void, Never>?

    func hold(_ continuation: CheckedContinuation<Bool??, Never>) {
        self.continuation = continuation
    }

    func give(_ value: Bool??) {
        guard !answered, let continuation else { return }
        answered = true
        if value == nil { operation?.cancel() }
        operation = nil
        self.continuation = nil
        timer?.cancel()
        timer = nil
        continuation.resume(returning: value)
    }
}
