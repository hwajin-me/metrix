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
        public var eventsFetched = 0
        public var current: String?
        public var lastPass: Date?
        public var roomsRemaining: Int { max(0, rooms - roomsComplete) }
    }

    public private(set) var progress = Progress()
    public private(set) var isRunning = false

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
            if isForeground { resume() } else { pause() }
            #else
            if isForeground { wake() }
            #endif
        }
    }

    /// Rooms of the current account whose start was reached.
    @ObservationIgnored private var complete: Set<String> = []
    @ObservationIgnored private var account: String?
    /// Rooms with new activity, and when they last had it.
    @ObservationIgnored private var active: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var lastSaveTime = ContinuousClock.now
    /// What was last written: nothing is written while nothing changed.
    @ObservationIgnored private var lastWritten: Stored?
    @ObservationIgnored private var passRequested = false
    /// Which loop is current: a stopped one, still finishing a fetch, must
    /// not write into the next account's progress.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var nap: CheckedContinuation<Void, Never>?

    @ObservationIgnored private let rooms: @MainActor () -> [RelayInterface.RoomSummary]
    @ObservationIgnored private let canFetch: @MainActor () -> Bool
    @ObservationIgnored private let paginate: @MainActor (String, Int) async -> Bool?
    /// How far back each room has been fetched, in events.
    @ObservationIgnored private var depth: [String: Int] = [:]

    /// How often the rooms are gone through again.
    static let passInterval: Duration = .seconds(600)
    /// How far back a room is fetched at most: what is kept, and searched,
    /// without holding more than a phone can spare while it is fetched.
    public static let deepest = 5000

    /// - Parameter paginate: Fetches a room's history back to the given number
    ///   of events: true once its start is reached, nil when it cannot be had.
    ///   What was fetched before comes from what the SDK keeps.
    init(
        rooms: @escaping @MainActor () -> [RelayInterface.RoomSummary],
        canFetch: @escaping @MainActor () -> Bool,
        paginate: @escaping @MainActor (String, Int) async -> Bool?
    ) {
        self.rooms = rooms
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
        complete = Set(stored.complete)
        depth = stored.depth
        progress = Progress()
        #if os(iOS)
        guard isForeground else { return }
        #endif
        resume()
    }

    func stop() {
        pause()
        account = nil
        active = [:]
    }

    /// Stops fetching, a fetch under way included, and keeps the account.
    private func pause() {
        generation &+= 1
        loop?.cancel()
        loop = nil
        wake()
        isRunning = false
        progress.current = nil
    }

    private func resume() {
        guard account != nil, loop == nil else { return }
        generation &+= 1
        let current = generation
        loop = Task { [weak self] in await self?.run(generation: current) }
    }

    /// Goes through the rooms now, rather than at the next pass.
    public func fetchNow() {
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
    struct Stored: Codable, Equatable {
        var complete: [String] = []
        var depth: [String: Int] = [:]
    }

    static func file(for account: String) -> URL? {
        let name = String(account.map { $0.isLetter || $0.isNumber ? $0 : "_" })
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

    private var isFast: Bool { fetchesFaster && isForeground }

    private func run(generation current: Int) async {
        var nextPass = ContinuousClock.now
        while !Task.isCancelled, current == generation {
            guard canFetch() else {
                isRunning = false
                await sleep(.seconds(5))
                continue
            }
            if let roomId = quietRoom() {
                await visit(roomId, fresh: true, generation: current)
                continue
            }
            guard passRequested || ContinuousClock.now >= nextPass else {
                isRunning = false
                // Back for the rooms that had activity, once they are quiet.
                let wait = active.isEmpty ? nextPass - ContinuousClock.now : min(nextPass - ContinuousClock.now, .seconds(10))
                await sleep(wait)
                continue
            }
            passRequested = false
            // Cut short, as when the sync stops, it goes on once it can.
            guard await pass(generation: current), current == generation else { continue }
            progress.lastPass = .now
            nextPass = ContinuousClock.now + Self.passInterval
        }
        if current == generation { isRunning = false }
    }

    /// Goes through the rooms not yet complete, newest activity first.
    /// - Returns: Whether every room was gone through.
    private func pass(generation current: Int) async -> Bool {
        isRunning = true
        defer { progress.current = nil }
        let joined = rooms().filter { $0.membership == .joined && !$0.isSpace }
        let present = Set(joined.map(\.id))
        complete.formIntersection(present)
        depth = depth.filter { present.contains($0.key) }
        refreshCounts(present)
        let todo = joined.filter { !complete.contains($0.id) }
        var index = 0
        while index < todo.count, !Task.isCancelled, current == generation, canFetch() {
            // New activity goes first, even in the middle of a pass.
            if let roomId = quietRoom() {
                await visit(roomId, fresh: true, generation: current)
                continue
            }
            // Two at most: more would compete with the sync for the server.
            let width = isFast ? 2 : 1
            let batch = todo[index ..< min(todo.count, index + width)]
            index += batch.count
            guard current == generation else { return false }
            // Side by side: each waits on the network, not on the others.
            let visits = batch.map { room in
                let (id, name) = (room.id, room.name)
                return Task { @MainActor [weak self] in await self?.visit(id, name: name, generation: current) }
            }
            await withTaskCancellationHandler {
                for visit in visits { await visit.value }
            } onCancel: {
                for visit in visits { visit.cancel() }
            }
            guard current == generation else { return false }
            refreshCounts(present)
            // Kept as it goes, as iOS may end the app before a pass ends, but
            // not after every room.
            if ContinuousClock.now - lastSaveTime > .seconds(10) { persist() }
            // Gently, and a little even when asked to hurry: the sync and the
            // user come first.
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            await sleep(lowPower ? .seconds(10) : isFast ? .milliseconds(300) : .milliseconds(1500))
        }
        guard current == generation else { return false }
        persist()
        return index >= todo.count
    }

    /// Fetches a room further back than before; `fresh` only its newest,
    /// for what just came in.
    private func visit(_ roomId: String, name: String? = nil, fresh: Bool = false, generation current: Int) async {
        guard !Task.isCancelled, current == generation, canFetch() else { return }
        isRunning = true
        if let name { progress.current = name }
        let reached = depth[roomId] ?? 0
        let target = fresh ? 50 : min(Self.deepest, reached + (isFast ? 500 : 100))
        guard let reachedStart = await paginate(roomId, target), current == generation else { return }
        if target > reached {
            progress.eventsFetched += target - reached
            depth[roomId] = target
        }
        if reachedStart || target >= Self.deepest { complete.insert(roomId) }
        if fresh, ContinuousClock.now - lastSaveTime > .seconds(10) { persist() }
    }

    /// Counts against the joined rooms, set at once: each change redraws
    /// the settings that show them.
    private func refreshCounts(_ joined: Set<String>) {
        var next = progress
        next.rooms = joined.count
        next.roomsComplete = complete.intersection(joined).count
        if next != progress { progress = next }
    }

    private func persist() {
        lastSaveTime = .now
        guard let account, let file = Self.file(for: account) else { return }
        let stored = Stored(complete: complete.sorted(), depth: depth)
        guard stored != lastWritten, let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? data.write(to: file, options: .atomic)) != nil { lastWritten = stored }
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
            Task { @MainActor [weak self] in self?.wake() }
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
