// swiftlint:disable file_length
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

import AuthenticationServices
import CoreGraphics
import struct CryptoKit.SHA256
import Foundation
import RelayInterface
import Synchronization

/// Device-local preferences use a separate namespace for every account and room.
public nonisolated enum ConversationPreferences {
    public static func key(account: String, room: String) -> String {
        accountPrefix(account) + digest(room)
    }

    private static func digest(_ value: String) -> String {
        let hex = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(value.utf8)) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func accountPrefix(_ account: String) -> String {
        "conversation." + digest(account) + "."
    }

    public static func photoURL(key: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "ConversationPhotos", directoryHint: .isDirectory)
            .appendingPathComponent(key + ".jpg")
    }

    static func forget(account: String) {
        let prefix = accountPrefix(account)
        let store = UserDefaults.standard
        for name in store.dictionaryRepresentation().keys where name.hasPrefix(prefix) {
            store.removeObject(forKey: name)
        }
        let folder = photoURL(key: prefix).deletingLastPathComponent()
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            where url.lastPathComponent.hasPrefix(prefix) && url.pathExtension == "jpg" {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public static func publicReceipts(account: String?, room: String, defaults: UserDefaults = .standard) -> Bool {
        guard let account, !account.isEmpty else { return false }
        let choice = defaults.string(forKey: key(account: account, room: room) + ".receipts")
        switch choice {
        case "on": return true
        case "off": return false
        default: return defaults.object(forKey: "safety.sendReadReceipts") as? Bool ?? true
        }
    }
}

/// The concrete implementation of ``MatrixServiceProtocol`` backed by the Matrix Rust SDK.
///
/// ``MatrixService`` acts as a thin facade that coordinates several focused sub-services:
/// - ``AuthenticationService`` — login, session restore, OAuth/OIDC
/// - ``SyncManager`` — sync lifecycle and state observation
/// - ``RoomListManager`` — room list polling and sorting
/// - ``MediaService`` — avatar and media caching/fetching
///
/// This class is `@Observable` and `@MainActor`-isolated so that SwiftUI views can bind
/// directly to its published state.
@Observable
// swiftlint:disable:next type_body_length
public final class MatrixService: MatrixServiceProtocol {

    public internal(set) var authState: AuthState = .unknown
    public var lastSyncedAt: Date? { syncManager.lastSyncedAt }
    public var syncDiagnostics: SyncDiagnostics { syncManager.diagnostics }
    /// Messages the SDK has not yet sent, those it tries again included.
    public var messagesWaiting: Int { pendingQueueItems.count }
    public var liveChatsConnected: Int { liveChats.values.count { $0.isConnected } }
    /// The last connection does not end, so none can follow.
    public var isSyncStopOverdue: Bool { syncManager.isStopOverdue }

    /// A mark to ask ``hasAnswered(since:)`` about later.
    public func syncMark() -> SyncMark {
        var mark = syncManager.answers.mark()
        if case .loggedIn(let account) = authState { mark.account = account }
        return mark
    }

    /// Whether the server has answered a sync asked for after `mark`: the second
    /// answer since then, or the first to a service started since. False once
    /// sync is stopped, until it is started and answered again, and for a mark
    /// taken with another account signed in.
    public func hasAnswered(since mark: SyncMark) -> Bool {
        guard case .loggedIn(let account) = authState, mark.account == nil || mark.account == account else { return false }
        return syncManager.answers.hasAnswered(since: mark)
    }
    public var syncState: SyncState { syncManager.syncState }
    public var rooms: [RelayInterface.RoomSummary] { roomListManager.rooms }
    public func publishedRoom(_ id: String) -> RelayInterface.RoomSummary? {
        roomListManager.publishedRoom(id)
    }

    /// Event IDs the sync has brought, by room, for the icon badge.
    public var syncedEventIDs: [String: [String]] { roomListManager.syncedEventIDs }
    public var settledEventIDs: [String: [String]] { roomListManager.settledEventIDs }
    /// Whether ``rooms`` has come from the server whole since the sync was last
    /// started: the first answers bring only the top of the list. An answer
    /// takes a moment longer to be in the rooms.
    public var hasWholeRoomList: Bool {
        syncState == .running && roomListManager.hasWholeList(answers: syncManager.answers.given)
    }
    public var spaces: [RelayInterface.RoomSummary] { spaceListManager.spaces }

    public var isSyncing: Bool { syncState == .syncing || syncState == .running }
    public var hasLoadedRooms: Bool { roomListManager.hasLoadedRooms }
    public var isNetworkConnected: Bool { networkMonitor.isConnected }
    public var isReconnecting: Bool { syncManager.isReconnecting }
    public var isSyncFailing: Bool { syncManager.isSyncFailing }
    public var reconnectAllowedAt: Date? {
        syncManager.retryNotBefore > .now ? syncManager.retryNotBefore : nil
    }

    public private(set) var isSessionVerified: Bool = false
    public private(set) var hasCheckedVerificationState: Bool = false
    public var pendingVerificationRequest: IncomingVerificationRequest?
    public var shouldPresentVerificationSheet: Bool = false
    public var pendingDeepLink: MatrixURI?
    public let errorReporter = ErrorReporter()

    /// Called with the room when a call starts in it. The app rings and
    /// posts a notification; the service only reports.
    public var onCallStarted: ((RelayInterface.RoomSummary) -> Void)? {
        didSet {
            let handler = onCallStarted
            roomListManager.onCallStarted = { [weak self] roomId in
                guard let self, let summary = self.publishedRoom(roomId) else { return }
                handler?(summary)
            }
        }
    }

    /// Callback invoked when a room has new notification-worthy unread activity.
    ///
    /// The app layer sets this to post system notifications. The callback
    /// provides the room name, room ID, message body, and whether it's a mention.
    public var onNotificationEvent: ((RoomNotificationEvent) -> Void)? {
        didSet {
            let externalHandler = onNotificationEvent
            roomListManager.onNotificationEvent = { [weak self] event in
                externalHandler?(event)
                // Donate an incoming message intent for share sheet suggestions.
                guard let self else { return }
                self.historyFetcher.noteActivity(in: event.roomId)
                if let roomSummary = self.publishedRoom(event.roomId) {
                    self.intentDonation.donateIncomingMessage(
                        roomSummary: roomSummary,
                        senderName: event.messageAuthor
                    )
                }
            }
        }
    }

    /// Whether conversations may be suggested to macOS for the share sheet.
    ///
    /// The app turns this off while notifications are set to reveal nothing:
    /// the suggestions would hand macOS the same names. Turning it off also
    /// withdraws the suggestions already made.
    @ObservationIgnored public var allowsShareSuggestions = true {
        didSet {
            let allowed = allowsShareSuggestions
            Task { await intentDonation.setEnabled(allowed) }
        }
    }

    /// Fetches the rooms' history in the background, for search and for
    /// reading back without waiting.
    @ObservationIgnored public private(set) var historyFetcher: HistoryFetcher!

    // MARK: - Private State

    var client: ClientProxy? {
        didSet {
            if client !== oldValue {
                stopLiveChats()
                observeClientSending()
                if client != nil { updateLiveChats() }
                if let client {
                    ApiLink.shared.connect(log: _activityLog) { [weak client] in client.flatMap(Self.chatCredentials) }
                } else {
                    ApiLink.shared.disconnect()
                    SessionFigures.shared.reset()
                }
            }
            indexRebuildRequested = false
            if client !== oldValue {
                incomingMedia?.stop()
                incomingMedia = client.map { owner in
                    IncomingMediaQueue { [weak owner] source in
                        guard let owner else { throw CancellationError() }
                        let key = MediaService.mediaKey(source.url(), source.toJson())
                        let archive = ContentArchive.shared
                        if await archive.hasHistoryFile(key, account: owner.userID, expectedSize: nil) { return }
                        try Task.checkCancellation()
                        let file = try await owner.getMediaFile(mediaSource: source, filename: nil,
                            mimeType: "application/octet-stream", useCache: true)
                        defer { withExtendedLifetime(file) {} }
                        try await archive.retainHistoryFile(key, account: owner.userID,
                            source: URL(fileURLWithPath: try file.path()), expectedSize: nil)
                    }
                }
                incomingMedia?.mayDownload = { SystemConditions.shared.now.mayPrefetch }
                incomingMedia?.canRetry = { [weak self] in
                    guard let self else { return false }
                    return self.isNetworkConnected && self.syncState == .running && !self.errorReporter.needsSignIn
                }
                incomingMedia?.onRecovered = { [weak self, weak owner = client] item in
                    guard let self, let owner, self.client === owner else { return }
                    self.historyMedia?.pendingIncoming.remove(item)
                }
                incomingMedia?.onIncomplete = { [weak self, weak owner = client] item in
                    guard let self, let owner, self.client === owner else { return }
                    if case .room(let id) = item { self.historyFetcher.noteActivity(in: id) }
                    self.historyMedia?.pendingIncoming.insert(item)
                    if !self.historyFetcher.needsFullFetch { self.historyFetcher.recordFullFetch(success: false) }
                }
                incomingMedia?.archiveSnapshot = { [weak self, weak owner = client] id, items, observed in
                    guard let self, let owner, self.client === owner else { return }
                    await self.archiveSyncedItems(items, roomID: id, owner: owner, observed: observed)
                }
                roomListManager.onMediaBurst = { [weak self, weak queue = incomingMedia] room in
                    guard let self, let queue else { return }
                    self.historyFetcher.noteActivity(in: room.id())
                    self.historyMedia?.noteChange(room.id())
                    queue.scan(room)
                }
                roomListManager.onIncomingMedia = { [weak queue = incomingMedia] type in queue?.receive(type) }
                activityRetry = ActivityRetry()
                registeredPusher = nil
                retiredPushers.removeAll()
                typingRequests.removeAll()
                for operation in unreadWrites.values { operation.task.cancel() }
                unreadWrites.removeAll()
                confirmedUnread.removeAll()
                pendingReadReceipts.removeAll()
                receiptMarks.removeAll()
                receiptTokens.removeAll()
                receiptEvents.removeAll()
                receiptAttempts.removeAll()
                receiptRetryTask?.cancel()
                receiptRetryTask = nil
            }
            // History is fetched for the account signed in, and only then.
            if client !== oldValue {
                historyTimelines = []
                historyMedia = nil
                pendingHistory = false
                historyChildren.removeAll()
                previousSpaceGraph.removeAll()
                previousSpaceIDs.removeAll()
                nextDirectoryRefresh = nil
                directoryCursor = nil
                refreshCursor = nil
                directoryRefreshID = nil
                fetchAllSummary = nil
                managedFetchSlot.reset()
                needsInitialSyncSetup = false
                historyRetry = HistoryRetry()
                // By device too: a new sign-in starts with an empty store.
                historyFetcher.begin(account: client == nil ? nil : userId().map { $0 + "/" + (deviceId() ?? "") })
            }
        }
    }
    private var sendUpdatesTask: Task<Void, Never>?
    private var queueRecoveryTasks: [String: Task<Void, Never>] = [:]
    // Transaction IDs are scoped to rooms. A room ID or a transaction can
    // itself contain "/", so a concatenated key cannot identify a queue.
    struct QueueItems {
        private var rooms: [String: Set<String>] = [:]
        var isEmpty: Bool { rooms.isEmpty }
        var count: Int { rooms.values.reduce(0) { $0 + $1.count } }
        func contains(room: String) -> Bool { rooms[room] != nil }
        mutating func insert(room: String, id: String) { rooms[room, default: []].insert(id) }
        mutating func remove(room: String, id: String) {
            rooms[room]?.remove(id)
            if rooms[room]?.isEmpty == true { rooms[room] = nil }
        }
    }

    @ObservationIgnored private var pendingQueueItems = QueueItems()
    @ObservationIgnored private var failedQueueItems = QueueItems()
    private var authDelegate: SessionAuthDelegate?
    private var authDelegateHandle: TaskHandle?

    public private(set) var roomsWithFailedSends: Set<String> = []

    private func observeClientSending() {
        roomsWithFailedSends.removeAll()
        authDelegateHandle?.cancel()
        authDelegateHandle = nil
        sendUpdatesTask?.cancel()
        queueRecoveryTasks.values.forEach { $0.cancel() }
        queueRecoveryTasks.removeAll()
        slowRecoveries.removeAll()
        pendingQueueItems = QueueItems()
        failedQueueItems = QueueItems()
        guard let owner = client else { authDelegate = nil; return }
        let delegate = SessionAuthDelegate { [weak self, weak owner] isSoftLogout in
            Task { @MainActor in
                guard let self, let owner, self.client === owner else { return }
                if isSoftLogout { self.tokenRejected() }
                else { await self.sessionRefused(by: owner) }
            }
        }
        authDelegate = delegate
        do { authDelegateHandle = try owner.client.setDelegate(delegate: delegate) }
        catch {
            _activityLog.log(category: .auth, severity: .error, source: "MatrixService",
                             summary: "Could not observe session authentication", detail: error.localizedDescription)
        }
        owner.client.enableSendQueueUploadProgress(enable: true)
        sendUpdatesTask = Task { [weak self, weak owner] in
            guard let owner else { return }
            for await (roomId, update) in owner.sendQueueUpdates {
                guard !Task.isCancelled, let self, self.client === owner else { return }
                let uploadKey = roomId + "/"
                switch update {
                case .mediaUpload(let id, _, _, let progress):
                    UploadTracker.shared.media(room: roomId, transaction: id, current: progress.current, total: progress.total)
                case .sentEvent(let id, let eventID):
                    self.liveChats[roomId]?.publish(event: eventID)
                    UploadTracker.shared.setState(uploadKey + id, .done)
                case .cancelledLocalEvent(let id): UploadTracker.shared.setState(uploadKey + id, .cancelled)
                case .sendError(let id, _, let recoverable):
                    UploadTracker.shared.setState(uploadKey + id, recoverable ? .waiting : .failed)
                default: break
                }
                self.replyWaits.note(update, roomId: roomId)
                SessionFigures.shared.note(update)
                defer {
                    if !self.pendingQueueItems.contains(room: roomId) {
                        self.queueRecoveryTasks.removeValue(forKey: roomId)?.cancel()
                        self.slowRecoveries.remove(roomId)
                    }
                }
                switch update {
                case .newLocalEvent(let id), .replacedLocalEvent(let id):
                    self.resumeForMessageActivity()
                    self.pendingQueueItems.insert(room: roomId, id: id)
                    // A new message does not wait out the pause of older ones.
                    // Only a long one: many messages in a row would otherwise
                    // put off the next try each time.
                    if self.slowRecoveries.remove(roomId) != nil {
                        self.queueRecoveryTasks[roomId]?.cancel()
                        self.queueRecoveryTasks[roomId] = nil
                    }
                    self.recoverQueue(roomId: roomId, owner: owner)
                case .sentEvent(let id, _), .cancelledLocalEvent(let id):
                    self.pendingQueueItems.remove(room: roomId, id: id)
                    self.failedQueueItems.remove(room: roomId, id: id)
                    if !self.failedQueueItems.contains(room: roomId) {
                        self.roomsWithFailedSends.remove(roomId)
                    }
                case .sendError(let id, let error, let recoverable):
                    self.pendingQueueItems.insert(room: roomId, id: id)
                    self.failedQueueItems.insert(room: roomId, id: id)
                    self.roomsWithFailedSends.insert(roomId)
                    if case .genericApiError(let message) = error, ErrorReporter.rejectedToken(message) {
                        self.tokenRejected()
                    }
                    if recoverable { self.recoverQueue(roomId: roomId, owner: owner) }
                    else { self.pendingQueueItems.remove(room: roomId, id: id) }
                case .retryEvent(let id):
                    self.resumeForMessageActivity()
                    self.pendingQueueItems.insert(room: roomId, id: id)
                    self.failedQueueItems.remove(room: roomId, id: id)
                    if !self.failedQueueItems.contains(room: roomId) {
                        self.roomsWithFailedSends.remove(roomId)
                    }
                    self.recoverQueue(roomId: roomId, owner: owner)
                case .mediaUpload(let id, _, _, let progress):
                    self.pendingQueueItems.insert(room: roomId, id: id)
                    self.timelineViewModels[roomId]?.updateUploadProgress(transactionId: id,
                        progress: progress.total == 0 ? nil : min(1, Double(progress.current) / Double(progress.total)))
                }
            }
        }
    }

    /// Rooms whose next try is many seconds away.
    @ObservationIgnored private var slowRecoveries: Set<String> = []

    private func recoverQueue(roomId: String, owner: ClientProxy) {
        guard queueRecoveryTasks[roomId] == nil else { return }
        // One retry loop per room. Suspension and connectivity gate every attempt.
        queueRecoveryTasks[roomId] = Task { [weak self, weak owner] in
            // Never given up: an outage may outlast any number of tries, and
            // nothing else would turn the room's queue on again.
            var delay = 2.0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay * Double.random(in: 0.8...1.0))) }
                catch { return }
                guard let self, let owner, self.client === owner else { return }
                guard self.pendingQueueItems.contains(room: roomId) else {
                    self.queueRecoveryTasks[roomId] = nil
                    self.slowRecoveries.remove(roomId)
                    return
                }
                if self.networkMonitor.isConnected, self.syncState == .running, !self.errorReporter.needsSignIn, self.syncManager.reconnectDelay == 0 {
                    (try? owner.getRoom(roomId: roomId))?.enableSendQueue(enable: true)
                }
                delay = min(180, delay * 2)
                if delay >= 16 { self.slowRecoveries.insert(roomId) }
            }
        }
    }

    private var syncTask: Task<Void, Never>?
    /// Which start ``syncTask`` is: an ended start clears only its own.
    private var syncGeneration: UInt = 0
    @ObservationIgnored private var timelineViewModels: [String: TimelineViewModel] = [:]

    /// The account's default notification level for direct chats, as the
    /// server has it. Rooms without a rule of their own follow it.
    public private(set) var defaultDirectNotificationMode: DefaultNotificationMode = .allMessages
    /// The same for group rooms.
    public private(set) var defaultGroupNotificationMode: DefaultNotificationMode = .mentionsAndKeywordsOnly
    /// Room IDs ordered by most-recent access (last element = most recent).
    /// Used to implement LRU eviction for ``timelineViewModels``.
    @ObservationIgnored private var timelineAccessOrder: [String] = []
    /// Maximum number of ``TimelineViewModel`` instances to keep cached.
    /// When exceeded, the least-recently-used entry is evicted.
    /// Going back to a recent conversation shows it at once.
    #if os(iOS)
    private let timelineCacheCapacity = 8
    #else
    private let timelineCacheCapacity = 16
    #endif
    public private(set) var timelineCacheRevision: UInt = 0
    private var preparationRevision: UInt = 0
    @ObservationIgnored private var pendingCacheRevisionBump = false
    @ObservationIgnored private var visibleTimelines: [UUID: String] = [:]
    @ObservationIgnored private var preparedRooms: Set<String> = []
    /// Opened rooms keep their SDK listener only while selected for reuse.
    @ObservationIgnored private var retainedTimelines: Set<String> = []
    private struct PreparingEntry {
        let token: UUID
        let task: Task<Void, Never>
        var claimed: Bool = false
    }
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var preparingTasks: [String: PreparingEntry] = [:]
    @ObservationIgnored private var prefetchedHistoryRooms: Set<String> = []
    private var cachedNotificationKeywords: [String] = []
    private var verificationController: SessionVerificationControllerProxy?
    private var verificationObservationTask: Task<Void, Never>?
    private var verificationStateTask: Task<Void, Never>?


    // MARK: - Sub-Services

    private let networkMonitor = NetworkMonitor()
    let auth: AuthenticationService
    let syncManager: SyncManager
    private let roomListManager = RoomListManager()
    private let spaceListManager = SpaceListManager()
    private let media = MediaService()
    @ObservationIgnored private var incomingMedia: IncomingMediaQueue?
    private let intentDonation = IntentDonationService()
    private let _activityLog = ActivityLog()
    @ObservationIgnored private var keychainRetryObservers: [any NSObjectProtocol] = []

    public var activityLog: any ActivityLogProtocol { _activityLog }

    /// Creates a new ``MatrixService``. Call ``restoreSession()`` after initialization to
    /// attempt automatic sign-in from a previously saved keychain session.
    public init() {
        auth = AuthenticationService(networkMonitor: networkMonitor)
        auth.activityLog = _activityLog
        syncManager = SyncManager(networkMonitor: networkMonitor, activityLog: _activityLog)
        auth.waitForStores = { [syncManager] in try await syncManager.waitUntilNoneAlive() }
        networkMonitor.activityLog = _activityLog
        roomListManager.activityLog = _activityLog
        media.errorReporter = errorReporter
        errorReporter.onTokenRejected = { [weak self] in self?.tokenRejected() }
        // Tokens refreshed while the Keychain was out of reach are written
        // as soon as the app is back in front.
        #if os(macOS)
        let activeName = NSApplication.didBecomeActiveNotification
        #else
        let activeName = UIApplication.didBecomeActiveNotification
        #endif
        #if os(macOS)
        let leavingName = NSApplication.willResignActiveNotification
        #else
        let leavingName = UIApplication.willResignActiveNotification
        #endif
        // And again on leaving it, before the app may be quit or suspended.
        historyFetcher = HistoryFetcher(
            rooms: { [weak self] in
                guard let self, let client = self.client else { return [] }
                var inventory = client.rooms().compactMap { room -> HistoryFetcher.Room? in
                    let membership = room.membership()
                    guard membership == .joined || membership == .left else { return nil }
                    let id = room.id()
                    return HistoryFetcher.Room(id: id, name: room.displayName() ?? id)
                }
                // A joined space can be in the space service before the room list.
                let known = Set(inventory.map(\.id))
                for space in self.spaces where space.membership == .joined && !known.contains(space.id) {
                    inventory.append(.init(id: space.id, name: space.name))
                }
                return inventory
            },
            joinedRoomIDs: { [weak self] in await self?.fetchJoinedRoomIDsForHistory() },
            canFetch: { [weak self] in self?.client != nil && self?.syncState == .running },
            paginate: { [weak self] roomId, events in await self?.paginateHistory(of: roomId, back: events) ?? nil }
        )
        #if os(iOS)
        // Launched in the background, as for a push, it is not in front.
        historyFetcher.isForeground = UIApplication.shared.applicationState == .active
        #endif
        keychainRetryObservers = [activeName, leavingName].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { () -> Void in
                    self?.auth.saveUnsavedSession()
                    self?.historyFetcher.isForeground = name == activeName
                    self?.updateLiveChats()
                    if name == activeName {
                        ApiLink.shared.wake()
                        self?.resumeOnActivation()
                    } else if let account = self?.currentClient?.userID {
                        self?.archiveMaintenance?.cancel()
                        self?.archiveMaintenance = nil
                        // Bypass the batching delay before the process may be suspended.
                        Task(priority: .utility) { await ContentArchive.shared.flush(account: account) }
                    }
                }
            }
        }
        historyFetcher.isHeld = !SystemConditions.shared.now.mayPrefetch
        keychainRetryObservers.append(NotificationCenter.default.addObserver(
            forName: SystemConditions.didChange, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { () -> Void in self?.followConditions() } })
        #if os(macOS)
        keychainRetryObservers.append(NotificationCenter.default.addObserver(
            forName: ScreenAttendance.didChange, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { () -> Void in self?.updateLiveChats() } })
        #endif
        #if os(iOS)
        syncManager.managedByStoreSuspension = true
        storeSuspension.client = { [weak self] in self?.client }
        storeSuspension.hasPendingSends = { [weak self] in !(self?.pendingQueueItems.isEmpty ?? true) }
        syncManager.hasBackgroundWork = { [weak self] in self?.storeSuspension.hasBackgroundWork == true }
        storeSuspension.onEnterBackground = { [weak self] in
            guard let self else { return }
            historyFetcher.isForeground = false
            cancelPrewarming()
            stopLiveChats()
            managedFetchSlot.enterBackground()
        }
        storeSuspension.prepareToPause = { [weak self] urgent in
            guard let self else { return }
            historyFetcher.isForeground = false
            stopLiveChats()
            historyFetcher.pauseForSuspension()
            var drainTasks: [Task<Void, Never>] = []
            if let preparation { drainTasks.append(preparation) }
            for entry in preparingTasks.values { drainTasks.append(entry.task) }
            for vm in timelineViewModels.values {
                if let opening = vm.cancelOpeningForSuspension() {
                    drainTasks.append(opening)
                }
            }
            cancelPrewarming()
            for entry in preparingTasks.values {
                entry.task.cancel()
                drainTasks.append(entry.task)
            }
            preparingTasks.removeAll()
            let managedWork = managedFetch
            managedFetchSlot.stopForSuspension()
            let workBudget: Duration = urgent ? .milliseconds(350) : .seconds(1)
            let syncBudget: Duration = urgent ? .milliseconds(800) : .seconds(1.5)
            // `async let` runs both drains at once; a task group of main-actor
            // closures is rejected by the region isolation checker.
            async let drained: Void = Self.drainBeforePause(tasks: drainTasks, managed: managedWork, timeout: workBudget)
            async let stopped: Void = syncManager.stopForSuspension(timeout: syncBudget)
            _ = await (drained, stopped)
            auth.saveUnsavedSession()
        }
        storeSuspension.didResume = { [weak self] isForeground in
            guard let self else { return }
            if isForeground {
                // A sync left stopped, as after a failed start in the
                // background, is started again; a sleeping one woken.
                if syncManager.syncState == .idle, syncTask == nil, client != nil {
                    startSyncIfNeeded()
                } else {
                    syncManager.wake()
                }
            }
        }
        syncManager.storesReady = { [weak self] in await self?.storeSuspension.ready() ?? true }
        #endif
    }

    private func followConditions() {
        let mayPrefetch = SystemConditions.shared.now.mayPrefetch
        historyFetcher.isHeld = !mayPrefetch
        if !mayPrefetch {
            managedFetchSlot.interrupt(onlyUnasked: true)
            cancelPrewarming()
        }
        incomingMedia?.goOn()
        ApiLink.shared.resume()
    }

    // A background launch may never become active. Use the same local
    // recovery as foreground activation, without starting an interactive login.
    private func prepareBackgroundSession(until deadline: ContinuousClock.Instant) async -> String? {
        guard !Task.isCancelled, .now < deadline, logoutInFlight == nil else { return nil }
        if let recovery { _ = await recovery.value }
        guard !Task.isCancelled, .now < deadline, logoutInFlight == nil, !isTearingDown else { return nil }
        let action = ActivationAction.background(authState, needsSignIn: errorReporter.needsSignIn)
        guard action != .none else { return nil }
        auth.saveUnsavedSession()
        switch action {
        case .retryKeychain: await restoreSession()
        case .checkLocalSession: await sessionRefused(by: client)
        case .resumeSync, .none: break
        }
        guard case .loggedIn(let account) = authState, !errorReporter.needsSignIn,
              logoutInFlight == nil, !isTearingDown, !Task.isCancelled, .now < deadline else { return nil }
        return account
    }

    #if os(iOS)
    @ObservationIgnored private let storeSuspension = StoreSuspension()

    /// Says whether a call is on, which keeps the app and its databases
    /// going in the background.
    public func keepStoresOpen(while isNeeded: @escaping () -> Bool) {
        storeSuspension.keepsRunning = isNeeded
    }

    /// Registers whether an active system `BGTask` owns its own expiration handler.
    public func setExternalBackgroundAssertion(_ isActive: @escaping () -> Bool) {
        storeSuspension.hasExternalBackgroundAssertion = isActive
    }

    /// Runs `body` with the databases open, in the background too.
    public func withStores<Value>(hold: Bool = true, _ body: () async throws -> Value) async rethrows -> Value {
        guard hold else { return try await body() }
        return try await storeSuspension.withStores {
            await ApiLink.shared.ready()
            return try await body()
        }
    }

    /// Forces store pause when iOS expires a background task.
    public func pauseStoresForExpiration(timeout: Duration = .seconds(3.5)) async {
        await storeSuspension.pauseForExpiration(timeout: timeout)
    }

    /// Closes stores if the app is backgrounded once a keep-open call ends.
    public func noteKeepStoresOpenEnded() {
        storeSuspension.noteKeepOpenEnded()
    }

    /// Counts the background fetches in which the sync really ran.
    public private(set) var backgroundFetchGeneration = 0

    /// Time iOS gave the app in the background: the session is restored if
    /// the app was started for it, the sync brings what came meanwhile, and
    /// with `history` older messages are fetched, until `deadline`.
    @discardableResult
    public func fetchInBackground(
        until deadline: ContinuousClock.Instant, history: Bool,
        holdStores: Bool = true,
        unasked: Bool = false,
        report: @escaping (HistoryFetcher.Progress) -> Void = { _ in }
    ) async -> Bool {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
        if holdStores {
            return await withStores {
                await performBackgroundFetch(until: deadline, history: history, unasked: unasked, report: report)
            }
        }
        return await performBackgroundFetch(until: deadline, history: history, unasked: unasked, report: report)
    }

    private func performBackgroundFetch(
        until deadline: ContinuousClock.Instant, history: Bool, unasked: Bool,
        report: @escaping (HistoryFetcher.Progress) -> Void
    ) async -> Bool {
        let rebuild = syncManager.completedRebuildGeneration
        let wasAsleep = syncManager.isSleeping || syncManager.suspended || syncManager.isRebuilding
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
        await ApiLink.shared.ready()
        // The SDK refreshes MAS credentials during normal sync. Retry
        // persistence before suspension, including on timeout or cancellation.
        defer { auth.saveUnsavedSession() }
        guard let account = await prepareBackgroundSession(until: deadline) else { return false }
        let generation = sessionGeneration
        @MainActor func stillSignedIn() -> Bool {
            generation == sessionGeneration && authState == .loggedIn(userId: account)
                && !errorReporter.needsSignIn && logoutInFlight == nil && !isTearingDown
        }
        // Asked again: it may have been put to sleep while waiting.
        guard !Task.isCancelled else { return false }
        let needsWake = syncManager.isSleeping || syncManager.suspended
        let needsRebuild = wasAsleep || needsWake || syncManager.isRebuilding
        if needsWake { syncManager.wake() }
        startSyncIfNeeded()
        // Not for ever: offline, iOS would see a task that does nothing.
        let syncDeadline = min(deadline, ContinuousClock.now + .seconds(30))
        // A disconnected radio can become usable after the initial wake.
        // Retry inside the original budget, leaving the SDK time to settle.
        let retryAfter = ContinuousClock.now + .seconds(3)
        var retried = false
        while stillSignedIn(), !Task.isCancelled, ContinuousClock.now < syncDeadline, (syncState != .running || (needsRebuild && syncManager.completedRebuildGeneration == rebuild)) {
            if !retried, syncState == .offline, !syncManager.isRebuilding,
               ContinuousClock.now >= retryAfter, ContinuousClock.now + .seconds(3) < syncDeadline,
               reconnectAllowedAt == nil {
                retried = true
                syncManager.retryNow()
            }
            try? await Task.sleep(for: .milliseconds(350))
        }
        guard stillSignedIn(), syncState == .running, !Task.isCancelled,
              !needsRebuild || syncManager.completedRebuildGeneration != rebuild,
              ContinuousClock.now < deadline else { return false }
        if history {
            await historyFetcher.fetchBoosted(until: deadline, unasked: unasked, report: report)
        } else {
            // What came while away arrives with the first answers: a few
            // seconds once running, not the whole time iOS allows.
            let settled = min(deadline, ContinuousClock.now + .seconds(5))
            while stillSignedIn(), !Task.isCancelled, ContinuousClock.now < settled { try? await Task.sleep(for: .seconds(1)) }
        }
        guard !Task.isCancelled, stillSignedIn(), syncState == .running else { return false }
        backgroundFetchGeneration &+= 1
        return true
    }
    #endif

    // MARK: - Session Restore

    /// The restore under way, so a second caller waits for it instead of
    /// building a second client: a reply typed into a notification, or a
    /// second window, can restore the session while the first is doing so,
    /// and two clients would rotate the same single-use refresh token.
    @ObservationIgnored private var restoreInFlight: Task<Void, Never>?

    enum ActivationAction: Equatable {
        case none, retryKeychain, resumeSync, checkLocalSession

        static func background(_ state: AuthState, needsSignIn: Bool) -> Self {
            // No login view drives restoration on a background-only launch.
            state == .unknown ? .retryKeychain : choose(state, needsSignIn: needsSignIn, busy: false)
        }

        static func choose(_ state: AuthState, needsSignIn: Bool, busy: Bool) -> Self {
            guard !busy else { return .none }
            switch state {
            case .keychainUnavailable: return .retryKeychain
            case .loggedIn: return needsSignIn ? .checkLocalSession : .resumeSync
            case .unknown, .loggedOut, .loggingIn, .localDataUnreadable, .error: return .none
            }
        }
    }

    private func resumeOnActivation() {
        let generation = sessionGeneration
        let busy = logoutInFlight != nil || isTearingDown || restoreInFlight != nil || recovery != nil
        switch ActivationAction.choose(authState, needsSignIn: errorReporter.needsSignIn, busy: busy) {
        case .none: break
        case .resumeSync:
            if let account = currentClient?.userID {
                startArchiveMaintenance(account)
            }
            if syncManager.isSleeping { syncManager.wake() }
            else { resumeForMessageActivity() }
        case .retryKeychain:
            Task { [weak self] in
                guard let self, generation == sessionGeneration, authState == .keychainUnavailable else { return }
                await restoreSession()
            }
        case .checkLocalSession:
            // Only a replacement already saved by this device can help after
            // a refusal. Never submit credentials or replay the refused session.
            guard let client else { return }
            Task { [weak self] in
                guard let self, generation == sessionGeneration, errorReporter.needsSignIn else { return }
                await sessionRefused(by: client)
            }
        }
    }

    // Device-local. Turning off automatic sign-in keeps the saved device
    // identity but requires confirmation before the first restore in a process.
    public static let keepSignedInKey = "session.keepSignedIn"
    public private(set) var awaitingSessionConfirmation = false
    @ObservationIgnored private var confirmedLaunch = false

    static func shouldConfirmLaunch(in defaults: UserDefaults, saved: () -> KeychainService.Lookup) -> Bool {
        guard defaults.object(forKey: keepSignedInKey) as? Bool == false else { return false }
        if case .notFound = saved() { return false }
        return true
    }

    public func continueSavedSession() async {
        guard awaitingSessionConfirmation, authState == .unknown else { return }
        confirmedLaunch = true
        awaitingSessionConfirmation = false
        await restoreSession()
    }

    public func restoreSession() async {
        if let restoreInFlight {
            await restoreInFlight.value
            return
        }
        // During an offline restore the SyncManager event loop owns all
        // attempts until it resolves the pending homeserver or is torn down.
        guard pendingHomeserver == nil, logoutInFlight == nil, !isTearingDown,
              authState != .loggedOut, authState != .loggingIn, client == nil else { return }
        let generation = sessionGeneration
        let restore = Task {
            // Clear before a waiter can resume and tap Continue. Otherwise
            // that tap could join the task that only presented the prompt.
            defer { restoreInFlight = nil }
            guard generation == sessionGeneration else { return }
            await performRestoreSession()
        }
        restoreInFlight = restore
        await restore.value
    }

    private func performRestoreSession() async {
        // Under a test run, never touch the developer's real session. The test
        // bundle executes inside this app as its host, so without this guard
        // every `xcodebuild test` restored the session and started a second
        // sync alongside the developer's running copy. OIDC refresh tokens are
        // single-use: two instances rotating the same token look like replay to
        // the server, which revokes the session — the developer found
        // themselves logged out and blamed whatever else shipped that day.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil {
            authState = .loggedOut
            return
        }

        if authState == .unknown, !confirmedLaunch {
            guard !awaitingSessionConfirmation else { return }
            if Self.shouldConfirmLaunch(in: .standard, saved: { auth.sessionForRestore() }) {
                awaitingSessionConfirmation = true
                return
            }
        }

        // Start the network monitor early so `AuthenticationService` can
        // see the current connectivity state and so the SyncManager can
        // wake us up when the network returns after an offline restore.
        networkMonitor.start()

        let generation = sessionGeneration
        guard logoutInFlight == nil, !isTearingDown else { return }
        let result = await auth.restoreSession()
        guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
        switch result {
        case .noSavedSession:
            authState = .loggedOut
            _activityLog.log(
                category: .auth, severity: .info, source: "MatrixService",
                summary: "No saved session found"
            )
            // Signed out, so nothing about any account's rooms should remain
            // for the share sheet, whichever way the last session ended.
            await forgetShareTargets()

        case .restored(let restoredClient, let userId):
            // Tokens refused later may be tried from the Keychain again; the
            // same ones never, as they are no longer different.
            triedKeychainTokens = false
            guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
            client = restoredClient
            authState = .loggedIn(userId: userId)
            loadProfile(of: restoredClient)
            _activityLog.log(
                category: .auth, severity: .info, source: "MatrixService",
                summary: "Session restored",
                metadata: ["userId": userId]
            )

        case .offlineWithSavedSession(let userId, let server):
            pendingHomeserver = server
            authState = .loggedIn(userId: userId)
            _activityLog.log(
                category: .auth, severity: .warning, source: "MatrixService",
                summary: "Offline with saved session — deferring sync",
                metadata: ["userId": userId]
            )
            syncManager.onPendingOnlineRestore = { [weak self] in
                await self?.retryPendingOnlineRestore()
            }
            syncManager.enterPendingOnlineRestore()

        case .localDataUnreadable(let userId):
            authState = .localDataUnreadable(userId: userId)
            _activityLog.log(
                category: .auth, severity: .error, source: "MatrixService",
                summary: "Local data cannot be decrypted — store key missing",
                metadata: ["userId": userId]
            )

        case .keychainUnavailable:
            authState = .keychainUnavailable

        case .failed(let error):
            authState = .error(error.readableDescription)
            _activityLog.log(
                category: .auth, severity: .error, source: "MatrixService",
                summary: "Session restore failed",
                detail: error.localizedDescription
            )
        }
    }

    /// Called by ``SyncManager`` when it detects a network reconnect while
    /// we're still in the offline-restored state. Re-runs
    /// ``AuthenticationService/restoreSession()`` and, on success, hands
    /// the freshly built ``ClientProxy`` to the sync pipeline.
    private func retryPendingOnlineRestore() async {
        guard case .loggedIn(let account) = authState, client == nil, pendingHomeserver != nil,
              !isTearingDown, logoutInFlight == nil else { return }
        let generation = sessionGeneration
        let restored = await auth.restoreSession()
        guard !Task.isCancelled, generation == sessionGeneration, !isTearingDown,
              logoutInFlight == nil, authState == .loggedIn(userId: account) else { return }
        switch restored {
        case .offlineWithSavedSession:
            syncManager.schedulePendingRestoreRetry()
            return
        case .restored:
            pendingHomeserver = nil
            syncManager.onPendingOnlineRestore = nil
        default:
            pendingHomeserver = nil
            // A later Keychain retry or fresh login must start from idle.
            syncManager.finishPendingRestore()
        }
        switch restored {
        case .restored(let restoredClient, let userId):
            client = restoredClient
            guard !Task.isCancelled, client === restoredClient, authState == .loggedIn(userId: account) else { return }
            authState = .loggedIn(userId: userId)
            loadProfile(of: restoredClient)
            await performSync(generation: syncGeneration)

        case .offlineWithSavedSession:
            break

        case .localDataUnreadable(let userId):
            authState = .localDataUnreadable(userId: userId)

        case .keychainUnavailable:
            authState = .keychainUnavailable

        case .failed(let error):
            authState = .error(error.readableDescription)

        case .noSavedSession:
            authState = .loggedOut
            await forgetShareTargets()
        }
    }

    // MARK: - Login

    public func login(username: String, password: String, homeserver: String) async {
        await login(username: username, password: password, homeserver: homeserver, deviceId: nil)
    }

    public func login(username: String, password: String, homeserver: String, deviceId: String?) async {
        // One sign-in at a time: two would take each other's client apart.
        guard authState != .loggingIn, logoutInFlight == nil, !isTearingDown else { return }
        let generation = sessionGeneration
        authState = .loggingIn
        // Confirmations the last account had open are not this one's.
        pendingDeviceDeletion = nil
        pendingWebConfirmation = nil
        await finishSignOut()
        guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
        do {
            let (newClient, userId) = try await auth.login(
                username: username, password: password, homeserver: homeserver, deviceId: deviceId
            )
            guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
            client = newClient
            // A new session: the warning about the old one no longer holds,
            // and would keep its sync from starting.
            errorReporter.resetSessionWarning()
            authState = .loggedIn(userId: userId)
            loadProfile(of: newClient)
        } catch is KeychainUnavailableError {
            guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
            authState = .keychainUnavailable
        } catch {
            guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
            authState = .error(error.readableDescription)
        }
    }

    // MARK: - OAuth Login

    public func startOAuthLogin(
        homeserver: String,
        openURL: @escaping @concurrent @Sendable (URL) async throws -> URL
    ) async throws {
        try await startOAuthLogin(homeserver: homeserver, prompt: nil, openURL: openURL)
    }

    func startOAuthLogin(
        homeserver: String,
        prompt: OAuthPrompt?,
        openURL: @escaping @concurrent @Sendable (URL) async throws -> URL
    ) async throws {
        await signInWithBrowser {
            try await self.auth.startOAuthLogin(homeserver: homeserver, prompt: prompt, openURL: openURL)
        }
    }

    /// Signs in with a server's single sign-on (`m.login.sso`), with one of
    /// the services from ``loginOptions(server:)`` or the server's own choice.
    public func startSSOLogin(
        homeserver: String,
        providerId: String?,
        openURL: @escaping @concurrent @Sendable (URL) async throws -> URL
    ) async {
        await signInWithBrowser {
            try await self.auth.startSSOLogin(homeserver: homeserver, providerId: providerId, openURL: openURL)
        }
    }

    private func signInWithBrowser(_ signIn: () async throws -> (ClientProxy, String)) async {
        guard authState != .loggingIn, logoutInFlight == nil, !isTearingDown else { return }
        let generation = sessionGeneration
        authState = .loggingIn
        // Confirmations the last account had open are not this one's.
        pendingDeviceDeletion = nil
        pendingWebConfirmation = nil
        await finishSignOut()
        guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
        do {
            let (newClient, userId) = try await signIn()
            guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
            client = newClient
            // A new session: the warning about the old one no longer holds,
            // and would keep its sync from starting.
            errorReporter.resetSessionWarning()
            authState = .loggedIn(userId: userId)
            loadProfile(of: newClient)
        } catch is KeychainUnavailableError {
            guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
            authState = .keychainUnavailable
        } catch let error as NSError
            where error.domain == ASWebAuthenticationSessionErrorDomain
            && error.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
            guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
            // Closing the browser sheet is a choice, not a failure.
            authState = .loggedOut
        } catch {
            guard generation == sessionGeneration, logoutInFlight == nil, !isTearingDown else { return }
            authState = .error(error.readableDescription)
        }
    }

    // MARK: - Logout

    /// The account whose data is on this device, readable or not.
    private var signedInAccount: String? {
        switch authState {
        case .loggedIn(let id), .localDataUnreadable(let id): id
        default: nil
        }
    }

    public func logout() async {
        // Set authState first so SwiftUI immediately switches to LoginView.
        // This prevents ContentView from seeing syncState == .idle (after
        // syncManager.stop()) and re-triggering startSyncIfNeeded() on the
        // old client while logout is still tearing down.
        // Not from the client: started offline, there is none yet.
        let account = signedInAccount
        await signingOut { deadline in
            // Offline neither gets through, and iOS may close Metrix before
            // they give up, with the session still there.
            let leaving = self.client
            await Self.wait(until: min(.now + Self.pusherLimit, deadline)) { await self.removePusher() }
            await Self.wait(until: deadline - Self.stopTime) { try? await leaving?.logout() }
            await self.eraseAccount(account, by: deadline)
            // Room and user names from this session have no place in the next.
            self._activityLog.clear()
            self._activityLog.forgetRooms()
        }
    }

    /// For all of a sign-out, well inside the 30 s iOS gives an app that was
    /// left. Of these the sync has the last to stop in.
    static let signOutLimit: Duration = .seconds(20), stopTime: Duration = .seconds(8)
    static let pusherLimit: Duration = .seconds(4), callsLimit: Duration = .seconds(5)

    private static func wait(until deadline: ContinuousClock.Instant, for work: @escaping @MainActor () async -> Void) async {
        _ = await BackgroundFetchPolicy.syncBefore(deadline) { await work(); return true }
    }

    /// The session first: closed by iOS after that, Metrix starts signed out.
    /// The databases only once no sync has them open; if it does not stop, the
    /// next sign-in, which waits for it, deletes them.
    func eraseAccount(_ account: String?, by deadline: ContinuousClock.Instant) async {
        auth.forgetSession()
        if let account { await MessageRevisions.shared.forget(account: account) }
        let isFree = await stopUsingStores(by: deadline)
        await teardown()
        if isFree { auth.deleteFiles(true) }
        // What the sync still wrote before it stopped.
        if let account { await MessageRevisions.shared.forget(account: account) }
        await forgetShareTargets()
    }

    @ObservationIgnored private var logoutInFlight: Task<Void, Never>?

    /// Shows the login screen while `work` still runs on the old client. A
    /// sign-in waits for it (``finishSignOut()``), or it would lose its
    /// session and stores to the rest of this sign-out.
    /// Runs before a sign-out tears the client down.
    @ObservationIgnored public var willSignOut: (@MainActor () async -> Void)?
    /// Runs once the client is gone, and before a sign-in may go on.
    @ObservationIgnored public var didSignOut: (@MainActor () -> Void)?

    private func signingOut(_ work: @escaping @MainActor (_ deadline: ContinuousClock.Instant) async -> Void) async {
        if case let .loggedIn(userId: account) = authState {
            ScheduledMessages.shared.removeAccount(account)
            ConversationPreferences.forget(account: account)
        }
        UploadTracker.shared.reset()
        sessionGeneration = UUID()
        cancelTokenCheck()
        stopLiveChats()
        // The server ends the tunnel when it signs the device out, and with it
        // its answer.
        ApiLink.shared.disconnect()
        // Queued, not dropped: a reset asked for during a sign-out still resets.
        let previous = logoutInFlight
        let task = Task {
            await previous?.value
            // Calls and fetches tied to the account end before the client goes.
            let deadline = ContinuousClock.now + Self.signOutLimit
            if let willSignOut = self.willSignOut { await Self.wait(until: .now + Self.callsLimit, for: willSignOut) }
            await work(deadline)
            self.didSignOut?()
        }
        logoutInFlight = task
        authState = .loggedOut
        #if os(iOS)
        // Leaving Metrix does not stop it half way.
        await withStores { await finishSignOut() }
        #else
        await finishSignOut()
        #endif
    }

    /// Returns once no sign-out is running.
    public func finishSignOut() async {
        while let task = logoutInFlight {
            await task.value
            if logoutInFlight == task { logoutInFlight = nil }
        }
    }

    // MARK: - Push Notifications

    /// The pusher this session registered, so signing out can withdraw it.
    @ObservationIgnored private var registeredPusher: PusherIdentifiers?
    @ObservationIgnored private var retiredPushers: [PusherIdentifiers] = []

    private func retirePushers(using owner: ClientProxy) async throws {
        while let old = retiredPushers.first {
            guard client === owner else { throw CancellationError() }
            try await owner.deletePusher(identifiers: old)
            guard client === owner else { throw CancellationError() }
            retiredPushers.removeAll { $0.pushkey == old.pushkey && $0.appId == old.appId }
        }
    }

    /// Asks the homeserver to send this device's notifications to a push
    /// gateway, which hands each one to the device.
    ///
    /// Only the room and event IDs leave the homeserver: the device fetches
    /// and decrypts the message itself. Registering again with the same
    /// key replaces the earlier pusher, including one another account on
    /// this device left behind.
    public func registerPusher(pushkey: String, appId: String, gatewayURL: String, deviceName: String) async throws {
        guard let client else { throw RoomToolError.unavailable }
        let identifiers = PusherIdentifiers(pushkey: pushkey, appId: appId)
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Metrix"
        try await client.setPusher(
            identifiers: identifiers,
            kind: .http(data: HttpPusherData(url: gatewayURL, format: .eventIdOnly, defaultPayload: nil)),
            appDisplayName: appName,
            deviceDisplayName: deviceName,
            profileTag: nil,
            lang: Locale.preferredLanguages.first ?? "en"
        )
        guard self.client === client else { throw CancellationError() }
        // Register first. A failed replacement must leave the old route intact.
        retiredPushers.removeAll { $0.pushkey == pushkey && $0.appId == appId }
        if let old = registeredPusher, old.pushkey != pushkey {
            retiredPushers.append(old)
        }
        registeredPusher = identifiers
        try await retirePushers(using: client)
    }

    /// Withdraws the pusher, so the device stops being woken for an
    /// account that left it.
    /// withdraws this device's pusher when no push server is set,
    /// whichever session registered it.
    public func removePusher(pushkey: String, appId: String) async throws {
        guard let client else { throw RoomToolError.unavailable }
        try await client.deletePusher(identifiers: PusherIdentifiers(pushkey: pushkey, appId: appId))
        guard self.client === client else { throw CancellationError() }
        if let old = registeredPusher, old.pushkey != pushkey {
            retiredPushers.append(old)
        }
        registeredPusher = nil
        retiredPushers.removeAll { $0.pushkey == pushkey && $0.appId == appId }
        try await retirePushers(using: client)
    }

    private func removePusher() async {
        guard let client else { return }
        if let identifiers = registeredPusher {
            registeredPusher = nil
            try? await client.deletePusher(identifiers: identifiers)
        }
        try? await retirePushers(using: client)
    }

    /// Discards unreadable local data and returns to the login screen.
    ///
    /// Used only from ``LocalDataUnreadableView``. There is no client to log
    /// out of — restore failed before one was built — so this deletes the
    /// stores, drops the saved session, and lets the user sign in fresh. The
    /// search index goes too: it holds decrypted message text under the same
    /// missing key.
    public func signOutAndResetLocalData() async {
        let account = signedInAccount
        await signingOut { await self.eraseAccount(account, by: $0) }
    }

    /// Removes what the share sheet and the share extension know about this
    /// account's rooms: the suggestions donated to macOS, and the room list
    /// and pending shares in the app group. Both live outside the encrypted
    /// stores and would otherwise outlast the session.
    private func forgetShareTargets() async {
        roomCacheWriteTask?.cancel()
        roomCacheWriteTask = nil
        shareAvatarData = [:]
        lastWrittenShareableRooms = nil
        await deleteShares()
    }

    // MARK: - Clear Local Data

    /// The files themselves; tests must not delete them.
    @ObservationIgnored var deleteCaches = {
        PendingShareStore.removeRoomCache()
        AuthenticationService.resetCacheData()
    }
    @ObservationIgnored lazy var deleteShares: () async -> Void = { [intentDonation] in
        PendingShareStore.removeAll()
        await intentDonation.removeAllDonations()
    }

    /// Stops sync, and says whether no service of this client is left. If one
    /// is, the client stays, and nothing on disk may be deleted or opened anew.
    private func stopUsingStores(by deadline: ContinuousClock.Instant? = nil) async -> Bool {
        tearDowns += 1
        defer { tearDowns -= 1 }
        cancelSyncStart()
        do {
            try await syncManager.stopAndWait(by: deadline)
            return true
        } catch {
            _activityLog.log(
                category: .sync, severity: .error, source: "MatrixService",
                summary: "Local data left as it is — still in use", detail: error.localizedDescription
            )
            return false
        }
    }

    /// Also one that waits right now: it would start a service after the stop.
    private func cancelSyncStart() {
        syncGeneration &+= 1
        syncTask?.cancel()
        syncTask = nil
    }

    public func clearLocalData() async {
        await finishSignOut()
        let session = sessionGeneration
        let isFree = await stopUsingStores()
        // Signed out meanwhile, and perhaps signing in again: not this one's to end.
        guard session == sessionGeneration else { return }
        guard isFree else {
            errorReporter.report(.localDataInUse)
            startSyncIfNeeded()
            return
        }
        historyFetcher.resetProgress()
        await teardown()

        // Delete only the rebuildable cache (sync state, timeline events).
        // The data directory (crypto store, device identity) is preserved
        // so the session remains verified after restart.
        roomCacheWriteTask?.cancel()
        roomCacheWriteTask = nil
        shareAvatarData.removeAll()
        lastWrittenShareableRooms = nil
        deleteCaches()

        // Restore the session from the keychain, rebuilding the client
        // with the existing crypto store, then restart sync.
        await restoreSession()
        startSyncIfNeeded()
    }

    // MARK: - Refresh

    public func requestRefresh() async -> Bool {
        let session = sessionGeneration
        guard case .loggedIn = authState, !errorReporter.needsSignIn, !isTearingDown, client != nil else { return false }
        #if os(iOS)
        guard await storeSuspension.ready() else { return false }
        #endif
        guard session == sessionGeneration, !Task.isCancelled else { return false }
        switch syncManager.syncState {
        case .offline:
            syncManager.retryNow()
        case .idle where syncTask == nil:
            startSyncIfNeeded()
        case .error:
            // Built again, which subscribes the room list and the open
            // conversations anew: nothing more to do here.
            if syncManager.isEventLoopRunning {
                syncManager.rebuildFromSleep()
            } else {
                let generation = sessionGeneration
                syncGeneration &+= 1
                let restartGeneration = syncGeneration
                syncTask?.cancel()
                syncTask = nil
                await syncManager.stop()
                guard generation == sessionGeneration, syncGeneration == restartGeneration,
                      logoutInFlight == nil, !isTearingDown else { return false }
                startSyncIfNeeded()
            }
            await waitForSync(seconds: 5)
            return session == sessionGeneration && !Task.isCancelled
        default:
            break
        }
        // Open conversations whose timeline failed are opened again; the rest
        // keep their place, and all their rooms are asked for in full again.
        var open: [String] = []
        for (roomId, viewModel) in timelineViewModels where viewModel.shouldBeLive {
            if viewModel.needsResume { await viewModel.reload() }
            if timelineViewModels[roomId] === viewModel, !preparedRooms.contains(roomId) { open.append(roomId) }
        }
        if !open.isEmpty {
            guard session == sessionGeneration, !Task.isCancelled, let rls = roomListManager.roomListService else { return false }
            do { try await rls.subscribeToRooms(roomIds: open) }
            catch { return false }
        }
        await waitForSync(seconds: 5)
        return session == sessionGeneration && !Task.isCancelled
    }

    /// Waits up to `seconds` for the sync to be running.
    private func waitForSync(seconds: Int) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !Task.isCancelled, syncManager.syncState != .running, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    // MARK: - Refused Session

    @ObservationIgnored private(set) var sessionGeneration = UUID()
    @ObservationIgnored private var tokenCheckGeneration = UUID()
    @ObservationIgnored private var tokenCheck: Task<Void, Never>?
    @ObservationIgnored private var lastTokenCheck: ContinuousClock.Instant?

    private func cancelTokenCheck() {
        tokenCheckGeneration = UUID()
        tokenCheck?.cancel()
        tokenCheck = nil
        lastTokenCheck = nil
    }

    /// A request failed for its access token. Usually the token had only
    /// expired and the SDK refreshes it: one request through the SDK, a
    /// moment later, tells which. Only a session the server still refuses
    /// asks the person to sign in, once, after the Keychain was tried.
    func tokenRejected() {
        guard case .loggedIn = authState, tokenCheck == nil, !errorReporter.needsSignIn, !isTearingDown, let checked = client else { return }
        if let lastTokenCheck, ContinuousClock.now - lastTokenCheck < .seconds(30) { return }
        lastTokenCheck = .now
        let generation = UUID()
        tokenCheckGeneration = generation
        tokenCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            defer {
                if self.tokenCheckGeneration == generation { self.tokenCheck = nil }
            }
            guard !Task.isCancelled, !self.isTearingDown, case .loggedIn = self.authState, checked === self.client, let userId = self.userId() else { return }
            do {
                // Through the SDK first, which renews an expired token, then
                // the server asked who the token belongs to: only an
                // authenticated answer proves the session.
                _ = try? await checked.getProfile(userId: userId)
                guard !Task.isCancelled, !self.isTearingDown, case .loggedIn = self.authState, checked === self.client else { return }
                switch await self.whoAmI(checked) {
                case .valid: break
                case .refused: throw RelayError.sessionExpired
                case .unknown:
                    // No proof of revocation: preserve the queued work for recovery.
                    await checked.enableAllSendQueues(enable: true)
                    return
                }
                // Signed out or replaced while asking: not this client's queues.
                guard checked === self.client, !Task.isCancelled, !self.isTearingDown, case .loggedIn = self.authState else { return }
                _activityLog.log(
                    category: .auth, severity: .info, source: "MatrixService",
                    summary: "Access token was refused once; the session still works")
                // Sending stopped at the refusal goes on.
                await checked.enableAllSendQueues(enable: true)
            } catch {
                guard !Task.isCancelled, !self.isTearingDown, case .loggedIn = self.authState, checked === self.client else { return }
                await self.sessionRefused(by: checked)
            }
        }
    }

    private enum TokenCheck { case valid, refused, unknown }

    /// GET /account/whoami with the session's current access token. Only a
    /// hard refusal of the token in use now says the session is gone: an
    /// expired one (soft logout) is the SDK's to renew, and its own refusal
    /// callback says so if it cannot. Asked again if the token changed while
    /// the request was out.
    private func whoAmI(_ client: ClientProxy) async -> TokenCheck {
        for _ in 0..<2 {
            guard let used = try? client.session().accessToken,
                  let url = try? Self.endpoint(of: client, "_matrix/client/v3/account/whoami") else { return .unknown }
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.setValue("Bearer \(used)", forHTTPHeaderField: "Authorization")
            guard let (data, response) = try? await URLSession.withoutRedirects.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode else { return .unknown }
            if status == 200 { return .valid }
            // Offline, a server error or a proxy: says nothing of the session.
            guard status == 401 else { return .unknown }
            // Renewed meanwhile: the answer was about the old token.
            if let now = try? client.session().accessToken, now != used { continue }
            struct Refusal: Decodable {
                let errcode: String?
                let soft_logout: Bool?
            }
            guard let refusal = try? JSONDecoder().decode(Refusal.self, from: data),
                  refusal.errcode == "M_UNKNOWN_TOKEN" || refusal.errcode == "M_MISSING_TOKEN" else { return .unknown }
            return refusal.soft_logout == true ? .unknown : .refused
        }
        return .unknown
    }

    /// Whether the Keychain was already tried for this refusal: once only.
    @ObservationIgnored private var triedKeychainTokens = false
    @ObservationIgnored private var recovery: Task<Recovery, Never>?
    /// `blocked`: the old client's sync has not ended. Tried again at the next
    /// refusal; the connection banner says what helps.
    enum Recovery { case done, impossible, blocked }

    /// The server turned the session's tokens away. Another process, such as
    /// the notification extension, may have refreshed them meanwhile and
    /// written the new ones to the Keychain: then the client is built again
    /// with those, once, before the person is asked to sign in again.
    func sessionRefused(by refused: ClientProxy?) async {
        // About a client since replaced: nothing to say of this one.
        guard let refused, refused === client, case .loggedIn = authState,
              logoutInFlight == nil, !isTearingDown else { return }
        // One recovery at a time; another refusal meanwhile waits for it.
        let attempt = recovery ?? Task { [weak self] in await self?.recoverWithKeychainTokens() ?? .impossible }
        recovery = attempt
        let result = await attempt.value
        if recovery == attempt { recovery = nil }
        guard result == .impossible, refused === client, case .loggedIn = authState,
              logoutInFlight == nil, !isTearingDown, !errorReporter.needsSignIn else { return }
        _activityLog.log(
            category: .auth, severity: .error, source: "MatrixService",
            summary: "Session invalidated — sign-in required"
        )
        syncManager.signInRequired()
        errorReporter.report(.sessionExpired)
    }

    func recoverWithKeychainTokens() async -> Recovery {
        guard case .loggedIn = authState, logoutInFlight == nil, !triedKeychainTokens,
              !isTearingDown, let client, let current = try? client.session(),
              case .found(let data) = auth.sessionForRestore(),
              let stored = try? JSONDecoder().decode(StoredSession.self, from: data),
              stored.userId == current.userId, stored.deviceId == current.deviceId,
              stored.homeserverUrl == current.homeserverUrl,
              stored.accessToken != current.accessToken || stored.refreshToken != current.refreshToken else { return .impossible }
        _activityLog.log(
            category: .auth, severity: .warning, source: "MatrixService",
            summary: "Session refused — trying newer tokens from the Keychain"
        )
        let session = sessionGeneration
        let isFree = await stopUsingStores()
        guard session == sessionGeneration else { return .blocked }
        guard isFree else {
            startSyncIfNeeded()
            return .blocked
        }
        triedKeychainTokens = true
        await teardown()
        await restoreSession()
        guard case .loggedIn = authState, self.client != nil else { return .impossible }
        startSyncIfNeeded()
        return .done
    }

    /// Cancels all background tasks, stops sync, and resets all in-memory state.
    private func teardown() async {
        archiveMaintenance?.cancel()
        archiveMaintenance = nil
        preparation?.cancel()
        preparation = nil
        for entry in preparingTasks.values { entry.task.cancel() }
        preparingTasks.removeAll()
        retainedTimelines.removeAll()
        prefetchedHistoryRooms.removeAll()
        sessionGeneration = UUID()
        CallDepartures.shared.stopAll()
        profileTask?.cancel()
        profileTask = nil
        cancelTokenCheck()
        triedKeychainTokens = false
        tearDowns += 1
        defer { tearDowns -= 1 }
        cancelSyncStart()
        syncFailures = 0
        needsInitialSyncSetup = false
        verificationObservationTask?.cancel()
        verificationObservationTask = nil
        verificationWakeUp?.resume(false)
        verificationWakeUp = nil
        verificationStateTask?.cancel()
        verificationStateTask = nil

        networkMonitor.stop()
        await syncManager.stop()

        client = nil
        stopChatKeyBridges()
        pendingHomeserver = nil
        verificationController = nil
        isSessionVerified = false
        hasCheckedVerificationState = false
        isVerificationFlowActive = false
        pendingVerificationRequest = nil
        shouldPresentVerificationSheet = false
        roomListManager.reset()
        spaceListManager.reset()
        media.reset()
        errorReporter.resetSessionWarning()
        discardTimelines(ids: Array(timelineViewModels.keys))
        cachedNotificationKeywords = []
        // Until the next account's own are loaded, not the last one's: a mute
        // left behind would silence its calls.
        defaultDirectNotificationMode = .allMessages
        defaultGroupNotificationMode = .mentionsAndKeywordsOnly
        pendingDeepLink = nil
    }

    // MARK: - Sync

    // Sends, retries, foreground pushes and scheduled messages all use
    // the same connection. A burst cannot keep cancelling SDK backoff.
    struct ActivityRetry {
        private var lastAttempt: ContinuousClock.Instant?

        mutating func claim(state: SyncState, online: Bool, retryDelay: TimeInterval,
                            now: ContinuousClock.Instant = .now) -> Bool {
            guard online, retryDelay <= 0, state == .idle || state == .offline else { return false }
            if let lastAttempt, now - lastAttempt < .seconds(3) { return false }
            lastAttempt = now
            return true
        }
    }

    @ObservationIgnored private var activityRetry = ActivityRetry()

    public func resumeForMessageActivity() {
        guard case .loggedIn = authState, client != nil, !awaitingSessionConfirmation,
              !errorReporter.needsSignIn, !isTearingDown, logoutInFlight == nil,
              !syncManager.suspended, !syncManager.isRebuilding, !syncManager.isSleeping,
              !syncManager.isReconnecting, syncTask == nil else { return }
        let state = syncState
        let online = networkMonitor.isConnected
        let delay = syncManager.reconnectDelay
        if activityRetry.claim(state: state, online: online, retryDelay: delay) {
            startSyncIfNeeded()
        }
    }

    public func startSyncIfNeeded() {
        // Not with a session the server turned away, nor while signing out.
        guard !errorReporter.needsSignIn, !isTearingDown, logoutInFlight == nil else { return }
        if syncManager.isSleeping { syncManager.wake(); return }
        if syncManager.syncState == .offline {
            syncManager.retryNow()
            return
        }
        // One start at a time: the state turns from idle only once the start
        // is well under way, and two calls in one moment would both pass.
        guard syncManager.syncState == .idle, syncTask == nil else { return }
        syncGeneration &+= 1
        let generation = syncGeneration
        syncTask = Task { [weak self] in
            await self?.performSync(generation: generation)
            guard let self, syncGeneration == generation else { return }
            syncTask = nil
        }
    }

    /// Sign-outs under way, which may overlap: nothing starts a sync for
    /// the client going away.
    private var tearDowns = 0
    private var isTearingDown: Bool { tearDowns > 0 }

    /// Sync starts that failed in a row, for the wait before the next.
    private var syncFailures = 0

    /// The rooms and messages kept on disk, while sync cannot start: what
    /// was received stays readable until signing in again or going online.
    private func showRoomsKeptOnDisk(of client: ClientProxy) async {
        guard currentClient === client, roomListManager.roomListService == nil,
              let service = await syncManager.roomListSource(client: client),
              currentClient === client, roomListManager.roomListService == nil else { return }
        do {
            try await roomListManager.start(syncService: service)
        } catch {
            _activityLog.log(
                category: .sync, severity: .warning, source: "MatrixService",
                summary: "Rooms kept on disk could not be shown", detail: error.localizedDescription
            )
        }
    }

    @ObservationIgnored private var archiveMaintenance: Task<Void, Never>?

    private func startArchiveMaintenance(_ account: String) {
        archiveMaintenance?.cancel()
        archiveMaintenance = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled, self?.client?.userID == account {
                let ran = SystemConditions.shared.now.mayTidy ? await ContentArchive.shared.maintain(account: account) : false
                if ran {
                    await self?.media.maintainAvatars()
                }
                do { try await Task.sleep(for: .seconds(min(900, ContentArchive.interval(.standard)))) }
                catch { return }
            }
        }
    }

    public func trimAvatarCache() async { await media.maintainAvatars() }

    @ObservationIgnored private var needsInitialSyncSetup = false

    static func drainBeforePause(
        tasks: [Task<Void, Never>],
        managed: Task<Bool, Never>?,
        timeout: Duration
    ) async {
        guard !tasks.isEmpty || managed != nil else { return }
        await Task { @MainActor in
            let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let waiter = Task { @MainActor in
                for task in tasks { _ = await task.value }
                if let managed { _ = await managed.value }
                continuation.yield(())
                continuation.finish()
            }
            let timer = Task {
                do { try await Task.sleep(for: timeout) } catch { return }
                continuation.finish()
            }
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
            timer.cancel()
            waiter.cancel()
            continuation.finish()
        }.value
    }

    private func completeInitialSyncSetup(
        client: ClientProxy,
        syncService: SyncService?,
        callsAreNews: Bool = false
    ) async throws {
        func checkReady() throws {
            // The service may have been replaced, as after a change of route:
            // its rebuild does the rest, with the new one.
            guard self.client === client, !Task.isCancelled, !self.syncManager.suspended,
                  syncService.map({ self.syncManager.isCurrent($0) }) ?? true else {
                throw CancellationError()
            }
        }
        try checkReady()
        _activityLog.log(
            category: .sync, severity: .info, source: "MatrixService",
            summary: "Sync manager started, starting client observation"
        )
        try await client.startObserving()
        try checkReady()
        roomListManager.currentUserId = client.userID
        observeSpaceDescendants()
        async let initialSpaces: Void = spaceListManager.start(client: client)
        let sdkController = try? await client.getSessionVerificationController()
        try checkReady()
        if let sdkController {
            verificationController = SessionVerificationControllerProxy(controller: sdkController)
            observeVerificationController()
        }
        observeVerificationState(client: client)
        if let syncService {
            // Shown from disk after an earlier attempt: moved over.
            if roomListManager.roomListService != nil {
                try await roomListManager.restart(syncService: syncService, callsAreNews: callsAreNews)
            } else {
                try await roomListManager.start(syncService: syncService)
            }
            try checkReady()
            _activityLog.log(
                category: .sync, severity: .info, source: "MatrixService",
                summary: "Room list manager started"
            )
        }
        await initialSpaces
        guard self.client === client, !Task.isCancelled, !self.syncManager.suspended else {
            if self.client == nil { spaceListManager.reset() }
            throw CancellationError()
        }
        _activityLog.log(
            category: .sync, severity: .info, source: "MatrixService",
            summary: "Space list manager started — sync pipeline complete"
        )
        let keywords = (try? await getNotificationKeywords()) ?? cachedNotificationKeywords
        try checkReady()
        cachedNotificationKeywords = keywords
        roomListManager.notificationKeywords = keywords
        await refreshDefaultNotificationModes()
        try checkReady()
        if roomListManager.roomListService != nil {
            needsInitialSyncSetup = false
        }
        // Fully started: the next failure waits the shortest time again.
        syncFailures = 0
    }

    private func performSync(generation: UInt) async {
        guard let client = currentClient else { return }
        needsInitialSyncSetup = true
        startArchiveMaintenance(client.userID)

        _activityLog.log(
            category: .sync, severity: .info, source: "MatrixService",
            summary: "Starting sync pipeline"
        )

        do {
            // Start network monitoring before sync so the SyncManager can
            // react to connectivity changes from the very beginning.
            networkMonitor.start()

            // Wire the auth failure callback so SyncManager can notify us
            // when a rebuild fails due to an expired refresh token (e.g.
            // after an extended sleep). Preserve keys and cached history
            // until the user explicitly confirms the device reset.
            syncManager.onAuthenticationFailure = { [weak self] in
                guard let self else { return }
                // Out of the sync manager's own call: recovering tears it down.
                let refused = self.client
                Task { @MainActor [weak self] in await self?.sessionRefused(by: refused) }
            }

            // Wire the restart callback so SyncManager can notify us when
            // the sync service is rebuilt after a connectivity restoration.
            // RoomListManager re-subscribes to the new service's room list,
            // preserving existing room state and receiving incremental diffs.
            syncManager.onSyncServiceRestarted = { [weak self] syncService in
                guard let self, let current = self.currentClient,
                      !Task.isCancelled, !self.syncManager.suspended else {
                    throw CancellationError()
                }
                // Away for long, a call found running is not a new one.
                let away = self.syncManager.syncedBeforeRebuild.map { Date.now.timeIntervalSince($0) > 180 } ?? true
                if self.needsInitialSyncSetup {
                    try await self.completeInitialSyncSetup(client: current, syncService: syncService, callsAreNews: !away)
                } else if self.roomListManager.roomListService == nil {
                    try await self.roomListManager.start(syncService: syncService)
                } else {
                    try await self.roomListManager.restart(syncService: syncService, callsAreNews: !away)
                }

                guard self.client === current, !Task.isCancelled, !self.syncManager.suspended else {
                    throw CancellationError()
                }

                // Cycle active timelines through suspend/resume so they
                // rebuild their SDK Timeline objects under the new sync
                // service. Without this, timelines created before the
                // reconnect hold stale references and never receive new
                // events.
                var activeRoomIds: [String] = []
                for (roomId, vm) in self.timelineViewModels where vm.shouldBeLive {
                    guard self.client === current, !Task.isCancelled, !self.syncManager.suspended else {
                        throw CancellationError()
                    }
                    // Dropped from the cache during an earlier resume: left alone.
                    guard self.timelineViewModels[roomId] === vm else { continue }
                    // One opened at an older message stays there: resuming
                    // would take the reader to the end.
                    if vm.timelineFocus == .live {
                        vm.suspend()
                        await vm.resume()
                    }
                    guard self.client === current, !Task.isCancelled, !self.syncManager.suspended else {
                        throw CancellationError()
                    }
                    guard self.timelineViewModels[roomId] === vm else { continue }
                    if !self.preparedRooms.contains(roomId) { activeRoomIds.append(roomId) }
                }

                // An open thread as well.
                for thread in self.threadTimelines.compactMap(\.model) {
                    await thread.reopenThread()
                    guard self.client === current, !Task.isCancelled, !self.syncManager.suspended else {
                        throw CancellationError()
                    }
                }

                // Re-subscribe active rooms to the new RoomListService so
                // the sliding sync proxy delivers full timeline events for
                // them. The previous subscriptions were tied to the old
                // sync service and are no longer valid.
                if !activeRoomIds.isEmpty {
                    for roomId in activeRoomIds {
                        guard self.client === current, !Task.isCancelled, !self.syncManager.suspended else {
                            throw CancellationError()
                        }
                        self.subscribeToRoom(roomId)
                    }
                }
            }

            // After each wait: the user may have signed out, and what starts
            // after that would run on for a session that is over.
            func checkStillSignedIn() throws {
                guard self.client === client else { throw CancellationError() }
            }

            // Before the sync, or its first messages would be missed.
            // Registered once for each client, so it outlives this start: a
            // start tried again has another generation, the same client.
            await client.observeNotifications { [weak self, weak client] item, roomId in
                guard let client, self?.client === client else { return }
                if case .timeline = item.event {
                    self?.historyMedia?.noteChange(roomId)
                    if let room = self?.room(id: roomId) { self?.incomingMedia?.scan(room) }
                }
                self?.roomListManager.announce(item, roomId: roomId)
                guard let queue = self?.incomingMedia, case .timeline(let event) = item.event,
                      case .messageLike(.roomMessage(let type, _)) = try? event.content() else { return }
                queue.receive(type)
            }
            // Signed out while that was set up: a start now would leave the
            // sync waiting for a client that is gone.
            try checkStillSignedIn()
            guard syncGeneration == generation else { throw CancellationError() }
            let outcome = try await syncManager.startSync(client: client)
            try checkStillSignedIn()
            guard outcome == .started, !syncManager.suspended else { return }
            let syncService = await syncManager.roomListSource(client: client)
            try checkStillSignedIn()
            guard !syncManager.suspended else { return }
            try await completeInitialSyncSetup(client: client, syncService: syncService)
        } catch is CancellationError {
            // Logout cancelled the sync — don't overwrite state. Still signed
            // in, the service was taken down meanwhile: until the next one is
            // up, what is on disk is shown.
            if currentClient === client, syncGeneration == generation, !Task.isCancelled, !syncManager.suspended {
                await showRoomsKeptOnDisk(of: client)
            }
        } catch {
            _activityLog.log(
                category: .sync, severity: .error, source: "MatrixService",
                summary: "Sync failed", detail: error.localizedDescription
            )
            // The connection banner times startup and reconnection failures.
            // Failures in the room pipeline after sync is up still surface here.
            if syncState == .running, !NetworkErrorClassifier.isOfflineShaped(error) {
                errorReporter.report(.syncFailed(error.localizedDescription))
            }
            // A session the server no longer accepts is not tried again: it
            // asks for signing in instead.
            guard !NetworkErrorClassifier.isAuthenticationError(error) else {
                await syncManager.stop()
                await showRoomsKeptOnDisk(of: client)
                let refused = self.client
                Task { @MainActor [weak self] in await self?.sessionRefused(by: refused) }
                return
            }
            await showRoomsKeptOnDisk(of: client)
            syncFailures += 1
            let wait = min(5 * (1 << min(syncFailures - 1, 4)), 60)
            try? await Task.sleep(for: .seconds(wait))
            // Not stopping a sync started since, such as on coming back to
            // the front.
            guard !Task.isCancelled, currentClient === client, syncGeneration == generation else { return }
            await syncManager.stop()
            // A sign-out and in meanwhile started a sync of its own. Not the
            // task's cancellation: run from the sync's own event loop, as a
            // restore is, stopping cancels the very task this is.
            guard currentClient === client, syncGeneration == generation else { return }
            syncTask = nil
            // Not with the databases closed, in the background: coming back
            // to the front starts it.
            guard await syncManager.storesReady?() ?? true else { return }
            guard currentClient === client, syncTask == nil else { return }
            startSyncIfNeeded()
        }
    }

    /// Whether a verification flow is currently being managed by a view model.
    ///
    /// When `true`, the `observeVerificationController` observer should not surface
    /// incoming requests as `pendingVerificationRequest` — the active view model
    /// handles them directly.
    private var isVerificationFlowActive = false
    /// Which sheet's flow ``isVerificationFlowActive`` is about.
    private var verificationFlowToken: UUID?
    /// Wakes the verification observer, so stopping it does not leave it
    /// waiting with the old session's controller.
    private var verificationWakeUp: OneShotContinuation<Bool>?

    /// Observes the verification controller's flow state for incoming verification requests.
    ///
    /// Only surfaces requests when no verification view model is currently active.
    /// When the user has the verification sheet open (outgoing or incoming), the
    /// ``SessionVerificationViewModel`` handles flow state transitions directly.
    private func observeVerificationController() {
        verificationObservationTask?.cancel()
        verificationWakeUp?.resume(false)
        verificationWakeUp = nil
        verificationObservationTask = Task { [weak self] in
            guard let controller = self?.verificationController else { return }
            while !Task.isCancelled {
                let changed: Bool = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    let once = OneShotContinuation(continuation)
                    // The body runs at once, on the caller's actor.
                    MainActor.assumeIsolated { self?.verificationWakeUp = once }
                    withObservationTracking {
                        _ = controller.flowState
                    } onChange: {
                        once.resume(true)
                    }
                }
                guard changed, !Task.isCancelled, let self else { return }
                let flowState = controller.flowState
                if case .receivedRequest(let details) = flowState, !isVerificationFlowActive {
                    _activityLog.log(
                        category: .auth, severity: .info, source: "MatrixService",
                        summary: "Incoming verification request from device \(details.deviceId)"
                    )
                    pendingVerificationRequest = IncomingVerificationRequest(
                        deviceId: String(details.deviceId),
                        senderId: details.senderProfile.userId,
                        flowId: details.flowId
                    )
                } else if !isVerificationFlowActive {
                    // Withdrawn by the other device before it was answered:
                    // asking about it further leads nowhere.
                    switch flowState {
                    case .cancelled, .failed: pendingVerificationRequest = nil
                    default: break
                    }
                }
            }
        }
    }

    /// Observes the SDK encryption verification state and keeps `isSessionVerified` in sync.
    private func observeVerificationState(client: ClientProxy) {
        verificationStateTask?.cancel()
        isSessionVerified = client.encryption().verificationState() == .verified
        hasCheckedVerificationState = true
        let generation = sessionGeneration
        verificationStateTask = Task { [weak self] in
            let encryption = client.encryption()
            let listener = SDKListener<MatrixRustSDK.VerificationState> { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(client: client, generation: generation) else { return }
                    self.isSessionVerified = state == .verified
                }
            }
            let handle = encryption.verificationStateListener(listener: listener)
            // Keep the handle alive until the task is cancelled.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
            }
            handle.cancel()
        }
    }

    // MARK: - Space Descendants

    /// Observes changes to the space-to-room mapping and propagates `parentSpaceIds`
    /// to each room's ``RoomSummary``.
    ///
    /// When the ``SpaceListManager`` updates its ``SpaceListManager/spaceDescendants``
    /// mapping (due to rooms being added/removed from spaces), this method iterates
    /// through all rooms and updates their `parentSpaceIds` accordingly.
    @ObservationIgnored private var previousSpaceGraph: [String: Set<String>] = [:]
    @ObservationIgnored private var previousSpaceIDs = Set<String>()

    private func observeSpaceDescendants() {
        spaceListManager.onDescendantsChanged = { [weak self] in
            guard let self else { return }
            applySpaceDescendantsToRooms()
            let ids = Set(spaces.lazy.filter { $0.membership == .joined }.map(\.id))
            historyFetcher.noteJoinedInventory(ids)
            let graph = spaceListManager.spaceDescendants
            let departed = previousSpaceIDs.subtracting(ids)
            if previousSpaceGraph != graph || previousSpaceIDs != ids {
                for id in historyChildren.keys where !ids.contains(id) || previousSpaceGraph[id] != graph[id] {
                    historyChildren[id] = nil
                }
                if let pass = historyMedia {
                    for id in pass.hierarchies where !ids.contains(id) || previousSpaceGraph[id] != graph[id] {
                        pass.hierarchyChanged = true
                    }
                }
                previousSpaceIDs = ids
                previousSpaceGraph = graph
            }
            guard let owner = currentClient?.userID, !ids.isEmpty || !departed.isEmpty else { return }
            let rows = spaceListManager.spaces.map {
                ContentArchive.Space(id: $0.id, name: $0.name, topic: $0.topic, avatar: $0.avatarURL,
                                     rooms: (graph[$0.id] ?? []).sorted())
            }
            let snapshot = ContentArchive.Snapshot(updated: Date(), spaces: rows)
            Task(priority: .utility) { await ContentArchive.shared.store(snapshot, kind: .spaces, account: owner) }
        }
        roomListManager.onPreviewsUpdated = { [weak self] in self?.scheduleRoomCacheWrite() }
        roomListManager.onRoomsRebuilt = { [weak self] in
            guard let self else { return }
            self.applySpaceDescendantsToRooms()
            self.scheduleRoomCacheWrite()
            if !self.historyFetcher.needsFullFetch {
                self.historyFetcher.noteJoinedInventory(Set(self.rooms.lazy.filter { $0.membership == .joined }.map(\.id)))
            }
        }
    }

    /// Updates each room and space summary's `parentSpaceIds` from the current space descendants map.
    private func applySpaceDescendantsToRooms() {
        let parents = spaceListManager.parentsByRoom
        for summaries in [roomListManager.rooms, spaceListManager.spaces] {
            for summary in summaries {
                let newParents = parents[summary.id] ?? []
                if summary.parentSpaceIds != newParents {
                    summary.parentSpaceIds = newParents
                }
            }
        }
    }

    // MARK: - Room Cache for Share Extension

    @ObservationIgnored private var roomCacheWriteTask: Task<Void, Never>?
    /// The rooms changed while a write was waiting or under way.
    @ObservationIgnored private var roomCacheChanged = false
    /// Avatar bytes already read for the share cache, by `mxc://` URL. The
    /// room list rebuilds on every message in any room, and each rebuild
    /// used to read every avatar from disk again.
    @ObservationIgnored private var shareAvatarData: [String: Data?] = [:]
    /// What was last written, so an identical snapshot is not written twice.
    @ObservationIgnored private var lastWrittenShareableRooms: [RelayInterface.ShareableRoom]?

    /// Writes the room list to the app group container a moment after a change.
    ///
    /// Changes meanwhile join that write or the one after it, and never put it
    /// off: with an account where something always happens it would not come.
    ///
    /// Called after each room list rebuild so the share extension always has a
    /// recent snapshot of available rooms. Avatar data is read from the
    /// on-disk media cache (no network requests are made).
    private func scheduleRoomCacheWrite() {
        roomCacheChanged = true
        guard roomCacheWriteTask == nil else { return }
        roomCacheWriteTask = Task { [weak self] in
            var wait = Duration.seconds(2)
            while self?.roomCacheChanged == true {
                // Whoever cancels this clears the slot.
                do { try await Task.sleep(for: wait) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.roomCacheChanged = false
                await self.writeRoomCache()
                guard !Task.isCancelled else { return }
                wait = .seconds(10)
            }
            self?.roomCacheWriteTask = nil
        }
    }

    private func writeRoomCache() async {
        let joinedRooms = self.rooms.filter { !$0.isSpace && $0.membership == .joined }
        var shareableRooms: [RelayInterface.ShareableRoom] = []
        shareableRooms.reserveCapacity(joinedRooms.count)

        for room in joinedRooms {
            guard !Task.isCancelled else { return }
            var avatarData: Data?
            if let mxcURL = room.avatarURL {
                if let known = self.shareAvatarData[mxcURL] {
                    avatarData = known
                } else {
                    avatarData = await self.media.cachedAvatarData(mxcURL: mxcURL, size: 48)
                    guard !Task.isCancelled else { return }
                    if avatarData != nil { self.shareAvatarData[mxcURL] = avatarData }
                }
            }
            shareableRooms.append(RelayInterface.ShareableRoom(
                id: room.id,
                name: room.name,
                isDirect: room.isDirect,
                avatarData: avatarData,
                lastActivityTimestamp: room.lastMessageTimestamp
            ))
        }

        guard shareableRooms != self.lastWrittenShareableRooms else { return }
        // Encoding carries every avatar, so it runs off the main actor.
        // The write stays on it, after the check: sign-out cancels this
        // task and removes the file, and nothing may put it back.
        guard let encoded = await PendingShareStore.encodeRoomCache(shareableRooms),
              !Task.isCancelled else { return }
        self.lastWrittenShareableRooms = shareableRooms
        PendingShareStore.writeRoomCache(encoded)
    }

    // MARK: - Room Access

    /// The timelines history was last fetched through, and how far back
    /// each went: the next visit goes on from there rather than paging back
    /// again from the newest message. A few only, for the memory they hold.
    @ObservationIgnored private var historyTimelines: [(roomId: String, timeline: Timeline, fetched: Int)] = []
    // Only an explicit Fetch All collects attachment sources. Never persist
    // source JSON (it can contain decryption keys) or plaintext temporary files.
    private var historyMedia: HistoryMediaPass?
    public var historyEventsProcessed: Int { historyMedia?.events ?? 0 }

    private typealias HistoryAttachment = (source: MediaSource, roomID: String, filename: String, size: UInt64?)

    private final class HistoryMediaPass {
        let id = UUID()
        let started = ContinuousClock.now
        var replies: [String: Set<String>] = [:]
        var readyReplies: [String: [String: InReplyToDetails]] = [:]
        var edits: [String: Set<String>] = [:]
        var unreadRooms = Set<String>()
        var revisions = 0
        var events = 0
        var redactions = 0
        var reactions = 0
        var receipts = 0
        var pendingIncoming = Set<IncomingMediaQueue.Pending>()
        var unresolved = 0
        var sources: [String: HistoryAttachment] = [:]
        var unreadableByRoom: [String: Int] = [:]
        var scanned = Set<String>()
        var scanning = Set<String>()
        var changedDuringScan = Set<String>()
        var counts: [String: (redactions: Int, reactions: Int, receipts: Int, events: Int)] = [:]
        var sharedSources: [String: Set<String>] = [:]

        func noteChange(_ id: String) {
            if scanning.contains(id) || scanned.contains(id) { changedDuringScan.insert(id) }
        }
        var membersLoaded = Set<String>()
        var users = Set<String>()
        var hierarchies = Set<String>()
        var hierarchyChanged = false
        var downloaded = 0
        var unreadable: Int { unreadableByRoom.values.reduce(0, +) }
    }

    private var pendingHistory = false
    private var historyChildren: [String: [SpaceChild]] = [:]
    public private(set) var fetchAllSummary: String?
    public var canResumeHistory: Bool { pendingHistory || historyFetcher.isPaused }
    /// Generation-scoped slot so a stale fetch winding down after a session
    /// change or reset can never clobber a newer fetch's task, status, or mode.
    @Observable
    @MainActor
    final class ManagedFetchSlot {
        private(set) var generation: UInt = 0
        @ObservationIgnored private(set) var task: Task<Bool, Never>?
        @ObservationIgnored private(set) var isBackground = false
        private(set) var status: String?
        /// Nobody pressed a button for it.
        @ObservationIgnored private var isUnasked = false
        @ObservationIgnored private var wasInterrupted = false
        /// Asked for while one that was stopped still ends.
        @ObservationIgnored private var next: (() -> Void)?

        @discardableResult
        func begin(
            status initialStatus: String,
            background: Bool,
            unasked: Bool = false,
            operation: @escaping @MainActor (UInt) async -> Bool,
            onComplete: @escaping @MainActor (Bool) -> Bool
        ) -> UInt {
            generation &+= 1
            let token = generation
            status = initialStatus
            isBackground = background
            isUnasked = unasked
            wasInterrupted = false
            task = Task { @MainActor [weak self] in
                let success = await operation(token)
                guard let self, self.generation == token else { return false }
                let finished = onComplete(success && !Task.isCancelled)
                if self.generation == token {
                    self.task = nil
                    self.isBackground = false
                    self.status = nil
                    let next = self.next
                    self.next = nil
                    next?()
                }
                return finished
            }
            return token
        }

        func isCurrent(_ token: UInt) -> Bool {
            generation == token && task != nil
        }

        func updateStatus(_ value: String, for token: UInt) {
            guard generation == token else { return }
            status = value
        }

        func cancel() {
            next = nil
            task?.cancel()
        }

        /// Somebody asks for what already runs by itself: it is theirs now.
        /// One that was stopped ends first, and `start` begins another.
        func ask(orStart start: @escaping () -> Void) {
            if task?.isCancelled == true { next = start } else { isUnasked = false }
        }

        /// Stops it for the background, Low Data Mode or heat: not a failure.
        func interrupt(onlyUnasked: Bool = false) {
            guard task != nil, isUnasked || !onlyUnasked else { return }
            wasInterrupted = true
            // What somebody asked for meanwhile still comes in Low Data Mode or heat.
            if !onlyUnasked { next = nil }
            task?.cancel()
        }

        /// One the system gave time for in the background goes on; nothing
        /// that was asked for in the app begins there.
        func enterBackground() {
            if isBackground { next = nil } else { interrupt() }
        }

        func stopForSuspension() {
            if isBackground { cancel() } else { interrupt() }
        }

        func takeInterruption() -> Bool {
            defer { wasInterrupted = false }
            return wasInterrupted
        }

        func reset() {
            generation &+= 1
            wasInterrupted = false
            next = nil
            task?.cancel()
            task = nil
            isBackground = false
            status = nil
        }
    }

    public var managedStatus: String? { managedFetchSlot.status }
    @ObservationIgnored private let managedFetchSlot = ManagedFetchSlot()
    private var managedFetch: Task<Bool, Never>? { managedFetchSlot.task }
    private var historyRetry = HistoryRetry()

    /// When the whole history is gone through again by itself.
    struct HistoryRetry {
        private(set) var after: ContinuousClock.Instant?
        /// Automatic passes that did not complete, in a row.
        private(set) var failures = 0

        mutating func ended(success: Bool, interrupted: Bool, took: Duration, changed: Bool) {
            // Stopped for the background, Low Data Mode or heat: goes on as soon as it may.
            if interrupted { return after = nil }
            // One that ran out of time has more to do, and is not a failure.
            failures = success || took > .seconds(25 * 60) ? 0 : failures + 1
            after = success ? nil : .now + MatrixService.historyRetryDelay(failures: failures, changed: changed)
        }
    }

    /// How long until the history is gone through again by itself. A message
    /// that never decrypts or a file the server lost keeps a pass from ever
    /// completing, so the wait grows: every pass reads every room.
    nonisolated static func historyRetryDelay(failures: Int, changed: Bool) -> Duration {
        if changed, failures <= 1 { return .seconds(5) }
        return .seconds(min(300 << min(max(failures - 1, 0), 7), 6 * 3600))
    }

    public var shouldStartInitialHistory: Bool {
        guard case .loggedIn = authState, client != nil, !isTearingDown, !awaitingSessionConfirmation,
              !errorReporter.needsSignIn, syncState == .running, historyFetcher.needsFullFetch,
              !historyFetcher.isPaused, historyMedia == nil, managedStatus == nil,
              SystemConditions.shared.now.mayPrefetch else { return false }
        return true
    }

    /// Called by the primary app scene. A retry delay belongs to this client,
    /// and survives scene changes. Never present a user-initiated system task here.
    public func loadInitialHistory() async {
        guard shouldStartInitialHistory, let owner = currentClient else { return }
        if let date = historyRetry.after, date > .now {
            try? await Task.sleep(until: date, clock: .continuous)
        }
        guard !Task.isCancelled, client === owner, shouldStartInitialHistory else { return }
        startManagedFetch(unasked: true)
    }

    #if os(iOS)
    public func runScheduledHistory(until deadline: ContinuousClock.Instant) async -> Bool {
        guard shouldStartInitialHistory, managedFetch == nil else { return false }
        startManagedFetch(until: deadline, background: true, unasked: true)
        guard let work = managedFetch else { return false }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: { work.cancel() }
    }
    #endif

    public func startManagedFetch(
        restart: Bool = false,
        until deadline: ContinuousClock.Instant = .now + .seconds(30 * 60),
        background: Bool = false,
        unasked: Bool = false
    ) {
        if managedFetch != nil, !unasked {
            managedFetchSlot.ask { [weak self] in self?.startManagedFetch(restart: restart, until: deadline, background: background) }
        }
        guard managedFetch == nil, historyMedia == nil, case .loggedIn = authState,
              !errorReporter.needsSignIn, !awaitingSessionConfirmation, let owner = currentClient else { return }
        guard let passID = beginHistoryMedia(restart: restart) else { return }
        managedFetchSlot.begin(
            status: "Checking rooms and spaces…",
            background: background,
            unasked: unasked,
            operation: { [weak self] token in
                guard let self else { return false }
                return await self.runManagedFetch(owner, fetchGeneration: token, until: deadline, background: background)
            },
            onComplete: { [weak self] success in
                guard let self, self.client === owner, self.historyMedia?.id == passID else {
                    return false
                }
                self.finishHistoryMedia(passID, success: success)
                return success
            }
        )
    }

    public func stopManagedFetch() {
        guard managedFetch != nil else { return }
        historyFetcher.pauseManualFetch()
        managedFetchSlot.cancel()
    }

    public func cancelCurrentManagedFetch() -> Task<Bool, Never>? {
        let work = managedFetch
        managedFetchSlot.cancel()
        return work
    }

    public func cancelManagedFetch() async {
        _ = await cancelCurrentManagedFetch()?.value
    }

    private func runManagedFetch(
        _ owner: ClientProxy,
        fetchGeneration: UInt,
        until deadline: ContinuousClock.Instant,
        background: Bool
    ) async -> Bool {
        func valid() -> Bool {
            guard case .loggedIn = authState else { return false }
            return !Task.isCancelled && client === owner && managedFetchSlot.isCurrent(fetchGeneration)
                && !errorReporter.needsSignIn && !historyFetcher.isPaused && ContinuousClock.now < deadline
        }
        guard valid() else { return false }
        let progress: @MainActor (HistoryFetcher.Progress) -> Void = { [weak self] state in
            guard let self, self.client === owner else { return }
            self.managedFetchSlot.updateStatus(
                "History · \(state.roomsComplete)/\(state.rooms) rooms and spaces",
                for: fetchGeneration
            )
        }
        #if os(iOS)
        if background {
            guard await fetchInBackground(until: deadline, history: true, holdStores: false, report: progress) else { return false }
        } else {
            await historyFetcher.fetchBoosted(until: deadline, report: progress)
        }
        #else
        await historyFetcher.fetchBoosted(until: deadline, report: progress)
        #endif
        guard valid() else { return false }
        let directory = await fetchHistoryDirectory(until: deadline) { _, _, index, total in
            self.managedFetchSlot.updateStatus("Members & spaces · \(index + 1)/\(total)", for: fetchGeneration)
        }
        guard valid() else { return false }
        var next = ContinuousClock.now
        let media = await downloadHistoryMedia(until: deadline) { done, total, failed, _, file in
            guard file == nil || ContinuousClock.now >= next else { return }
            next = .now + .milliseconds(300)
            self.managedFetchSlot.updateStatus(
                "Files · \(done)/\(total) · \(failed) failed",
                for: fetchGeneration
            )
        }
        return valid() && directory && media.covered && media.unreadable == 0 && media.failed == 0
    }

    public func syncAllAvailable() async -> Bool {
        guard !Task.isCancelled, let owner = currentClient else { return false }
        startManagedFetch()
        guard let work = managedFetch else { return false }
        var result = await work.value
        // One that was stopped still ended; this is the one asked for.
        if !result, client === owner, let next = managedFetch, next != work { result = await next.value }
        return result && client === owner && !Task.isCancelled
    }

    public func beginHistoryMedia(restart: Bool = false) -> UUID? {
        guard historyMedia == nil, currentClient != nil else { return nil }
        let pass = HistoryMediaPass()
        // Resume from verified archive files and SDK pages, not stale media
        // descriptors. A redaction can remove a queued source between attempts.
        if restart || !pendingHistory {
            historyTimelines.removeAll()
            directoryCursor = nil
        }
        pendingHistory = false
        historyMedia = pass
        fetchAllSummary = nil
        historyFetcher.fetchNow()
        historyFetcher.recordFullFetch(success: false)
        return pass.id
    }

    public func ownsHistoryPass(_ id: UUID) -> Bool { historyMedia?.id == id }

    public func finishHistoryMedia(_ id: UUID, success: Bool) {
        guard let pass = historyMedia, pass.id == id else { return }
        historyMedia = nil
        let pendingCount = pass.sources.count
        pendingHistory = !success
        historyRetry.ended(
            success: success, interrupted: managedFetchSlot.takeInterruption(),
            took: ContinuousClock.now - pass.started, changed: pass.hierarchyChanged
        )
        historyFetcher.recordFullFetch(success: success, joined: pass.membersLoaded)
        if success { nextDirectoryRefresh = .now + .seconds(1800) }
        let counts = "\(pass.users.count) users · \(pass.hierarchies.count) spaces · \(pass.downloaded) files"
        let events = "\(pass.reactions) reactions · \(pass.revisions) edits · \(pass.redactions) deleted · \(pass.receipts) read receipts · \(pass.unreadRooms.count) unread rooms"
        fetchAllSummary = success ? "Complete · " + counts + " · " + events
            : "Incomplete · " + counts + " · \(pendingCount) files pending · \(pass.unreadable + pass.unresolved + pass.pendingIncoming.count) unresolved"
    }

    /// SDK member sync populates its account store. Only IDs are retained for
    /// deduplication. Non-joined descendants are listed, never auto-joined.
    public func fetchHistoryDirectory(
        until deadline: ContinuousClock.Instant,
        report: (String, String, Int, Int) -> Void
    ) async -> Bool {
        guard let pass = historyMedia, let owner = currentClient else { return false }
        // Live sync can advance after a room reached its start. Rebuild just
        // those snapshots before hydrating relations and downloading media.
        // Bound catch-up under continuous traffic and never certify a stale pass.
        for _ in 0..<2 where !pass.changedDuringScan.isEmpty {
            let dirty = pass.changedDuringScan
            var obsolete: [String] = []
            for (key, item) in pass.sources where dirty.contains(item.roomID) {
                if let other = pass.sharedSources[key]?.first(where: { !dirty.contains($0) }) {
                    pass.sources[key]?.roomID = other
                } else { obsolete.append(key) }
            }
            for key in obsolete { pass.sources[key] = nil; pass.sharedSources[key] = nil }
            for (index, id) in dirty.enumerated() {
                guard historyMedia === pass, client === owner, !Task.isCancelled, ContinuousClock.now < deadline,
                      let room = room(id: id) else { return false }
                report(id, room.displayName() ?? "Room", index, dirty.count)
                pass.scanned.remove(id)
                pass.replies[id] = nil
                pass.readyReplies[id] = nil
                pass.edits[id] = nil
                if let counts = pass.counts.removeValue(forKey: id) {
                    pass.events -= counts.events
                    pass.redactions -= counts.redactions
                    pass.reactions -= counts.reactions
                    pass.receipts -= counts.receipts
                }
                do {
                    let timeline = try await room.timelineWithConfiguration(configuration: Self.historyConfiguration)
                    while true {
                        guard historyMedia === pass, client === owner, !Task.isCancelled, ContinuousClock.now < deadline else { return false }
                        if try await timeline.paginateBackwards(numEvents: 100) { break }
                    }
                    guard ContinuousClock.now < deadline, await collectHistoryMedia(timeline, roomID: id, pass: pass) else { return false }
                } catch { return false }
            }
        }
        return await loadDirectory(pass, until: deadline, report: report)
    }

    @ObservationIgnored private var directoryCursor: String?
    @ObservationIgnored private var refreshCursor: String?
    @ObservationIgnored private var nextDirectoryRefresh: ContinuousClock.Instant?
    @ObservationIgnored private var directoryRefreshID: UUID?

    public var directorySession: UUID? {
        guard case .loggedIn = authState, client != nil, syncState == .running,
              !isTearingDown, !awaitingSessionConfirmation, !errorReporter.needsSignIn,
              !historyFetcher.needsFullFetch, !historyFetcher.isPaused, historyMedia == nil else { return nil }
        return sessionGeneration
    }

    /// Rebuild the in-memory space inventory on launch even for completed accounts.
    /// Refresh membership independently of message pagination while sync is active.
    public func refreshDirectoryWhileActive() async {
        guard let session = directorySession else { return }
        var failures = 0
        while !Task.isCancelled, directorySession == session {
            if let nextDirectoryRefresh, nextDirectoryRefresh > .now {
                try? await Task.sleep(until: nextDirectoryRefresh, clock: .continuous)
                continue
            }
            if directoryRefreshID != nil {
                try? await Task.sleep(for: .seconds(30))
                continue
            }
            let id = UUID()
            directoryRefreshID = id
            let ok = await loadDirectory(HistoryMediaPass(), until: .now + .seconds(600), refreshID: id) { _, _, _, _ in }
            guard directoryRefreshID == id else { return }
            directoryRefreshID = nil
            guard !Task.isCancelled, directorySession == session else { return }
            failures = ok ? 0 : failures + 1
            nextDirectoryRefresh = .now + .seconds(ok ? 1800 : min(300 << min(failures - 1, 3), 1800))
        }
    }

    private func loadDirectory(
        _ pass: HistoryMediaPass, until deadline: ContinuousClock.Instant, refreshID: UUID? = nil,
        report: (String, String, Int, Int) -> Void
    ) async -> Bool {
        guard let owner = currentClient else { return false }
        func current() -> Bool {
            guard !Task.isCancelled, client === owner, ContinuousClock.now < deadline else { return false }
            if let refreshID { return directoryRefreshID == refreshID && directorySession != nil }
            return historyMedia === pass
        }
        var complete = true
        let joined = owner.rooms().filter { $0.membership() == .joined }
        var ids = Set(joined.map { $0.id() }).union(spaces.filter { $0.membership == .joined }.map(\.id))
        for id in historyFetcher.verifiedRooms where !ids.contains(id) {
            if room(id: id)?.membership() == .joined { ids.insert(id) }
        }
        if refreshID != nil && ids.isEmpty { return false }
        let ordered = ids.sorted()
        let cursor = refreshID == nil ? directoryCursor : refreshCursor
        let start = cursor.flatMap { ordered.firstIndex(of: $0) } ?? 0
        for index in ordered.indices {
            guard current() else { return false }
            let id = ordered[(start + index) % ordered.count]
            // Rotate past a slow room on retry without treating it as complete.
            let next = ordered[(start + index + 1) % ordered.count]
            if refreshID == nil { directoryCursor = next } else { refreshCursor = next }
            guard let room = room(id: id), room.membership() == .joined else { complete = false; continue }
            let space = room.isSpace()
            if pass.membersLoaded.contains(id), !space || pass.hierarchies.contains(id) { continue }
            report(id, room.displayName() ?? "Room", index, ids.count)
            if !pass.membersLoaded.contains(id) {
                do {
                    let info = try await room.roomInfo()
                    guard current() else { return false }
                    if info.isMarkedUnread || info.numUnreadMessages > 0 { pass.unreadRooms.insert(id) }
                    else { pass.unreadRooms.remove(id) }
                    // Re-read identities even after an interrupted run. Equal counts
                    // do not detect a leave/join pair or any change in child spaces.
                    let members = try await room.members()
                    var joined = Set<String>()
                    while let chunk = members.nextChunk(chunkSize: 256), !chunk.isEmpty {
                        guard current() else { return false }
                        for member in chunk where member.membership == .join { joined.insert(member.userId) }
                        await Task.yield()
                    }
                    guard current() else { return false }
                    let latest = room.joinedMembersCount()
                    if latest != 0 && UInt64(joined.count) != latest { throw CocoaError(.fileReadUnknown) }
                    pass.users.formUnion(joined)
                    pass.membersLoaded.insert(id)
                } catch { complete = false }
            }
            guard current() else { return false }
            if space, !pass.hierarchies.contains(id) {
                do {
                    let descendants = previousSpaceGraph[id]
                    let wasListed = previousSpaceIDs.contains(id)
                    let service = await owner.spaceService()
                    let list = try await service.spaceRoomList(spaceId: id)
                    let limit = min(deadline, ContinuousClock.now + .seconds(90))
                    while list.paginationState() != .idle(endReached: true) {
                        guard current(), ContinuousClock.now < limit else { throw CancellationError() }
                        if case .loading = list.paginationState() {
                            try await Task.sleep(for: .milliseconds(200))
                        } else {
                            try await list.paginate()
                        }
                    }
                    let children = await list.rooms()
                    guard current() else { return false }
                    guard room.membership() == .joined, descendants == previousSpaceGraph[id],
                          wasListed == previousSpaceIDs.contains(id) else {
                        pass.hierarchyChanged = true
                        complete = false
                        continue
                    }
                    var seen: Set<String> = [id]
                    historyChildren[id] = children.compactMap { child in
                        guard seen.insert(child.roomId).inserted else { return nil }
                        return SpaceChild(roomId: child.roomId, name: child.displayName, topic: child.topic,
                            avatarURL: child.avatarUrl, memberCount: child.numJoinedMembers,
                            roomType: child.roomType == .space ? .space : .room, isJoined: child.state == .joined,
                            childrenCount: child.childrenCount, canonicalAlias: child.canonicalAlias)
                    }
                    pass.hierarchies.insert(id)
                } catch { complete = false }
            }
        }
        if complete && current() {
            if refreshID == nil { directoryCursor = nil } else { refreshCursor = nil }
        }
        // Replies and edits can also belong to a formerly joined room.
        let related = Set(pass.replies.keys).union(pass.edits.keys)
        for id in related.sorted() {
            guard current() else { return false }
            guard let room = room(id: id) else { complete = false; continue }
            if let targets = pass.replies[id], !targets.isEmpty {
                var timeline: Timeline?
                for target in targets {
                    guard current() else { return false }
                    do {
                        let detail: InReplyToDetails
                        if let cached = pass.readyReplies[id]?.removeValue(forKey: target) {
                            detail = cached
                        } else {
                            if timeline == nil {
                                timeline = try await room.timelineWithConfiguration(configuration: Self.historyConfiguration)
                            }
                            guard let timeline, current() else { return false }
                            detail = try await timeline.loadReplyDetails(eventIdStr: target)
                        }
                        guard current() else { return false }
                        guard case .ready(let value, let sender, _, let timestamp, _) = detail.event() else {
                            pass.unresolved += 1
                            continue
                        }
                        if case .msgLike(let content) = value {
                            var chunk = HistoryChunk()
                            let body: String
                            var edited = false
                            switch content.kind {
                            case .message(let message):
                                body = chunk.collect(message.msgType, roomID: id)
                                edited = message.isEdited
                                if edited { pass.edits[id, default: []].insert(target) }
                            case .sticker(let description, let info, let source):
                                body = description
                                chunk.kind = .sticker
                                chunk.add(source, description, info.size, id)
                            case .redacted:
                                body = ""
                                chunk.kind = .redacted
                            case .poll(let question, _, _, _, _, _, _):
                                body = question
                                chunk.kind = .poll
                            default:
                                pass.unresolved += 1
                                continue
                            }
                            let media = chunk.firstAttachment.map { item in
                                TimelineMessage.MediaInfo(mxcURL: item.source.url(), mediaSourceJSON: item.source.toJson(),
                                                          filename: item.filename, size: item.size)
                            }
                            let row = TimelineMessage(id: target, eventID: target, senderID: sender,
                                body: body, timestamp: Date(timeIntervalSince1970: Double(timestamp) / 1000),
                                isOutgoing: sender == owner.userID, kind: chunk.kind, mediaInfo: media, isEdited: edited)
                            if !(await ContentArchive.shared.record([row], room: id, account: owner.userID,
                                missingOnly: true, galleryKeys: chunk.gallery.map { [target: $0] } ?? [:])) {
                                pass.unresolved += 1
                            }
                            pass.sources.merge(chunk.sources) { old, _ in old }
                            pass.unresolved += chunk.unreadable
                        }
                    } catch { pass.unresolved += 1 }
                }
            }
            for original in pass.edits[id] ?? [] {
                guard current() else { return false }
                do {
                    let count = try await loadHistoryRevisions(room, eventID: original, pass: pass, until: deadline)
                    if count == 0 { pass.unresolved += 1 }
                    pass.revisions += count
                } catch { pass.unresolved += 1 }
            }
        }
        return complete && current() && ids.isSubset(of: pass.membersLoaded)
    }

    /// Follow every server-provided replacement page. Use the SDK event store
    /// for decryption. Only the existing opt-in revision store keeps bodies.
    private func loadHistoryRevisions(
        _ room: Room, eventID: String, pass: HistoryMediaPass, until deadline: ContinuousClock.Instant
    ) async throws -> Int {
        var token: String?
        var tokens = Set<String>()
        var seen = Set<String>()
        let roomID = room.id()
        guard let account = currentClient?.userID else { throw CancellationError() }
        let original = try await room.loadOrFetchEvent(eventId: eventID)
        let sender = original.senderId()
        guard historyMedia === pass, !Task.isCancelled, original.eventId() == eventID else { throw CancellationError() }
        if case .messageLike(.roomMessage(let type, _)) = try original.content() {
            var chunk = HistoryChunk()
            let body = chunk.collect(type, roomID: roomID)
            pass.sources.merge(chunk.sources) { old, _ in old }
            pass.unresolved += chunk.unreadable
            let date = Date(timeIntervalSince1970: Double(original.timestamp()) / 1000)
            try await MessageRevisions.shared.importEdits([(eventID, date, body)], account: account, room: roomID, event: eventID)
        } else {
            pass.unresolved += 1
        }
        var count = 0
        repeat {
            guard !Task.isCancelled, historyMedia === pass, ContinuousClock.now < deadline else { throw CancellationError() }
            var query = [URLQueryItem(name: "limit", value: "100")]
            if let token { query.append(URLQueryItem(name: "from", value: token)) }
            let page = try await http { api -> ([String], String?) in
                guard self.historyMedia === pass,
                      case .ok(let json) = try await api.send("GET", ["v1", "rooms", roomID, "relations", eventID, "m.replace"], query: query),
                      let chunk = json["chunk"] as? [[String: Any]] else { throw MatrixHTTP.Failure.invalidResponse }
                let ids = chunk.compactMap { $0["event_id"] as? String }
                guard ids.count == chunk.count else { throw MatrixHTTP.Failure.invalidResponse }
                return (ids, json["next_batch"] as? String)
            }
            var versions: [(id: String, date: Date, body: String)] = []
            for id in page.0 where seen.insert(id).inserted {
                guard !Task.isCancelled, historyMedia === pass, ContinuousClock.now < deadline else { throw CancellationError() }
                let event = try await room.loadOrFetchEvent(eventId: id)
                guard event.senderId() == sender, event.eventId() == id else { continue }
                guard case .messageLike(.roomMessage(let type, _)) = try event.content() else {
                    pass.unresolved += 1
                    continue
                }
                var chunk = HistoryChunk()
                let body = chunk.collect(type, roomID: roomID)
                pass.sources.merge(chunk.sources) { old, _ in old }
                pass.unresolved += chunk.unreadable
                versions.append((id, Date(timeIntervalSince1970: Double(event.timestamp()) / 1000), body))
                count += 1
            }
            guard historyMedia === pass, !Task.isCancelled else { throw CancellationError() }
            try await MessageRevisions.shared.importEdits(versions, account: account, room: roomID, event: eventID)
            token = page.1
            if let token, !tokens.insert(token).inserted { throw MatrixHTTP.Failure.invalidResponse }
        } while token != nil
        return count
    }

    public func downloadHistoryMedia(
        until deadline: ContinuousClock.Instant,
        report: (Int, Int, Int, String?, String?) -> Void
    ) async -> (failed: Int, unreadable: Int, covered: Bool) {
        guard let pass = historyMedia, let owner = currentClient else { return (1, 0, false) }
        // Retain only the keys so completed SDK handles can be released immediately.
        let keys = Array(pass.sources.keys)
        var done = 0
        var failed = 0
        for key in keys {
            guard let item = pass.sources[key], !pass.changedDuringScan.contains(item.roomID) else { continue }
            guard !Task.isCancelled, client === owner, historyMedia === pass, ContinuousClock.now < deadline else { break }
            report(done, keys.count, failed, item.roomID, item.filename)
            do {
                let archive = ContentArchive.shared
                if !(await archive.hasHistoryFile(key, account: owner.userID, expectedSize: item.size)) {
                    for useCache in [true, false] {
                        guard !Task.isCancelled, client === owner, historyMedia === pass, ContinuousClock.now < deadline else { throw CancellationError() }
                        let file = try await owner.getMediaFile(mediaSource: item.source, filename: nil,
                                                               mimeType: "application/octet-stream", useCache: useCache)
                        defer { withExtendedLifetime(file) {} }
                        guard !Task.isCancelled, client === owner, historyMedia === pass,
                              !pass.changedDuringScan.contains(item.roomID), ContinuousClock.now < deadline else { throw CancellationError() }
                        do {
                            try await archive.retainHistoryFile(key, account: owner.userID,
                                source: URL(fileURLWithPath: try file.path()), expectedSize: item.size)
                            break
                        } catch let error as CocoaError where error.code == .fileReadCorruptFile && useCache {
                            continue
                        }
                    }
                }
                guard !Task.isCancelled, client === owner, historyMedia === pass else { break }
                guard !pass.changedDuringScan.contains(item.roomID) else { continue }
                pass.sources[key] = nil
                pass.pendingIncoming.remove(.file(key))
                pass.downloaded += 1
                done += 1
            } catch {
                failed += 1
            }
            guard !Task.isCancelled, client === owner, historyMedia === pass else { break }
        }
        guard client === owner, historyMedia === pass else { return (1, 0, false) }
        report(done, keys.count, failed, nil, nil)
        guard historyFetcher.coversVerifiedRooms(pass.scanned), !Task.isCancelled, ContinuousClock.now < deadline,
              let latest = await fetchJoinedRoomIDsForHistory(), historyMedia === pass, client === owner else {
            return (pass.sources.count, pass.unreadable + pass.unresolved + pass.pendingIncoming.count, false)
        }
        // Left history stays archived but must not count as current membership.
        let membershipChanged = latest != pass.membersLoaded
        if membershipChanged { pass.hierarchyChanged = true }
        let covered = !pass.hierarchyChanged && pass.changedDuringScan.isEmpty && latest.isSubset(of: pass.scanned)
            && !Task.isCancelled && ContinuousClock.now < deadline
        return (pass.sources.count, pass.unreadable + pass.unresolved + pass.pendingIncoming.count, covered)
    }

    /// A closed conversation has no mounted view model to persist live rows.
    /// The SDK snapshot is a delta, never evidence of a complete room.
    private func archiveSyncedItems(_ items: [TimelineItem], roomID: String, owner: ClientProxy, observed: Date) async {
        guard client === owner, !Task.isCancelled else { return }
        let account = owner.userID
        let versions = UserDefaults.standard.bool(forKey: MessageRevisions.key(account))
        let messages = (UserDefaults.standard.object(forKey: ContentArchive.enabledKey) as? Bool ?? true)
            && ContentArchive.Policy(.messages, owner: ContentArchive.hash(account)).enabled
        guard messages || versions else { return }
        let mapper = TimelineMessageMapper(currentUserId: account, notificationKeywords: cachedNotificationKeywords)
        for start in stride(from: 0, to: items.count, by: 256) {
            guard client === owner, !Task.isCancelled else { return }
            let chunk = await Self.scanHistoryChunk(items[start..<min(start + 256, items.count)], roomID: roomID, mapper: mapper)
            guard client === owner, !Task.isCancelled else { return }
            var failed = false
            if messages {
                let saved = await ContentArchive.shared.record(chunk.rows, room: roomID, account: account,
                    galleryKeys: chunk.galleryKeys, observed: observed)
                failed = !saved
            }
            if versions {
                do { try await MessageRevisions.shared.record(chunk.rows, room: roomID, account: account, now: observed) }
                catch { failed = true }
            }
            guard client === owner, !Task.isCancelled else { return }
            if failed {
                historyFetcher.recordFullFetch(success: false)
                historyMedia?.unresolved += 1
                return
            }
        }
    }

    private func collectHistoryMedia(_ timeline: Timeline, roomID: String, pass: HistoryMediaPass) async -> Bool {
        guard historyMedia === pass else { return false }
        if pass.scanned.contains(roomID) { return true }
        pass.scanning.insert(roomID)
        pass.changedDuringScan.remove(roomID)
        defer { pass.scanning.remove(roomID) }
        // Pagination can reach the start before the timeline has applied
        // the final cache diffs. Never process a delta as a full snapshot.
        // If a following batch arrives, let the SDK coalesce it, then subscribe
        // afresh instead of rebuilding a large array with repeated front inserts.
        let observed = Date.now
        let cutoff = ContinuousClock.now + .seconds(10)
        var snapshot: [TimelineDiff]?
        while ContinuousClock.now < cutoff, !Task.isCancelled, historyMedia === pass {
            let (stream, sink) = AsyncStream<[TimelineDiff]>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let updates = Mutex(0)
            let listener = SDKListener<[TimelineDiff]> { diffs in
                let first = updates.withLock { count in
                    if count == 0 { count = 1; return true }
                    // Tail appends and receipt changes are live sync, not
                    // evidence that earlier cache pages are still missing.
                    if diffs.contains(where: { diff in
                        switch diff {
                        case .append, .pushBack, .set: false
                        default: true
                        }
                    }) { count += 1 }
                    return false
                }
                if first { sink.yield(diffs) }
            }
            let handle = await timeline.addListener(listener: listener)
            let timeout = Task {
                try? await Task.sleep(until: cutoff, clock: .continuous)
                sink.finish()
            }
            defer { timeout.cancel(); sink.finish(); handle.cancel() }
            var iterator = stream.makeAsyncIterator()
            guard let initial = await iterator.next(), !Task.isCancelled else { return false }
            var last = 1
            while ContinuousClock.now < cutoff {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return false }
                let count = updates.withLock { $0 }
                if count == last { break }
                last = count
            }
            guard ContinuousClock.now < cutoff, historyMedia === pass else { return false }
            if last == 1 {
                snapshot = initial
                break
            }
        }
        guard let diffs = snapshot, !Task.isCancelled, historyMedia === pass else { return false }
        var unreadable = 0
        guard let account = currentClient?.userID else { return false }
        let storeVersions = UserDefaults.standard.bool(forKey: MessageRevisions.key(account))
        let storeMessages = (UserDefaults.standard.object(forKey: ContentArchive.enabledKey) as? Bool ?? true)
            && ContentArchive.Policy(.messages, owner: ContentArchive.hash(account)).enabled
        let mapper = storeVersions || storeMessages
            ? TimelineMessageMapper(currentUserId: account, notificationKeywords: cachedNotificationKeywords) : nil
        // Bound FFI work separately from daily archive file rewrites.
        // Bound memory while avoiding lookups for targets already mapped in
        // this page or the preceding window. Keep embedded out-of-window data.
        var recent = Set<String>()
        var prior = Set<String>()
        var pendingRows: [TimelineMessage] = []
        var pendingGalleries: [String: [String]] = [:]
        func flushRows() async {
            guard !pendingRows.isEmpty else { return }
            if !(await ContentArchive.shared.record(pendingRows, room: roomID, account: account, galleryKeys: pendingGalleries, observed: observed)) {
                pass.unresolved += 1
            }
            pendingRows.removeAll(keepingCapacity: true)
            pendingGalleries.removeAll(keepingCapacity: true)
        }
        for diff in diffs {
            let items: [TimelineItem]
            switch diff {
            case .append(let values), .reset(let values): items = values
            case .pushFront(let item), .pushBack(let item), .insert(_, let item), .set(_, let item): items = [item]
            default: continue
            }
            // TimelineItem.asEvent crosses the Rust FFI and materializes message
            // content. Keep that work off the UI actor and bound each result.
            for start in stride(from: 0, to: items.count, by: 256) {
                let chunk = items[start..<min(start + 256, items.count)]
                let result = await Self.scanHistoryChunk(chunk, roomID: roomID, mapper: mapper)
                guard !Task.isCancelled, historyMedia === pass else { return false }
                historyFetcher.notePage(in: roomID)
                if storeMessages {
                    pendingRows.append(contentsOf: result.rows)
                    pendingGalleries.merge(result.galleryKeys) { _, new in new }
                    if pendingRows.count >= 2048 { await flushRows() }
                }
                if storeVersions {
                    do { try await MessageRevisions.shared.record(result.rows, room: roomID, account: account, now: observed) }
                    catch { pass.unresolved += 1 }
                }
                guard !Task.isCancelled, historyMedia === pass else { return false }
                for (key, attachment) in result.sources {
                    if let existing = pass.sources[key] {
                        if existing.roomID != roomID { pass.sharedSources[key, default: []].insert(roomID) }
                    } else { pass.sources[key] = attachment }
                }
                if recent.count >= 4096 { prior = recent; recent = [] }
                for id in result.seenIDs {
                    recent.insert(id)
                    pass.replies[roomID]?.remove(id)
                    pass.readyReplies[roomID]?[id] = nil
                }
                for target in result.replies where !recent.contains(target) && !prior.contains(target) {
                    pass.replies[roomID, default: []].insert(target)
                    if let ready = result.readyReplies[target] { pass.readyReplies[roomID, default: [:]][target] = ready }
                }
                if !result.edits.isEmpty { pass.edits[roomID, default: []].formUnion(result.edits) }
                if result.events > 0 {
                    var counts = pass.counts[roomID] ?? (0, 0, 0, 0)
                    counts.3 += result.events
                    pass.events += result.events
                    counts.0 += result.redactions
                    counts.1 += result.reactions
                    counts.2 += result.receipts
                    pass.counts[roomID] = counts
                }
                pass.redactions += result.redactions
                pass.reactions += result.reactions
                pass.receipts += result.receipts
                unreadable += result.unreadable
            }
        }
        await flushRows()
        guard !Task.isCancelled, historyMedia === pass else { return false }
        pass.pendingIncoming.remove(.room(roomID))
        pass.unreadableByRoom[roomID] = unreadable > 0 ? unreadable : nil
        pass.scanned.insert(roomID)
        return true
    }

    private nonisolated struct HistoryChunk: Sendable {
        var rows: [TimelineMessage] = []
        var kind: TimelineMessage.Kind = .text
        var firstAttachment: HistoryAttachment?
        var gallery: [String]?
        var galleryKeys: [String: [String]] = [:]
        var sources: [String: HistoryAttachment] = [:]
        var unreadable = 0
        var edits = Set<String>()
        var replies = Set<String>()
        var readyReplies: [String: InReplyToDetails] = [:]
        var seenIDs: [String] = []
        var events = 0
        var redactions = 0
        var reactions = 0
        var receipts = 0

        mutating func add(_ source: MediaSource, _ name: String, _ size: UInt64?, _ roomID: String) {
            let key = MediaService.mediaKey(source.url(), source.toJson())
            gallery?.append(key)
            sources[key] = (source, roomID, String(decoding: name.utf8.prefix(160), as: UTF8.self), size)
            if firstAttachment == nil { firstAttachment = sources[key] }
        }

        @discardableResult
        mutating func collect(_ type: MessageType, roomID: String) -> String {
            switch type {
            case .image(let v): kind = .image; add(v.source, v.filename, v.info?.size, roomID); return v.caption ?? v.filename
            case .video(let v): kind = .video; add(v.source, v.filename, v.info?.size, roomID); return v.caption ?? v.filename
            case .audio(let v): kind = .audio; add(v.source, v.filename, v.info?.size, roomID); return v.caption ?? v.filename
            case .file(let v): kind = .file; add(v.source, v.filename, v.info?.size, roomID); return v.caption ?? v.filename
            case .gallery(let gallery):
                kind = .image
                self.gallery = []
                for item in gallery.itemtypes {
                    switch item {
                    case .image(let v): add(v.source, v.filename, v.info?.size, roomID)
                    case .video(let v): add(v.source, v.filename, v.info?.size, roomID)
                    case .audio(let v): add(v.source, v.filename, v.info?.size, roomID)
                    case .file(let v): add(v.source, v.filename, v.info?.size, roomID)
                    case .other: unreadable += 1
                    }
                }
                let count = gallery.itemtypes.count
                return gallery.body.isEmpty ? (count == 1 ? "1 item" : "\(count) items") : gallery.body
            case .text(let v): return v.body
            case .notice(let v): kind = .notice; return v.body
            case .emote(let v): kind = .emote; return v.body
            case .location(let v): kind = .location; return v.body
            case .other(_, let body): kind = .other; return body
            }
        }
    }

    @concurrent
    private static func scanHistoryChunk(
        _ items: ArraySlice<TimelineItem>, roomID: String, mapper: TimelineMessageMapper?
    ) async -> HistoryChunk {
        var result = HistoryChunk()
        for item in items {
            guard let event = item.asEvent() else { continue }
            // The visible timeline also maps membership, profile and room-state
            // events. Archive these before inspecting message-only relations.
            result.events += 1
            if let row = mapper?.mapItem(item, event: event)?.message {
                result.rows.append(row)
                result.seenIDs.append(row.eventID)
            } else if mapper == nil, case .eventId(let id) = event.eventOrTransactionId {
                result.seenIDs.append(id)
            }
            result.receipts += event.readReceipts.count
            guard case .msgLike(let content) = event.content else { continue }
            result.reactions += content.reactions.reduce(0) { $0 + $1.senders.count }
            if let reply = content.inReplyTo {
                let target = reply.eventId()
                result.replies.insert(target)
                if case .ready = reply.event() { result.readyReplies[target] = reply }
            }
            switch content.kind {
            case .redacted: result.redactions += 1
            case .unableToDecrypt: result.unreadable += 1
            case .sticker(_, let info, let source): result.add(source, "Sticker", info.size, roomID)
            case .message(let message):
                if message.isEdited, case .eventId(let id) = event.eventOrTransactionId { result.edits.insert(id) }
                result.collect(message.msgType, roomID: roomID)
                if let keys = result.gallery, case .eventId(let id) = event.eventOrTransactionId {
                    result.galleryKeys[id] = keys
                }
                result.gallery = nil
            default: break
            }
        }
        return result
    }

    static let historyConfiguration = TimelineConfiguration(
        focus: .live(hideThreadedEvents: false), filter: .all, internalIdPrefix: nil,
        dateDividerMode: .daily, trackReadReceipts: .allEvents, reportUtds: false
    )
    private static let historyTimelinesKept = 2

    private func fetchJoinedRoomIDsForHistory() async -> Set<String>? {
        struct JoinedRooms: Decodable {
            let joined_rooms: [String]
        }
        guard let client = currentClient, let session = try? client.session() else { return nil }
        let generation = sessionGeneration
        do {
            try AuthenticationService.requireSecureHomeserver(client.homeserver)
            let url = try Self.endpoint(of: client, "_matrix/client/v3/joined_rooms")
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
            let (data, reply) = try await URLSession.withoutRedirects.data(for: request)
            guard (reply as? HTTPURLResponse)?.statusCode == 200,
                  !Task.isCancelled, isCurrentSession(client: client, generation: generation) else { return nil }
            return Set(try JSONDecoder().decode(JoinedRooms.self, from: data).joined_rooms)
        } catch {
            return nil
        }
    }

    /// Fetches a room's history back to about `events` events. True once its
    /// start is reached; nil when it cannot be had.
    private func paginateHistory(of roomId: String, back events: Int) async -> Bool? {
        guard let owner = currentClient else { return nil }
        let mediaPass = historyMedia
        guard let room = room(id: roomId) else {
            // The server can list a joined room before sliding sync knows it.
            if let roomListService = roomListManager.roomListService {
                try? await roomListService.subscribeToRooms(roomIds: [roomId])
            }
            return nil
        }
        do {
            var timeline: Timeline
            var fetched: Int
            if let kept = historyTimelines.firstIndex(where: { $0.roomId == roomId }) {
                (timeline, fetched) = (historyTimelines[kept].timeline, historyTimelines[kept].fetched)
                historyTimelines.remove(at: kept)
            } else {
                // A timeline of its own: the room's shared one would keep
                // every event fetched here, and is the one sending uses.
                timeline = try await room.timelineWithConfiguration(configuration: Self.historyConfiguration)
                fetched = 0
            }
            var reachedStart = false
            defer {
                // Keep the last successful page if a later request fails.
                if !reachedStart, fetched > 0, client === owner, historyMedia === mediaPass {
                    historyTimelines.append((roomId, timeline, fetched))
                    if historyTimelines.count > Self.historyTimelinesKept { historyTimelines.removeFirst() }
                }
            }
            while fetched < events {
                guard !Task.isCancelled, client === owner, historyMedia === mediaPass else { return nil }
                let reachedRoomStart = try await timeline.paginateBackwards(numEvents: 100)
                guard client === owner, historyMedia === mediaPass else { return nil }
                historyFetcher.notePage(in: roomId)
                if reachedRoomStart {
                    if let mediaPass, !(await collectHistoryMedia(timeline, roomID: roomId, pass: mediaPass)) {
                        return nil
                    }
                    reachedStart = true
                    return true
                }
                fetched += 100
            }
            return client === owner ? false : nil
        } catch {
            return nil
        }
    }

    /// Looks up a joined room by its Matrix room identifier.
    ///
    /// - Parameter id: The Matrix room ID.
    /// - Returns: The SDK `Room` object, or `nil` if not found.
    func room(id: String) -> Room? {
        // The one room asked for, not every room made to find it.
        roomListManager.sdkRoom(id: id) ?? (try? client?.getRoom(roomId: id)) ?? nil
    }

    /// Returns the client proxy, throwing ``RelayError/notLoggedIn`` if nil.
    ///
    /// Use in methods whose API contract already throws.
    private func requireClient() throws -> ClientProxy {
        guard let client else { throw RelayError.notLoggedIn }
        return client
    }

    /// Returns the client proxy, or `nil` with a logged warning if not available.
    ///
    /// Use in non-throwing methods where a nil client indicates an unexpected state.
    func isCurrentSession(client checkedClient: ClientProxy, generation: UUID) -> Bool {
        generation == sessionGeneration && client === checkedClient && logoutInFlight == nil && !isTearingDown
    }

    var currentClient: ClientProxy? {
        guard let client else {
            _activityLog.log(
                category: .auth, severity: .warning, source: "MatrixService",
                summary: "Operation attempted without an active client"
            )
            return nil
        }
        return client
    }

    public func userId() -> String? {
        client?.userID
    }

    @ObservationIgnored private var profileTask: Task<Void, Never>?

    /// Not waited for when signing in: a slow server would hold up showing
    /// the conversations already on this device.
    private func loadProfile(of client: ClientProxy) {
        profileTask?.cancel()
        profileTask = Task { [weak self] in
            await client.loadProfile()
            guard !Task.isCancelled, client.displayName != nil || client.avatarURL != nil else { return }
            self?.archiveProfile(client)
        }
    }

    private func archiveProfile(_ owner: ClientProxy) {
        guard currentClient === owner else { return }
        let snapshot = ContentArchive.Snapshot(updated: Date(), name: owner.displayName, avatar: owner.avatarURL?.absoluteString)
        Task(priority: .utility) { [account = owner.userID] in
            await ContentArchive.shared.store(snapshot, kind: .profile, account: account)
        }
    }

    public func userDisplayName() async -> String? {
        guard let client = currentClient else { return nil }
        if client.displayName == nil { await profileTask?.value }
        return client.displayName
    }

    public func setDisplayName(_ name: String) async throws {
        guard let client = currentClient else { return }
        try await client.setDisplayName(name)
        archiveProfile(client)
    }

    public func userAvatarURL() async -> String? {
        guard let client = currentClient else { return nil }
        if client.avatarURL == nil { await profileTask?.value }
        return client.avatarURL?.absoluteString
    }

    public func uploadUserAvatar(mimeType: String, data: Data) async throws {
        guard let client = currentClient else { return }
        try await client.uploadAvatar(mimeType: mimeType, data: data)
        archiveProfile(client)
    }

    public func removeUserAvatar() async throws {
        guard let client = currentClient else { return }
        try await client.removeAvatar()
        archiveProfile(client)
    }

    private var pendingHomeserver: String?

    public func homeserverAddress() -> String? {
        client?.homeserver ?? pendingHomeserver
    }

    public func deviceId() -> String? {
        client?.deviceID
    }

    @ObservationIgnored private var liveChats: [String: RealtimeChat] = [:]
    private struct ThreadTimeline {
        let room: String
        weak var model: TimelineViewModel?
    }
    @ObservationIgnored private var threadTimelines: [ThreadTimeline] = []
    @ObservationIgnored private var publishedEchoes = Set<String>()
    @ObservationIgnored private var chatKeyBridges: [String: ChatKeyBridge] = [:]
    @ObservationIgnored private weak var chatKeyBridgeOwner: ClientProxy?
    @ObservationIgnored private var identityPins: (account: String, pins: IdentityPins)?

    private func stopLiveChat(_ id: String) {
        liveChats.removeValue(forKey: id)?.stop()
        timelineViewModels[id]?.clearLiveHints()
    }

    /// Read each time: the access token can be refreshed.
    private static func chatCredentials(_ owner: ClientProxy) -> LiveKitCredentialService? {
        guard let session = try? owner.session() else { return nil }
        return LiveKitCredentialService(
            homeserver: owner.homeserver, accessToken: session.accessToken, userID: owner.userID, deviceID: owner.deviceID,
            serverName: owner.userID.split(separator: ":").dropFirst().joined(separator: ":"), activityLog: nil)
    }

    private static func mayPost(_ message: LiveMessage, _ user: String, _ levels: RoomPowerLevels, isEncrypted: Bool) -> Bool {
        // Reactions and deletions are never encrypted; the rest needs both levels.
        if isEncrypted, ![.reaction, .redaction, .receipt].contains(message.kind),
           (try? levels.canUserSendMessage(userId: user, message: .roomEncrypted)) != true { return false }
        let type: MessageLikeEventType? = switch message.kind {
        case .reaction: .reaction
        case .sticker: .sticker
        case .poll: .unstablePollStart
        case .vote: .unstablePollResponse
        case .endPoll: .unstablePollEnd
        case .receipt: nil
        case .redaction: .roomRedaction
        default: .roomMessage
        }
        return type.map { (try? levels.canUserSendMessage(userId: user, message: $0)) == true } ?? true
    }

    /// The room's timeline and those of its threads that are open.
    private func liveTimelines(_ id: String) -> [TimelineViewModel] {
        threadTimelines.removeAll { $0.model == nil }
        return (timelineViewModels[id].map { [$0] } ?? []) + threadTimelines.filter { $0.room == id }.compactMap(\.model)
    }

    /// Two timelines can show the same local echo: a thread open twice.
    private func claimEcho(_ transaction: String) -> Bool {
        if publishedEchoes.count >= 512 { publishedEchoes.removeAll() }
        return publishedEchoes.insert(transaction).inserted
    }

    private func publishLive(_ message: LiveMessage, _ data: Data?, in roomId: String, owner: ClientProxy?) {
        guard let owner, client === owner else { return }
        liveChats[roomId]?.publish(message, picture: data)
    }

    /// Live pictures are held in memory only, by the timeline showing them.
    private func livePicture(_ url: String) -> Data? {
        for model in Array(timelineViewModels.values) + threadTimelines.compactMap(\.model) {
            if let data = model.livePicture(url) { return data }
        }
        return nil
    }

    /// Kept until the account changes, because the SDK does not reliably end a
    /// stopped driver: one for each encrypted room, not one for each visit.
    private func chatKeyring(_ id: String, room: MatrixRustSDK.Room, owner: ClientProxy) -> ChatKeyring? {
        if chatKeyBridgeOwner !== owner { stopChatKeyBridges() }
        if let bridge = chatKeyBridges[id] { return bridge.keyring }
        guard let bridge = try? ChatKeyBridge(room: room, trust: { [weak self] in self?.timelineViewModels[id]?.settledIdentities },
                                              member: { [weak self, weak owner] user in
            guard let self, let owner, self.client === owner, let member = try? await room.member(userId: user) else { return nil }
            return await self.keyHolder(user, isPresent: member.membership == .join, in: id, owner: owner)
        }, areTrusted: { [weak owner] devices in
            guard let owner, let credentials = Self.chatCredentials(owner) else { return nil }
            return await credentials.areTrusted(devices, encryption: owner.encryption())
        }) else { return nil }
        bridge.keyring.changed = { [weak self] user in self?.liveChats[id]?.keysChanged(user) }
        bridge.start()
        chatKeyBridges[id] = bridge
        chatKeyBridgeOwner = owner
        return bridge.keyring
    }

    func pins(_ owner: ClientProxy) -> IdentityPins {
        if let identityPins, identityPins.account == owner.userID { return identityPins.pins }
        let pins = IdentityPins(account: owner.userID)
        identityPins = (owner.userID, pins)
        return pins
    }

    /// Nil if the user's identity changed without being accepted.
    private func keyHolder(_ user: String, isPresent: Bool, in id: String, owner: ClientProxy) async -> ChatKeyring.Member? {
        // Someone who left needs no identity, and gets no warning about one.
        guard isPresent else { return .init(isPresent: false, identity: nil) }
        let pins = pins(owner)
        guard let found = try? await owner.encryption().userIdentity(userId: user, fallbackToServer: true),
              let key = found.masterKey() else { return nil }
        if found.isVerified() { pins.accept(user, key) }
        guard !found.hasVerificationViolation(), pins.matches(user, key) else {
            timelineViewModels[id]?.noteIdentityChange(user, wasVerified: found.hasVerificationViolation())
            return nil
        }
        return .init(isPresent: isPresent, identity: key)
    }

    private func stopChatKeyBridges() {
        for bridge in chatKeyBridges.values { bridge.stop() }
        chatKeyBridges.removeAll()
        chatKeyBridgeOwner = nil
    }

    private func stopLiveChats() {
        for id in Array(liveChats.keys) { stopLiveChat(id) }
    }

    /// Being in a live chat tells the others that the conversation is open.
    private var isAttended: Bool {
        #if os(macOS)
        ScreenAttendance.shared.isAttended
        #else
        true
        #endif
    }

    private func updateLiveChats() {
        guard historyFetcher.isForeground, isAttended, logoutInFlight == nil, let owner = client else { stopLiveChats(); return }
        let visible = Set(visibleTimelines.values)
        for id in Set(liveChats.keys).subtracting(visible) { stopLiveChat(id) }
        for id in visible where liveChats[id] == nil {
            guard let room = room(id: id) else { continue }
            let access = RealtimeChat.Access(
                isEncrypted: {
                    switch room.encryptionState() {
                    case .encrypted: true
                    case .notEncrypted: false
                    default: nil
                    }
                },
                introduces: { [weak self] in self?.maySendPublicly(roomId: id) == true },
                isMember: { [weak owner] user in
                    guard let ignored = try? await owner?.ignoredUsers() else { return nil }
                    guard !ignored.contains(user) else { return false }
                    return (try? await room.member(userId: user)).map { $0.membership == .join }
                },
                identitiesHold: { [weak self] in self?.timelineViewModels[id]?.settledIdentities != nil },
                keyring: { [weak self, weak owner] in
                    guard let self, let owner, self.client === owner else { return nil }
                    return self.chatKeyring(id, room: room, owner: owner)
                }
            )
            liveChats[id] = RealtimeChat(roomID: id, sender: owner.userID, device: owner.deviceID, access: access, log: _activityLog) { [weak owner] member in
                guard let owner, let credentials = Self.chatCredentials(owner) else { throw LiveKitCredentialError.serverError }
                return try await credentials.nativeCredentials(roomID: id, member: member)
            } receive: { [weak self, weak owner] packet in
                guard let self, let owner, self.client === owner, let chat = self.liveChats[id] else { return }
                Task { [weak self, weak chat] in
                    guard let ignored = try? await owner.ignoredUsers(), !ignored.contains(packet.sender),
                          let member = try? await room.member(userId: packet.sender), member.membership == .join,
                          let self, let chat, self.liveChats[id] === chat else { return }
                    await self.timelineViewModels[id]?.receiveLiveHint(packet)
                }
            } receiveMessage: { [weak self, weak owner] sender, message, picture in
                guard let self, let owner, self.client === owner, let chat = self.liveChats[id] else { return }
                // The homeserver would refuse the event itself.
                guard let levels = try? await room.getPowerLevels(), Self.mayPost(message, sender, levels, isEncrypted: room.encryptionState() != .notEncrypted),
                      let ignored = try? await owner.ignoredUsers(), !ignored.contains(sender),
                      self.liveChats[id] === chat else { return }
                let moderates = (try? levels.canUserRedactOther(userId: sender)) == true
                for model in self.liveTimelines(id) {
                    model.receiveLiveMessage(message, picture: picture, from: sender, moderates: moderates)
                }
            }
        }
    }

    public func trackTimeline(_ token: UUID, roomId: String?) {
        let previous = visibleTimelines[token]
        visibleTimelines[token] = roomId
        if let roomId {
            preparingTasks[roomId]?.claimed = true
        }
        updateLiveChats()
        if let previous, previous != roomId, !visibleTimelines.values.contains(previous) {
            suspendTimeline(roomId: previous)
            evictStaleTimelines()
        }
    }

    public func cachedTimelineViewModel(roomId: String) -> (any TimelineViewModelProtocol)? {
        // Let each preload start grouping as soon as its model exists, even
        // if another room in the same batch is still waiting for the server.
        _ = preparationRevision
        _ = timelineCacheRevision
        return timelineViewModels[roomId]
    }

    public func makeTimelineViewModel(roomId: String) -> (any TimelineViewModelProtocol)? {
        preparedRooms.remove(roomId)
        preparingTasks[roomId]?.claimed = true
        let model = timelineModel(roomId: roomId, preparing: false)
        // Only navigation may retire opened rooms. Protect every window.
        if model != nil, !retainedTimelines.isEmpty {
            let protected = Set(visibleTimelines.values).union(retainedTimelines)
            discardTimelines(ids: Self.retiredRooms(
                cached: timelineAccessOrder, prepared: preparedRooms, capacity: timelineCacheCapacity,
                visible: protected, reserved: min(5, retainedTimelines.count + 1)
            ))
        }
        return model
    }

    nonisolated static func retiredRooms(cached: [String], prepared: Set<String>, capacity: Int,
                                          visible: Set<String> = [], reserved: Int = 4) -> [String] {
        let opened = cached.filter { !prepared.contains($0) }
        let excess = max(0, opened.count - max(1, capacity - reserved))
        return Array(opened.dropLast().filter { !visible.contains($0) }.prefix(excess))
    }

    private func timelineModel(roomId: String, preparing: Bool) -> TimelineViewModel? {
        if let cached = timelineViewModels[roomId] {
            touchTimelineAccessOrder(roomId)
            // A SwiftUI body refresh of a visible room isn't navigation.
            if !preparing, !visibleTimelines.values.contains(roomId) {
                subscribeToRoom(roomId)
            }
            return cached
        }
        guard let room = room(id: roomId) else { return nil }
        let summary = publishedRoom(roomId)
        let unreadCount = summary?.lastKnownUnreadCount ?? summary?.notificationCount ?? 0
        // swiftlint:disable:next identifier_name
        let vm = TimelineViewModel(
            room: room, currentUserId: userId(),
            unreadCount: Int(clamping: unreadCount),
            notificationKeywords: cachedNotificationKeywords,
            errorReporter: errorReporter,
            activityLog: _activityLog,
            encryption: client?.encryption(),
            allowsColdLiveSubmission: true
        )
        let owner = client
        vm.claimEcho = { [weak self] in self?.claimEcho($0) ?? false }
        vm.publishLive = { [weak self, weak owner] message, picture in
            self?.publishLive(message, picture, in: roomId, owner: owner)
        }
        vm.onIdentityChange = { [weak self, weak owner] in
            guard let self, let owner, self.client === owner else { return }
            self.liveChats[roomId]?.identityChanged()
        }
        vm.onIdentityAccepted = { [weak self, weak owner] user, key in
            guard let self, let owner, self.client === owner else { return }
            self.pins(owner).accept(user, key)
        }
        vm.onIncomingMedia = { [weak self, weak owner, weak queue = incomingMedia] event, replacing in
            if let self, let owner, self.client === owner, event.isRemote, event.origin == .sync {
                self.historyMedia?.noteChange(roomId)
            }
            queue?.receive(event, snapshot: replacing)
        }
        vm.onFailedLocalEcho = { [weak self, weak owner] in
            guard let self, let owner, self.client === owner else { return }
            self.roomsWithFailedSends.insert(roomId)
        }
        timelineViewModels[roomId] = vm
        touchTimelineAccessOrder(roomId)
        evictStaleTimelines()

        // A speculative load must not permanently subscribe every room
        // scrolled past. Selecting a cached room subscribes it above.
        if preparing {
            preparedRooms.insert(roomId)
            preparationRevision &+= 1
        } else {
            subscribeToRoom(roomId)
        }

        return vm
    }

    /// Keep one slot for navigation. A scroll can replace only speculative
    /// entries that are no longer visible, never a room opened by the user.
    nonisolated static func preparationPlan(visible: [String], cached: [String], prepared: Set<String>,
                                            capacity: Int) -> (drop: [String], load: [String]) {
        let wanted = Set(visible)
        var seen = Set(cached)
        let missing = visible.filter { seen.insert($0).inserted }
        let spare = capacity - 1 - cached.count
        let replaceable = cached.filter { prepared.contains($0) && !wanted.contains($0) }
        let load = Array(missing.prefix(max(0, spare + replaceable.count)))
        guard !load.isEmpty else { return ([], []) }
        return (Array(replaceable.prefix(max(0, load.count - spare))), load)
    }

    nonisolated static func cancellablePrewarmRooms(
        running: Set<String>,
        wanted: Set<String>,
        claimed: Set<String>,
        visible: Set<String>,
        preserving: Set<String>
    ) -> Set<String> {
        running.subtracting(wanted.union(claimed).union(visible).union(preserving))
    }

    nonisolated static func obsoletePreparedRooms(
        prepared: Set<String>,
        wanted: Set<String>,
        claimed: Set<String>,
        visible: Set<String>,
        preserving: Set<String>
    ) -> Set<String> {
        prepared.subtracting(wanted.union(claimed).union(visible).union(preserving))
    }

    public func prewarmTimelines(roomIds: [String]) async {
        await prewarmTimelines(roomIds: roomIds, preserving: [])
    }

    public func cancelPrewarming(preserving roomIds: Set<String> = []) {
        updatePreparation(wanted: [], preserving: roomIds, enabled: false)
    }

    /// Stop only work that hasn't been claimed by a window. An opened room
    /// keeps its messages on eviction from the warm set, a speculative one
    /// can be discarded completely.
    private func updatePreparation(wanted: Set<String>, preserving: Set<String>, enabled: Bool) {
        preparation?.cancel()
        preparation = nil
        let visible = Set(visibleTimelines.values)
        let claimed = Set(preparingTasks.compactMap { $0.value.claimed ? $0.key : nil })
        let previous = retainedTimelines
        retainedTimelines = enabled ? wanted.union(preserving) : []
        let toCancel = Self.cancellablePrewarmRooms(
            running: Set(preparingTasks.keys), wanted: wanted, claimed: claimed,
            visible: visible, preserving: preserving
        )
        for id in toCancel {
            preparingTasks.removeValue(forKey: id)?.task.cancel()
        }
        let obsolete = Self.obsoletePreparedRooms(
            prepared: preparedRooms, wanted: wanted, claimed: claimed,
            visible: visible, preserving: preserving
        )
        discardTimelines(ids: Array(obsolete))
        let retiring = Self.cancellablePrewarmRooms(
            running: previous, wanted: wanted, claimed: claimed, visible: visible, preserving: preserving
        )
        for id in retiring { suspendTimeline(roomId: id) }
    }

    private var mayPrepareTimelines: Bool {
        #if os(iOS)
        guard !storeSuspension.isPaused else { return false }
        #endif
        return !errorReporter.needsSignIn && isNetworkConnected && SystemConditions.shared.now.mayPrefetch
    }

    public func prewarmTimelines(roomIds: [String], preserving: Set<String>) async {
        guard !Task.isCancelled else { return }
        guard mayPrepareTimelines, let session = currentClient else {
            cancelPrewarming(preserving: preserving)
            return
        }
        let generation = sessionGeneration
        updatePreparation(wanted: Set(roomIds), preserving: preserving, enabled: true)
        guard !roomIds.isEmpty else { return }
        let next = Task(priority: .utility) { [weak self] in
            guard let self, !Task.isCancelled, self.isCurrentSession(client: session, generation: generation) else { return }
            await self.prepareVisibleRooms(roomIds, session: session, generation: generation)
        }
        preparation = next
        await withTaskCancellationHandler { await next.value } onCancel: { next.cancel() }
    }

    private func prepareVisibleRooms(_ ids: [String], session: ClientProxy, generation: UUID) async {
        let visible = Set(visibleTimelines.values)
        let plan = Self.preparationPlan(visible: ids, cached: timelineAccessOrder,
                                        prepared: preparedRooms, capacity: timelineCacheCapacity)
        discardTimelines(ids: plan.drop.filter { !visible.contains($0) })
        let missing = Set(plan.load)
        var seen = Set<String>()
        for roomId in ids where seen.insert(roomId).inserted {
            // Refill slots as work completes. A concurrency limit must not
            // silently truncate the tail of the user's selection.
            while preparingTasks.count >= 2, let running = preparingTasks.values.first {
                guard !Task.isCancelled else { return }
                await running.task.value
            }
            guard !Task.isCancelled, mayPrepareTimelines,
                  isCurrentSession(client: session, generation: generation) else { return }
            guard preparingTasks[roomId] == nil, !visibleTimelines.values.contains(roomId),
                  let summary = publishedRoom(roomId), summary.membership == .joined, !summary.isSpace else { continue }
            let vm: TimelineViewModel
            if let existing = timelineViewModels[roomId] {
                guard existing.timelineFocus == .live,
                      existing.sdkTimeline == nil || shouldPrefetchHistory(existing, roomId: roomId) else { continue }
                vm = existing
            } else {
                guard missing.contains(roomId), timelineViewModels.count < timelineCacheCapacity - 1,
                      let created = timelineModel(roomId: roomId, preparing: true) else { continue }
                vm = created
            }
            let token = UUID()
            let task = Task(priority: .utility) { [weak self] in
                await self?.prepareTimeline(vm, roomId: roomId, session: session, generation: generation)
                guard let self, self.sessionGeneration == generation,
                      self.preparingTasks[roomId]?.token == token else { return }
                self.preparingTasks.removeValue(forKey: roomId)
            }
            preparingTasks[roomId] = PreparingEntry(token: token, task: task)
        }
        let active = preparingTasks.filter { seen.contains($0.key) }.values.map(\.task)
        for task in active {
            guard !Task.isCancelled else { return }
            await task.value
        }
    }

    private func shouldPrefetchHistory(_ vm: TimelineViewModel, roomId: String) -> Bool {
        !vm.hasReachedStart && vm.messages.count < 40 && !prefetchedHistoryRooms.contains(roomId)
    }

    private func prepareTimeline(_ vm: TimelineViewModel, roomId: String, session: ClientProxy, generation: UUID) async {
        guard !Task.isCancelled, mayPrepareTimelines,
              isCurrentSession(client: session, generation: generation),
              timelineViewModels[roomId] === vm, preparingTasks[roomId]?.claimed == false else { return }
        if vm.sdkTimeline == nil { await vm.preloadTimeline() }
        guard !Task.isCancelled, mayPrepareTimelines,
              isCurrentSession(client: session, generation: generation),
              timelineViewModels[roomId] === vm, preparingTasks[roomId]?.claimed == false,
              vm.timelineFocus == .live, vm.sdkTimeline != nil, shouldPrefetchHistory(vm, roomId: roomId) else { return }
        prefetchedHistoryRooms.insert(roomId)
        await vm.prefetchMoreHistory()
    }

    public func makeThreadTimelineViewModel(roomId: String) -> (any TimelineViewModelProtocol)? {
        guard let room = room(id: roomId) else { return nil }
        let vm = TimelineViewModel(
            room: room,
            currentUserId: userId(),
            notificationKeywords: cachedNotificationKeywords,
            errorReporter: errorReporter,
            activityLog: _activityLog,
            encryption: client?.encryption()
        )
        let owner = client
        vm.claimEcho = { [weak self] in self?.claimEcho($0) ?? false }
        vm.publishLive = { [weak self, weak owner] message, data in
            self?.publishLive(message, data, in: roomId, owner: owner)
        }
        threadTimelines.append(.init(room: roomId, model: vm))
        return vm
    }

    /// Suspends the timeline view model for a room to free background resources.
    ///
    /// The cached ``TimelineViewModel`` is kept so previously loaded messages are
    /// available for instant display, but its SDK observation tasks and handles
    /// are released.
    public func suspendTimeline(roomId: String) {
        guard !visibleTimelines.values.contains(roomId), let vm = timelineViewModels[roomId] else { return }
        guard !retainedTimelines.contains(roomId) || vm.timelineFocus != .live else { return }
        vm.suspend()
        // The SDK's Timeline object is released by suspend(), allowing the
        // Rust runtime to drop its internal resources.  There is no explicit
        // unsubscribe API on RoomListService -- the server-side sliding sync
        // window is managed automatically by the SDK.
        _activityLog.log(
            category: .timeline, severity: .info, source: "MatrixService",
            summary: "Suspended timeline VM", roomId: roomId
        )
    }

    /// Resumes a previously suspended timeline view model, re-establishing live
    /// observation with the SDK.
    ///
    /// This also re-subscribes to the room in sliding sync so the server
    /// prioritises updates for it again.
    public func resumeTimeline(roomId: String) async {
        await timelineViewModels[roomId]?.resume()
        subscribeToRoom(roomId)
    }

    /// Subscribes to a room at a higher detail level in the sliding sync.
    ///
    /// This tells the sliding sync proxy to prioritise this room for
    /// full timeline event delivery (including `m.room.pinned_events`
    /// and other state events). Must be called every time a room becomes
    /// active — the subscription is tied to the current ``RoomListService``
    /// and is lost when the sync service is rebuilt.
    private func subscribeToRoom(_ roomId: String) {
        guard let rls = roomListManager.roomListService else { return }
        Task { [weak self] in
            // Without it the room's new messages come late or not at all:
            // a refusal is tried again a few times, while the service lasts.
            for wait in [0, 1, 3, 10] {
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                guard let self, !Task.isCancelled, self.roomListManager.roomListService === rls else { return }
                do {
                    try await rls.subscribeToRooms(roomIds: [roomId])
                    return
                } catch {
                    self._activityLog.log(
                        category: .sync, severity: .warning, source: "MatrixService",
                        summary: "Room subscription refused", detail: error.localizedDescription, roomId: roomId
                    )
                }
            }
        }
    }

    /// Moves `roomId` to the end of the access-order list (most recently used).
    private func touchTimelineAccessOrder(_ roomId: String) {
        timelineAccessOrder.removeAll { $0 == roomId }
        timelineAccessOrder.append(roomId)
    }

    /// Drops timeline view models for good: suspended first, so their
    /// observation tasks and SDK handles end with them. Removing one from
    /// the cache while it still observed left its task, its listener and the
    /// SDK timeline alive — after sign-out, after leaving a room.
    private func discardTimelines(ids: [String]) {
        var removedAny = false
        for id in ids {
            preparedRooms.remove(id)
            stopLiveChat(id)
            visibleTimelines = visibleTimelines.filter { $0.value != id }
            preparingTasks.removeValue(forKey: id)?.task.cancel()
            retainedTimelines.remove(id)
            prefetchedHistoryRooms.remove(id)
            if let vm = timelineViewModels.removeValue(forKey: id) {
                removedAny = true
                if !vm.isSuspended {
                    vm.suspend()
                }
            }
            timelineAccessOrder.removeAll { $0 == id }
        }
        if removedAny, !pendingCacheRevisionBump {
            pendingCacheRevisionBump = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingCacheRevisionBump = false
                self.timelineCacheRevision &+= 1
            }
        }
    }

    /// Evicts the least-recently-used timeline view models when the cache
    /// exceeds ``timelineCacheCapacity``. Suspended VMs are evicted first;
    /// if all are active, the oldest is suspended then evicted.
    private func evictStaleTimelines() {
        while timelineViewModels.count > timelineCacheCapacity, !timelineAccessOrder.isEmpty {
            guard let candidateId = timelineAccessOrder.first(where: preparedRooms.contains)
                ?? timelineAccessOrder.dropLast().first(where: { !visibleTimelines.values.contains($0) }) else { break }
            discardTimelines(ids: [candidateId])
            _activityLog.log(
                category: .timeline, severity: .info, source: "MatrixService",
                summary: "Evicted timeline VM", roomId: candidateId
            )
        }
    }

    // MARK: - Room Management

    public func joinRoom(idOrAlias: String) async throws {
        guard currentClient != nil else { return }
        _ = try await joinRoom(idOrAlias: idOrAlias, via: [])
    }

    public func joinRoom(idOrAlias: String, via: [String]) async throws -> String {
        guard let client = currentClient else { throw RoomToolError.unavailable }
        let id = try await client.joinRoomByIdOrAlias(roomIdOrAlias: idOrAlias, serverNames: via).id()
        roomListManager.roomJoined(id: id)
        return id
    }

    public func acceptInvite(roomId: String) async throws {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await sdkRoom.join()
        roomListManager.roomJoined(id: roomId)
    }

    public func declineInvite(roomId: String) async throws {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await sdkRoom.leave()
    }

    /// Power level overrides that allow any room member to send MatrixRTC call
    /// membership and encryption key state events (matching Element Call's setup).
    private static let callPowerLevels = PowerLevels(
        usersDefault: nil,
        eventsDefault: nil,
        stateDefault: nil,
        ban: nil,
        kick: nil,
        redact: nil,
        invite: nil,
        notifications: nil,
        users: [:],
        events: [
            "org.matrix.msc3401.call.member": 0,
            "io.element.call.encryption_keys": 0
        ]
    )

    public func createRoom(options: CreateRoomOptions) async throws -> String {
        let client = try requireClient()
        let params = CreateRoomParameters(
            name: options.name,
            topic: options.topic,
            isEncrypted: options.isEncrypted,
            isDirect: false,
            visibility: options.isPublic ? .public : .private,
            preset: options.isPublic ? .publicChat : .privateChat,
            powerLevelContentOverride: Self.callPowerLevels,
            canonicalAlias: options.address,
            isSpace: options.isSpace
        )
        return try await client.createRoom(parameters: params)
    }

    public func createDirectMessage(userId: String) async throws -> String {
        let client = try requireClient()

        // Check if a DM room already exists with this user
        if let existingRoom = try? client.getDmRoom(userId: userId) {
            return existingRoom.id()
        }

        // m.direct may lack a room that is a direct chat in every other way:
        // made by a client that never wrote the account data. A joined
        // two-person room flagged direct, with this user in it, is the
        // conversation; opening a second one beside it helps no one.
        // One known to be with someone else needs no asking about its members.
        for summary in rooms where summary.isDirect && summary.membership == .joined
            && (summary.directUserId == nil || summary.directUserId == userId) {
            guard let candidate = room(id: summary.id), candidate.joinedMembersCount() == 2,
                  let member = try? await candidate.member(userId: userId),
                  member.membership == .join else { continue }
            return summary.id
        }

        // Create a new DM room
        let params = CreateRoomParameters(
            name: nil,
            isEncrypted: true,
            isDirect: true,
            visibility: .private,
            preset: .trustedPrivateChat,
            invite: [userId],
            powerLevelContentOverride: Self.callPowerLevels
        )
        return try await client.createRoom(parameters: params)
    }

    public func makeRoomDirectoryViewModel() -> (any RoomDirectoryViewModelProtocol)? {
        guard let client = currentClient else { return nil }
        return RoomDirectoryViewModel(client: client)
    }

    private var indexRebuildRequested = false

    public var searchIndexStatus: String {
        guard client != nil else { return "Offline" }
        if indexRebuildRequested { return "Rebuild scheduled" }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: AuthenticationService.searchIndexDirectory.path,
                                                    isDirectory: &isDirectory)
        return exists && isDirectory.boolValue && FileManager.default.fileExists(atPath: AuthenticationService.searchIndexStampURL.path)
            ? "On this device" : "Rebuild pending"
    }

    public func rebuildSearchIndexOnNextLaunch() {
        guard client != nil else { return }
        indexRebuildRequested = AuthenticationService.invalidateSearchIndexStamp()
        if !indexRebuildRequested { errorReporter.report(.searchFailed("Could not schedule index rebuild.")) }
    }

    public func makeMessageSearchService() -> (any MessageSearchServiceProtocol)? {
        guard let client = currentClient else { return nil }
        return MessageSearchService(client: client) { [weak self, weak client] allowed in
            guard let self, let client, self.client === client else { return [:] }
            guard let allowed else { return self.timelineViewModels.mapValues { $0.messages } }
            var snapshot: [String: [TimelineMessage]] = [:]
            for (id, model) in self.timelineViewModels where allowed.contains(id) {
                snapshot[id] = model.messages
            }
            return snapshot
        }
    }

    public func makeRoomPreviewViewModel(roomId: String, via: [String]) -> (any RoomPreviewViewModelProtocol)? {
        guard let client = currentClient else { return nil }
        return RoomPreviewViewModel(roomId: roomId, via: via, client: client, errorReporter: errorReporter)
    }

    public func makeSpaceHierarchyViewModel(spaceId: String) -> (any SpaceHierarchyViewModelProtocol)? {
        guard let client = currentClient else { return nil }
        let space = spaceListManager.spaces.first(where: { $0.id == spaceId })
        return SpaceHierarchyViewModel(
            spaceId: spaceId,
            spaceName: space?.name ?? "",
            client: client,
            errorReporter: errorReporter,
            known: .init(
                isJoined: space?.membership == .joined,
                avatarURL: space?.avatarURL,
                topic: space?.topic,
                children: knownChildren(of: spaceId)
            ),
            onJoined: { [weak self] in self?.roomListManager.roomJoined(id: $0) }
        )
    }

    /// The rooms and spaces kept on this device that sit in a space, so the
    /// space can still be browsed when the server cannot be reached.
    /// Rooms inside one of its sub-spaces are left to that sub-space.
    func knownChildren(of spaceId: String) -> [SpaceChild] {
        let joined = { (summary: RelayInterface.RoomSummary) in
            summary.membership == .joined && summary.parentSpaceIds.contains(spaceId)
        }
        let subSpaces = spaceListManager.spaces.filter { $0.id != spaceId && joined($0) }
        let nested = Set(subSpaces.map(\.id))
        let rooms = roomListManager.rooms.filter {
            !$0.isSpace && joined($0) && $0.parentSpaceIds.isDisjoint(with: nested)
        }
        func child(_ summary: RelayInterface.RoomSummary, type: SpaceChildType) -> SpaceChild {
            SpaceChild(
                roomId: summary.id,
                name: summary.name,
                topic: summary.topic,
                avatarURL: summary.avatarURL,
                roomType: type,
                isJoined: true,
                canonicalAlias: summary.canonicalAlias
            )
        }
        var seen = Set<String>()
        return (subSpaces.map { child($0, type: .space) }
            + rooms.sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }
                .map { child($0, type: .room) } + (historyChildren[spaceId] ?? []))
            .filter { seen.insert($0.roomId).inserted }
    }

    private func invalidateLeftChildren(_ ids: Set<String>) {
        historyMedia?.hierarchyChanged = true
        for id in historyChildren.keys {
            if ids.contains(id) { historyChildren[id] = nil }
            else { historyChildren[id]?.removeAll { ids.contains($0.roomId) } }
        }
    }

    public func leaveRoom(id: String) async throws {
        // Not a success: the caller would take the room for left.
        guard let client, let room = room(id: id) else { throw RelayError.roomNotFound(id) }
        let generation = sessionGeneration
        try await room.leave()
        guard isCurrentSession(client: client, generation: generation) else { return }
        discardTimelines(ids: [id])
        invalidateLeftChildren([id])
        roomListManager.removeRooms(ids: [id])
        if room.isSpace() { spaceListManager.removeSpaces(ids: [id]) }
    }

    public func leaveSpace(spaceId: String) async throws -> [LeaveSpaceChild] {
        guard let client = currentClient else { return [] }
        let service = await client.spaceService()
        let handle = try await service.leaveSpace(spaceId: spaceId)
        return handle.rooms().map { room in
            LeaveSpaceChild(
                roomId: room.spaceRoom.roomId,
                name: room.spaceRoom.displayName,
                avatarURL: room.spaceRoom.avatarUrl,
                isLastOwner: room.isLastOwner,
                memberCount: room.spaceRoom.numJoinedMembers,
                isSpace: room.spaceRoom.roomType == .space
            )
        }
    }

    public func confirmLeaveSpace(spaceId: String, roomIds: [String]) async throws {
        guard let client = currentClient else { return }
        let generation = sessionGeneration
        let service = await client.spaceService()
        let handle = try await service.leaveSpace(spaceId: spaceId)
        var allIds = roomIds
        if !allIds.contains(spaceId) {
            allIds.append(spaceId)
        }
        try await handle.leave(roomIds: allIds)
        guard isCurrentSession(client: client, generation: generation) else { return }
        discardTimelines(ids: allIds)
        let idSet = Set(allIds)
        invalidateLeftChildren(idSet)
        roomListManager.removeRooms(ids: idSet)
        spaceListManager.removeSpaces(ids: idSet)
    }

    public func inviteUser(roomId: String, userId: String) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await room.inviteUserById(userId: userId)
    }

    public func setRoomName(roomId: String, name: String) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await room.setName(name: name)
    }

    public func setRoomTopic(roomId: String, topic: String) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await room.setTopic(topic: topic)
    }

    public func uploadRoomAvatar(roomId: String, mimeType: String, data: Data) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await room.uploadAvatar(mimeType: mimeType, data: data, mediaInfo: nil)
    }

    public func removeRoomAvatar(roomId: String) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await room.removeAvatar()
    }

    // MARK: Room Alias Management

    public func updateCanonicalAlias(roomId: String, alias: String?, altAliases: [String]) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await room.updateCanonicalAlias(alias: alias, altAliases: altAliases)
    }

    @discardableResult
    public func publishRoomAlias(roomId: String, alias: String) async throws -> Bool {
        guard let room = room(id: roomId) else { return false }
        return try await room.publishRoomAliasInRoomDirectory(alias: alias)
    }

    @discardableResult
    public func removeRoomAlias(roomId: String, alias: String) async throws -> Bool {
        guard let room = room(id: roomId) else { return false }
        return try await room.removeRoomAliasFromRoomDirectory(alias: alias)
    }

    public func isRoomAliasAvailable(alias: String) async throws -> Bool {
        let client = try requireClient()
        return try await client.isRoomAliasAvailable(alias: alias)
    }

    public func editableSpaces() async -> [EditableSpace] {
        guard let client = currentClient else { return [] }
        let service = await client.spaceService()
        let sdkSpaces = await service.editableSpaces()
        return sdkSpaces.map { spaceRoom in
            EditableSpace(
                roomId: spaceRoom.roomId,
                name: spaceRoom.displayName,
                avatarURL: spaceRoom.avatarUrl
            )
        }
    }

    public func addChildToSpace(childId: String, spaceId: String) async throws {
        let client = try requireClient()
        let service = await client.spaceService()
        try await service.addChildToSpace(childId: childId, spaceId: spaceId)
    }

    public func removeChildFromSpace(childId: String, spaceId: String) async throws {
        let client = try requireClient()
        let service = await client.spaceService()
        try await service.removeChildFromSpace(childId: childId, spaceId: spaceId)
    }

    public func setFavourite(roomId: String, isFavourite: Bool) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await room.setIsFavourite(isFavourite: isFavourite, tagOrder: nil)
    }

    // MARK: - Read Receipts & Typing

    public var canSendReadMarkers: Bool {
        guard isNetworkConnected, !errorReporter.needsSignIn else { return false }
        switch syncManager.syncState {
        case .running, .syncing: return true
        default: return false
        }
    }

    @ObservationIgnored var unreadWrites: [String: (token: UUID, task: Task<Void, Error>)] = [:]
    /// The unread mark the server holds, for rooms with a write under way.
    @ObservationIgnored var confirmedUnread: [String: Bool] = [:]
    @ObservationIgnored private var pendingReadReceipts: [String: Bool] = [:]
    @ObservationIgnored private var receiptEvents: [String: String] = [:]
    @ObservationIgnored private var receiptAttempts: [String: Int] = [:]
    /// The newest message when a room was marked as read without its event known.
    @ObservationIgnored private var receiptMarks: [String: Date] = [:]
    /// Which request each pending receipt is of: an older one that is
    /// answered late must not clear a newer.
    @ObservationIgnored private var receiptTokens: [String: UUID] = [:]
    @ObservationIgnored private var receiptCursor = 0
    @ObservationIgnored private var receiptRetryGeneration = UUID()
    @ObservationIgnored private var receiptRetryTask: Task<Void, Never>?

    public func cancelPendingReads() {
        receiptRetryTask?.cancel()
        receiptRetryTask = nil
        receiptRetryGeneration = UUID()
        for room in Array(pendingReadReceipts.keys) { clearReadReceipt(roomId: room) }
    }

    func clearReadReceipt(roomId: String) {
        pendingReadReceipts.removeValue(forKey: roomId)
        receiptEvents.removeValue(forKey: roomId)
        receiptAttempts.removeValue(forKey: roomId)
        receiptMarks.removeValue(forKey: roomId)
        receiptTokens.removeValue(forKey: roomId)
    }

    /// Whether a receipt that waited may be sent publicly: only if it was
    /// meant so, and still is.
    nonisolated static func sendsPublicly(asked: Bool, allowed: Bool) -> Bool { asked && allowed }

    /// Whether messages came since the room was marked: sent now, a mark for
    /// the whole room would take those for read too.
    nonisolated static func isOutdated(mark: Date?, newest: Date?) -> Bool {
        guard let newest else { return false }
        return mark.map { newest > $0 } ?? true
    }

    nonisolated static func receiptBatch(keys: [String], cursor: Int) -> [String] {
        guard !keys.isEmpty else { return [] }
        let offset = max(0, cursor) % keys.count
        return Array((Array(keys[offset...]) + Array(keys[..<offset])).prefix(16))
    }

    @discardableResult
    private func rememberReadReceipt(roomId: String, publicReceipt: Bool) -> UUID {
        let token = UUID()
        receiptEvents = receiptEvents.filter { pendingReadReceipts[$0.key] != nil }
        receiptAttempts = receiptAttempts.filter { pendingReadReceipts[$0.key] != nil }
        if pendingReadReceipts.count >= 256, pendingReadReceipts[roomId] == nil { return token }
        receiptTokens[roomId] = token
        receiptMarks[roomId] = publishedRoom(roomId)?.lastMessageTimestamp
        // Unknown for a room marked as read from the list, never opened: that
        // was asked for whatever is in it.
        let model = timelineViewModels[roomId]
        let last = model?.timelineFocus == .live ? model?.messages.last(where: { $0.eventID.hasPrefix("$") }) : nil
        if let last, last.timestamp >= (receiptMarks[roomId] ?? .distantPast) {
            receiptEvents[roomId] = last.eventID
        } else {
            receiptEvents[roomId] = nil
        }
        pendingReadReceipts[roomId] = publicReceipt
        guard receiptRetryTask == nil, let owner = client else { return token }
        let generation = UUID()
        receiptRetryGeneration = generation
        receiptRetryTask = Task { [weak self, weak owner] in
            defer {
                if self?.receiptRetryGeneration == generation { self?.receiptRetryTask = nil }
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self, let owner, self.client === owner else { return }
                if self.pendingReadReceipts.isEmpty { return }
                guard self.syncState == .running, self.canSendReadMarkers else { continue }
                let keys = self.pendingReadReceipts.keys.sorted()
                let batch = Self.receiptBatch(keys: keys, cursor: self.receiptCursor)
                self.receiptCursor = keys.isEmpty ? 0 : (self.receiptCursor + batch.count) % keys.count
                for roomId in batch {
                    guard self.pendingReadReceipts[roomId] != nil else { continue }
                    // Marking it unread drops the receipt itself, so a mark still
                    // there is one that this is to clear.
                    guard self.room(id: roomId) != nil,
                          (self.receiptAttempts[roomId] ?? 0) < 5 else {
                        self.clearReadReceipt(roomId: roomId)
                        continue
                    }
                    self.receiptAttempts[roomId, default: 0] += 1
                    guard !Task.isCancelled, self.client === owner else { return }
                    let token = self.receiptTokens[roomId]
                    guard let room = self.room(id: roomId), let eventID = self.receiptEvents[roomId] else {
                        let newest = self.publishedRoom(roomId)?.lastMessageTimestamp
                        if Self.isOutdated(mark: self.receiptMarks[roomId], newest: newest) {
                            self.clearReadReceipt(roomId: roomId)
                        } else {
                            _ = await self.markWholeRoom(
                                roomId: roomId, sendPublicReceipt: self.maySendPublicly(roomId: roomId), isRetry: true)
                        }
                        continue
                    }
                    do {
                        let timeline = try await room.timeline()
                        guard self.client === owner, self.canSendReadMarkers,
                              // A newer one has taken its place: that is sent next time.
                              self.receiptTokens[roomId] == token, self.receiptEvents[roomId] == eventID,
                              self.pendingReadReceipts[roomId] != nil else { continue }
                        // Asked for only now: the setting may have changed meanwhile.
                        try await timeline.sendReadReceipt(
                            receiptType: self.maySendPublicly(roomId: roomId) ? .read : .readPrivate, eventId: eventID)
                        self.publishReceipt(eventID, in: roomId)
                        if self.client === owner, self.receiptTokens[roomId] == token,
                           self.pendingReadReceipts[roomId] != nil, self.receiptEvents[roomId] == eventID,
                           self.publishedRoom(roomId)?.isMarkedUnread == true {
                            try await self.setMarkedUnread(roomId: roomId, isMarkedUnread: false)
                        }
                        if self.receiptTokens[roomId] == token { self.clearReadReceipt(roomId: roomId) }
                    } catch {
                        if Self.permanentReceiptFailure(String(describing: error)), self.receiptTokens[roomId] == token {
                            self.clearReadReceipt(roomId: roomId)
                        }
                    }
                }
            }
        }
        return token
    }

    public func markAsRead(roomId: String, sendPublicReceipt: Bool) async {
        await markAsReadSuccessfully(roomId: roomId, sendPublicReceipt: sendPublicReceipt)
    }

    private func publishReceipt(_ event: String?, in roomId: String) {
        guard maySendPublicly(roomId: roomId) else { return }
        timelineViewModels[roomId]?.publishChange(.receipt, to: event)
    }

    private func maySendPublicly(roomId: String) -> Bool {
        Self.sendsPublicly(
            asked: pendingReadReceipts[roomId] ?? true,
            allowed: ConversationPreferences.publicReceipts(account: userId(), room: roomId))
    }

    @discardableResult
    public func markAsReadSuccessfully(roomId: String, sendPublicReceipt: Bool) async -> Bool {
        await markWholeRoom(roomId: roomId, sendPublicReceipt: sendPublicReceipt, isRetry: false)
    }

    private func markWholeRoom(roomId: String, sendPublicReceipt: Bool, isRetry: Bool) async -> Bool {
        let mark = publishedRoom(roomId)?.lastMessageTimestamp
        // Offline the conversation is only shown: no receipt, and the unread
        // count stays as it is, to be cleared once reading can be recorded.
        guard let room = room(id: roomId) else { return false }
        // A new request has all its tries before it.
        if !isRetry { receiptAttempts[roomId] = nil }
        let token = rememberReadReceipt(roomId: roomId, publicReceipt: sendPublicReceipt)
        guard canSendReadMarkers else { return false }
        let owner = client

        // Reading a room ends a mark as unread (MSC2867), as Element and
        // Messages do.
        if unreadWrites[roomId] != nil || publishedRoom(roomId)?.isMarkedUnread == true {
            do {
                try await setMarkedUnread(roomId: roomId, isMarkedUnread: false)
            } catch {
                if !Task.isCancelled { errorReporter.report(.unreadUpdateFailed(error.localizedDescription)) }
            }
            // Offline, signed out or another account by now: nothing is read.
            guard canSendReadMarkers, owner === client, !Task.isCancelled else { return false }
            // Marked unread again, or asked anew, meanwhile: not this one's to send.
            if receiptTokens[roomId] != token { return false }
            // Nobody is looking at a room marked again later: what came in
            // the meantime stays unread.
            if isRetry, Self.isOutdated(mark: mark, newest: publishedRoom(roomId)?.lastMessageTimestamp) {
                if receiptTokens[roomId] == token { clearReadReceipt(roomId: roomId) }
                return false
            }
        }

        // Optimistically clear unread indicators so the room list updates immediately
        // rather than waiting for the server round-trip through the sync loop.
        // The isOptimisticallyCleared flag prevents the room info listener from
        // overwriting these zeros with stale server values before the server processes
        // the read receipt.
        let summary = publishedRoom(roomId)
        let before = (summary?.notificationCount ?? 0, summary?.highlightCount ?? 0)
        let started = Date.now
        if let summary {
            summary.optimisticClearedBaseline = summary.notificationCount
            summary.notificationCount = 0
            summary.highlightCount = 0
            summary.isOptimisticallyCleared = true
            summary.optimisticClearedAt = started
        }

        // One that waited follows the setting as it is now.
        let isPublic = isRetry ? maySendPublicly(roomId: roomId) : Self.sendsPublicly(
            asked: sendPublicReceipt, allowed: ConversationPreferences.publicReceipts(account: userId(), room: roomId))
        let receiptType: ReceiptType = isPublic ? .read : .readPrivate
        do {
            try await room.markAsRead(receiptType: receiptType)
            if isPublic { publishReceipt(timelineViewModels[roomId]?.messages.last { $0.eventID.hasPrefix("$") }?.eventID, in: roomId) }
            guard owner === client, receiptTokens[roomId] == token else { return false }
            clearReadReceipt(roomId: roomId)
            return canSendReadMarkers && !Task.isCancelled
        } catch {
            if Self.permanentReceiptFailure(String(describing: error)), receiptTokens[roomId] == token {
                clearReadReceipt(roomId: roomId)
            }
            // Do not undo a newer receipt or a fresh notification.
            guard let summary, summary.optimisticClearedAt == started, summary.isOptimisticallyCleared else { return false }
            summary.notificationCount = max(summary.notificationCount, before.0)
            summary.highlightCount = max(summary.highlightCount, before.1)
            summary.isOptimisticallyCleared = false
            summary.optimisticClearedAt = nil
            return false
        }
    }

    nonisolated static func permanentReceiptFailure(_ error: String) -> Bool {
        ["M_FORBIDDEN", "M_NOT_FOUND", "M_UNKNOWN_TOKEN"].contains { error.contains($0) }
    }

    public func fullyReadEventId(roomId: String) async -> String? {
        guard let client = currentClient else { return nil }
        // Use a nonisolated(unsafe) var so the handle stays alive until the callback fires.
        nonisolated(unsafe) var handle: TaskHandle?
        let result: String? = await withCheckedContinuation { continuation in
            // The listener fires on every change, from the SDK's threads, and
            // not at all for a room never marked read: a continuation may be
            // resumed only once, and must be resumed at all.
            let once = OneShotContinuation(continuation)
            let listener = RoomAccountDataListenerAdapter { event, _ in
                if case .fullyReadEvent(let eventId) = event {
                    once.resume(eventId)
                } else {
                    once.resume(nil)
                }
            }
            do {
                handle = try client.observeRoomAccountDataEvent(
                    roomId: roomId,
                    eventType: .fullyRead,
                    listener: listener
                )
            } catch {
                once.resume(nil)
            }
            Task {
                try? await Task.sleep(for: .seconds(3))
                once.resume(nil)
            }
        }
        handle?.cancel()
        return result
    }

    // Coalesce a slow request to the most recent intent. Never send a
    // queued typing update through a different login session.
    @ObservationIgnored private var typingRequests: [String: Bool] = [:]

    public func sendTypingNotice(roomId: String, isTyping: Bool) async {
        guard let session = client else { return }
        liveChats[roomId]?.publish(typing: isTyping)
        if typingRequests[roomId] != nil {
            typingRequests[roomId] = isTyping
            return
        }
        guard let room = room(id: roomId) else { return }
        var active = isTyping
        while client === session {
            typingRequests[roomId] = active
            try? await room.typingNotice(isTyping: active)
            guard client === session, let latest = typingRequests.removeValue(forKey: roomId),
                  latest != active else { return }
            active = latest
        }
    }

    public func forwardMessage(eventId: String, from roomId: String, to targetRoomId: String) async throws {
        guard let source = room(id: roomId), let target = room(id: targetRoomId) else {
            throw RelayError.roomNotFound(targetRoomId)
        }
        let item = try await source.timeline().getEventTimelineItemByEventId(eventId: eventId)
        guard case .msgLike(let msgLike) = item.content, case .message(let message) = msgLike.kind else {
            throw RelayError.messageSendFailed("This kind of message cannot be forwarded.")
        }
        // The content as sent, relations stripped: a forwarded reply is not
        // a reply in the room it lands in.
        let content = try contentWithoutRelationFromMessage(message: message)
        _ = try await target.timeline().send(msg: content)
        _activityLog.log(
            category: .timeline, severity: .info, source: "MatrixService",
            summary: "Forwarded a message", roomId: targetRoomId
        )
    }

    public func searchUsers(term: String, limit: Int) async throws -> [UserSearchResult] {
        let client = try requireClient()
        let results = try await client.searchUsers(searchTerm: term, limit: UInt64(max(1, limit)))
        return results.results.map {
            UserSearchResult(userId: $0.userId, displayName: $0.displayName, avatarURL: $0.avatarUrl)
        }
    }

    public func saveDraft(roomId: String, text: String) async {
        // Text from elsewhere, as a share, leaves the reply being written.
        let session = client
        let replyTo = await loadFormattedDraft(roomId: roomId)?.replyTo
        // Another account may be in the same room.
        guard client === session else { return }
        await saveDraft(roomId: roomId, text: text, html: nil, replyTo: replyTo)
    }

    public func saveDraft(roomId: String, text: String, html: String?, replyTo: String?) async {
        guard let room = room(id: roomId) else { return }
        if text.isEmpty && replyTo == nil {
            try? await room.clearComposerDraft(threadRoot: nil)
        } else {
            let type: ComposerDraftType = replyTo.map { .reply(eventId: $0) } ?? .newMessage
            let draft = ComposerDraft(plainText: text, htmlText: html, draftType: type, attachments: [])
            try? await room.saveComposerDraft(draft: draft, threadRoot: nil)
        }
    }

    public func loadFormattedDraft(roomId: String) async -> (text: String, html: String?, replyTo: String?)? {
        guard let room = room(id: roomId), let draft = try? await room.loadComposerDraft(threadRoot: nil) else { return nil }
        var replyTo: String?
        if case .reply(let eventId) = draft.draftType { replyTo = eventId }
        return (draft.plainText, draft.htmlText, replyTo)
    }

    public func loadDraft(roomId: String) async -> String? {
        guard let room = room(id: roomId) else { return nil }
        return try? await room.loadComposerDraft(threadRoot: nil)?.plainText
    }

    /// Sends a plain text message to a room without a timeline on screen:
    /// the Reply action of a notification.
    public func sendText(roomId: String, text: String) async throws {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        let content = messageEventContentFromMarkdown(md: text)
            .withMentions(mentions: Mentions(userIds: [], room: false))
        _ = try await room.timeline().send(msg: content)
    }

    @ObservationIgnored private let replyWaits = QuickReplyWaits()

    public enum QuickReplyTarget: Equatable, Sendable {
        case room
        case thread(String)
        case unavailable

        public nonisolated init(isInThread: Bool, threadRoot: String?) {
            guard isInThread else {
                self = threadRoot == nil ? .room : .unavailable
                return
            }
            guard let root = threadRoot, root.hasPrefix("$"), root.utf8.count > 1, root.utf8.count <= 255,
                  !root.contains(where: { $0.isWhitespace }), root.rangeOfCharacter(from: .controlCharacters) == nil else {
                self = .unavailable
                return
            }
            self = .thread(root)
        }
    }

    public enum QuickReplyResult: Equatable, Sendable {
        case sent, queued, failed(String)
    }

    nonisolated static func replyOwnerMatches(expected: String?, current: String?) -> Bool {
        guard let current, !current.isEmpty else { return false }
        return expected == nil || expected == current
    }

    /// Queue once; only claim delivery after observing the local echo as sent.
    public func sendTextNow(roomId: String, text: String, expectedOwner: String? = nil,
                            target: QuickReplyTarget = .room) async -> QuickReplyResult {
        guard let owner = client, let room = room(id: roomId) else {
            return .failed("Conversation unavailable")
        }
        do {
            // Direct queue submission avoids loading an entire UI timeline in background.
            let content = messageEventContentFromMarkdown(md: text)
                .withMentions(mentions: Mentions(userIds: [], room: false))
            let timeline: Timeline
            switch target {
            case .room:
                timeline = try await room.timeline()
            case .thread(let root):
                guard QuickReplyTarget(isInThread: true, threadRoot: root) == target else {
                    return .failed("Thread unavailable")
                }
                timeline = try await room.timelineWithConfiguration(configuration: TimelineConfiguration(
                    focus: .thread(rootEventId: root), filter: .all, internalIdPrefix: nil,
                    dateDividerMode: .daily, trackReadReceipts: .allEvents, reportUtds: false))
            case .unavailable:
                return .failed("Quick reply unavailable")
            }
            guard client === owner, Self.replyOwnerMatches(expected: expectedOwner, current: userId()) else {
                return .failed("Session changed")
            }
            let wait = replyWaits.begin(roomId: roomId)
            defer { replyWaits.end(wait) }
            _ = try await timeline.send(msg: content)
            guard client === owner else { return .failed("Session changed") }
            // In the background the app may be suspended once this returns.
            return await replyWaits.result(of: wait, limit: .seconds(15))
        } catch { return .failed(error.localizedDescription) }
    }

    /// Sends the call's ring notification (MSC4075) in a room of two, under
    /// the type Element Call sends; it is encrypted like any message in an
    /// encrypted room. Lasts 30 seconds, as Element's does.
    public func ringForCall(roomId: String, isVideo: Bool) async throws -> Bool {
        guard let owner = client, let room = room(id: roomId) else { throw RoomToolError.unavailable }
        let info = try? await room.roomInfo()
        let isOneToOne = info?.isDirect == true || (info?.joinedMembersCount ?? room.joinedMembersCount()) == 2
        guard isOneToOne else { return false }
        try Task.checkCancellation()
        guard owner === client else { throw CancellationError() }
        let content: [String: Any] = [
            "notification_type": "ring",
            "sender_ts": Int(Date.now.timeIntervalSince1970 * 1000),
            "lifetime": 30_000,
            "m.mentions": ["user_ids": [String](), "room": true],
            "m.call.intent": isVideo ? "video" : "audio",
        ]
        let json = try JSONSerialization.data(withJSONObject: content)
        try await room.sendRaw(
            eventType: "org.matrix.msc4075.rtc.notification",
            content: String(decoding: json, as: UTF8.self)
        )
        return true
    }

    /// sendRaw returns no event ID. Match our own remote ring in this
    /// room, then follow its SDK-projected decline list until cancellation.
    public func awaitRemoteDecline(roomId: String, since: Date) async -> Bool {
        guard let owner = client, let room = room(id: roomId),
              let timeline = try? await room.timeline(), !Task.isCancelled else { return false }
        let (stream, sink) = AsyncStream<[TimelineDiff]>.makeStream()
        let listener = SDKListener<[TimelineDiff]> { sink.yield($0) }
        let handle = await timeline.addListener(listener: listener)
        defer { handle.cancel(); sink.finish() }
        var ringID: String?
        for await diffs in stream {
            guard !Task.isCancelled, owner === client else { return false }
            for diff in diffs {
                let items: [TimelineItem]
                switch diff {
                case .reset(let batch), .append(let batch): items = batch
                case .pushBack(let item), .set(_, let item), .insert(_, let item): items = [item]
                default: continue
                }
                for item in items.reversed() {
                    guard let event = item.asEvent(), event.isOwn, event.isRemote,
                          case .eventId(let id) = event.eventOrTransactionId,
                          case .rtcNotification(_, let declinedBy) = event.content,
                          Double(event.timestamp) >= floor(since.timeIntervalSince1970 * 1000),
                          ringID == nil || ringID == id else { continue }
                    ringID = id
                    if declinedBy.contains(where: { $0 != owner.userID }) { return true }
                }
            }
        }
        return false
    }

    public func donateOutgoingInteraction(roomId: String) {
        guard let roomSummary = publishedRoom(roomId) else { return }
        intentDonation.donateOutgoingMessage(roomSummary: roomSummary)
    }

    // MARK: - Room Details

    public func roomDetails(roomId: String) async -> RoomDetails? {
        guard let room = room(id: roomId) else { return nil }

        let info = try? await room.roomInfo()
        let name = room.displayName() ?? room.id()
        let topic = info?.topic
        let avatarUrl = room.avatarUrl()
        let isEncrypted = info?.encryptionState != .notEncrypted
        let isPublic = info?.isPublic ?? false
        let isDirect = info?.isDirect ?? false
        let canonicalAlias = room.canonicalAlias()
        let alternativeAliases = room.alternativeAliases()

        let memberCount = info?.joinedMembersCount ?? room.joinedMembersCount()

        var memberDetails: [RoomMemberDetails] = []
        if let membersIterator = try? await room.members() {
            let chunk = membersIterator.nextChunk(chunkSize: 200)
            if let chunk {
                memberDetails = chunk.compactMap(Self.mapMember)
            }
        }

        let pinnedEventIds = info?.pinnedEventIds ?? []

        let joinRuleString: String? = switch info?.joinRule {
        case .public: "public"
        case .invite: "invite"
        case .knock: "knock"
        case .restricted: "restricted"
        case .knockRestricted: "knock_restricted"
        case .custom(let rule): rule
        default: nil
        }

        let histVisString: String? = switch info?.historyVisibility {
        case .joined: "joined"
        case .invited: "invited"
        case .shared: "shared"
        case .worldReadable: "world_readable"
        default: nil
        }

        // Build permissions and power level settings from the SDK's power levels.
        var permissions: RoomPermissions?
        var powerLevelSettings: RoomPowerLevelSettings?
        if let pl = info?.powerLevels {
            permissions = RoomPermissions(
                canEditName: pl.canOwnUserSendState(stateEvent: .roomName),
                canEditTopic: pl.canOwnUserSendState(stateEvent: .roomTopic),
                canEditAvatar: pl.canOwnUserSendState(stateEvent: .roomAvatar),
                canInvite: pl.canOwnUserInvite(),
                canKick: pl.canOwnUserKick(),
                canBan: pl.canOwnUserBan(),
                canRedactOther: pl.canOwnUserRedactOther(),
                canChangePermissions: pl.canOwnUserSendState(stateEvent: .roomPowerLevels),
                canPin: pl.canOwnUserSendState(stateEvent: .roomPinnedEvents),
                canEditJoinRules: pl.canOwnUserSendState(stateEvent: .roomJoinRules),
                canEditHistoryVisibility: pl.canOwnUserSendState(stateEvent: .roomHistoryVisibility),
                canEditCanonicalAlias: pl.canOwnUserSendState(stateEvent: .roomCanonicalAlias),
                canSendMessages: pl.canOwnUserSendMessage(message: .roomMessage)
            )
            let values = pl.values()
            powerLevelSettings = RoomPowerLevelSettings(
                ban: values.ban,
                kick: values.kick,
                invite: values.invite,
                redact: values.redact,
                eventsDefault: values.eventsDefault,
                stateDefault: values.stateDefault,
                usersDefault: values.usersDefault,
                roomName: values.roomName,
                roomTopic: values.roomTopic,
                roomAvatar: values.roomAvatar
            )
        }

        return RoomDetails(
            id: room.id(),
            name: name,
            topic: topic,
            avatarURL: avatarUrl,
            isEncrypted: isEncrypted,
            isPublic: isPublic,
            isDirect: isDirect,
            canonicalAlias: canonicalAlias,
            alternativeAliases: alternativeAliases,
            memberCount: memberCount,
            members: memberDetails,
            pinnedEventIds: pinnedEventIds,
            joinRule: joinRuleString,
            historyVisibility: histVisString,
            permissions: permissions,
            powerLevelSettings: powerLevelSettings
        )
    }

    // MARK: - Room Members

    /// Converts an SDK ``RoomMember`` into a ``RoomMemberDetails``, filtering out non-joined members.
    private static func mapMember(_ member: RoomMember) -> RoomMemberDetails? {
        guard member.membership == .join else { return nil }
        let role: RoomMemberDetails.Role = switch member.suggestedRoleForPowerLevel {
        case .creator, .administrator: .administrator
        case .moderator: .moderator
        default: .user
        }
        let powerLevel: Int64 = switch member.powerLevel {
        case .value(let value): value
        case .infinite: 100
        }
        return RoomMemberDetails(
            userId: member.userId,
            displayName: member.displayName,
            avatarURL: member.avatarUrl,
            role: role,
            powerLevel: powerLevel,
            isCreator: member.suggestedRoleForPowerLevel == .creator
        )
    }

    public func roomMembers(roomId: String) async -> [RoomMemberDetails] {
        (try? await fetchJoinedMembers(roomId: roomId)) ?? []
    }

    public func fetchJoinedMembers(roomId: String) async throws -> [RoomMemberDetails] {
        guard let room = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        var memberDetails: [RoomMemberDetails] = []
        let membersIterator = try await room.members()
        while let chunk = membersIterator.nextChunk(chunkSize: 500), !chunk.isEmpty {
            try Task.checkCancellation()
            memberDetails.append(contentsOf: chunk.compactMap(Self.mapMember))
            await Task.yield()
        }

        return memberDetails
    }

    // MARK: - Pinned Messages

    // swiftlint:disable:next cyclomatic_complexity
    public func pinnedMessages(roomId: String) async -> [TimelineMessage] {
        guard let room = room(id: roomId) else {
            _activityLog.log(
                category: .timeline, severity: .warning, source: "MatrixService",
                summary: "Pinned messages: room not found", roomId: roomId
            )
            return []
        }

        let info = try? await room.roomInfo()
        let pinnedIds = info?.pinnedEventIds ?? []
        guard !pinnedIds.isEmpty else { return [] }

        let currentUser = userId()
        var messages: [TimelineMessage] = []

        // Fetch each pinned event directly from the server/cache using
        // Room.loadOrFetchEvent, which works regardless of whether the event
        // is in the loaded timeline window.
        for eventId in pinnedIds {
            do {
                let event = try await room.loadOrFetchEvent(eventId: eventId)
                let content = try event.content()

                guard case .messageLike(let msgContent) = content,
                      case .roomMessage(let messageType, _) = msgContent else {
                    continue
                }

                let body: String
                let kind: TimelineMessage.Kind
                // swiftlint:disable identifier_name
                switch messageType {
                case .text(let c):    body = c.body; kind = .text
                case .emote(let c):   body = c.body; kind = .emote
                case .notice(let c):  body = c.body; kind = .notice
                case .image:          body = "Image"; kind = .image
                case .video:          body = "Video"; kind = .video
                case .audio:          body = "Audio"; kind = .audio
                case .file:           body = "File";  kind = .file
                case .location:       body = "Location"; kind = .location
                case .gallery:        body = "Gallery"; kind = .image
                case .other(_, let b): body = b; kind = .other
                }
                // swiftlint:enable identifier_name

                let senderId = event.senderId()
                let displayName = try? await room.memberDisplayName(userId: senderId)
                let avatarURL = try? await room.memberAvatarUrl(userId: senderId)
                // swiftlint:disable:next identifier_name
                let ts = Date(timeIntervalSince1970: TimeInterval(event.timestamp()) / 1000)

                messages.append(TimelineMessage(
                    id: event.eventId(),
                    senderID: senderId,
                    senderDisplayName: displayName,
                    senderAvatarURL: avatarURL,
                    body: body,
                    timestamp: ts,
                    isOutgoing: senderId == currentUser,
                    kind: kind
                ))
            } catch {
                _activityLog.log(
                    category: .timeline, severity: .warning, source: "MatrixService",
                    summary: "Pinned messages: failed to fetch event \(eventId)",
                    detail: error.localizedDescription, roomId: roomId
                )
            }
        }

        return messages
    }

    // MARK: - Media

    public func cachedAvatar(mxcURL: String) -> PlatformImage? {
        guard currentClient != nil else { return nil }
        return media.cachedAvatar(mxcURL: mxcURL)
    }

    /// A notification can arrive before the timeline has loaded its sender profile.
    public func notificationAvatarURL(roomId: String, senderId: String) async -> String? {
        guard let client else { return nil }
        if let room = room(id: roomId), let url = try? await room.memberAvatarUrl(userId: senderId),
           !url.isEmpty {
            return self.client === client ? url : nil
        }
        guard !Task.isCancelled, self.client === client else { return nil }
        let profile = try? await client.getProfile(userId: senderId)
        return self.client === client ? profile?.avatarUrl : nil
    }

    public func avatarThumbnail(mxcURL: String, size: CGFloat) async -> PlatformImage? {
        guard let client = currentClient else { return nil }
        return await media.avatarThumbnail(mxcURL: mxcURL, size: size, client: client)
    }

    public func mediaContent(mxcURL: String, mediaSourceJSON: String?) async -> Data? {
        if mxcURL.hasPrefix(TimelineViewModel.livePicturePrefix) { return livePicture(mxcURL) }
        guard let client = currentClient else { return nil }
        let data = await media.mediaContent(mxcURL: mxcURL, mediaSourceJSON: mediaSourceJSON, client: client)
        return !Task.isCancelled && currentClient === client ? data : nil
    }

    public func localMediaPreview(mxcURL: String, mediaSourceJSON: String?, expectedSize: UInt64?,
                                  pixels: UInt64) async -> PlatformImage? {
        guard !mxcURL.hasPrefix(TimelineViewModel.livePicturePrefix), let account = userId() else { return nil }
        let generation = sessionGeneration
        let image = await media.localMediaPreview(mxcURL: mxcURL, mediaSourceJSON: mediaSourceJSON,
                                                  expectedSize: expectedSize, pixels: pixels, account: account)
        guard !Task.isCancelled, generation == sessionGeneration, account == userId() else { return nil }
        return image
    }

    public func localVideoFile(mxcURL: String, mediaSourceJSON: String?, expectedSize: UInt64?) async -> URL? {
        guard let account = userId() else { return nil }
        let generation = sessionGeneration
        for key in MediaService.compatibleLocalKeys(mxcURL, mediaSourceJSON) {
            if let file = await ContentArchive.shared.localMediaURL(key, account: account, expectedSize: expectedSize) {
                guard !Task.isCancelled, generation == sessionGeneration else { return nil }
                return file
            }
        }
        return nil
    }

    public func localVideoPoster(mxcURL: String, mediaSourceJSON: String?) async -> Data? {
        guard let account = userId() else { return nil }
        let generation = sessionGeneration
        let key = Self.videoPosterKey(mxcURL, mediaSourceJSON)
        let data = await ContentArchive.shared.readLocalMedia([key], account: account)
        return generation == sessionGeneration && !Task.isCancelled ? data : nil
    }

    public func saveVideoPoster(_ data: Data, mxcURL: String, mediaSourceJSON: String?, account: String) async {
        guard userId() == account, data.count <= 512 * 1024, !Task.isCancelled else { return }
        await ContentArchive.shared.save(Self.videoPosterKey(mxcURL, mediaSourceJSON), account: account, data: data)
    }

    private static func videoPosterKey(_ url: String, _ json: String?) -> String {
        let key = MediaService.compatibleLocalKeys(url, json).min() ?? MediaService.mediaKey(url, json)
        return "video-poster-v1:" + key
    }

    public func removeLocalMedia(id: String, account: String) async throws {
        guard userId() == account else { throw CancellationError() }
        _ = try await ContentArchive.shared.removeLocalMedia(id: id, account: account)
        guard userId() == account else { throw CancellationError() }
        media.discardLocalOriginal(id: id)
    }

    public func mediaThumbnail(mxcURL: String, mediaSourceJSON: String?, width: UInt64, height: UInt64) async -> Data? {
        // The server must never be asked for, or supply, a live picture.
        if mxcURL.hasPrefix(TimelineViewModel.livePicturePrefix) { return livePicture(mxcURL) }
        guard let client = currentClient else { return nil }
        let data = await media.mediaThumbnail(mxcURL: mxcURL, mediaSourceJSON: mediaSourceJSON, width: width, height: height, client: client)
        return !Task.isCancelled && currentClient === client ? data : nil
    }

    // MARK: - Notification Settings

    private func notificationSettings() async throws -> NotificationSettings {
        let client = try requireClient()
        return await client.getNotificationSettings()
    }

    public func getDefaultNotificationMode(isOneToOne: Bool) async throws -> DefaultNotificationMode {
        let settings = try await notificationSettings()
        let mode = await settings.getDefaultRoomNotificationMode(isEncrypted: true, isOneToOne: isOneToOne)
        return DefaultNotificationMode(sdkMode: mode)
    }

    public func setDefaultNotificationMode(isOneToOne: Bool, mode: DefaultNotificationMode) async throws {
        let client = try requireClient()
        let generation = sessionGeneration
        let settings = await client.getNotificationSettings()
        guard isCurrentSession(client: client, generation: generation) else { return }
        try await settings.setDefaultRoomNotificationMode(isEncrypted: true, isOneToOne: isOneToOne, mode: mode.sdkMode)
        guard isCurrentSession(client: client, generation: generation) else { return }
        try await settings.setDefaultRoomNotificationMode(isEncrypted: false, isOneToOne: isOneToOne, mode: mode.sdkMode)
        guard isCurrentSession(client: client, generation: generation) else { return }
        if isOneToOne {
            defaultDirectNotificationMode = mode
        } else {
            defaultGroupNotificationMode = mode
        }
    }

    /// Reads the account's default levels once per session, for the Dock
    /// badge: a room without a rule of its own counts by these, not by a
    /// guess of what they might be.
    private func refreshDefaultNotificationModes() async {
        guard let client else { return }
        let generation = sessionGeneration
        let settings = await client.getNotificationSettings()
        let direct = await settings.getDefaultRoomNotificationMode(isEncrypted: true, isOneToOne: true)
        let group = await settings.getDefaultRoomNotificationMode(isEncrypted: true, isOneToOne: false)
        guard isCurrentSession(client: client, generation: generation) else { return }
        defaultDirectNotificationMode = DefaultNotificationMode(sdkMode: direct)
        defaultGroupNotificationMode = DefaultNotificationMode(sdkMode: group)
    }

    public func hasConsistentNotificationSettings() async throws -> Bool {
        let settings = try await notificationSettings()

        let directEncrypted = await settings.getDefaultRoomNotificationMode(isEncrypted: true, isOneToOne: true)
        let directUnencrypted = await settings.getDefaultRoomNotificationMode(isEncrypted: false, isOneToOne: true)
        let groupEncrypted = await settings.getDefaultRoomNotificationMode(isEncrypted: true, isOneToOne: false)
        let groupUnencrypted = await settings.getDefaultRoomNotificationMode(isEncrypted: false, isOneToOne: false)

        return directEncrypted == directUnencrypted && groupEncrypted == groupUnencrypted
    }

    public func fixInconsistentNotificationSettings() async throws {
        let settings = try await notificationSettings()

        // For each chat type, read the encrypted mode and apply it to unencrypted as well
        let directMode = await settings.getDefaultRoomNotificationMode(isEncrypted: true, isOneToOne: true)
        try await settings.setDefaultRoomNotificationMode(isEncrypted: false, isOneToOne: true, mode: directMode)

        let groupMode = await settings.getDefaultRoomNotificationMode(isEncrypted: true, isOneToOne: false)
        try await settings.setDefaultRoomNotificationMode(isEncrypted: false, isOneToOne: false, mode: groupMode)
    }

    public func roomsWithCustomNotificationSettings() async throws -> [String] {
        let settings = try await notificationSettings()
        let ids = await settings.getRoomsWithUserDefinedRules(enabled: true)
        return Array(Set(ids))
    }

    public func isCallNotificationEnabled() async throws -> Bool {
        try await notificationSettings().isCallEnabled()
    }

    public func setCallNotificationEnabled(_ enabled: Bool) async throws {
        try await notificationSettings().setCallEnabled(enabled: enabled)
    }

    public func isInviteNotificationEnabled() async throws -> Bool {
        try await notificationSettings().isInviteForMeEnabled()
    }

    public func setInviteNotificationEnabled(_ enabled: Bool) async throws {
        try await notificationSettings().setInviteForMeEnabled(enabled: enabled)
    }

    public func isRoomMentionEnabled() async throws -> Bool {
        try await notificationSettings().isRoomMentionEnabled()
    }

    public func setRoomMentionEnabled(_ enabled: Bool) async throws {
        try await notificationSettings().setRoomMentionEnabled(enabled: enabled)
    }

    public func isUserMentionEnabled() async throws -> Bool {
        try await notificationSettings().isUserMentionEnabled()
    }

    public func setUserMentionEnabled(_ enabled: Bool) async throws {
        try await notificationSettings().setUserMentionEnabled(enabled: enabled)
    }

    // MARK: - Keyword Notification Settings

    /// An address on the account's server. A server address that makes no
    /// URL fails the one request, not the app.
    static func endpoint(of client: any ClientProxyProtocol, _ path: String) throws -> URL {
        let base = client.homeserver.hasSuffix("/") ? client.homeserver : client.homeserver + "/"
        guard let url = URL(string: base + path) else { throw URLError(.badURL) }
        return url
    }

    /// Text as one segment of a path: a keyword with a slash or a question
    /// mark in it cannot reach another address with the account's token.
    nonisolated static func pathSegment(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    public func getNotificationKeywords() async throws -> [String] {
        let client = try requireClient()
        let session = try client.session()

        var request = URLRequest(
            url: try Self.endpoint(of: client, "_matrix/client/v3/pushrules/global/")
        )
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.withoutRedirects.data(for: request)
        // An error is not an account without keywords.
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard let ruleset = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = ruleset["content"] as? [[String: Any]]
        else {
            return []
        }

        var keywords: [String] = []

        for rule in content {
            guard let isDefault = rule["default"] as? Bool, !isDefault,
                  let enabled = rule["enabled"] as? Bool, enabled,
                  let actions = rule["actions"] as? [Any], !actions.isEmpty,
                  let pattern = rule["pattern"] as? String
            else { continue }
            keywords.append(pattern)
        }

        return keywords
    }

    /// The request body for creating a content-type push rule via the Matrix
    /// REST API. Uses `Codable` for type-safe JSON serialization.
    private struct ContentPushRuleBody: Encodable {
        enum Action: Encodable {
            case notify
            case setTweak(name: String, value: String? = nil)

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .notify:
                    try container.encode("notify")
                case .setTweak(let name, let value):
                    var tweakDict: [String: String] = ["set_tweak": name]
                    if let value { tweakDict["value"] = value }
                    try container.encode(tweakDict)
                }
            }
        }

        let pattern: String
        let actions: [Action]
    }

    public func addNotificationKeyword(_ keyword: String) async throws {
        let client = try requireClient()
        let session = try client.session()

        let url = try Self.endpoint(of: client, "_matrix/client/v3/pushrules/global/content/\(Self.pathSegment(keyword))")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body = ContentPushRuleBody(
            pattern: keyword,
            actions: [.notify, .setTweak(name: "highlight"), .setTweak(name: "sound", value: "default")]
        )
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await URLSession.withoutRedirects.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode)
        else {
            let serverMessage = String(data: data, encoding: .utf8) ?? ""
            throw RelayError.notificationSettingsFailed("Failed to add keyword rule: \(serverMessage)")
        }

        // Another account's keywords, if it signed in meanwhile.
        guard self.client === client else { return }
        if !cachedNotificationKeywords.contains(keyword) {
            cachedNotificationKeywords.append(keyword)
        }
        roomListManager.notificationKeywords = cachedNotificationKeywords
    }

    public func removeNotificationKeyword(_ keyword: String) async throws {
        let client = try requireClient()
        let session = try client.session()

        let url = try Self.endpoint(of: client, "_matrix/client/v3/pushrules/global/content/\(Self.pathSegment(keyword))")
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.withoutRedirects.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode)
        else {
            let serverMessage = String(data: data, encoding: .utf8) ?? ""
            throw RelayError.notificationSettingsFailed("Failed to remove keyword rule: \(serverMessage)")
        }

        guard self.client === client else { return }
        cachedNotificationKeywords.removeAll { $0 == keyword }
        roomListManager.notificationKeywords = cachedNotificationKeywords
    }

    // MARK: - Per-Room Notification Settings

    public func getRoomNotificationMode(roomId: String) async throws -> RelayInterface.RoomNotificationMode? {
        guard let sdkRoom = room(id: roomId) else { return nil }
        let settings = try await notificationSettings()
        let info = try? await sdkRoom.roomInfo()
        let isEncrypted = info?.encryptionState != .notEncrypted
        let isOneToOne = info?.isDirect ?? false
        let roomSettings = try await settings.getRoomNotificationSettings(
            roomId: roomId,
            isEncrypted: isEncrypted,
            isOneToOne: isOneToOne
        )
        guard !roomSettings.isDefault else { return nil }
        return RelayInterface.RoomNotificationMode(sdkMode: roomSettings.mode)
    }

    public func setRoomNotificationMode(
        roomId: String,
        mode: RelayInterface.RoomNotificationMode
    ) async throws {
        let settings = try await notificationSettings()
        try await settings.setRoomNotificationMode(roomId: roomId, mode: mode.sdkMode)
    }

    public func restoreDefaultRoomNotificationMode(roomId: String) async throws {
        let settings = try await notificationSettings()
        try await settings.restoreDefaultRoomNotificationMode(roomId: roomId)
    }

    // MARK: - Power Levels

    public func setMemberPowerLevel(roomId: String, userId: String, powerLevel: Int64) async throws {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        let update = UserPowerLevelUpdate(userId: userId, powerLevel: powerLevel)
        try await sdkRoom.updatePowerLevelsForUsers(updates: [update])
    }

    /// Sends only what differs: the rest, sent along, would undo a change
    /// made elsewhere or one that has yet to come back in the sync.
    public func updatePowerLevelSettings(
        roomId: String, from old: RoomPowerLevelSettings, to new: RoomPowerLevelSettings
    ) async throws {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        func changed(_ field: KeyPath<RoomPowerLevelSettings, Int64>) -> Int64? {
            old[keyPath: field] == new[keyPath: field] ? nil : new[keyPath: field]
        }
        let changes = RoomPowerLevelChanges(
            ban: changed(\.ban),
            invite: changed(\.invite),
            kick: changed(\.kick),
            redact: changed(\.redact),
            eventsDefault: changed(\.eventsDefault),
            stateDefault: changed(\.stateDefault),
            usersDefault: changed(\.usersDefault),
            roomName: changed(\.roomName),
            roomAvatar: changed(\.roomAvatar),
            roomTopic: changed(\.roomTopic)
        )
        try await sdkRoom.applyPowerLevelChanges(changes: changes)
    }

    // MARK: - Room Access Settings

    public func updateJoinRule(roomId: String, rule: String) async throws {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        let joinRule: JoinRule = switch rule {
        case "public": .public
        case "invite": .invite
        case "knock": .knock
        default: .invite
        }
        try await sdkRoom.updateJoinRules(newRule: joinRule)
    }

    public func updateHistoryVisibility(roomId: String, visibility: String) async throws {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        let histVis: MatrixRustSDK.RoomHistoryVisibility = switch visibility {
        case "joined": .joined
        case "invited": .invited
        case "shared": .shared
        case "world_readable": .worldReadable
        default: .shared
        }
        try await sdkRoom.updateHistoryVisibility(visibility: histVis)
    }

    public func updateRoomVisibility(roomId: String, isPublic: Bool) async throws {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        let visibility: RoomVisibility = isPublic ? .public : .private
        try await sdkRoom.updateRoomVisibility(visibility: visibility)
    }

    public func isRoomInDirectory(roomId: String) async throws -> Bool {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        return try await sdkRoom.getRoomVisibility() == .public
    }

    // MARK: - Member Moderation

    public func kickMember(roomId: String, userId: String, reason: String?) async throws {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await sdkRoom.kickUser(userId: userId, reason: reason)
    }

    public func banMember(roomId: String, userId: String, reason: String?) async throws {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await sdkRoom.banUser(userId: userId, reason: reason)
    }

    public func unbanMember(roomId: String, userId: String) async throws {
        guard let sdkRoom = room(id: roomId) else { throw RelayError.roomNotFound(roomId) }
        try await sdkRoom.unbanUser(userId: userId, reason: nil)
    }

    // MARK: - Ignore List

    public func isUserIgnored(userId: String) async throws -> Bool {
        guard let client = currentClient else { return false }
        let ignored = try await client.ignoredUsers()
        return ignored.contains(userId)
    }

    public func ignoreUser(userId: String) async throws {
        let client = try requireClient()
        try await client.ignoreUser(userId: userId)
    }

    public func unignoreUser(userId: String) async throws {
        let client = try requireClient()
        try await client.unignoreUser(userId: userId)
    }

    // MARK: - Moderation

    public func reportContent(roomId: String, eventId: String, reason: String?) async throws {
        let client = try requireClient()
        guard let room = try client.getRoom(roomId: roomId) else {
            throw RelayError.roomNotFound(roomId)
        }
        try await room.reportContent(eventId: eventId, reason: reason)
    }

    public func reportRoom(roomId: String, reason: String) async throws {
        let client = try requireClient()
        guard let room = try client.getRoom(roomId: roomId) else {
            throw RelayError.roomNotFound(roomId)
        }
        try await room.reportRoom(reason: reason)
    }

    // MARK: - Account Management

    public func accountManagementURL(action: AccountAction?) async throws -> String? {
        let client = try requireClient()
        return try await client.accountURL(action: action.map(Self.sdkAction))
    }

    /// Translates Metrix's own account action into the SDK's.
    ///
    /// The indirection exists because `RelayInterface` carries no SDK
    /// dependency — that is what keeps Xcode previews from loading the Rust
    /// binary — so the shared protocol cannot name an SDK type.
    private static func sdkAction(_ action: AccountAction) -> AccountManagementAction {
        switch action {
        case .profile: .profile
        case .devices: .devicesList
        case .deviceDelete(let deviceId): .deviceDelete(deviceId: deviceId)
        case .deactivate: .accountDeactivate
        }
    }

    // MARK: - Session Verification

    public func makeSessionVerificationViewModel(acceptingIncomingRequest: Bool = false) async throws -> (any SessionVerificationViewModelProtocol)? {
        guard let controller = verificationController else { return nil }
        if !acceptingIncomingRequest {
            controller.resetFlowState()
        }
        isVerificationFlowActive = true
        let token = UUID()
        verificationFlowToken = token
        let viewModel = SessionVerificationViewModel(
            controller: controller, service: self,
            errorReporter: errorReporter, activityLog: _activityLog,
            acceptingIncomingRequest: acceptingIncomingRequest
        )
        // Reset the flag when the view model is deallocated (sheet dismissed).
        Task { [weak self, weak viewModel] in
            // Wait until the view model is released.
            while viewModel != nil {
                try? await Task.sleep(for: .milliseconds(500))
            }
            // Not if a later sheet has opened its own flow meanwhile.
            guard let self, verificationFlowToken == token else { return }
            isVerificationFlowActive = false
        }
        return viewModel
    }

    public var callSessionGeneration: UUID { sessionGeneration }

    public func isCallSessionReady(roomId: String) -> Bool {
        guard case .loggedIn = authState else { return false }
        return publishedRoom(roomId)?.membership == .joined && room(id: roomId) != nil
    }

    public func prepareIncomingCall() async {
        if restoreInFlight != nil || authState == .unknown || authState == .keychainUnavailable { await restoreSession() }
        guard case .loggedIn = authState else { return }
        syncManager.wake()
        startSyncIfNeeded()
    }

    public func declineIncomingCall(roomId: String, eventId: String) async throws {
        guard let room = room(id: roomId) else { throw RoomToolError.unavailable }
        try await room.declineCall(rtcNotificationEventId: eventId)
    }

    public func observeCallDeclines(roomId: String, eventId: String,
                                   onOwnDecline: @escaping @MainActor @Sendable () -> Void) -> (() -> Void)? {
        guard let room = room(id: roomId), let ownUser = userId() else { return nil }
        let listener = IncomingCallDeclineListener { user in
            guard user == ownUser else { return }
            Task { @MainActor in onOwnDecline() }
        }
        guard let handle = try? room.subscribeToCallDeclineEvents(rtcNotificationEventId: eventId, listener: listener) else { return nil }
        return { handle.cancel() }
    }

    public func makeCallViewModel(roomId: String) async -> (any CallViewModelProtocol)? {
        guard let client = currentClient else { return nil }
        do {
            let session = try client.session()
            // Whether the room is encrypted decides whether the call's media
            // is. Unknown is not "no": a call that silently went out in the
            // clear because a lookup failed is the one outcome to avoid.
            guard let sdkRoom = room(id: roomId), let info = try? await sdkRoom.roomInfo() else {
                _activityLog.log(
                    category: .call, severity: .error, source: "MatrixService",
                    summary: "Call refused: the room's encryption state is unknown",
                    roomId: roomId
                )
                return nil
            }
            let isEncrypted = info.encryptionState != .notEncrypted
            let context = CallViewModel.EncryptionContext(
                homeserver: client.homeserver,
                accessToken: session.accessToken,
                userID: client.userID,
                deviceID: client.deviceID,
                roomID: roomId,
                isRoomEncrypted: isEncrypted,
                matrixRoom: sdkRoom
            )
            let viewModel = CallViewModel(encryptionContext: context)
            viewModel.activityLog = _activityLog
            _activityLog.log(
                category: .call, severity: .info, source: "MatrixService",
                summary: "Created call view model",
                detail: "E2EE: \(isEncrypted ? "enabled" : "disabled")",
                roomId: roomId
            )
            return viewModel
        } catch {
            _activityLog.log(
                category: .call, severity: .error, source: "MatrixService",
                summary: "Call refused: no session for the call",
                detail: error.localizedDescription, roomId: roomId
            )
            return nil
        }
    }

    public func callCredentials(for roomId: String) async throws -> (livekitURL: String, token: String, sfuServiceURL: String) {
        guard let client else {
            throw LiveKitCredentialError.serverError
        }
        let session = try client.session()
        // Extract the server name from the user ID (e.g. "@user:fedora.im" → "fedora.im").
        // .well-known must be queried on the server name domain, not the delegated homeserver.
        let serverName = client.userID.split(separator: ":").dropFirst().joined(separator: ":")
        let service = LiveKitCredentialService(
            homeserver: client.homeserver,
            accessToken: session.accessToken,
            userID: client.userID,
            deviceID: client.deviceID,
            serverName: serverName,
            activityLog: _activityLog
        )
        let result = try await service.credentials(for: roomId)
        return (livekitURL: result.url, token: result.token, sfuServiceURL: result.sfuServiceURL)
    }

    public func declinePendingVerificationRequest() async {
        pendingVerificationRequest = nil
        try? await verificationController?.cancelVerification()
    }

    public func isCurrentSessionVerified() async -> Bool {
        guard let client = currentClient else { return false }
        return client.encryption().verificationState() == .verified
    }

    public func encryptionState() async -> EncryptionStatus {
        guard let client = currentClient else { return EncryptionStatus() }
        let encryption = client.encryption()
        let recovery: RecoveryStatus = switch encryption.recoveryState() {
        case .enabled: .enabled
        case .disabled: .disabled
        case .incomplete: .incomplete
        case .unknown: .unknown
        }
        return EncryptionStatus(
            backupEnabled: encryption.backupState() == .enabled,
            recovery: recovery
        )
    }

    public func enableRecovery() async throws -> String {
        let client = try requireClient()
        // Progress is not shown: the key is what the user waits for, and
        // the upload of existing keys continues on its own afterwards.
        let listener = SDKListener<EnableRecoveryProgress> { _ in }
        let key = try await client.encryption().enableRecovery(
            waitForBackupsToUpload: false, passphrase: nil, progressListener: listener
        )
        _activityLog.log(
            category: .auth, severity: .info, source: "MatrixService",
            summary: "Recovery set up and key backup enabled"
        )
        return key
    }

    public func recover(recoveryKey: String) async throws {
        let client = try requireClient()
        try await client.encryption().recover(recoveryKey: recoveryKey.trimmingCharacters(in: .whitespacesAndNewlines))
        _activityLog.log(
            category: .auth, severity: .info, source: "MatrixService",
            summary: "Recovered secrets with the recovery key"
        )
    }

    public func resetRecoveryKey() async throws -> String {
        let client = try requireClient()
        let key = try await client.encryption().resetRecoveryKey()
        _activityLog.log(
            category: .auth, severity: .info, source: "MatrixService",
            summary: "Recovery key replaced"
        )
        return key
    }

    public func enableKeyBackup() async throws {
        let client = try requireClient()
        try await client.encryption().enableBackups()
        _activityLog.log(
            category: .auth, severity: .info, source: "MatrixService",
            summary: "Key backup enabled"
        )
    }

    public func hasDevicesToVerifyAgainst() async throws -> Bool {
        let client = try requireClient()
        return try await client.encryption().hasDevicesToVerifyAgainst()
    }

    public func recoverWithKey(_ recoveryKey: String) async throws {
        let client = try requireClient()
        try await client.encryption().recover(recoveryKey: recoveryKey.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Devices

    // swiftlint:disable nesting
    public func signOutDevices(ids: [String], password: String?) async throws -> DeviceSignOutResult {
        let client = try requireClient()
        guard !ids.isEmpty else { return .signedOut }

        // An OIDC server manages devices on its own account page; the
        // client API below is refused there.
        let action: AccountManagementAction = ids.count == 1 ? .deviceDelete(deviceId: ids[0]) : .devicesList
        if let url = try? await client.accountURL(action: action) {
            return .managedElsewhere(url: url)
        }

        let session = try client.session()
        var body: [String: Any] = ["devices": ids]
        if let password {
            // User-interactive auth: the first call answered 401 with a
            // session; the password completes it. Both go in the body.
            body["auth"] = [
                "type": "m.login.password",
                "identifier": ["type": "m.id.user", "user": session.userId],
                "password": password,
                // Only the session the server opened for these same devices.
                "session": (pendingDeviceDeletion?.ids == ids ? pendingDeviceDeletion?.session : nil) as Any,
            ]
        } else if let confirmed = pendingWebConfirmation, confirmed.ids == ids {
            // Confirmed on the server's page: the server knows by the session.
            body["auth"] = ["session": confirmed.session]
        }
        pendingWebConfirmation = nil
        // MatrixHTTP follows no redirect, which would take the password along.
        let reply: MatrixHTTP.Reply
        do {
            reply = try await http { try await $0.send("POST", ["v3", "delete_devices"], body: body) }
        } catch let error as MatrixHTTPError {
            throw RelayError.sessionsFailed(error.readableDescription)
        }
        switch reply {
        case .ok:
            pendingDeviceDeletion = nil
            _activityLog.log(
                category: .auth, severity: .info, source: "MatrixService",
                summary: "Signed out \(ids.count) other device(s)"
            )
            return .signedOut
        case .challenge(let challenge):
            // The server's auth session, to quote back with the password.
            pendingDeviceDeletion = challenge.session.map { (ids, $0) }
            if password != nil {
                throw RelayError.sessionsFailed("The password was not accepted.")
            }
            switch ServerConfirmation(challenge, prefersWeb: AuthenticationService.signedInWithSSO) {
            case .password:
                return .passwordRequired
            case .web:
                let authSession = challenge.session ?? ""
                let page = try await http { try $0.singleSignOnPage(session: authSession) }
                pendingWebConfirmation = (ids, authSession)
                return .webConfirmationRequired(url: page)
            case nil:
                throw RelayError.sessionsFailed(
                    "This server wants a confirmation Metrix cannot give. Sign the session out on its website."
                )
            }
        }
    }

    /// The sign-out of devices that waits for the server's single sign-on page.
    @ObservationIgnored private var pendingWebConfirmation: (ids: [String], session: String)?

    /// The user-interactive auth session of a device sign-out awaiting a
    /// password. Not a secret: an opaque server-side handle.
    @ObservationIgnored private var pendingDeviceDeletion: (ids: [String], session: String)?

    private struct DevicesResponse: Decodable {
        struct Device: Decodable {
            let deviceId: String
            let displayName: String?
            let lastSeenIP: String?
            let lastSeenTS: UInt64?

            enum CodingKeys: String, CodingKey {
                case deviceId = "device_id"
                case displayName = "display_name"
                case lastSeenIP = "last_seen_ip"
                case lastSeenTS = "last_seen_ts"
            }
        }
        let devices: [Device]
    }
    // swiftlint:enable nesting

    public func renameDevice(id: String, name: String) async throws {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !id.isEmpty, id != ".", id != ".." else { throw URLError(.badURL) }
        _ = try await http { try await $0.call("PUT", ["v3", "devices", id], body: ["display_name": title]) }
    }

    public func getDevices() async throws -> [DeviceInfo] {
        let client = try requireClient()

        let currentDeviceId = client.deviceID
        let session = try client.session()

        var request = URLRequest(url: try Self.endpoint(of: client, "_matrix/client/v3/devices"))
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")

        let (data, _) = try await URLSession.withoutRedirects.data(for: request)
        let response = try JSONDecoder().decode(DevicesResponse.self, from: data)

        return response.devices.map { device in
            let lastSeen: Date? = device.lastSeenTS.map {
                Date(timeIntervalSince1970: TimeInterval($0) / 1000)
            }
            return DeviceInfo(
                id: device.deviceId,
                displayName: device.displayName,
                lastSeenIP: device.lastSeenIP,
                lastSeenTimestamp: lastSeen,
                isCurrentDevice: device.deviceId == currentDeviceId
            )
        }
    }
}

/// Resumes a continuation at most once, from whichever thread gets there first.
nonisolated private final class OneShotContinuation<T: Sendable>: Sendable {
    private let pending: Mutex<CheckedContinuation<T, Never>?>

    init(_ continuation: CheckedContinuation<T, Never>) {
        pending = Mutex(continuation)
    }

    func resume(_ value: T) {
        let continuation = pending.withLock { slot -> CheckedContinuation<T, Never>? in
            defer { slot = nil }
            return slot
        }
        continuation?.resume(returning: value)
    }
}

private final class IncomingCallDeclineListener: CallDeclineListener, Sendable {
    let callback: @Sendable (String) -> Void
    init(_ callback: @escaping @Sendable (String) -> Void) { self.callback = callback }
    func call(declinerUserId: String) { callback(declinerUserId) }
}
