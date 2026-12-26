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

/// Information about a new notification-worthy event in a room.
public struct RoomNotificationEvent: Sendable {
    /// The room ID that has new unread activity.
    public let roomId: String
    /// The display name of the room.
    public let roomName: String
    /// A plain-text representation of the latest author, if available.
    public let messageAuthor: String?
    /// A plain-text preview of the latest message, if available.
    public let messageBody: String?
    /// Message text only, never an encrypted placeholder or a generated media label.
    public var focusText: String? = nil
    /// Whether the new activity includes a mention of the current user.
    public let isMention: Bool
    /// Whether the new activity is in a direct message room.
    public let isDirect: Bool
    /// The room's per-room notification mode override, or `nil` if using the default.
    public let notificationMode: RelayInterface.RoomNotificationMode?
    /// Present for live Matrix events, absent from room-list snapshots.
    public var messageEventId: String? = nil
    /// Used for policy resolution without reserving the final alert's receipt.
    public var bridgeEventID: String? = nil
    public var callEventId: String? = nil
    public var callExpiresAt: Date? = nil
    public var callIsVideo: Bool = false
    public var isCatchUp: Bool = false
    /// Who sent it, for the banner's picture.
    public var senderId: String?
    public var senderAvatarURL: String?
    public var roomAvatarURL: String?
    /// The photo a message carries, for a banner that shows it.
    public var photo: NotificationPhoto?
    public var replacementID: String? = nil
    /// A placeholder that this message takes the place of.
    public var removesID: String? = nil
    public var playsSound: Bool = true
    /// A reply in a thread, which the room's unread count leaves out.
    public var isInThread = false
    public var threadRoot: String?
    public var reactionTarget: String?
}

/// Where to fetch a photo a message carries: its thumbnail where it has one.
public struct NotificationPhoto: Sendable, Equatable {
    public let url: String
    public let sourceJSON: String
    /// Its size in bytes, when the sender gave it.
    public let size: UInt64?

    /// The video itself may only be used with the thumbnail endpoint.
    public let thumbnailOnly: Bool

    nonisolated init(source: MediaSource, size: UInt64? = nil, thumbnailOnly: Bool = false) {
        self.url = source.url()
        self.sourceJSON = source.toJson()
        self.size = size
        self.thumbnailOnly = thumbnailOnly
    }

    nonisolated init?(_ video: VideoMessageContent) {
        self.init(movie: video.source, poster: video.info?.thumbnailSource, size: video.info?.thumbnailInfo?.size)
    }

    nonisolated init?(movie: MediaSource, poster: MediaSource?, size: UInt64?) {
        if let poster, poster.url() != movie.url() {
            self.init(source: poster, size: size)
        } else {
            // An encrypted movie cannot be resized by the server.
            guard let plain = try? MediaSource.fromUrl(url: movie.url()),
                  plain.toJson() == movie.toJson() else { return nil }
            self.init(source: plain, thumbnailOnly: true)
        }
    }

    nonisolated init(_ image: ImageMessageContent) {
        let source = image.info?.thumbnailSource ?? image.source
        self.init(source: source, size: image.info?.thumbnailSource != nil ? image.info?.thumbnailInfo?.size : image.info?.size)
    }
}

/// Maintains the sorted list of joined rooms using the SDK's reactive `RoomListService`.
///
/// ``RoomListManager`` subscribes to `RoomListService.allRooms().entriesWithDynamicAdapters()`
/// for incremental room list diffs, and each room subscribes to `Room.subscribeToRoomInfoUpdates()`
/// for live unread counts, display names, and latest message previews. This replaces the
/// previous polling approach with event-driven updates from the Matrix Rust SDK.
@Observable
@MainActor
final class RoomListManager {
    /// The current list of room summaries, updated reactively via SDK diffs.
    private(set) var rooms: [RelayInterface.RoomSummary] = [] {
        didSet { publishedIndex = PublishedIndex() }
    }

    // SDK entries may include departed rooms or a partially rebuilt list.
    // Index only the published snapshot, lazily, up to the requested room.
    struct PublishedIndex {
        private var positions: [String: Int] = [:]
        private(set) var scanned = 0

        mutating func lookup(_ id: String, in rooms: [RelayInterface.RoomSummary]) -> RelayInterface.RoomSummary? {
            if let index = positions[id] { return rooms[index] }
            while scanned < rooms.count {
                let index = scanned
                scanned += 1
                let room = rooms[index]
                if positions[room.id] == nil { positions[room.id] = index }
                if room.id == id { return room }
            }
            return nil
        }
    }

    @ObservationIgnored private var publishedIndex = PublishedIndex()

    func publishedRoom(_ id: String) -> RelayInterface.RoomSummary? {
        let snapshot = rooms
        return publishedIndex.lookup(id, in: snapshot)
    }

    /// Whether the initial room list has been loaded.
    private(set) var hasLoadedRooms = false

    /// Rooms the server says the list has, spaces and all.
    @ObservationIgnored private var serverCount: UInt32?
    @ObservationIgnored private var loadingHandle: RoomListLoadingStateResult?

    /// Whether so many answers to one service cover a list of `rooms`: the SDK
    /// asks for 20 first, then for a hundred more each time.
    nonisolated static func isWhole(rooms: UInt32?, answers: Int) -> Bool {
        guard let rooms, answers > 0 else { return false }
        return rooms <= 20 || answers > (Int(rooms) + 99) / 100
    }

    /// The whole list has come since the service was started, and is in ``rooms``,
    /// but for what the SDK is just handing over.
    func hasWholeList(answers: Int) -> Bool {
        hasLoadedRooms && restartTarget == 0 && roomEntries.count < pagesAsked * Self.roomsPerPage
            && Self.isWhole(rooms: serverCount, answers: answers)
    }

    private func observeCount(of list: RoomList) {
        serverCount = nil
        let session = resets
        let listener = SDKListener<RoomListLoadingState> { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, session == self.resets, case .loaded(let count) = state else { return }
                self.serverCount = count
            }
        }
        loadingHandle = try? list.loadingState(listener: listener)
        if case .loaded(let count) = loadingHandle?.state { serverCount = count }
    }

    /// The current state of the room list service.
    private(set) var roomListServiceState: RoomListServiceState?

    /// The SDK's room list service, exposed for room subscription calls.
    private(set) var roomListService: RoomListService?
    private var entriesHandle: RoomListEntriesWithDynamicAdaptersResult?
    /// Pages of rooms the subscription has been asked for.
    @ObservationIgnored private var pagesAsked = 1
    /// Rooms per page of the list's subscription.
    static let roomsPerPage = 100
    private var serviceStateHandle: TaskHandle?
    private var stateObservationTask: Task<Void, Never>?
    private var entriesTask: Task<Void, Never>?

    /// Counts calls to ``reset()``, so a subscription that was waiting
    /// meanwhile is not set up for a session that is over.
    @ObservationIgnored private var resets = 0

    /// Internal room entries that wrap SDK `Room` objects and manage `subscribeToRoomInfoUpdates`.
    private var roomEntries: [RoomEntry] = []
    @ObservationIgnored private var restartEntries: [String: RoomEntry] = [:]
    @ObservationIgnored private var restartTarget = 0
    /// The new service has begun its list; until then the old one stands.
    @ObservationIgnored private var restartFilling = false
    /// Most rooms seen in the new list so far.
    @ObservationIgnored private var restartPeak = 0
    @ObservationIgnored private var callsAreNews = false
    @ObservationIgnored private var restartLimit = ContinuousClock.now
    @ObservationIgnored private var restartDeadlineTask: Task<Void, Never>?

    @ObservationIgnored private var entriesByID: [String: RoomEntry] = [:]
    @ObservationIgnored private var sessionStarted = Date.now
    @ObservationIgnored private var publicationTask: Task<Void, Never>?
    /// Rooms just left, and until when each is kept out of the list.
    @ObservationIgnored private var departedRooms: [String: Date] = [:]
    @ObservationIgnored private var observesLeaves = false
    /// Rooms in which the user's own membership is still to be looked up.
    @ObservationIgnored private var roomsToPrepare: [Room] = []
    /// Where the next room to prepare is in ``roomsToPrepare``, and which
    /// rooms were queued this session.
    @ObservationIgnored private var nextToPrepare = 0
    @ObservationIgnored private var queuedForPreparation: Set<String> = []
    @ObservationIgnored private var preparationTask: Task<Void, Never>?

    @ObservationIgnored private var resortTask: Task<Void, Never>?
    @ObservationIgnored private var initialOrderDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var publishedInitialOrder = false
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var nextExpiry: Date?

    /// The diagnostic activity log for capturing service-level events.
    var activityLog: ActivityLog?

    var onMediaBurst: ((Room) -> Void)?
    var onIncomingMedia: ((MessageType) -> Void)?

    /// Callback invoked when a room has new notification-worthy activity.
    ///
    /// The app layer uses this to post system notifications.
    var onNotificationEvent: ((RoomNotificationEvent) -> Void)?
    /// Called with the room ID when a call starts in a room that had none.
    var onCallStarted: ((String) -> Void)?

    /// The signed-in user's Matrix ID, used for client-side highlight detection.
    // Ordering is only a scheduling hint. Membership and counts always come from the SDK.
    @ObservationIgnored private var priorityRoomIDs = Set<String>()
    var currentUserId: String?

    /// The user's notification keywords, used for client-side keyword matching.
    ///
    /// Used by room entries to detect keyword matches in new messages for
    /// system notification banners. The server-side `highlightCount` is the
    /// authoritative source for badge display.
    var notificationKeywords: [String] = []

    /// Callback invoked after the room summaries list is rebuilt.
    ///
    /// Used by ``MatrixService`` to re-apply space membership (`parentSpaceIds`)
    /// to newly arrived rooms.
    var onRoomsRebuilt: (() -> Void)?
    var onPreviewsUpdated: (() -> Void)?

    /// Starts the reactive room list using the sync service's `RoomListService`.
    ///
    /// This method subscribes to room list entry diffs and applies them incrementally.
    /// Each room entry subscribes to `subscribeToRoomInfoUpdates` for live property changes.
    ///
    /// - Parameter syncService: The active SDK sync service.
    func start(syncService: SyncService) async throws {
        if !observesLeaves {
            observesLeaves = true
            PendingRoomLeaves.shared.observe(self) { [weak self] in self?.rebuildRoomSummaries() }
        }
        priorityRoomIDs = Set((UserDefaults.standard.string(forKey: "pinnedRoomOrder") ?? "")
            .split(separator: "\n").map(String.init))
        sessionStarted = .now
        let rls = syncService.roomListService()
        roomListService = rls

        // Observe room list service state
        let (stateStream, stateContinuation) = AsyncStream<RoomListServiceState>.makeStream()
        let stateListener = SDKListener<RoomListServiceState> { state in
            stateContinuation.yield(state)
        }
        serviceStateHandle = rls.state(listener: stateListener)
        stateObservationTask = Task { [weak self] in
            for await state in stateStream {
                guard let self else { break }
                self.roomListServiceState = state
            }
        }

        // Subscribe to room list entries with dynamic adapters
        let entries = OrderedUpdateBuffer<RoomListEntriesUpdate>()
        let entriesListener = SDKListener<[RoomListEntriesUpdate]> { entries.append($0) }
        let session = resets
        let allRooms = try await rls.allRooms()
        // Signed out, given up, or another service's list since: subscribing
        // now would outlive the session, or replace the newer list.
        guard session == resets, !Task.isCancelled, roomListService === rls else { throw CancellationError() }
        let handle = allRooms.entriesWithDynamicAdapters(pageSize: UInt32(Self.roomsPerPage), listener: entriesListener)
        _ = handle.controller().setFilter(kind: .all(filters: [.nonLeft, .nonSpace]))
        entriesHandle = handle
        pagesAsked = 1
        observeCount(of: allRooms)

        #if os(iOS)
        // Only once the first rooms are in, so the list does not show
        // itself empty for an instant before they arrive.
        #else
        hasLoadedRooms = true
        #endif

        entriesTask = Task { [weak self] in
            for await _ in entries.wakeups {
                guard let self, !Task.isCancelled, session == self.resets else { break }
                let batches = entries.take()
                guard let first = batches.first else { continue }
                self.applyEntryUpdates(batches.count == 1 ? first : batches.flatMap { $0 })
                #if os(iOS)
                self.hasLoadedRooms = true
                #endif
            }
        }
    }

    /// Restarts the room list subscriptions using a new sync service.
    ///
    /// Unlike ``start(syncService:)``, this method preserves existing ``roomEntries``
    /// and ``rooms`` arrays so cached room data remains available. It cancels the
    /// previous subscription handles and re-subscribes to the new `RoomListService`.
    /// The SDK delivers incremental diffs from the new sync position, reconciling
    /// the room list state without requiring a full replacement.
    ///
    /// - Parameter syncService: The newly rebuilt SDK sync service.
    func restart(syncService: SyncService, callsAreNews: Bool = false) async throws {
        // The old list stands until the new one has filled.
        publicationTask?.cancel()
        publicationTask = nil
        self.callsAreNews = callsAreNews
        restartDeadlineTask?.cancel()
        restartDeadlineTask = nil
        for entry in roomEntries { restartEntries[entry.id] = entry }
        restartTarget = max(restartTarget, roomEntries.count)
        restartFilling = false
        // Cancel existing subscriptions but preserve room data
        stateObservationTask?.cancel()
        stateObservationTask = nil
        entriesTask?.cancel()
        entriesTask = nil
        entriesHandle = nil
        serviceStateHandle = nil
        serverCount = nil

        let rls = syncService.roomListService()
        roomListService = rls

        // Re-observe room list service state
        let (stateStream, stateContinuation) = AsyncStream<RoomListServiceState>.makeStream()
        let stateListener = SDKListener<RoomListServiceState> { state in
            stateContinuation.yield(state)
        }
        serviceStateHandle = rls.state(listener: stateListener)
        stateObservationTask = Task { [weak self] in
            for await state in stateStream {
                guard let self else { break }
                self.roomListServiceState = state
            }
        }

        // Re-subscribe to room list entries
        let entries = OrderedUpdateBuffer<RoomListEntriesUpdate>()
        let entriesListener = SDKListener<[RoomListEntriesUpdate]> { entries.append($0) }
        let session = resets
        let allRooms = try await rls.allRooms()
        // Signed out, given up, or another service's list since: subscribing
        // now would outlive the session, or replace the newer list.
        guard session == resets, !Task.isCancelled, roomListService === rls else { throw CancellationError() }
        let handle = allRooms.entriesWithDynamicAdapters(pageSize: UInt32(Self.roomsPerPage), listener: entriesListener)
        _ = handle.controller().setFilter(kind: .all(filters: [.nonLeft, .nonSpace]))
        entriesHandle = handle
        pagesAsked = 1
        observeCount(of: allRooms)

        #if !os(iOS)
        hasLoadedRooms = true
        #endif

        entriesTask = Task { [weak self] in
            for await _ in entries.wakeups {
                guard let self, !Task.isCancelled, session == self.resets else { break }
                let batches = entries.take()
                guard let first = batches.first else { continue }
                self.applyEntryUpdates(batches.count == 1 ? first : batches.flatMap { $0 })
                #if os(iOS)
                self.hasLoadedRooms = true
                #endif
            }
        }

        activityLog?.log(
            category: .roomList, severity: .info, source: "RoomListManager",
            summary: "Room list restarted with new sync service",
            detail: "Preserving \(roomEntries.count) existing room entries"
        )
    }

    /// Stops listening and clears state.
    func reset() {
        finishRestart()
        syncedEventIDs = [:]
        settledEvents = SettledEvents()
        publicationTask?.cancel()
        publicationTask = nil
        for entry in roomEntries { entry.stop() }
        for entry in entriesByID.values { entry.stop() }
        entriesByID = [:]
        pendingAnnouncements = []
        resets += 1
        stateObservationTask?.cancel()
        stateObservationTask = nil
        entriesTask?.cancel()
        entriesTask = nil
        resortTask?.cancel()
        resortTask = nil
        initialOrderDeadline = nil
        publishedInitialOrder = false
        expiryTask?.cancel()
        expiryTask = nil
        nextExpiry = nil
        entriesHandle = nil
        serviceStateHandle = nil
        loadingHandle = nil
        serverCount = nil
        roomListService = nil
        roomEntries = []
        departedRooms = [:]
        roomsToPrepare = []
        nextToPrepare = 0
        queuedForPreparation = []
        preparationTask?.cancel()
        preparationTask = nil
        rooms = []
        hasLoadedRooms = false
        roomListServiceState = nil
        priorityRoomIDs.removeAll()
        currentUserId = nil
        notificationKeywords = []
    }

    // MARK: - Room Lookup

    /// Event IDs the sync has brought, by room, so the notification
    /// extension does not count a late push for a message already counted.
    @ObservationIgnored private(set) var syncedEventIDs: [String: [String]] = [:]

    /// Those of them that their room's count has had time to take in.
    var settledEventIDs: [String: [String]] { settledEvents.ids(at: .now) }
    @ObservationIgnored private var settledEvents = SettledEvents()

    private func noteSynced(eventID: String, roomId: String) {
        var ids = syncedEventIDs[roomId, default: []]
        guard !ids.contains(eventID) else { return }
        ids.append(eventID)
        if ids.count > 64 { ids.removeFirst(ids.count - 64) }
        syncedEventIDs[roomId] = ids
        if syncedEventIDs.count > 600,
           let drop = syncedEventIDs.keys.first(where: { $0 != roomId }) {
            syncedEventIDs[drop] = nil
        }
    }

    @ObservationIgnored private var pendingAnnouncements: [(roomID: String, item: NotificationItem, received: Date)] = []

    /// Passes on a message of the sync to the room it is in.
    func announce(_ item: NotificationItem, roomId: String) {
        let now = Date.now
        if case .timeline(let event) = item.event {
            noteSynced(eventID: event.eventId(), roomId: roomId)
            // Not decrypted, it is in no count yet.
            if case .messageLike(.roomEncrypted) = try? event.content() {} else {
                settledEvents.note(event.eventId(), room: roomId, at: now)
            }
            // Capture the readable original even when its room has no mounted
            // timeline. Replacements and deletions require the SDK projection.
            if let account = currentUserId, UserDefaults.standard.bool(forKey: MessageRevisions.key(account)),
               case .messageLike(.roomMessage(let type, _)) = try? event.content() {
                let body: String? = switch type {
                case .text(let text): text.body
                case .notice(let text): text.body
                case .emote(let text): text.body
                default: nil
                }
                if let body {
                    let row = TimelineMessage(id: event.eventId(), eventID: event.eventId(), senderID: event.senderId(),
                        body: body, timestamp: Date(timeIntervalSince1970: Double(event.timestamp()) / 1000),
                        isOutgoing: event.senderId() == account)
                    Task(priority: .utility) {
                        do { try await MessageRevisions.shared.record([row], room: roomId, account: account, now: now) }
                        catch { UserDefaults.standard.set(true, forKey: MessageRevisions.key(account) + ".failed") }
                    }
                }
            }
        }
        pendingAnnouncements.removeAll { now.timeIntervalSince($0.received) >= 120 }
        if let entry = entriesByID[roomId] {
            entry.announce(item)
            return
        }
        if pendingAnnouncements.filter({ $0.roomID == roomId }).count >= 50,
           let oldest = pendingAnnouncements.firstIndex(where: { $0.roomID == roomId }) {
            pendingAnnouncements.remove(at: oldest)
        }
        pendingAnnouncements.append((roomId, item, now))
        if pendingAnnouncements.count > 500 { pendingAnnouncements.removeFirst() }
    }

    /// Returns the SDK `Room` for a given room ID, if known.
    func sdkRoom(id: String) -> Room? {
        entriesByID[id]?.room
    }

    // MARK: - Private

    /// Called by individual `RoomEntry` instances when their room info updates.
    /// Batch updates without delaying publication indefinitely on busy accounts.
    fileprivate func scheduleResort() {
        guard resortTask == nil else { return }
        resortTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            self.resortTask = nil
            // Keep the SDK's initial order until previews settle. A room
            // with no response must not hold up live updates indefinitely.
            if let limit = self.initialOrderDeadline, .now < limit,
               self.roomEntries.contains(where: { !$0.hasLatestEventBaseline }) {
                self.scheduleResort()
                return
            }
            self.initialOrderDeadline = nil
            if !self.roomEntries.isEmpty { self.publishedInitialOrder = true }
            for entry in self.roomEntries { entry.summary.publishListOrder() }
            self.onPreviewsUpdated?()
        }
    }

    private func hasDeparted(_ roomId: String) -> Bool {
        departedRooms[roomId].map { $0 > .now } ?? false
            || PendingRoomLeaves.shared.hiddenRooms(account: currentUserId).contains(roomId)
    }

    /// Makes sure the SDK knows the user's own membership of a room, without
    /// which it notifies of nothing there. Most servers send it with the sync;
    /// for those that do not, the members are asked for, one room at a time.
    private func prepareNotifications(in room: Room) {
        // Rooms joined only, once a session; one joined from an invitation
        // is prepared as the user joins it.
        guard room.membership() == .joined, queuedForPreparation.insert(room.id()).inserted else { return }
        roomsToPrepare.append(room)
        guard preparationTask == nil else { return }
        preparationTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled, let room = self?.nextRoomToPrepare() {
                // Not prepared, as for a room left before its turn: free to
                // be queued again, at a rejoin.
                if await !Self.loadOwnMember(of: room), !Task.isCancelled {
                    self?.queuedForPreparation.remove(room.id())
                }
            }
        }
    }

    private func nextRoomToPrepare() -> Room? {
        // Taken from the front without moving the rest; the queue is let go
        // of once it is through.
        guard nextToPrepare < roomsToPrepare.count else {
            roomsToPrepare = []
            nextToPrepare = 0
            preparationTask = nil
            return nil
        }
        defer { nextToPrepare += 1 }
        return roomsToPrepare[nextToPrepare]
    }

    /// Whether the room was prepared; one that was not may be queued again.
    @concurrent private static func loadOwnMember(of room: Room) async -> Bool {
        guard room.membership() == .joined, let known = try? await room.membersNoSync() else { return false }
        let userId = room.ownUserId()
        while !Task.isCancelled, let members = known.nextChunk(chunkSize: 200), !members.isEmpty {
            if members.contains(where: { $0.userId == userId }) { return true }
        }
        guard !Task.isCancelled else { return false }
        return (try? await room.member(userId: userId)) != nil
    }

    private func makeEntry(room: Room) -> RoomEntry {
        prepareNotifications(in: room)
        let entry = RoomEntry(
            room: room,
            sessionStarted: sessionStarted,
            prioritizePreview: priorityRoomIDs.contains(room.id()),
            activityLog: activityLog,
            onInfoUpdated: { [weak self] in self?.scheduleResort() },
            // A room just left is still in the list the SDK keeps, and may
            // still report: neither its messages nor its calls are announced.
            onNotificationEvent: { [weak self] event in
                guard let self, !self.hasDeparted(event.roomId) else { return }
                self.onNotificationEvent?(event)
            },
            onCallStarted: { [weak self] roomId in
                guard let self, !self.hasDeparted(roomId) else { return }
                self.onCallStarted?(roomId)
            },
            highlightContextProvider: { [weak self] in
                (userId: self?.currentUserId, keywords: self?.notificationKeywords ?? [])
            }
        )
        entry.onMediaBurst = { [weak self] room in self?.onMediaBurst?(room) }
        entry.onIncomingMedia = { [weak self] type in self?.onIncomingMedia?(type) }
        entry.onReturned = { [weak self] in self?.roomJoined(id: $0) }
        entry.onJoined = { [weak self] in self?.prepareNotifications(in: $0) }
        return entry
    }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    private func applyEntryUpdates(_ updates: [RoomListEntriesUpdate]) {
        let entryCountBefore = roomEntries.count
        let state = PerformanceSignposts.roomList.beginInterval(
            PerformanceSignposts.RoomListName.applyEntryUpdates,
            "\(updates.count) updates, \(entryCountBefore) entries"
        )

        // Track whether any operation structurally changed the room list
        // (entries added, removed, or replaced with a different room).
        // Pure in-place updates (.set with the same room ID) don't need
        // an immediate rebuild — the debounced scheduleResort() path
        // handles those once the room info and latest event are updated.
        var structurallyChanged = false
        // An update at a place the list does not have: the SDK's list and this
        // one differ, and every later update by position would hit the wrong room.
        var isOutOfStep = false
        // The SDK represents a move as removal + insertion. Reuse the entry
        // within this ordered batch so its preview and notification baseline
        // do not disappear while the new room reference is being refreshed.
        // Timed from the first answer: a slow server may take long to give it.
        if restartTarget > 0 {
            // Whatever comes first is from the new service: its list has begun.
            if !restartFilling {
                restartFilling = true
                restartLimit = .now + .seconds(20)
                restartPeak = 0
                awaitMoreRooms()
            }
        }
        var removed: [String: RoomEntry] = [:]
        func remember(_ old: RoomEntry) {
            removed[old.id] = old
            if restartTarget > 0 { restartEntries[old.id] = old }
        }
        func entry(for room: Room) -> RoomEntry {
            guard let existing = removed.removeValue(forKey: room.id()) ?? restartEntries.removeValue(forKey: room.id()) else {
                return makeEntry(room: room)
            }
            restartEntries.removeValue(forKey: room.id())
            existing.updateRoom(room, afterRestart: restartFilling, callsAreNews: !restartFilling || callsAreNews)
            return existing
        }

        for update in updates {
            switch update {
            case .append(let values):
                let entries = values.map { entry(for: $0) }
                roomEntries.append(contentsOf: entries)
                structurallyChanged = true
            case .clear:
                for old in roomEntries { remember(old) }
                roomEntries.removeAll()
                structurallyChanged = true
            case .pushFront(let value):
                roomEntries.insert(entry(for: value), at: 0)
                structurallyChanged = true
            case .pushBack(let value):
                roomEntries.append(entry(for: value))
                structurallyChanged = true
            case .popFront:
                if !roomEntries.isEmpty { remember(roomEntries.removeFirst()) }
                structurallyChanged = true
            case .popBack:
                if !roomEntries.isEmpty { remember(roomEntries.removeLast()) }
                structurallyChanged = true
            case .insert(let index, let value):
                // swiftlint:disable:next identifier_name
                let i = Int(index)
                if i <= roomEntries.count {
                    roomEntries.insert(entry(for: value), at: i)
                    structurallyChanged = true
                } else {
                    isOutOfStep = true
                }
            case .set(let index, let value):
                // swiftlint:disable:next identifier_name
                let i = Int(index)
                if i < roomEntries.count {
                    let existing = roomEntries[i]
                    if existing.id == value.id() {
                        // Same room — update in place. The room info
                        // subscription will trigger scheduleResort().
                        existing.updateRoom(value)
                    } else {
                        remember(existing)
                        roomEntries[i] = entry(for: value)
                        structurallyChanged = true
                    }
                } else {
                    isOutOfStep = true
                }
            case .remove(let index):
                // swiftlint:disable:next identifier_name
                let i = Int(index)
                if i < roomEntries.count {
                    remember(roomEntries.remove(at: i))
                    structurallyChanged = true
                } else {
                    isOutOfStep = true
                }
            case .truncate(let length):
                let len = Int(length)
                if len < roomEntries.count {
                    for old in roomEntries[len...] { remember(old) }
                    roomEntries.removeSubrange(len..<roomEntries.count)
                    structurallyChanged = true
                }
            case .reset(let values):
                let previousOrder = roomEntries.map(\.id)
                for old in roomEntries { remember(old) }
                roomEntries = values.map { entry(for: $0) }
                // A same-size reset may be a move, including rooms with no timestamps.
                if !roomEntries.lazy.map(\.id).elementsEqual(previousOrder) { structurallyChanged = true }
            }
        }

        if isOutOfStep, let entriesHandle {
            // Setting the filter again has the SDK send the whole list anew.
            activityLog?.log(
                category: .roomList, severity: .warning, source: "RoomListManager",
                summary: "Room list out of step with the SDK; asking for it again"
            )
            _ = entriesHandle.controller().setFilter(kind: .all(filters: [.nonLeft, .nonSpace]))
            // The list starts again from one page.
            pagesAsked = 1
        }

        // The subscription holds one page of rooms until asked for more:
        // without this, an account with more rooms than a page would never
        // list, or hear of new messages in, the rest. Another page is asked
        // for each time the list fills the ones it has.
        if !isOutOfStep, let entriesHandle, roomEntries.count >= pagesAsked * Self.roomsPerPage {
            pagesAsked += 1
            entriesHandle.controller().addOnePage()
        }

        if restartFilling {
            if roomEntries.count >= restartTarget {
                finishRestart()
            } else if roomEntries.count > restartPeak {
                // Only growth is waited for: other news may never pause.
                restartPeak = roomEntries.count
                awaitMoreRooms()
            }
        }
        let entryCountAfter = roomEntries.count
        PerformanceSignposts.roomList.endInterval(
            PerformanceSignposts.RoomListName.applyEntryUpdates,
            state,
            "\(entryCountAfter) entries after"
        )

        // Log the diff batch to the activity log.
        let diffSummary = updates.prefix(20).map { update -> String in
            switch update {
            case .append(let v): "append(\(v.count))"
            case .clear: "clear"
            case .pushFront: "pushFront"
            case .pushBack: "pushBack"
            case .popFront: "popFront"
            case .popBack: "popBack"
            case .insert(let idx, _): "insert(@\(idx))"
            case .set(let idx, _): "set(@\(idx))"
            case .remove(let idx): "remove(@\(idx))"
            case .truncate(let len): "truncate(\(len))"
            case .reset(let v): "reset(\(v.count))"
            }
        }.joined(separator: ", ")
        activityLog?.log(
            category: .roomList, severity: .debug, source: "RoomListManager",
            summary: "\(updates.count) entry update(s): \(entryCountBefore) → \(entryCountAfter) entries",
            detail: diffSummary
        )

        if structurallyChanged {
            entriesByID = restartEntries.merging(Dictionary(roomEntries.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })) { _, current in current }
            let queued = pendingAnnouncements
            pendingAnnouncements = []
            for queuedItem in queued where Date.now.timeIntervalSince(queuedItem.received) < 120 {
                if let entry = entriesByID[queuedItem.roomID] { entry.announce(queuedItem.item) }
                else { pendingAnnouncements.append(queuedItem) }
            }
            if rooms.isEmpty { rebuildRoomSummaries() }
            else if publicationTask == nil {
                publicationTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(200))
                    guard let self, !Task.isCancelled else { return }
                    self.publicationTask = nil
                    self.rebuildRoomSummaries()
                }
            }
        }
    }

    /// The new list is taken as whole once nothing has come for a few
    /// seconds: an account may have fewer rooms than before. One still empty
    /// is waited for longer.
    private func awaitMoreRooms() {
        restartDeadlineTask?.cancel()
        restartDeadlineTask = Task { [weak self] in
            repeat {
                guard let limit = self?.restartLimit else { return }
                let pause = max(.milliseconds(100), min(.seconds(4), limit - .now))
                do { try await Task.sleep(for: pause) } catch { return }
            } while self.map { $0.roomEntries.isEmpty && .now < $0.restartLimit } ?? false
            guard let self else { return }
            self.finishRestart()
            self.rebuildRoomSummaries()
        }
    }

    private func finishRestart() {
        restartFilling = false
        let retained = Set(roomEntries.map(\.id))
        for (id, entry) in restartEntries where !retained.contains(id) { entry.stop() }
        restartEntries = [:]
        entriesByID = Dictionary(roomEntries.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        restartTarget = 0
        restartDeadlineTask?.cancel()
        restartDeadlineTask = nil
    }

    private func rebuildRoomSummaries() {
        if restartFilling || (restartTarget > 0 && roomEntries.count < restartTarget) {
            // The new list is still filling: the old one stays, less what
            // was left meanwhile.
            rooms.removeAll { hasDeparted($0.id) }
            return
        }
        let entryCount = roomEntries.count
        if !publishedInitialOrder, initialOrderDeadline == nil, entryCount > 0 {
            initialOrderDeadline = .now + .milliseconds(1500)
            scheduleResort()
        }
        let state = PerformanceSignposts.roomList.beginInterval(
            PerformanceSignposts.RoomListName.rebuildSummaries,
            "\(entryCount) entries"
        )
        // Preserve the SDK's entry order — sliding sync delivers rooms
        // sorted by recency.  The view layer applies its own sort using
        // lastMessageTimestamp when available, but this baseline order
        // ensures rooms without cached event data still appear in a
        // sensible position rather than being pushed to the bottom.
        // Rooms just left are kept out until the SDK takes them out itself.
        // Its diffs name positions in `roomEntries`, so that array is never
        // changed from here: a room removed by hand would shift every
        // position after it, and the SDK's own removal would then take the
        // wrong room.
        if !departedRooms.isEmpty {
            let now = Date.now
            let present = Set(roomEntries.lazy.map(\.id))
            departedRooms = departedRooms.filter { $0.value > now && present.contains($0.key) }
        }
        scheduleExpiry()
        let leaving = PendingRoomLeaves.shared.hiddenRooms(account: currentUserId)
        if departedRooms.isEmpty, leaving.isEmpty {
            rooms = roomEntries.map(\.summary)
        } else {
            rooms = roomEntries.compactMap {
                departedRooms[$0.id] == nil && !leaving.contains($0.id) ? $0.summary : nil
            }
        }
        let roomCount = rooms.count
        PerformanceSignposts.roomList.endInterval(
            PerformanceSignposts.RoomListName.rebuildSummaries,
            state,
            "\(roomCount) rooms"
        )
        activityLog?.log(
            category: .roomList, severity: .debug, source: "RoomListManager",
            summary: "Room list rebuilt: \(roomCount) rooms sorted"
        )
        onRoomsRebuilt?()
    }

    // A failed leave may produce no further SDK updates to unhide the room.
    private func scheduleExpiry() {
        let deadline = departedRooms.values.min()
        guard deadline != nextExpiry else { return }
        expiryTask?.cancel()
        nextExpiry = deadline
        guard let deadline else {
            expiryTask = nil
            return
        }
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.nextExpiry = nil
            self.expiryTask = nil
            self.rebuildRoomSummaries()
        }
    }

    /// Shows a room again that was left moments ago and is joined anew.
    func roomJoined(id: String) {
        // Joining it is a newer choice than leaving it.
        PendingRoomLeaves.shared.undo(roomId: id, account: currentUserId)
        guard departedRooms.removeValue(forKey: id) != nil else { return }
        rebuildRoomSummaries()
    }

    /// Eagerly removes rooms from the list after a leave operation.
    ///
    /// The SDK will eventually deliver a diff that removes these rooms, but
    /// calling this immediately after `Room.leave()` avoids a visible delay.
    func removeRooms(ids: Set<String>) {
        // Not for good: if the leave did not take after all, the room shows again.
        let until = Date.now.addingTimeInterval(30)
        for id in ids { departedRooms[id] = until }
        rebuildRoomSummaries()
    }
}

// MARK: - Room Entry

/// Wraps a Matrix SDK `Room` and subscribes to `subscribeToRoomInfoUpdates` for live property changes.
///
/// Each ``RoomEntry`` owns a ``RoomSummary`` that it updates reactively when the SDK delivers
/// room info updates. This preserves object identity so SwiftUI can efficiently diff the room list.
@Observable
@MainActor
private final class RoomEntry: Identifiable {
    let id: String
    private(set) var room: Room
    let summary: RelayInterface.RoomSummary

    @ObservationIgnored private var roomInfoHandle: TaskHandle?
    @ObservationIgnored private var listenerTask: Task<Void, Never>?
    /// Asked for once per invitation, not at every update of the room.
    @ObservationIgnored private var askedForInviter = false
    /// Which lookup of the inviter may still answer: a later one, or the
    /// invitation ending, makes an earlier answer stale.
    @ObservationIgnored private var inviterRequest = 0
    @ObservationIgnored private var onInfoUpdated: (() -> Void)?
    @ObservationIgnored private weak var activityLog: ActivityLog?

    @ObservationIgnored private var onNotificationEvent: ((RoomNotificationEvent) -> Void)?
    @ObservationIgnored private var onCallStarted: ((String) -> Void)?
    @ObservationIgnored var onMediaBurst: ((Room) -> Void)?
    @ObservationIgnored var onIncomingMedia: ((MessageType) -> Void)?
    /// Told when a room that had been left has the user in it again.
    @ObservationIgnored var onReturned: ((String) -> Void)?
    /// Told when the user is in the room after not being in it, as after
    /// accepting an invitation.
    @ObservationIgnored var onJoined: ((Room) -> Void)?

    /// The SDK's membership as the app shows it; a knock counts as joined.
    static func relayMembership(_ membership: Membership) -> RelayInterface.RoomMembership {
        switch membership {
        case .invited: .invited
        case .joined: .joined
        case .left: .left
        case .banned: .banned
        case .knocked: .joined
        }
    }
    @ObservationIgnored private var hasBeenOut = false
    @ObservationIgnored private var highlightContextProvider: (() -> (userId: String?, keywords: [String]))?
    /// The timestamp (ms) of the last event we fired a notification for.
    @ObservationIgnored private var lastNotifiedEventTimestamp: UInt64 = 0
    @ObservationIgnored private var lastArchivedPreview: (UInt64, String?)?
    @ObservationIgnored private let sessionStarted: Date
    @ObservationIgnored private var announced = AnnouncedMessages()
    @ObservationIgnored private var hasReceivedInitialInfo = false
    @ObservationIgnored private var hasReceivedLiveInfo = false
    /// Counts the room references this entry has had.
    @ObservationIgnored private var roomGeneration = 0
    static func shortAddress(_ userId: String) -> String {
        guard userId.hasPrefix("@"), let end = userId.firstIndex(of: ":") else { return userId }
        return String(userId[userId.index(after: userId.startIndex)..<end])
    }

    @ObservationIgnored private var lastPlaceholderSound: Date?
    @ObservationIgnored private var nameTask: Task<Void, Never>?
    @ObservationIgnored private var callsAreNews = false
    @ObservationIgnored private var isRestartRefresh = false

    /// One sound a minute for a placeholder and the text that replaces it.
    private func takesPlaceholderSound() -> Bool {
        if let last = lastPlaceholderSound, Date.now.timeIntervalSince(last) < 60 { return false }
        lastPlaceholderSound = .now
        return true
    }
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// Counts the fetches of the latest event, so that one overtaken by a
    /// later fetch does not put its older answer back.
    @ObservationIgnored private var latestEventGeneration = 0
    @ObservationIgnored private var latestEventTask: Task<Void, Never>?
    /// Whether a fetch of the latest event that has not applied its answer
    /// yet was to check it for a notification.
    @ObservationIgnored private var owesNotificationCheck = false
    /// Whether a fetch has set what the latest event was, be it none.
    @ObservationIgnored private(set) var hasLatestEventBaseline = false
    /// The events seen so far at ``lastNotifiedEventTimestamp``: more than
    /// one may carry it, and an earlier of them shows again as the latest
    /// when a later one is removed.
    @ObservationIgnored private var eventKeysAtLastTimestamp: Set<String> = []
    private var catchUpKeys: Set<String> = []
    private var catchUpOrder: [String] = []

    func stop() {
        roomGeneration &+= 1
        onInfoUpdated = nil
        onCallStarted = nil
        latestEventGeneration &+= 1
        latestEventTask?.cancel()
        nameTask?.cancel()
        refreshTask?.cancel()
        listenerTask?.cancel()
        roomInfoHandle?.cancel()
        onIncomingMedia = nil
        onMediaBurst = nil
        onNotificationEvent = nil
    }

    deinit {
        latestEventTask?.cancel()
        roomInfoHandle?.cancel()
        listenerTask?.cancel()
        refreshTask?.cancel()
    }

    init(
        room: Room,
        sessionStarted: Date = .now,
        prioritizePreview: Bool = false,
        activityLog: ActivityLog? = nil,
        onInfoUpdated: (() -> Void)? = nil,
        onNotificationEvent: ((RoomNotificationEvent) -> Void)? = nil,
        onCallStarted: ((String) -> Void)? = nil,
        highlightContextProvider: (() -> (userId: String?, keywords: [String]))? = nil
    ) {
        self.sessionStarted = sessionStarted
        self.id = room.id()
        self.room = room
        self.activityLog = activityLog
        self.onInfoUpdated = onInfoUpdated
        self.onNotificationEvent = onNotificationEvent
        self.onCallStarted = onCallStarted
        self.highlightContextProvider = highlightContextProvider
        self.summary = RelayInterface.RoomSummary(
            id: room.id(),
            name: room.displayName() ?? room.id()
        )
        // As the SDK has it now, not assumed joined: an invitation accepted
        // before the first info arrives is then seen being joined.
        let membership = Self.relayMembership(room.membership())
        if summary.membership != membership { summary.membership = membership }

        summary.publishListOrder()

        // Fetch initial room info and start listening. Tracked like every
        // later refresh, so that one for a newer reference replaces it.
        let generation = roomGeneration
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await RoomRefreshGate.shared.acquire(urgent: prioritizePreview)
            defer { RoomRefreshGate.shared.release() }
            guard !Task.isCancelled else { return }
            await self.fetchAndApplyRoomInfo(generation: generation)
        }
    }

    /// Updates the underlying room reference in-place without replacing this entry.
    ///
    /// After a reconnect every room comes at once: none is ahead of others.
    func updateRoom(_ newRoom: Room, afterRestart: Bool = false, callsAreNews: Bool = true) {
        self.callsAreNews = callsAreNews
        isRestartRefresh = afterRestart
        assert(id == newRoom.id())
        latestEventGeneration &+= 1
        room = newRoom
        listenerTask?.cancel()
        roomInfoHandle?.cancel()
        roomInfoHandle = nil
        // An earlier refresh still under way is for a reference now replaced.
        refreshTask?.cancel()
        roomGeneration &+= 1
        let generation = roomGeneration

        // The SDK hands over a new reference when the room changes, a new
        // message included. Once the entry has its baseline, that message
        // must be checked for a notification, not taken as the baseline.
        let hasBaseline = hasLatestEventBaseline

        // Re-fetch info and re-subscribe on the new room reference: news,
        // so ahead of rooms still loading.
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await RoomRefreshGate.shared.acquire(urgent: hasBaseline && !afterRestart)
            defer { RoomRefreshGate.shared.release() }
            guard !Task.isCancelled else { return }
            await self.fetchAndApplyRoomInfo(checkNotification: hasBaseline, generation: generation)
            if generation == self.roomGeneration { self.isRestartRefresh = false }
        }
    }

    private func fetchAndApplyRoomInfo(checkNotification: Bool = false, generation: Int? = nil) async {
        guard let info = try? await room.roomInfo() else {
            // Listened to all the same, or the room would stay as it is until
            // the SDK hands over a new reference to it.
            if !Task.isCancelled, generation == nil || generation == roomGeneration { listenToRoomInfo() }
            return
        }
        // Answered for a reference since replaced: its counts are older.
        if let generation, generation != roomGeneration { return }
        applyRoomInfo(info, isInitialFetch: true)
        listenToRoomInfo()
        // Establish the latest-event baseline.
        await fetchAndApplyLatestEvent(checkNotification: checkNotification)
    }

    private func listenToRoomInfo() {
        // One subscription at a time: an earlier one would go on applying
        // what an old reference reports.
        listenerTask?.cancel()
        roomInfoHandle?.cancel()
        let (stream, continuation) = AsyncStream<RoomInfo>.makeStream()
        let listener = SDKListener<RoomInfo> { info in
            continuation.yield(info)
        }
        roomInfoHandle = room.subscribeToRoomInfoUpdates(listener: listener)

        listenerTask = Task { [weak self] in
            for await info in stream {
                guard let self, !Task.isCancelled else { break }
                self.applyRoomInfo(info)
            }
        }
    }

    /// The time of the clearing the SDK has confirmed with counts of zero.
    @ObservationIgnored private var confirmedClearing: Date?

    nonisolated static func shouldAnnounceCall(hasCall: Bool, hadCall: Bool, hasReceivedLiveInfo: Bool, isInitialFetch: Bool, sessionAge: TimeInterval) -> Bool {
        RoomOutagePolicy.shouldAnnounceCall(hasCall: hasCall, hadCall: hadCall, hasReceivedLiveInfo: hasReceivedLiveInfo, isInitialFetch: isInitialFetch, sessionAge: sessionAge)
    }

    private func applyRoomInfo(_ info: RoomInfo, isInitialFetch: Bool = false) {
        // Left, then in again by another device or the server: told apart
        // from a report made before the leave took effect by having been out.
        if info.membership == .left || info.membership == .banned {
            hasBeenOut = true
        } else if hasBeenOut {
            hasBeenOut = false
            onReturned?(id)
        }
        let previousNotifications = summary.notificationCount
        if summary.name != info.displayName ?? room.displayName() ?? id { summary.name = info.displayName ?? room.displayName() ?? id }
        if summary.topic != info.topic { summary.topic = info.topic }
        // For DM rooms without an explicit room avatar, fall back to the
        // first hero's avatar so the sidebar shows the other user's picture.
        if let explicit = info.avatarUrl, !explicit.isEmpty {
            if summary.avatarURL != explicit { summary.avatarURL = explicit }
        } else if info.heroes.count == 1, info.isDirect || info.joinedMembersCount == 2,
                  let heroAvatar = info.heroes.first?.avatarUrl, !heroAvatar.isEmpty {
            if summary.avatarURL != heroAvatar { summary.avatarURL = heroAvatar }
        } else {
            if summary.avatarURL != nil { summary.avatarURL = nil }
        }

        // Use the SDK's client-side unread counts. The server-side
        // notificationCount/highlightCount from /sync are not reliably
        // populated under sliding sync, so we use numUnreadMessages (which
        // counts "interesting" messages independently of push rules) and
        // numUnreadMentions (which counts mention/highlight events).
        //
        // When the room was optimistically marked as read, the SDK may still
        // report stale non-zero counts until it processes the read receipt.
        // Skip overwriting the cleared values in that case.
        let sdkNotifications = UInt(info.numUnreadMessages)
        let sdkHighlights = UInt(info.numUnreadMentions)
        if !isInitialFetch, info.membership == .joined, sdkNotifications != summary.lastKnownUnreadCount {
            onMediaBurst?(room)
        }
        if summary.lastKnownUnreadCount != sdkNotifications { summary.lastKnownUnreadCount = sdkNotifications }
        if summary.isOptimisticallyCleared {
            // Zeros may come within the cooldown, and then not again: what is
            // counted after them is new, however little it is. And a receipt
            // that never arrived must not hide the count for good.
            if sdkNotifications == 0 && sdkHighlights == 0 { confirmedClearing = summary.optimisticClearedAt }
            let isConfirmed = confirmedClearing != nil && confirmedClearing == summary.optimisticClearedAt
            let hasExpired = summary.optimisticClearedAt.map { Date.now.timeIntervalSince($0) >= 60 } ?? true
            if sdkNotifications == 0 && sdkHighlights == 0 {
                // A confirmed zero ends suppression immediately; no later update is required.
                if summary.isOptimisticallyCleared != false { summary.isOptimisticallyCleared = false }
                if summary.optimisticClearedAt != nil { summary.optimisticClearedAt = nil }
                if summary.highlightCount != 0 { summary.highlightCount = 0 }
            } else if sdkNotifications > summary.optimisticClearedBaseline || isConfirmed || hasExpired {
                // New messages arrived after the read receipt was sent.
                // Accept the SDK's values and clear the optimistic flag.
                if summary.isOptimisticallyCleared != false { summary.isOptimisticallyCleared = false }
                if summary.optimisticClearedAt != nil { summary.optimisticClearedAt = nil }
                if summary.notificationCount != sdkNotifications { summary.notificationCount = sdkNotifications }
                if summary.highlightCount != sdkHighlights { summary.highlightCount = sdkHighlights }
            }
            // Otherwise keep the optimistically-cleared zeros — the SDK
            // is still echoing stale counts from before the read receipt.
        } else {
            if summary.notificationCount != sdkNotifications { summary.notificationCount = sdkNotifications }
            if summary.highlightCount != sdkHighlights { summary.highlightCount = sdkHighlights }
        }
        if summary.isDirect != info.isDirect { summary.isDirect = info.isDirect }
        if summary.directUserId != (info.heroes.count == 1 ? info.heroes.first?.userId : nil) { summary.directUserId = info.heroes.count == 1 ? info.heroes.first?.userId : nil }
        if summary.canonicalAlias != info.canonicalAlias { summary.canonicalAlias = info.canonicalAlias }
        if summary.pinnedEventIds != info.pinnedEventIds { summary.pinnedEventIds = info.pinnedEventIds }
        if summary.isFavourite != info.isFavourite { summary.isFavourite = info.isFavourite }
        if summary.isLowPriority != info.isLowPriority { summary.isLowPriority = info.isLowPriority }
        if summary.isMarkedUnread != info.isMarkedUnread { summary.isMarkedUnread = info.isMarkedUnread }
        if summary.successorRoomId != info.successorRoom?.roomId { summary.successorRoomId = info.successorRoom?.roomId }
        // A call that was not there a moment ago is one to announce; one
        // found already running at launch is not.
        if Self.shouldAnnounceCall(hasCall: info.hasRoomCall, hadCall: summary.hasRoomCall, hasReceivedLiveInfo: hasReceivedLiveInfo, isInitialFetch: isInitialFetch && !(roomGeneration > 0 && callsAreNews), sessionAge: Date.now.timeIntervalSince(sessionStarted)) {
            onCallStarted?(id)
        }
        let ownInCall = highlightContextProvider?().userId.map { info.activeRoomCallParticipants.contains($0) } ?? false
        if summary.ownUserInRoomCall != ownInCall { summary.ownUserInRoomCall = ownInCall }
        if summary.hasRoomCall != info.hasRoomCall { summary.hasRoomCall = info.hasRoomCall }
        if !isInitialFetch { hasReceivedLiveInfo = true }

        let membership = Self.relayMembership(info.membership)
        // Unchanged values are not set: each set redraws the row.
        if summary.membership != membership {
            let wasJoined = summary.membership == .joined
            summary.membership = membership
            if membership == .joined, !wasJoined { onJoined?(room) }
        }

        // Fetch inviter details for invited rooms, once.
        if info.membership != .invited, askedForInviter || summary.inviterName != nil {
            askedForInviter = false
            inviterRequest &+= 1
            summary.inviterName = nil
            summary.inviterAvatarURL = nil
            summary.inviterUserId = nil
        }
        if info.membership == .invited, summary.inviterName == nil, !askedForInviter {
            askedForInviter = true
            inviterRequest &+= 1
            let request = inviterRequest
            Task { [weak self] in
                guard let self else { return }
                do {
                    let inviter = try await self.room.inviter()
                    guard self.inviterRequest == request, let inviter else { return }
                    self.summary.inviterName = inviter.displayName ?? inviter.userId
                    self.summary.inviterAvatarURL = inviter.avatarUrl
                    self.summary.inviterUserId = inviter.userId
                } catch {
                    // Asked again at the room's next update.
                    if self.inviterRequest == request { self.askedForInviter = false }
                }
            }
        }

        // Map SDK notification mode to RelayInterface type
        if let sdkMode = info.cachedUserDefinedNotificationMode {
            let mode: RelayInterface.RoomNotificationMode = switch sdkMode {
            case .allMessages: .allMessages
            case .mentionsAndKeywordsOnly: .mentionsAndKeywordsOnly
            case .mute: .mute
            }
            if summary.notificationMode != mode { summary.notificationMode = mode }
        } else {
            if summary.notificationMode != nil { summary.notificationMode = nil }
        }

        // Log significant room info changes (notification count transitions).
        if summary.notificationCount != previousNotifications {
            var meta = ["roomName": summary.name]
            if let alias = summary.canonicalAlias {
                meta["roomAlias"] = alias
            }
            activityLog?.log(
                category: .roomList, severity: .debug, source: "RoomEntry",
                summary: "Room info updated: \(summary.canonicalAlias ?? summary.name)",
                detail: "Notifications: \(previousNotifications) → \(summary.notificationCount), highlights: \(summary.highlightCount)",
                roomId: id,
                metadata: meta
            )
        }

        let shouldCheckNotification = hasReceivedInitialInfo
        hasReceivedInitialInfo = true

        // During the initial fetch, fetchAndApplyRoomInfo() awaits the
        // latest event inline so the timestamp is ready before the first
        // resort.  Skip the detached Task here to avoid a duplicate fetch.
        guard !isInitialFetch else { return }

        // Fetch the latest event, update the message preview, and check
        // for new notification-worthy events in a single task.
        //
        // The room info update fires before the SDK's event cache is
        // guaranteed to have the new event available via latestEvent().
        // When the fetched event has the same timestamp as the last one
        // we processed, we yield briefly (up to 2 retries at 50ms) to
        // give the SDK time to flush the event into its cache.
        refreshLatestEvent(checkNotification: shouldCheckNotification)
    }

    /// Whether a fetch of the latest event is under way.
    @ObservationIgnored private var isRefreshingLatestEvent = false
    /// Set when the room changed during that fetch: whether the fetch that
    /// must follow checks for a notification.
    @ObservationIgnored private var nextLatestEventCheck: Bool?

    /// Fetches the latest event, one fetch at a time. A sync burst updates a
    /// room many times, and all updates during a fetch need just one more.
    private func refreshLatestEvent(checkNotification: Bool) {
        guard !isRefreshingLatestEvent else {
            nextLatestEventCheck = (nextLatestEventCheck ?? false) || checkNotification
            return
        }
        isRefreshingLatestEvent = true
        latestEventTask = Task { [weak self] in
            var next: Bool? = checkNotification
            while let check = next {
                guard let self, !Task.isCancelled else { return }
                if check {
                    // May be a message to announce, so it does not queue.
                    await self.fetchAndApplyLatestEvent(checkNotification: true)
                } else {
                    await RoomRefreshGate.shared.acquire()
                    if !Task.isCancelled { await self.fetchAndApplyLatestEvent(checkNotification: false) }
                    RoomRefreshGate.shared.release()
                }
                next = self.nextLatestEventCheck
                self.nextLatestEventCheck = nil
            }
            self?.isRefreshingLatestEvent = false
        }
    }

    /// Fetches the room's latest event, updates the message preview, and
    /// optionally checks for notification-worthy activity.
    ///
    /// Called inline during the initial room info fetch (so the timestamp
    /// is available before the first sort) and from a detached Task during
    /// live room info updates.
    private func fetchAndApplyLatestEvent(checkNotification: Bool) async {
        latestEventGeneration &+= 1
        let generation = latestEventGeneration
        // A fetch that overtakes one still under way answers for it too:
        // what that one was to check for a notification, this one checks.
        // Before any fetch has set what the latest event was, there is
        // nothing to tell a new message by: an old one would be announced.
        let hadEarlierEvent = lastNotifiedEventTimestamp > 0
        let checkNotification = checkNotification || owesNotificationCheck
        owesNotificationCheck = checkNotification
        var latest = await room.latestEvent()
        var eventInfo = Self.extractEventInfo(from: latest)

        // Retry if the event looks stale (same timestamp as what we
        // already processed).  Two short retries cover the common
        // case where the event cache lags by a few milliseconds.
        // Not after a reconnect: most rooms have nothing new, and each would
        // hold its place in the queue for nothing.
        if checkNotification, !isRestartRefresh,
           let ts = eventInfo?.timestamp,
           ts <= lastNotifiedEventTimestamp {
            for _ in 0 ..< 2 {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                latest = await room.latestEvent()
                eventInfo = Self.extractEventInfo(from: latest)
                if let newTs = eventInfo?.timestamp, newTs > lastNotifiedEventTimestamp {
                    break
                }
            }
        }
        guard !Task.isCancelled, generation == latestEventGeneration else { return }
        // Room list replacement can deliver a new baseline without an unread
        // counter increment. Coalesce it with any notification for the same room.
        if let eventInfo, summary.membership == .joined,
           lastArchivedPreview?.0 != eventInfo.timestamp || lastArchivedPreview?.1 != eventInfo.body {
            let hadPreview = lastArchivedPreview != nil
            lastArchivedPreview = (eventInfo.timestamp, eventInfo.body)
            if hadPreview || Date(timeIntervalSince1970: Double(eventInfo.timestamp) / 1000) >= sessionStarted {
                onMediaBurst?(room)
            }
        }
        // Muted rooms may have neither a notification nor a mounted timeline.
        if summary.membership == .joined,
           case .remote(let timestamp, _, _, _, .msgLike(let content)) = latest,
           Date(timeIntervalSince1970: Double(timestamp) / 1000) >= sessionStarted,
           case .message(let message) = content.kind {
            onIncomingMedia?(message.msgType)
        }
        let preview = await Self.extractPreview(from: latest)
        guard !Task.isCancelled, generation == latestEventGeneration else { return }
        // The event is ready. Resolving an author's display name may need
        // additional I/O and must not delay showing the text or timestamp.
        let sender = eventInfo?.senderId
        var author = eventInfo?.author
        if let sender, sender == summary.lastSenderId, author == sender,
           let known = summary.lastAuthor, known != sender {
            author = known
        }
        if summary.lastSenderId != sender { summary.lastSenderId = sender }
        if summary.lastMessage != preview.text { summary.lastMessage = preview.text }
        let orderingDate = preview.date.map { min($0, Date.now) }
        if summary.lastMessageTimestamp != orderingDate { summary.lastMessageTimestamp = orderingDate }
        if summary.lastAuthor != author { summary.lastAuthor = author }
        if let eventInfo, !eventInfo.isEdit, let sender, let body = eventInfo.body,
           summary.membership == .joined {
            let message = RelayInterface.RoomSummary.ChatMessagePreview(
                timestamp: eventInfo.timestamp, sender: sender,
                // The name may still be on its way, as for a notification.
                author: author == sender ? author.map(Self.shortAddress) : author, body: body
            )
            if summary.latestChatMessage != message { summary.latestChatMessage = message }
        }
        onInfoUpdated?()

        if let sender, author == sender {
            let reference = room
            let roomVersion = roomGeneration
            let refresh = refreshTask
            nameTask?.cancel()
            nameTask = Task { [weak self] in
                // Run after the refresh has released its slot.
                await refresh?.value
                await RoomRefreshGate.names.acquire()
                defer { RoomRefreshGate.names.release() }
                guard !Task.isCancelled, let self, roomVersion == self.roomGeneration, generation == self.latestEventGeneration,
                      let name = try? await reference.memberDisplayName(userId: sender), !name.isEmpty,
                      roomVersion == self.roomGeneration, generation == self.latestEventGeneration else { return }
                self.summary.lastAuthor = name
                self.onInfoUpdated?()
            }
        }

        // A fetch begun after this one has the newer answer, or will have.
        guard !Task.isCancelled, generation == latestEventGeneration else { return }
        owesNotificationCheck = false
        hasLatestEventBaseline = true

        if summary.lastAuthor != author { summary.lastAuthor = author }

        guard let eventInfo else { return }

        // The SDK's latest event carries no event ID (LatestEventValue has
        // only timestamp, sender and content), so sender and what was sent
        // tell apart two messages of the same millisecond.
        let eventKey = (eventInfo.senderId ?? "") + "\u{1F}" + (eventInfo.body ?? "")
        let timing = RelayInterface.RoomNotificationTiming.classify(
            timestampMilliseconds: eventInfo.timestamp, sessionStarted: sessionStarted,
            hasEarlierEvent: hadEarlierEvent
        )
        let isCatchUp = timing == .catchUp
        guard checkNotification, timing != .baseline else {
            lastNotifiedEventTimestamp = min(eventInfo.timestamp, UInt64(Date.now.timeIntervalSince1970 * 1000))
            eventKeysAtLastTimestamp = eventInfo.body == nil ? [] : [eventKey]
            return
        }

        // Sender timestamps cannot gate receipt: a future-dated event must
        // not suppress later arrivals. Live deduplication below uses event IDs.
        guard eventInfo.body != nil else { return }

        // An edit changes a message already shown; it is not a new one.
        guard !eventInfo.isEdit else { return }

        let roomName = summary.name
        let roomId = id
        let isDirect = summary.isDirect
        let mode = summary.notificationMode
        let highlightContext = highlightContextProvider?()

        // Don't notify for our own messages.
        if let userId = highlightContext?.userId,
           eventInfo.senderId == userId {
            return
        }

        // A later snapshot can supply the text for a noted encrypted event.
        let catchUpKey = "\(eventInfo.timestamp)|\(eventKey)"
        // Repeated snapshots must not consume another pending event from the
        // same sender and millisecond.
        guard !catchUpKeys.contains(catchUpKey) else { return }
        let decryptedID = announced.takeDecryptedID(timestamp: eventInfo.timestamp, sender: eventInfo.senderId ?? "")
        let decrypted = decryptedID != nil
        guard isCatchUp || decrypted else { return }
        catchUpKeys.insert(catchUpKey)
        catchUpOrder.append(catchUpKey)
        if catchUpOrder.count > 2_000 { catchUpKeys.remove(catchUpOrder.removeFirst()) }

        // Catch-up mentions are emitted only by announce(_:) after push-rule
        // evaluation and event-ID deduplication. Latest snapshots only feed the digest.
        let isMention = MentionNotificationPolicy.isMention(
            pushResult: nil, userIDs: eventInfo.mentions?.userIds ?? [],
            currentUserID: highlightContext?.userId, body: eventInfo.body ?? "",
            keywords: highlightContext?.keywords ?? [], requiresEvaluation: isCatchUp)

        onNotificationEvent?(RoomNotificationEvent(
            roomId: roomId,
            roomName: roomName,
            // The name may still be on its way: better the short form of the
            // address than all of it.
            messageAuthor: author == eventInfo.senderId ? author.map(Self.shortAddress) : author,
            messageBody: eventInfo.body, focusText: eventInfo.focusText,
            isMention: isMention,
            isDirect: isDirect,
            notificationMode: mode,
            bridgeEventID: decryptedID, isCatchUp: isCatchUp,
            senderId: eventInfo.senderId,
            senderAvatarURL: eventInfo.avatarURL,
            roomAvatarURL: summary.avatarURL,
            photo: eventInfo.photo,
            removesID: decrypted && !announced.hasUndecrypted ? "utd-\(id)" : nil, playsSound: !decrypted || takesPlaceholderSound(),
            isInThread: eventInfo.threadRoot != nil, threadRoot: eventInfo.threadRoot
        ))
    }

    /// Information extracted from the latest event for notification purposes.
    struct LatestEventInfo {
        let timestamp: UInt64
        let senderId: String?
        let author: String?
        let body: String?
        let mentions: Mentions?
        var focusText: String?
        var avatarURL: String?
        var photo: NotificationPhoto?
        /// An edit: the message it changes was already announced.
        var isEdit = false
        var threadRoot: String?
    }

    /// Preview information extracted from the latest event.
    nonisolated struct PreviewInfo: Sendable {
        let text: AttributedString?
        let date: Date?
    }

    /// Extracts notification-relevant information from a latest event snapshot.
    private static func extractEventInfo(from latest: LatestEventValue) -> LatestEventInfo? {
        let timestamp: UInt64
        let senderId: String?
        let profile: ProfileDetails
        let content: TimelineItemContent

        switch latest {
        case .remote(let ts, let s, _, let p, let c):
            timestamp = UInt64(ts)
            senderId = s
            profile = p
            content = c
        case .local(let ts, let s, let p, let c, _):
            timestamp = UInt64(ts)
            senderId = s
            profile = p
            content = c
        case .remoteInvite(let ts, let s, let p):
            let author: String? = if case .ready(let name, _, _) = p { name ?? s } else { s }
            return LatestEventInfo(
                timestamp: UInt64(ts), senderId: s,
                author: author, body: "Invited you to join", mentions: nil
            )
        case .none:
            return nil
        }

        let author: String? = switch profile {
        case .ready(let displayName, _, _): displayName ?? senderId
        default: senderId
        }

        let avatarURL: String? = if case .ready(_, _, let url) = profile { url } else { nil }

        var body: String?
        var focusText: String?
        var mentions: Mentions?
        var photo: NotificationPhoto?
        var isEdit = false
        var threadRoot: String?
        if case .msgLike(let msgLike) = content {
            threadRoot = msgLike.threadRoot
            switch msgLike.kind {
            case .message(let mc):
                isEdit = mc.isEdited
                mentions = mc.mentions
                body = notificationBody(mc.msgType)
                focusText = filterText(mc.msgType)
                photo = Self.photo(in: mc.msgType)
            case .sticker(_, let info, let source):
                body = "Sent a sticker"
                focusText = ""
                photo = NotificationPhoto(source: info.thumbnailSource ?? source,
                                          size: info.thumbnailSource == nil ? info.size : info.thumbnailInfo?.size)
            case .poll: body = "Started a poll"; focusText = ""
            default: break
            }
        }

        return LatestEventInfo(
            timestamp: timestamp, senderId: senderId,
            author: author, body: body, mentions: mentions, focusText: focusText,
            avatarURL: avatarURL, photo: photo, isEdit: isEdit, threadRoot: threadRoot
        )
    }

    nonisolated private static func filterText(_ type: MessageType) -> String? {
        switch type {
        case .text(let text): NotificationBodyText.plain(text.body, formatted: text.formatted?.body)
        case .notice(let text): NotificationBodyText.plain(text.body, formatted: text.formatted?.body)
        case .emote(let text): text.body
        // Known media has no searchable text. nil is reserved for unknown content.
        case .image, .video, .audio, .file, .gallery, .location: ""
        default: nil
        }
    }

    nonisolated private static func photo(in type: MessageType) -> NotificationPhoto? {
        switch type {
        case .image(let image): NotificationPhoto(image)
        case .video(let video): NotificationPhoto(video)
        case .file(let file) where NotificationBodyText.isVideo(file):
            NotificationPhoto(movie: file.source, poster: file.info?.thumbnailSource, size: file.info?.thumbnailInfo?.size)
        default: nil
        }
    }

    /// What a banner says of a message; `nil` for what is not announced.
    nonisolated private static func notificationBody(_ type: MessageType) -> String? {
        switch type {
        case .text(let content): NotificationBodyText.plain(content.body, formatted: content.formatted?.body)
        case .image(let image): NotificationBodyText.caption(image.caption, formatted: image.formattedCaption?.body, fallback: "Sent an image")
        case .video(let video): NotificationBodyText.caption(video.caption, formatted: video.formattedCaption?.body, fallback: "Sent a video")
        case .audio: "Sent audio"
        case .file(let file) where NotificationBodyText.isVideo(file):
            NotificationBodyText.caption(file.caption, formatted: file.formattedCaption?.body, fallback: "Sent a video")
        case .file: "Sent a file"
        case .emote(let content): "* \(content.body)"
        case .notice(let content): NotificationBodyText.plain(content.body, formatted: content.formatted?.body)
        case .location: "Shared a location"
        case .gallery: "Sent a gallery"
        case .other: nil
        }
    }

    /// Announces a message as the sync brings it. The latest event alone
    /// would skip all but the last of several that arrive together.
    ///
    /// Messages from before the session are left to the catch-up, and one that
    /// cannot be read yet to the latest event, which changes once it can.
    func announce(_ item: NotificationItem) {
        guard case .timeline(let event) = item.event else { return }
        let timestamp = UInt64(event.timestamp())
        let sender = event.senderId()
        let isCatchUp = RelayInterface.RoomNotificationTiming.classify(
            timestampMilliseconds: timestamp, sessionStarted: sessionStarted, hasEarlierEvent: true
        ) != .live
        let context = highlightContextProvider?()
        guard sender != context?.userId else { return }
        let content = try? event.content()
        if case .messageLike(.rtcNotification(let type, let expiry, let intent)) = content,
           type == .ring, Date(timeIntervalSince1970: Double(expiry) / 1000) > .now {
            onNotificationEvent?(RoomNotificationEvent(
                roomId: id, roomName: summary.name, messageAuthor: item.senderInfo.displayName,
                messageBody: nil, isMention: false, isDirect: summary.isDirect,
                notificationMode: summary.notificationMode, callEventId: event.eventId(),
                callExpiresAt: Date(timeIntervalSince1970: Double(expiry) / 1000), callIsVideo: intent == .video))
            return
        }
        if case .messageLike(.roomEncrypted) = content {
            guard !isCatchUp || item.hasMention == true,
                  announced.noteUndecrypted(eventID: event.eventId(), timestamp: timestamp, sender: sender) else { return }
            let sound = takesPlaceholderSound()
            onNotificationEvent?(RoomNotificationEvent(
                roomId: id, roomName: summary.name,
                messageAuthor: item.senderInfo.displayName ?? Self.shortAddress(sender),
                messageBody: "New encrypted message", isMention: item.hasMention == true,
                isDirect: summary.isDirect, notificationMode: summary.notificationMode,
                bridgeEventID: event.eventId(), isCatchUp: isCatchUp, senderId: sender,
                senderAvatarURL: item.senderInfo.avatarUrl,
                roomAvatarURL: item.roomInfo.avatarUrl ?? summary.avatarURL, photo: nil,
                replacementID: "utd-\(id)", playsSound: sound
            ))
            return
        }
        let raw = item.rawEvent.data(using: .utf8).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
        let relation = (raw?["content"] as? [String: Any])?["m.relates_to"] as? [String: Any]
        let inThread = relation?["rel_type"] as? String == "m.thread"
        let body: String?
        var focusText: String?
        let photo: NotificationPhoto?
        var reactionTarget: String?
        if case .messageLike(.reactionContent(let target)) = content {
            reactionTarget = target
            body = NotificationBodyText.reaction(relation, target: target)
            focusText = ""
            photo = nil
        } else if case .messageLike(.sticker) = content {
            body = "Sent a sticker"
            focusText = ""
            photo = NotificationBodyText.stickerSource(raw?["content"] as? [String: Any]).map { NotificationPhoto(source: $0) }
        } else if case .messageLike(.roomMessage(let type, _)) = content {
            body = Self.notificationBody(type)
            focusText = Self.filterText(type)
            photo = Self.photo(in: type)
        } else {
            switch content {
            case .messageLike(.poll): focusText = ""
            default: break
            }
            body = RoomOutagePolicy.notificationDescription(eventType: raw?["type"] as? String)
            photo = nil
        }
        guard let body else { return }
        let decrypted = announced.admitDecrypted(eventID: event.eventId())
        guard decrypted || announced.admitSynced(eventID: event.eventId()) else { return }
        if decrypted { _ = announced.admitSynced(eventID: event.eventId()) }
        let highlight = item.actions?.compactMap { action -> Bool? in
            if case .setTweak(.highlight(let value)) = action { return value }
            return nil
        }.last
        let mentions = (raw?["content"] as? [String: Any])?["m.mentions"] as? [String: Any]
        let isMention = MentionNotificationPolicy.isMention(
            pushResult: item.hasMention, highlight: highlight,
            userIDs: mentions?["user_ids"] as? [String] ?? [],
            currentUserID: context?.userId, body: body, keywords: context?.keywords ?? [])
        guard !isCatchUp || isMention else { return }
        onNotificationEvent?(RoomNotificationEvent(
            roomId: id,
            roomName: summary.name,
            messageAuthor: item.senderInfo.displayName ?? Self.shortAddress(sender),
            messageBody: body, focusText: focusText,
            isMention: isMention,
            isDirect: summary.isDirect,
            notificationMode: summary.notificationMode,
            messageEventId: event.eventId(), isCatchUp: isCatchUp,
            senderId: sender,
            senderAvatarURL: item.senderInfo.avatarUrl,
            roomAvatarURL: item.roomInfo.avatarUrl ?? summary.avatarURL,
            photo: photo,
            removesID: decrypted && !announced.hasUndecrypted ? "utd-\(id)" : nil,
            playsSound: (item.isNoisy ?? true) && (!decrypted || takesPlaceholderSound()),
            isInThread: inThread, threadRoot: inThread ? relation?["event_id"] as? String : nil,
            reactionTarget: reactionTarget
        ))
    }

    /// Extracts a message preview from a latest event snapshot.
    // swiftlint:disable:next identifier_name
    @concurrent private static func extractPreview(from latest: LatestEventValue) async -> PreviewInfo {
        let content: TimelineItemContent
        let timestamp: Timestamp

        switch latest {
        case .remote(let ts, _, _, _, let c):
            content = c
            timestamp = ts
        case .remoteInvite(let ts, _, _):
            let date = Date(timeIntervalSince1970: TimeInterval(ts) / 1000)
            return PreviewInfo(text: AttributedString("Invited you to join"), date: date)
        case .local(let ts, _, _, let c, _):
            content = c
            timestamp = ts
        case .none:
            return PreviewInfo(text: nil, date: nil)
        }

        let date = Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000)
        let preview = contentPreview(content)
        return PreviewInfo(text: preview, date: date)
    }

    // swiftlint:disable:next cyclomatic_complexity
    nonisolated private static func contentPreview(_ content: TimelineItemContent) -> AttributedString? {
        // swiftlint:disable identifier_name
        switch content {
        case .msgLike(let msgLike):
            switch msgLike.kind {
            case .message(let mc):
                switch mc.msgType {
                case .text(let t): return Self.parseMarkdown(t.body)
                case .image: return AttributedString("Sent an image")
                case .video: return AttributedString("Sent a video")
                case .audio: return AttributedString("Sent audio")
                case .file: return AttributedString("Sent a file")
                case .emote(let e): return Self.parseMarkdown("* \(e.body)")
                case .notice(let n): return Self.parseMarkdown(n.body)
                case .location: return AttributedString("Shared a location")
                case .gallery: return AttributedString("Sent a gallery")
                case .other: return nil
                }
            case .sticker: return AttributedString("Sent a sticker")
            case .poll: return AttributedString("Started a poll")
            case .redacted: return AttributedString("Message deleted")
            case .unableToDecrypt: return AttributedString("Encrypted message")
            case .liveLocation: return AttributedString("Sharing live location")
            case .other: return nil
            }
        case .roomMembership(let userId, let userDisplayName, let change, _):
            let name = userDisplayName ?? userId
            return TimelineMessageMapper.membershipDescription(name: name, change: change)
        case .profileChange(let displayName, let prevDisplayName, let avatarUrl, let prevAvatarUrl):
            return TimelineMessageMapper.profileChangeDescription(
                displayName: displayName,
                prevDisplayName: prevDisplayName,
                avatarUrl: avatarUrl,
                prevAvatarUrl: prevAvatarUrl
            )
        case .state(let stateKey, let content):
            let (body, _) = TimelineMessageMapper.describeStateEvent(
                content,
                stateKey: stateKey,
                senderDisplayName: nil,
                senderId: ""
            )
            guard let body else { return nil }
            return AttributedString(body)
        // A call's ring is often a room's latest event; without this the
        // preview line was left empty.
        case .callInvite, .rtcNotification:
            return AttributedString("Started a call")
        default: return nil
        }
        // swiftlint:enable identifier_name
    }

    /// Parses a raw message body as inline Markdown, falling back to plain text on failure.
    nonisolated private static func parseMarkdown(_ body: String) -> AttributedString {
        // swiftlint:disable:next identifier_name
        if let md = try? AttributedString(
            markdown: body,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return md
        }
        return AttributedString(body)
    }
}

/// FIFO admission keeps early rooms responsive without flooding the SDK with fetches.
@MainActor
final class RoomRefreshGate {
    static let shared = RoomRefreshGate()
    /// Names may take a request for all members each: few at a time, and
    /// apart from what every room needs.
    static let names = RoomRefreshGate(capacity: 4)
    private let capacity: Int
    private var active = 0
    private var waiters = Queue()
    /// Rooms with a new message: let in before the rooms still loading, or
    /// a message would wait behind thousands of them to show.
    private var urgent = Queue()
    /// Urgent ones let in since a waiting room last was: rooms still loading
    /// get a turn now and then, however busy the account.
    private var urgentStreak = 0

    init(capacity: Int = 8) { self.capacity = capacity }

    func acquire(urgent isUrgent: Bool = false) async {
        if active < capacity { active += 1; return }
        await withCheckedContinuation { continuation in
            if isUrgent { urgent.push(continuation) } else { waiters.push(continuation) }
        }
    }

    func release() {
        if !urgent.isEmpty, urgentStreak < 3 || waiters.isEmpty {
            urgentStreak += 1
            urgent.pop()?.resume()
        } else if let next = waiters.pop() {
            urgentStreak = 0
            next.resume()
        } else {
            active -= 1
        }
    }

    var waiting: Int { urgent.count + waiters.count }

    /// First in, first out, without moving every element on each take.
    private struct Queue {
        private var items: [CheckedContinuation<Void, Never>] = []
        private var head = 0
        var isEmpty: Bool { head == items.count }
        var count: Int { items.count - head }
        mutating func push(_ item: CheckedContinuation<Void, Never>) { items.append(item) }
        mutating func pop() -> CheckedContinuation<Void, Never>? {
            guard head < items.count else { return nil }
            let item = items[head]
            head += 1
            if head > 64, head * 2 > items.count {
                items.removeFirst(head)
                head = 0
            }
            return item
        }
    }
}
