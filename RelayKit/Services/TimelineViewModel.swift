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

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import RelayInterface
import UniformTypeIdentifiers
import os

/// Concrete implementation of ``TimelineViewModelProtocol`` backed by the Matrix Rust SDK.
///
/// ``TimelineViewModel`` manages a single room's message timeline. It subscribes to live
/// timeline diffs from the SDK using ``SDKListener``, converts them into ``TimelineMessage``
/// models, handles backward pagination via ``subscribeToBackPaginationStatus``, computes the
/// unread marker position, and observes typing notifications.
@Observable
// swiftlint:disable:next type_body_length
final class TimelineViewModel: TimelineViewModelProtocol {
    @ObservationIgnored var onIncomingMedia: ((EventTimelineItem, Bool) -> Void)?
    @ObservationIgnored var onFailedLocalEcho: (() -> Void)?
    private(set) var messages: [TimelineMessage] = []
    private(set) var messagesVersion: UInt = 0
    private(set) var lastChangedMessageIDs: Set<String>?
    @ObservationIgnored private var patchState = TimelineMessageMapper.PatchState()
    @ObservationIgnored private var pendingPatches: [TimelineMessageMapper.ItemPatch] = []
    private(set) var isLoading = true
    private(set) var isLoadingMore = false
    private(set) var hasReachedStart = false
    private(set) var hasReachedEnd = true
    var firstUnreadMessageId: String?
    @ObservationIgnored var publishLive: ((LiveMessage, Data?) -> Void)?
    /// A member's identity is no longer the one accepted before, or is again.
    @ObservationIgnored var onIdentityChange: (() -> Void)?
    /// The user accepted this identity key.
    @ObservationIgnored var onIdentityAccepted: ((_ user: String, _ key: String) -> Void)?
    @ObservationIgnored private var identityStretch = UUID()
    @ObservationIgnored private var identityRetry: Task<Void, Never>?
    @ObservationIgnored private var liveRows = LiveRows()
    @ObservationIgnored private var liveExpiry: Task<Void, Never>?
    @ObservationIgnored private var liveShowing: Task<Void, Never>?
    @ObservationIgnored private var liveShown = ContinuousClock.now - .seconds(1)
    /// False if another timeline of this room already published this local echo.
    @ObservationIgnored var claimEcho: ((_ transaction: String) -> Bool)?

    private var liveTyping: [String: TypingUser] = [:]
    @ObservationIgnored private var typingExpiry: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingLiveEvents = Set<String>()
    @ObservationIgnored private var liveGeneration = 0
    var typingUsers: [TypingUser] {
        guard !liveTyping.isEmpty else { return syncedTypingUsers }
        let known = Set(syncedTypingUsers.map(\.id))
        return syncedTypingUsers + liveTyping.values.filter { !known.contains($0.id) }.sorted { $0.id < $1.id }
    }

    func clearLiveHints() {
        liveExpiry?.cancel()
        liveExpiry = nil
        liveShowing?.cancel()
        liveShowing = nil
        // Undone first: afterwards nothing knows what Matrix had there.
        let durable = liveRows.matrix(from: messages)
        liveRows.removeAll()
        show(durable)
        liveGeneration &+= 1
        for task in typingExpiry.values { task.cancel() }
        typingExpiry.removeAll()
        liveTyping.removeAll()
        pendingLiveEvents.removeAll()
    }

    nonisolated static let livePicturePrefix = "mxc://live.metrix.invalid/"

    func livePicture(_ url: String) -> Data? { liveRows.pictures[url] }

    /// Shows a message from the data channel until the event itself arrives.
    func receiveLiveMessage(_ message: LiveMessage, picture: Data, from sender: String, moderates: Bool = false) {
        guard trackingLiveTimeline || threadRootEventId != nil, !isSuspended, sdkTimeline != nil,
              message.kind.isChange || message.withdrawn == true || message.thread == threadRootEventId else { return }
        if message.withdrawn == true {
            if liveRows.withdraw(message.body, from: sender) { showLiveRows() }
            return
        }
        let durable = liveRows.matrix(from: messages)
        // Other threads' changes come here too.
        if message.kind.isChange, threadRootEventId != nil, !durable.contains(where: { $0.eventID == message.target }) { return }
        guard liveRows.add(message, picture: picture, from: sender, moderates: moderates, after: durable) else { return }
        if !message.kind.isChange {
            liveTyping[sender] = nil
            typingExpiry.removeValue(forKey: sender)?.cancel()
        }
        showLiveRowsSoon()
        guard liveExpiry == nil else { return }
        liveExpiry = Task { [weak self] in
            // Not held while asleep: a closed thread must be able to go.
            while self?.liveRows.isEmpty == false {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                if self.liveRows.expire() { self.showLiveRows() }
            }
            self?.liveExpiry = nil
        }
    }

    private func showLiveRows() {
        liveShown = .now
        show(liveRows.merge(into: liveRows.matrix(from: messages)))
    }

    /// At once, or together with others that come within a moment: every
    /// member's receipt for one message arrives at about the same time.
    private func showLiveRowsSoon() {
        guard liveShowing == nil else { return }
        guard liveShown.duration(to: .now) < .milliseconds(100) else { return showLiveRows() }
        liveShowing = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.liveShowing = nil
            self.showLiveRows()
        }
    }

    private func show(_ rows: [TimelineMessage]) {
        guard rows != messages else { return }
        let isSameOrder = rows.count == messages.count && zip(rows, messages).allSatisfy { $0.id == $1.id }
        lastChangedMessageIDs = isSameOrder ? Set(zip(rows, messages).filter { $0 != $1 }.map(\.0.id)) : nil
        messages = rows
        messagesVersion &+= 1
    }

    func receiveLiveHint(_ packet: ChatPacket) async {
        guard trackingLiveTimeline, !isSuspended, let sdkTimeline else { return }
        let sender = packet.sender
        typingExpiry.removeValue(forKey: sender)?.cancel()
        liveTyping[sender] = nil
        if packet.typing == true {
            liveTyping[sender] = TypingUser(id: sender, displayName: sender)
            typingExpiry[sender] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                self?.liveTyping[sender] = nil
                self?.typingExpiry[sender] = nil
            }
        }
        // Event hints carry IDs only. Warm the SDK event cache,
        // including decryption, and let native sync own order, relations and receipts.
        guard let id = packet.event, pendingLiveEvents.count < 6,
              !messages.suffix(64).contains(where: { $0.eventID == id }),
              pendingLiveEvents.insert(id).inserted else { return }
        let generation = liveGeneration
        defer { if generation == liveGeneration { pendingLiveEvents.remove(id) } }
        guard let event = try? await room.loadOrFetchEvent(eventId: id),
              generation == liveGeneration, event.senderId() == sender, event.eventId() == id,
              abs(Date.now.timeIntervalSince1970 - Double(event.timestamp()) / 1000) < 30,
              self.sdkTimeline === sdkTimeline, trackingLiveTimeline, !isSuspended,
              !messages.contains(where: { $0.eventID == id }),
              let item = try? await sdkTimeline.getEventTimelineItemByEventId(eventId: id),
              generation == liveGeneration, self.sdkTimeline === sdkTimeline,
              case .msgLike(let content) = item.content, content.threadRoot == nil,
              case .message = content.kind, !item.isOwn, item.sender == sender,
              let row = messageMapper.mapEventItem(item, uniqueId: id), row.eventID == id,
              !messages.contains(where: { $0.eventID == id }) else { return }
        // A temporary row only. The next SDK projection replaces it atomically.
        messages = liveRows.merge(into: liveRows.matrix(from: messages) + [row])
        lastChangedMessageIDs = nil
        messagesVersion &+= 1
    }

    private(set) var syncedTypingUsers: [TypingUser] = []
    private(set) var timelineFocus: TimelineFocusState = .live

    let room: Room

    /// Shows pictures, videos, files and recordings only. Set before loading.
    @ObservationIgnored var mediaOnly = false

    /// The thread this is a timeline of, for events the SDK does not place.
    @ObservationIgnored private(set) var threadRootEventId: String?
    private let roomId: String
    /// A human-readable label for this room used in activity log entries.
    /// Prefers the canonical alias (e.g. ``"#design:matrix.org"``) over the
    /// display name, falling back to the room ID.
    private let roomLabel: String
    private let currentUserId: String?
    @ObservationIgnored private var unreadBoundary: UnreadBoundary
    private weak var activityLog: ActivityLog?
    /// The SDK timeline, exposed for use by ``MatrixService/pinnedMessages(roomId:)``.
    private(set) var sdkTimeline: Timeline?
    private var timelineItems: [TimelineItem] = []
    private var bridgeDelivery = BridgeDeliveryStatus()
    @ObservationIgnored private var retryExpiry: Task<Void, Never>?
    @ObservationIgnored private var scheduledExpiry: Int64?
    /// Pre-extracted event/transaction IDs for each item in ``timelineItems``,
    /// maintained in parallel during ``applyDiffs``. Used to avoid FFI calls
    /// during incremental cache lookups in the mapper.  `nil` entries
    /// represent non-event items (e.g. date dividers) that have no ID.
    private var timelineItemIDs: [String?] = []
    @ObservationIgnored private var repeatedEvents = RepeatedEvents()
    @ObservationIgnored private var hasRepeats = false
    private enum Repair { case none, loading, emptied }
    /// Whether the room's store was emptied and nothing has come since.
    @ObservationIgnored private var repair = Repair.none
    @ObservationIgnored private var lastDiffs = ContinuousClock.now
    /// How often the room was loaded again for that.
    @ObservationIgnored private(set) var repairs = 0
    @ObservationIgnored private var repairTask: Task<Void, Never>?
    private var observationTask: Task<Void, Never>?
    private var paginationTask: Task<Void, Never>?
    private var typingTask: Task<Void, Never>?
    private let messageMapper: TimelineMessageMapper
    private let errorReporter: ErrorReporter
    @ObservationIgnored private var trackingLiveTimeline = false
    private var isSendingFullyReadReceipt = false
    private var pendingFullyReadEventID: String?
    private var fetchedReplyEventIds: Set<String> = []
    private var replyFetchFailures: [String: Int] = [:]
    /// Set to `true` when backward pagination hits a permanent error (e.g.
    /// corrupted event cache). Prevents the auto-pagination loop from
    /// retrying indefinitely.
    private var paginationPermanentlyFailed = false

    /// Tracks which indices in ``timelineItems`` were modified by the latest
    /// batch of diffs. `nil` means a full remap is required (e.g. after a
    /// reset or clear). An empty set means nothing changed.
    private var pendingChangedIndices: IndexSet?

    /// Monotonically increasing counter used to discard stale results from
    /// background mapping tasks that were superseded by a newer rebuild.
    private var rebuildGeneration: UInt = 0

    /// Continuation that is resumed once the first batch of timeline diffs has
    /// been received and applied.  Both the pagination-status observer (live
    /// timelines) and ``focusOnEvent`` (focused timelines) await this before
    /// clearing ``isLoading`` so the view never transiently shows an empty state.
    private var initialDiffsContinuation: AsyncStream<Void>.Continuation?
    private var initialDiffsStream: AsyncStream<Void>?

    @ObservationIgnored private var timelineHandle: TaskHandle?
    @ObservationIgnored private var paginationHandle: TaskHandle?
    @ObservationIgnored private var typingHandle: TaskHandle?
    @ObservationIgnored private var identityHandle: TaskHandle?

    /// Bumped by every suspension and teardown. A setup that was awaiting the
    /// SDK when that happened finds the number changed on return and stops,
    /// instead of installing handles and tasks on a timeline that is meant to
    /// be idle — which left a live subscription, and the SDK timeline it kept
    /// alive, behind on every quick room switch.
    @ObservationIgnored private var setupGeneration = 0
    @ObservationIgnored private var focusRequest = 0
    @ObservationIgnored private var openingTimeline: Task<Void, Never>?

    /// Fetches of quoted events still in flight, cancelled with the timeline.
    @ObservationIgnored private var replyFetchTask: Task<Void, Never>?

    /// Members whose encryption identity changed since this account last
    /// trusted it, until the user acknowledges each.
    private(set) var identityChanges: [IdentityChange] = []

    /// The account's encryption, for pinning identities. `nil` in previews
    /// and tests.
    private let encryption: Encryption?

    /// Creates a new view model for the given room.
    ///
    /// - Parameters:
    ///   - room: The Matrix Rust SDK `Room` object.
    ///   - currentUserId: The Matrix user ID of the signed-in user, used for highlight detection.
    ///   - unreadCount: The number of unread messages, used to position the "New" divider.
    ///   - notificationKeywords: User-defined keywords that trigger message highlighting.
    init(
        room: Room,
        currentUserId: String?,
        unreadCount: Int = 0,
        notificationKeywords: [String] = [],
        errorReporter: ErrorReporter,
        activityLog: ActivityLog? = nil,
        encryption: Encryption? = nil,
        allowsColdLiveSubmission: Bool = false
    ) {
        self.room = room
        self.allowsColdLiveSubmission = allowsColdLiveSubmission
        self.encryption = encryption
        self.roomId = room.id()
        self.roomLabel = room.canonicalAlias() ?? room.displayName() ?? room.id()
        self.currentUserId = currentUserId
        self.unreadBoundary = UnreadBoundary(count: unreadCount)
        self.messageMapper = TimelineMessageMapper(
            currentUserId: currentUserId,
            notificationKeywords: notificationKeywords
        )
        self.errorReporter = errorReporter
        self.activityLog = activityLog
    }

    isolated deinit {
        repairTask?.cancel()
        retryExpiry?.cancel()
        openingTimeline?.cancel()
        observationTask?.cancel()
        paginationTask?.cancel()
        typingTask?.cancel()
        replyFetchTask?.cancel()
    }

    // MARK: - Public

    func loadTimeline() async {
        // A cold open may coincide with prewarming the same conversation.
        // Join its setup instead of installing two listeners on the same VM.
        if let openingTimeline {
            await openingTimeline.value
            return
        }
        guard sdkTimeline == nil else { return }
        let generation = setupGeneration
        let opening = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.openLiveTimeline()
        }
        openingTimeline = opening
        await opening.value
        if generation == setupGeneration { openingTimeline = nil }
    }

    private func openLiveTimeline() async {
        if isSuspended {
            await resumeLiveTimeline()
            return
        }
        guard sdkTimeline == nil else { return }

        isLoading = messages.isEmpty
        let generation = setupGeneration
        do {
            try await setupTimeline(focus: .live(hideThreadedEvents: true))
            guard generation == setupGeneration else { return }
            timelineFocus = .live
            hasReachedEnd = true
            observeTypingNotifications()
        } catch is CancellationError {
            if generation == setupGeneration { isLoading = false }
        } catch {
            guard generation == setupGeneration else { return }
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to load timeline in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            #if os(iOS)
            if !NetworkErrorClassifier.isOfflineShaped(error) {
                errorReporter.report(.messageLoadFailed(error.localizedDescription))
            }
            #else
            errorReporter.report(.messageLoadFailed(error.localizedDescription))
            #endif
            isLoading = false
        }
    }

    public func loadThreadTimeline(rootEventId: String) async {
        if let openingTimeline {
            await openingTimeline.value
            return
        }
        guard sdkTimeline == nil else { return }
        threadRootEventId = rootEventId

        let generation = setupGeneration
        let opening = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.openThreadTimeline(rootEventId: rootEventId)
        }
        openingTimeline = opening
        await opening.value
        if generation == setupGeneration { openingTimeline = nil }
    }

    private func openThreadTimeline(rootEventId: String, prepared: Timeline? = nil) async {
        isLoading = messages.isEmpty
        do {
            try await setupTimeline(focus: .thread(rootEventId: rootEventId), prepared: prepared)
            let generation = setupGeneration
            timelineFocus = .live
            hasReachedEnd = true

            // Thread timelines don't deliver initial diffs automatically —
            // we must paginate to fetch the thread content from the server.
            guard let sdkTimeline else {
                isLoading = false
                return
            }
            // The first page counts as loading more, so scrolling up meanwhile
            // does not ask for the same page again.
            isLoadingMore = true
            defer { if generation == setupGeneration { isLoadingMore = false } }
            let hitStart = try await sdkTimeline.paginateBackwards(numEvents: 100)
            // Another timeline took over while this one loaded: it is not this one's to finish.
            guard generation == setupGeneration else { return }
            hasReachedStart = hitStart

            // Wait for the diff observer to process the paginated items,
            // then rebuild messages and clear the loading flag.
            await waitForInitialDiffs()
            guard generation == setupGeneration else { return }
            await rebuildMessages()
            isLoading = false
        } catch is CancellationError {
            isLoading = false
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to load thread timeline in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            errorReporter.report(.messageLoadFailed(error.localizedDescription))
            isLoading = false
        }
    }

    @ObservationIgnored private var backPaginationGeneration: Int?
    private(set) var historyPageVersion: UInt = 0

    func loadMoreHistory() async {
        await paginateHistory(silent: false)
    }

    func prefetchMoreHistory() async {
        await paginateHistory(silent: true)
    }

    private func paginateHistory(silent: Bool) async {
        guard let sdkTimeline, !isSuspended, !isLoadingMore, !hasReachedStart,
              (!silent || !paginationPermanentlyFailed),
              backPaginationGeneration != setupGeneration else { return }
        // A live timeline reports its own progress; a thread or one focused
        // on an event does not.
        let reportsStatus = paginationHandle != nil
        let generation = setupGeneration
        backPaginationGeneration = generation
        if !reportsStatus { isLoadingMore = true }
        defer {
            if backPaginationGeneration == generation { backPaginationGeneration = nil }
            if !reportsStatus, generation == setupGeneration { isLoadingMore = false }
        }
        do {
            let hitStart = try await sdkTimeline.paginateBackwards(numEvents: 50)
            guard generation == setupGeneration else { return }
            paginationPermanentlyFailed = false
            historyPageVersion &+= 1
            if hitStart || !reportsStatus { hasReachedStart = hitStart }
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to load earlier messages in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            // Not in a room opened since, and never interrupt active reading
            // on silent proactive prefetch.
            if !silent, generation == setupGeneration {
                errorReporter.report(.messageLoadFailed(error.localizedDescription))
            }
        }
    }

    @ObservationIgnored private var isLoadingFuture = false

    func loadMoreFuture() async {
        guard let sdkTimeline, !hasReachedEnd, !isLoadingFuture else { return }
        let generation = setupGeneration
        isLoadingFuture = true
        defer { if generation == setupGeneration { isLoadingFuture = false } }
        do {
            let hitEnd = try await sdkTimeline.paginateForwards(numEvents: 40)
            // Still focused on the event: this timeline gets no new messages.
            // The view returns to the live one once the user is at its end.
            if hitEnd, generation == setupGeneration { hasReachedEnd = true }
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to load newer messages in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
        }
    }

    private(set) var acknowledgedFullyReadEventID: String?

    func sendFullyReadReceipt(upTo eventId: String) async {
        guard sdkTimeline != nil, eventId.hasPrefix("$") else { return }
        // The view advances monotonically. Keep the newest marker if another
        // request is in flight; concurrent receipt requests are rejected.
        pendingFullyReadEventID = eventId
        guard !isSendingFullyReadReceipt else { return }
        isSendingFullyReadReceipt = true
        defer { isSendingFullyReadReceipt = false }
        while let next = pendingFullyReadEventID, let timeline = sdkTimeline {
            guard !UserDefaults.standard.bool(forKey: "safety.manualRead") else {
                pendingFullyReadEventID = nil
                break
            }
            pendingFullyReadEventID = nil
            do {
                try await timeline.sendReadReceipt(receiptType: .fullyRead, eventId: next)
                acknowledgedFullyReadEventID = next
            } catch {
                activityLog?.log(
                    category: .timeline, severity: .error, source: "TimelineViewModel",
                    summary: "Failed to send fully-read receipt in \(roomLabel)",
                    detail: error.localizedDescription, roomId: roomId
                )
                // Kept for the next scroll or the next time the room is opened.
                if pendingFullyReadEventID == nil { pendingFullyReadEventID = next }
                break
            }
        }
    }

    func focusOnEvent(eventId: String) async {
        let generation = setupGeneration
        // Asked for twice, the later one counts, whichever answers first.
        focusRequest &+= 1
        let asked = focusRequest
        isLoading = true
        let focus = TimelineFocus.event(
            eventId: eventId, numContextEvents: 50,
            // A direct jump may target a threaded reply hidden in the live room.
            threadMode: .automatic(hideThreadedEvents: false)
        )
        var swapped = false
        do {
            let prepared = try await prepareTimeline(focus: focus)
            guard asked == focusRequest, generation == setupGeneration else { return }
            guard !Task.isCancelled, !isSuspended else { isLoading = false; return }
            teardownTimeline(preserveMessages: true)
            isLoading = true
            swapped = true
            try await setupTimeline(focus: focus, prepared: prepared)
            timelineFocus = .focusedOnEvent(eventId)
            hasReachedEnd = false
        } catch {
            guard asked == focusRequest else { return }
            if swapped {
                // The live one is gone already: open it again.
                guard !(error is CancellationError) else { isLoading = false; return }
                errorReporter.report(.messageLoadFailed(error.localizedDescription))
                await returnToLive()
                return
            }
            guard generation == setupGeneration else { return }
            isLoading = false
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            errorReporter.report(.messageLoadFailed(error.localizedDescription))
            return
        }

        // Wait for the diff observer to deliver initial content so
        // `timelineItems` is populated before we clear the loading flag.
        // Focused timelines don't use the pagination-status observer,
        // so this is the only gate that prevents an empty flash.
        let focusedGeneration = setupGeneration
        await waitForInitialDiffs()
        guard focusedGeneration == setupGeneration else { return }
        await rebuildMessages()
        guard focusedGeneration == setupGeneration else { return }
        isLoading = false
    }

    func returnToLive() async {
        guard !isSuspended, timelineFocus != .live || sdkTimeline == nil else { return }
        let generation = setupGeneration
        focusRequest &+= 1
        let request = focusRequest
        let focus = TimelineFocus.live(hideThreadedEvents: true)
        isLoading = true

        do {
            let prepared = try await prepareTimeline(focus: focus)
            guard request == focusRequest, generation == setupGeneration, !isSuspended else { return }
            try Task.checkCancellation()
            teardownTimeline(preserveMessages: true)
            isLoading = true
            try await setupTimeline(focus: focus, prepared: prepared)
            timelineFocus = .live
            hasReachedEnd = true
            observeTypingNotifications()
            let liveGeneration = setupGeneration
            await waitForInitialDiffs(timeout: .seconds(5))
            guard liveGeneration == setupGeneration, !Task.isCancelled, !isSuspended else { return }
            await rebuildMessages()
            guard liveGeneration == setupGeneration, !Task.isCancelled, !isSuspended else { return }
            if !messages.isEmpty { isLoading = false }
        } catch {
            guard request == focusRequest, !isSuspended else { return }
            isLoading = false
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to return to live timeline in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            errorReporter.report(.messageLoadFailed("Couldn’t load the latest messages. Try again."))
        }
    }

    private func prepareTimeline(focus: TimelineFocus) async throws -> Timeline {
        let config = TimelineConfiguration(
            focus: focus,
            filter: mediaOnly ? .onlyMessage(types: [.image, .video, .file, .audio]) : .all,
            internalIdPrefix: nil, dateDividerMode: .daily,
            trackReadReceipts: .allEvents, reportUtds: false
        )
        let (results, continuation) = AsyncStream<Result<Timeline, Error>>.makeStream()
        let request = Task { @MainActor [room] in
            do { continuation.yield(.success(try await room.timelineWithConfiguration(configuration: config))) }
            catch { continuation.yield(.failure(error)) }
            continuation.finish()
        }
        let timeout = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            continuation.yield(.failure(URLError(.timedOut)))
            continuation.finish()
        }
        defer { request.cancel(); timeout.cancel(); continuation.finish() }
        var iterator = results.makeAsyncIterator()
        guard let result = await iterator.next() else { throw CancellationError() }
        return try result.get()
    }

    private let allowsColdLiveSubmission: Bool

    private func timelineForSubmission() async -> Timeline? {
        guard !Task.isCancelled else { return nil }
        let generation = setupGeneration
        if sdkTimeline == nil {
            if let openingTimeline {
                await openingTimeline.value
            } else if !isSuspended, pendingSetups == 0 {
                if let threadRootEventId {
                    await loadThreadTimeline(rootEventId: threadRootEventId)
                } else if allowsColdLiveSubmission {
                    await loadTimeline()
                }
            }
        }
        guard !Task.isCancelled, generation == setupGeneration, !isSuspended else { return nil }
        return sdkTimeline
    }

    private static let notLoadedReason = "The conversation has not loaded yet. Try again in a moment."

    @discardableResult
    func send(text: String, inReplyTo eventId: String? = nil, mentionedUserIds: [String] = []) async -> Bool {
        await send(text: text, inReplyTo: eventId, mentionedUserIds: mentionedUserIds, reportsErrors: true)
    }

    @discardableResult
    func send(text: String, inReplyTo eventId: String? = nil, mentionedUserIds: [String] = [], reportsErrors: Bool, onFailure: ((String) -> Void)? = nil) async -> Bool {
        guard let sdkTimeline = await timelineForSubmission() else {
            onFailure?(Self.notLoadedReason)
            if reportsErrors { errorReporter.report(.messageSendFailed(Self.notLoadedReason)) }
            return false
        }
        // The spec recommends always including m.mentions on every event, even
        // when empty, to prevent legacy push rules (e.g. .m.rule.contains_display_name)
        // from triggering unintentional notifications.
        switch await SlashCommand.run(text, in: room, mentions: mentionedUserIds) {
        case .notACommand: break
        case .done: return true
        case .failed(let reason):
            onFailure?(reason)
            if reportsErrors { errorReporter.report(.messageSendFailed(reason)) }
            return false
        }
        // A plain @room in pasted text must not trigger a room-wide alert.
        let broadcast = text.hasPrefix("/notifyroom ") || text == "/notifyroom"
        let body: String
        if broadcast {
            let argument = SlashCommand.split(text).argument
            guard !argument.isEmpty, let levels = try? await room.getPowerLevels(),
                  levels.canOwnUserTriggerRoomNotification(), !Task.isCancelled else {
                let reason = "Use /notifyroom followed by a message in a room where you can notify everyone."
                onFailure?(reason)
                if reportsErrors { errorReporter.report(.messageSendFailed(reason)) }
                return false
            }
            body = "@room " + argument
        } else {
            body = text
        }
        let msg = SlashCommand.content(for: body)
            .withMentions(mentions: Mentions(userIds: mentionedUserIds, room: broadcast))
        do {
            if let eventId {
                try await sdkTimeline.sendReply(msg: msg, eventId: eventId)
            } else {
                _ = try await sdkTimeline.send(msg: msg)
            }
            return true
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to send message in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            onFailure?(error.localizedDescription)
            if reportsErrors { errorReporter.report(.messageSendFailed(error.localizedDescription)) }
            return false
        }
    }

    @discardableResult
    func edit(messageId: String, newText: String, mentionedUserIds: [String] = []) async -> Bool {
        guard !SlashCommand.actsOnRoom(newText) else {
            errorReporter.report(.messageSendFailed("A command cannot replace a message. Send it as a new one."))
            return false
        }
        guard let sdkTimeline = await timelineForSubmission() else {
            errorReporter.report(.editFailed(Self.notLoadedReason))
            return false
        }
        let itemId = eventOrTransactionId(from: messageId)
        let content = messageEventContentFromMarkdown(md: newText)
            .withMentions(mentions: Mentions(userIds: mentionedUserIds, room: false))
        let editedContent = EditedContent.roomMessage(content: content)
        do {
            let before = messages.last { $0.id == messageId || $0.eventID == messageId }
            if let before, before.eventID.hasPrefix("$") { liveEdits[before.eventID] = (before.body, .now) }
            try await sdkTimeline.edit(eventOrTransactionId: itemId, newContent: editedContent)
            return true
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to edit message in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            liveEdits[messages.last { $0.id == messageId || $0.eventID == messageId }?.eventID ?? messageId] = nil
            errorReporter.report(.editFailed(error.localizedDescription))
            return false
        }
    }

    func toggleReaction(messageId: String, key: String) async {
        guard let sdkTimeline else {
            errorReporter.report(.messageSendFailed("Timeline is temporarily unavailable. Try again shortly."))
            return
        }
        let itemId = eventOrTransactionId(from: messageId)
        do {
            let before = messages.last { $0.id == messageId || $0.eventID == messageId }
            let isAdded = try await sdkTimeline.toggleReaction(itemId: itemId, key: key)
            publishChange(.reaction, to: before?.eventID) {
                $0.values = [key]
                $0.isRemoved = !isAdded
            }
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to toggle reaction in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            errorReporter.report(.reactionFailed(error.localizedDescription))
        }
    }

    func redact(messageId: String, reason: String? = nil) async {
        guard let sdkTimeline else {
            errorReporter.report(.messageSendFailed("Timeline is temporarily unavailable. Try again shortly."))
            return
        }
        let itemId = eventOrTransactionId(from: messageId)
        do {
            let target = messages.last { $0.id == messageId || $0.eventID == messageId }?.eventID
            try await sdkTimeline.redactEvent(eventOrTransactionId: itemId, reason: reason)
            publishChange(.redaction, to: target)
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to delete message in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            errorReporter.report(.redactFailed(error.localizedDescription))
        }
    }

    // MARK: - Live copies

    /// The text of each message being edited, until the new one shows here.
    @ObservationIgnored private var liveEdits: [String: (old: String, asked: ContinuousClock.Instant)] = [:]
    @ObservationIgnored private var publishedEchoes = Set<String>()

    func publishChange(_ kind: LiveMessage.Kind, to event: String?, _ fill: (inout LiveMessage) -> Void = { _ in }) {
        guard let event, event.hasPrefix("$") else { return }
        var message = LiveMessage(kind: kind, target: event)
        fill(&message)
        publishLive?(message, nil)
    }

    /// Publishes what this device has just sent, from the row it made of it:
    /// commands, formatting and mentions have been applied by then.
    private func publishEchoes(_ rows: [TimelineMessage]) {
        guard publishLive != nil else { return }
        for (event, (old, asked)) in liveEdits {
            // It may have changed nothing, and must not claim a later change.
            guard asked.duration(to: .now) < .seconds(30) else { liveEdits[event] = nil; continue }
            guard let row = rows.last(where: { $0.eventID == event }) else { continue }
            guard row.body != old || row.kind == .redacted else { continue }
            liveEdits[event] = nil
            guard row.kind != .redacted else { continue }
            publishChange(.edit, to: event) {
                $0.body = row.body
                $0.formattedBody = row.formattedBody
            }
        }
        for row in rows.suffix(12) where row.isOutgoing && !row.eventID.hasPrefix("$") && row.sendState == .notSentYet {
            // One left over from an earlier session is not news.
            guard abs(row.timestamp.timeIntervalSinceNow) < 10, let message = Self.liveCopy(row, thread: threadRootEventId ?? row.threadRootEventID),
                  publishedEchoes.insert(row.eventID).inserted, claimEcho?(row.eventID) ?? true else { continue }
            publishLive?(message, nil)
        }
    }

    /// Nil for pictures and sound, which are published with their data.
    static func liveCopy(_ row: TimelineMessage, thread: String?) -> LiveMessage? {
        var message = LiveMessage(body: row.body, formattedBody: row.formattedBody, thread: thread)
        if let reply = row.replyDetail?.eventID, reply.hasPrefix("$"), reply != thread { message.replyTo = reply }
        switch row.kind {
        case .text: message.kind = .text
        case .emote: message.kind = .emote
        case .notice: message.kind = .notice
        case .video, .file:
            guard let info = row.mediaInfo else { return nil }
            message.kind = row.kind == .video ? .video : .file
            message.body = info.caption ?? ""
            message.media = .init(name: info.filename, mimetype: info.mimetype, width: info.width, height: info.height,
                                  size: info.size, duration: info.duration)
        case .location:
            guard let location = row.location else { return nil }
            message.kind = .location
            message.body = location.description ?? ""
            message.geoURI = location.geoURI
        case .poll:
            guard let poll = row.poll else { return nil }
            message.kind = .poll
            message.body = poll.question
            message.poll = .init(answers: poll.answers.map { .init(id: $0.id, text: $0.text) },
                                 maxSelections: poll.maxSelections, isDisclosed: poll.isDisclosed)
        default: return nil
        }
        return message
    }

    private func publishSound(_ url: URL, name: String, mimetype: String?, duration: TimeInterval, waveform: [UInt16]?,
                              caption: String?, replyTo: String?) {
        guard publishLive != nil, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= LiveMessage.maximumPicture, let data = try? Data(contentsOf: url) else { return }
        publishLive?(LiveMessage(kind: .audio, body: caption ?? "", replyTo: replyTo, thread: threadRootEventId, media: .init(
            name: name, mimetype: mimetype, size: UInt64(size), duration: duration, isVoice: waveform != nil, waveform: waveform)), data)
    }

    private var uploadProgressByTransaction: [String: Double] = [:]

    func updateUploadProgress(transactionId: String, progress: Double?) {
        uploadProgressByTransaction[transactionId] = progress
        // The mapper uses the transaction ID as eventID until the server echo.
        guard let index = messages.lastIndex(where: { $0.eventID == transactionId }),
              messages[index].uploadProgress != progress else { return }
        lastChangedMessageIDs = [messages[index].id]
        messages[index].uploadProgress = progress
        messagesVersion &+= 1
    }

    // MARK: - Failed Sends

    /// The SDK send handle for a local echo, or `nil` for anything already on
    /// the server.
    ///
    /// A failed send has no event ID — only a transaction ID — so the SDK's
    /// lookup by event ID cannot reach it. The retained `timelineItems` can.
    private func sendHandle(for messageId: String) -> SendHandle? {
        guard let item = timelineItems.first(where: { Self.extractItemID($0) == messageId }),
              let event = item.asEvent()
        else { return nil }
        return event.lazyProvider.getSendHandle()
    }

    private static var retryNow: Int64 { Int64(Date.now.timeIntervalSince1970 * 1000) }

    private func refreshBridgeStatus(_ target: String) {
        guard let index = messages.firstIndex(where: { $0.eventID == target }),
              let update = bridgeDelivery.latest[target] else { return }
        let status = bridgeDelivery.display(update, now: Self.retryNow)
        guard status != messages[index].bridgeStatus else { return }
        lastChangedMessageIDs = [messages[index].id]
        liveRows.note(target) { $0.bridgeStatus = status }
        messages[index].bridgeStatus = status
        messagesVersion &+= 1
    }

    private func scheduleRetryExpiry() {
        let now = Self.retryNow
        let next = bridgeDelivery.latest.values.compactMap(\.retryUntil).filter { $0 > now }.min()
        guard next != scheduledExpiry else { return }
        retryExpiry?.cancel()
        scheduledExpiry = next
        guard let next else { return }
        retryExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(next - now)) } catch { return }
            guard let self else { return }
            self.scheduledExpiry = nil
            for update in self.bridgeDelivery.latest.values where (update.retryUntil ?? .max) <= Self.retryNow {
                self.refreshBridgeStatus(update.target)
            }
            self.scheduleRetryExpiry()
        }
    }

    /// Asks the send queue to try a failed message again.
    ///
    /// The queue retries on its own once it can, so this is for the case where
    /// the user knows something changed — the network came back — and would
    /// rather not wait for the queue to notice.
    func retrySend(messageId: String) async {
        if let message = messages.first(where: { $0.id == messageId || $0.eventID == messageId }),
           let status = message.bridgeStatus {
            guard case .failedRetriable = status, message.kind == .text,
                  message.isOutgoing else { return }
            let target = message.eventID
            guard let update = bridgeDelivery.beginRetry(target, now: Self.retryNow) else {
                refreshBridgeStatus(target)
                return
            }
            refreshBridgeStatus(target)
            let sent: Bool
            if update.usesAppleRetry {
                do {
                    // A fresh annotation, never a toggle (which could remove a prior retry).
                    try await room.sendRaw(eventType: "m.reaction", content: update.reactionContent())
                    sent = true
                } catch {
                    sent = false
                    errorReporter.report(.messageSendFailed("Could not request a bridge retry."))
                }
            } else {
                sent = await send(text: message.body, inReplyTo: message.replyDetail?.eventID
                    ?? (message.threadRootEventID == nil ? nil : message.eventID))
            }
            bridgeDelivery.finishRetry(update, sent: sent)
            refreshBridgeStatus(target)
            return
        }
        guard let handle = sendHandle(for: messageId) else {
            activityLog?.log(
                category: .timeline, severity: .warning, source: "TimelineViewModel",
                summary: "No send handle for the message to retry in \(roomLabel)",
                roomId: roomId
            )
            errorReporter.report(.messageSendFailed("Message is temporarily unavailable. Try again shortly."))
            return
        }
        do {
            room.enableSendQueue(enable: true)
            try await handle.tryResend()
            activityLog?.log(
                category: .timeline, severity: .info, source: "TimelineViewModel",
                summary: "Retrying a failed send in \(roomLabel)", roomId: roomId
            )
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Retry failed in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            errorReporter.report(.messageSendFailed(error.localizedDescription))
        }
    }

    /// Discards a message that has not reached the server.
    ///
    /// `abort()` reports `false` when the event turned out to have been sent
    /// after all — a race with the queue succeeding. Leaving the message in
    /// place is then correct: it is real, and removing it from view would hide
    /// something the recipient can see.
    func cancelSend(messageId: String) async {
        guard let handle = sendHandle(for: messageId) else {
            errorReporter.report(.messageSendFailed("Message is temporarily unavailable. Try again shortly."))
            return
        }
        do {
            let row = messages.first { $0.id == messageId }, body = row?.mediaInfo?.filename ?? row?.body
            let aborted = try await handle.abort()
            if aborted, let body, !body.isEmpty {
                var message = LiveMessage(body: body)
                message.withdrawn = true
                publishLive?(message, nil)
            }
            if !aborted { errorReporter.report(.messageSendFailed("This message has already been sent.")) }
            activityLog?.log(
                category: .timeline, severity: .info, source: "TimelineViewModel",
                summary: aborted
                    ? "Discarded an unsent message in \(roomLabel)"
                    : "Could not discard — the message had already been sent in \(roomLabel)",
                roomId: roomId
            )
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to discard an unsent message in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            errorReporter.report(.messageSendFailed(error.localizedDescription))
        }
    }

    func pin(eventId: String) async {
        guard let sdkTimeline else { return }
        do {
            _ = try await sdkTimeline.pinEvent(eventId: eventId)
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to pin message in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            errorReporter.report(.pinFailed(error.localizedDescription))
        }
    }

    func unpin(eventId: String) async {
        guard let sdkTimeline else { return }
        do {
            _ = try await sdkTimeline.unpinEvent(eventId: eventId)
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to unpin message in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            errorReporter.report(.pinFailed(error.localizedDescription))
        }
    }

    /// Sends a recording as a voice message rather than a plain audio attachment.
    ///
    /// Uses the SDK's `sendVoiceMessage`, which writes the
    /// [MSC3245](https://github.com/matrix-org/matrix-spec-proposals/pull/3245)
    /// markers and the waveform into the event. Receiving clients — Metrix
    /// included — use those to render a waveform instead of a filename.
    ///
    /// The file is deleted once the upload settles, as with other attachments.
    ///
    /// - Parameters:
    ///   - url: The local recording.
    ///   - duration: Length in seconds.
    ///   - waveform: Amplitudes on the Matrix 0–1024 scale.
    ///   - mimeType: MIME type matching the encoder that produced the file.
    ///   - inReplyTo: Event ID this replies to, if any.
    func sendVoiceMessage(
        url: URL,
        duration: TimeInterval,
        waveform: [UInt16],
        mimeType: String,
        inReplyTo: String? = nil
    ) async -> Bool {
        let filename = url.lastPathComponent
        guard let sdkTimeline = await timelineForSubmission() else {
            errorReporter.report(.attachmentSendFailed(filename: filename, reason: Self.notLoadedReason))
            return false
        }
        do {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let fileSize = UInt64((attributes?[.size] as? UInt64) ?? 0)

            let params = UploadParameters(
                source: .file(filename: url.path),
                caption: nil,
                formattedCaption: nil,
                mentions: nil,
                inReplyTo: inReplyTo
            )
            let handle = try sdkTimeline.sendVoiceMessage(
                params: params,
                audioInfo: AudioInfo(duration: duration, size: fileSize, mimetype: mimeType),
                // The SDK takes floats here even though the wire format is
                // integers on a 0–1024 scale, so hand it the same numbers.
                waveform: waveform.map(Float.init)
            )
            publishSound(url, name: url.lastPathComponent, mimetype: mimeType, duration: duration, waveform: waveform,
                         caption: nil, replyTo: inReplyTo)
            try await handle.join()
            // The recording is a plaintext file: gone once it is sent.
            try? FileManager.default.removeItem(at: url)
            return true
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to send voice message in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            errorReporter.report(.attachmentSendFailed(filename: filename, reason: error.readableDescription))
            // Kept for the compose bar, which offers to send it again.
            return false
        }
    }

    /// The image's size as it is shown: a camera stores a portrait photo as
    /// landscape pixels with an orientation that turns it a quarter, and
    /// readers lay the image out from the size the event announces.
    nonisolated static func displayedSize(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        // Orientations 5 to 8 include a quarter turn.
        return (5 ... 8).contains(orientation) ? (height, width) : (width, height)
    }

    private enum PreparedImage: Sendable {
        case ready(data: Data, width: UInt64, height: UInt64, hash: String)
        case notAnImage, locationKept
        case unreadable(String)
    }

    /// Reads a picture and takes its location out, off the main actor: a large
    /// photo holds the app up for as long as that takes.
    @concurrent
    private nonisolated static func prepareImage(at url: URL, encoded: Data?) async -> PreparedImage {
        let source = encoded.map { CGImageSourceCreateWithData($0 as CFData, nil) } ?? CGImageSourceCreateWithURL(url as CFURL, nil)
        guard let source, let bitmap = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return .notAnImage }
        let read: Data
        do { read = try encoded ?? Data(contentsOf: url) } catch { return .unreadable(error.localizedDescription) }
        guard let data = imageDataRemovingLocation(read) else { return .locationKept }
        let size = displayedSize(of: source) ?? (bitmap.width, bitmap.height)
        // The placeholder is drawn upright too, and from a small decode rather
        // than the full image.
        let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
        ] as CFDictionary) ?? bitmap
        // A file can claim any size; a negative one is no size.
        return .ready(data: data, width: UInt64(max(0, size.width)), height: UInt64(max(0, size.height)),
                      hash: blurHash(from: preview) ?? "000000")
    }

    @discardableResult
    // swiftlint:disable:next function_body_length
    func sendAttachment(url: URL, caption: String? = nil, inReplyTo: String? = nil) async -> Bool {
        let filename = url.stagedFileOriginalName
        // The SDK reads movies and audio from disk and names them after the
        // path, so those go out from a folder of their own, under the file's
        // own name. It lives until the upload below has finished.
        let uploadFolder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        // Both are plaintext. Once sent, neither is needed; until then the
        // staged copy stays with the composer, which offers it again or
        // deletes it.
        var isSent = false
        defer {
            if isSent {
                try? FileManager.default.removeItem(at: url)
            } else if !FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.moveItem(at: uploadFolder.appending(path: filename), to: url)
            }
            try? FileManager.default.removeItem(at: uploadFolder)
        }
        guard let sdkTimeline = await timelineForSubmission() else {
            errorReporter.report(.attachmentSendFailed(filename: filename, reason: Self.notLoadedReason))
            return false
        }
        let utType = UTType(filenameExtension: url.pathExtension) ?? .data
        let mime = utType.preferredMIMEType

        // Keep attachment captions as plain text.
        let formattedCaption: String? = nil

        do {
            let handle: SendAttachmentJoinHandle

            // Convert before the file fallback so failed conversions stay in the draft.
            let convert = utType == .webP || utType == .svg
            let encoded = convert ? try await UploadPNG.encode(url, maxSide: 2048) : nil
            try Task.checkCancellation()
            let image = utType.conforms(to: .image) || encoded != nil
                ? await Self.prepareImage(at: url, encoded: encoded) : .notAnImage
            try Task.checkCancellation()
            if convert, case .notAnImage = image { throw CocoaError(.fileReadCorruptFile) }
            if case .unreadable(let reason) = image {
                activityLog?.log(
                    category: .timeline, severity: .error, source: "TimelineViewModel",
                    summary: "Failed to read attachment \(filename) in \(roomLabel)",
                    detail: reason, roomId: roomId
                )
                errorReporter.report(.fileCopyFailed(filename: filename, reason: reason))
                return false
            }
            if case .locationKept = image {
                let reason = "Its location could not be removed, so it was not sent."
                activityLog?.log(
                    category: .timeline, severity: .error, source: "TimelineViewModel",
                    summary: "Refused to send \(filename) with its location in \(roomLabel)",
                    detail: reason, roomId: roomId
                )
                errorReporter.report(.attachmentSendFailed(filename: filename, reason: reason))
                return false
            }
            if case .ready(let data, let width, let height, let hash) = image {
                let imageName = convert ? (filename as NSString).deletingPathExtension + ".png" : filename
                let fileSize = UInt64(data.count)

                let params = UploadParameters(
                    source: .data(bytes: data, filename: imageName),
                    caption: caption,
                    formattedCaption: formattedCaption.map { .init(format: .html, body: $0) },
                    mentions: nil,
                    inReplyTo: inReplyTo
                )
                handle = try sdkTimeline.sendImage(
                    params: params,
                    thumbnailSource: nil,
                    imageInfo: ImageInfo(
                        height: height, width: width, mimetype: convert ? "image/png" : mime, size: fileSize,
                        thumbnailInfo: nil, thumbnailSource: nil, blurhash: hash, isAnimated: nil
                    )
                )
                // The same bytes Matrix uploads: location already removed.
                publishLive?(LiveMessage(kind: .image, body: caption ?? "", replyTo: inReplyTo, thread: threadRootEventId, media: .init(
                    name: imageName, mimetype: convert ? "image/png" : mime, width: width, height: height)), data)
            } else if utType.conforms(to: .movie) || utType.conforms(to: .video) {
                try FileManager.default.createDirectory(at: uploadFolder, withIntermediateDirectories: true)
                let videoURL = uploadFolder.appending(path: filename)
                if try await videoHasLocation(url) {
                    do {
                        try await exportVideoRemovingLocation(from: url, to: videoURL)
                    } catch {
                        let reason = "Its location could not be removed, so it was not sent."
                        activityLog?.log(
                            category: .timeline, severity: .error, source: "TimelineViewModel",
                            summary: "Refused to send \(filename) with its location in \(roomLabel)",
                            detail: error.localizedDescription, roomId: roomId
                        )
                        errorReporter.report(.attachmentSendFailed(filename: filename, reason: reason))
                        return false
                    }
                } else {
                    try FileManager.default.moveItem(at: url, to: videoURL)
                }
                let attrs = try? FileManager.default.attributesOfItem(atPath: videoURL.path)
                let fileSize = UInt64((attrs?[.size] as? UInt64) ?? 0)

                let asset = AVURLAsset(url: videoURL)
                guard fileSize > 0, let track = try await asset.loadTracks(withMediaType: .video).first else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let size = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let bounds = CGRect(origin: .zero, size: size).applying(transform)
                let duration = try await asset.load(.duration).seconds
                guard let videoWidth = UInt64(exactly: abs(bounds.width).rounded()), videoWidth > 0,
                      let videoHeight = UInt64(exactly: abs(bounds.height).rounded()), videoHeight > 0,
                      duration.isFinite, duration > 0 else { throw CocoaError(.fileReadCorruptFile) }

                let poster = await VideoPoster.make(from: videoURL)
                try Task.checkCancellation()
                let thumbnail = poster.map { ThumbnailInfo(height: $0.height, width: $0.width,
                                                           mimetype: "image/jpeg", size: UInt64($0.bytes.count)) }
                let posterHash = poster.flatMap { poster -> String? in
                    guard let source = CGImageSourceCreateWithData(poster.bytes as CFData, nil),
                          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                              kCGImageSourceCreateThumbnailFromImageAlways: true,
                              kCGImageSourceThumbnailMaxPixelSize: 32
                          ] as CFDictionary) else { return nil }
                    return blurHash(from: image)
                }

                let params = UploadParameters(
                    source: .file(filename: videoURL.path),
                    caption: caption,
                    formattedCaption: formattedCaption.map { .init(format: .html, body: $0) },
                    mentions: nil,
                    inReplyTo: inReplyTo
                )
                handle = try sdkTimeline.sendVideo(
                    params: params,
                    thumbnailSource: poster.map { .data(bytes: $0.bytes, filename: "poster.jpg") },
                    videoInfo: VideoInfo(
                        duration: duration, height: videoHeight, width: videoWidth,
                        mimetype: mime, size: fileSize,
                        thumbnailInfo: thumbnail, thumbnailSource: nil, blurhash: posterHash
                    )
                )
            } else if utType.conforms(to: .audio) {
                try FileManager.default.createDirectory(at: uploadFolder, withIntermediateDirectories: true)
                let audioURL = uploadFolder.appending(path: filename)
                try FileManager.default.moveItem(at: url, to: audioURL)
                let attrs = try? FileManager.default.attributesOfItem(atPath: audioURL.path)
                let fileSize = UInt64((attrs?[.size] as? UInt64) ?? 0)

                let asset = AVURLAsset(url: audioURL)
                let cmDuration = try? await asset.load(.duration)
                let duration = cmDuration.map { CMTimeGetSeconds($0) } ?? 0

                let params = UploadParameters(
                    source: .file(filename: audioURL.path),
                    caption: caption,
                    formattedCaption: formattedCaption.map { .init(format: .html, body: $0) },
                    mentions: nil,
                    inReplyTo: inReplyTo
                )
                handle = try sdkTimeline.sendAudio(
                    params: params,
                    audioInfo: AudioInfo(
                        duration: duration, size: fileSize, mimetype: mime
                    )
                )
                publishSound(audioURL, name: filename, mimetype: mime, duration: duration, waveform: nil,
                             caption: caption, replyTo: inReplyTo)
            } else {
                // From the file, as video and audio: a large one read into
                // memory would freeze the app, or end it.
                try FileManager.default.createDirectory(at: uploadFolder, withIntermediateDirectories: true)
                let fileURL = uploadFolder.appending(path: filename)
                try FileManager.default.moveItem(at: url, to: fileURL)
                let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
                let fileSize = UInt64((attrs?[.size] as? UInt64) ?? 0)
                let params = UploadParameters(
                    source: .file(filename: fileURL.path),
                    caption: caption,
                    formattedCaption: formattedCaption.map { .init(format: .html, body: $0) },
                    mentions: nil,
                    inReplyTo: inReplyTo
                )
                handle = try sdkTimeline.sendFile(
                    params: params,
                    fileInfo: FileInfo(
                        mimetype: mime, size: fileSize,
                        thumbnailInfo: nil, thumbnailSource: nil
                    )
                )
            }

            try await handle.join()
            isSent = true
            return true
        } catch {
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to send attachment \(filename) in \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            errorReporter.report(.attachmentSendFailed(filename: filename, reason: error.localizedDescription))
            return false
        }
    }

    // MARK: - Timeline Lifecycle

    /// Whether the timeline has been suspended to save resources while off-screen.
    ///
    /// When `true`, the timeline's observation tasks and SDK handles have been
    /// released but the cached ``messages`` array is preserved for instant display
    /// if the user returns to this room.
    private(set) var isSuspended = false
    /// Its last resume failed: it is to be opened again, unlike one put away.
    private(set) var needsResume = false
    @ObservationIgnored private var resumeFailures = 0
    /// Counts ``suspend()`` calls: a resume that fails after one was not
    /// wanted any more, and must not be tried again.
    @ObservationIgnored private var suspends = 0
    @ObservationIgnored private var resumeRetry: Task<Void, Never>?

    /// Suspends background timeline observation to save resources while off-screen.
    ///
    /// Cancels observation, pagination, and typing tasks and releases SDK handles,
    /// but preserves the current ``messages`` array so the view can display cached
    /// content immediately if the user returns. Call ``resume()`` to re-establish
    /// live timeline observation.
    @ObservationIgnored private var pendingSetups = 0

    /// Cancels an in-flight `openingTimeline` task before store suspension so
    /// the caller can boundedly drain it while preserving live resume on wake.
    func cancelOpeningForSuspension() -> Task<Void, Never>? {
        guard let opening = openingTimeline else { return nil }
        openingTimeline = nil
        opening.cancel()
        let keepLive = shouldBeLive && timelineFocus == .live
        setupGeneration &+= 1
        isLoading = false
        if keepLive {
            isSuspended = true
            needsResume = true
        }
        return opening
    }

    func suspend() {
        clearLiveHints()
        paginationPermanentlyFailed = false
        isLoading = false
        // Put away on purpose: a resume that failed tries no more.
        resumeRetry?.cancel()
        resumeRetry = nil
        needsResume = false
        suspends &+= 1
        // A resume queued on the main actor can still be waiting to start.
        if isSuspended, let openingTimeline {
            openingTimeline.cancel()
            self.openingTimeline = nil
            setupGeneration &+= 1
            return
        }
        guard !isSuspended, sdkTimeline != nil || openingTimeline != nil || pendingSetups > 0 else { return }
        openingTimeline?.cancel()
        openingTimeline = nil
        activityLog?.log(
            category: .timeline, severity: .info, source: "TimelineViewModel",
            summary: "Suspending timeline for \(roomLabel)",
            roomId: roomId
        )
        isSuspended = true

        observationTask?.cancel()
        observationTask = nil
        paginationTask?.cancel()
        paginationTask = nil
        typingTask?.cancel()
        typingTask = nil
        replyFetchTask?.cancel()
        replyFetchTask = nil
        timelineHandle = nil
        paginationHandle = nil
        typingHandle = nil
        identityHandle = nil
        identityRetry?.cancel()
        sdkTimeline = nil
        setupGeneration &+= 1
        // Keep the fully-read marker across a temporary store suspension.

        // Clear raw SDK items but keep the mapped messages for instant display.
        timelineItems = []
        timelineItemIDs = []
        patchState = .init()
        pendingPatches = []
        repair = .none
        repairTask?.cancel()
        repairTask = nil
        lastChangedMessageIDs = nil
        pendingChangedIndices = IndexSet()
        rebuildGeneration &+= 1
        initialDiffsContinuation?.finish()
        initialDiffsContinuation = nil
        initialDiffsStream = nil
        syncedTypingUsers = []
        // The next SDK timeline knows none of the quoted events, and the fetch
        // cancelled above may have left some it never asked for.
        fetchedReplyEventIds = []
        replyFetchFailures = [:]
        // Whoever was loading a page finds the generation changed and leaves these.
        isLoadingMore = false
        isLoadingFuture = false
    }

    /// Opens a thread again after the sync service was rebuilt, as ``resume()``
    /// does for a room. What it shows stays until the new one is there, and
    /// for good when that cannot be had.
    func reopenThread() async {
        guard let threadRootEventId, !isSuspended, sdkTimeline != nil, openingTimeline == nil else { return }
        let generation = setupGeneration
        guard let prepared = try? await prepareTimeline(focus: .thread(rootEventId: threadRootEventId)),
              generation == setupGeneration, !isSuspended, !Task.isCancelled else { return }
        teardownTimeline(preserveMessages: true)
        let current = setupGeneration
        let opening = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.openThreadTimeline(rootEventId: threadRootEventId, prepared: prepared)
        }
        openingTimeline = opening
        await opening.value
        if current == setupGeneration { openingTimeline = nil }
    }

    /// Resumes live timeline observation after a ``suspend()``.
    ///
    /// Re-creates the SDK timeline and re-subscribes to diffs, pagination status,
    /// and typing notifications. Unlike the initial ``loadTimeline()`` call, a
    /// resume does not show a loading spinner — the existing ``messages`` remain
    /// visible until fresh data arrives via the normal diff pipeline.
    func resume() async {
        guard isSuspended else { return }
        // A reconnect and a tap share the same in-flight SDK setup.
        await loadTimeline()
    }

    private func resumeLiveTimeline() async {
        paginationPermanentlyFailed = false
        guard isSuspended else { return }
        let label = roomLabel
        let resumeState = PerformanceSignposts.roomSwitch.beginInterval(
            PerformanceSignposts.RoomSwitchName.resume,
            "\(label)"
        )
        activityLog?.log(
            category: .timeline, severity: .info, source: "TimelineViewModel",
            summary: "Resuming timeline for \(roomLabel)",
            roomId: roomId
        )
        isSuspended = false
        // A speculative open may have been suspended before its first page.
        isLoading = messages.isEmpty
        let suspendsBefore = suspends

        do {
            try await setupTimeline(focus: .live(hideThreadedEvents: true))
            timelineFocus = .live
            hasReachedEnd = true
            observeTypingNotifications()
            needsResume = false
            resumeFailures = 0
            PerformanceSignposts.roomSwitch.endInterval(
                PerformanceSignposts.RoomSwitchName.resume,
                resumeState,
                "success"
            )
        } catch is CancellationError {
            PerformanceSignposts.roomSwitch.endInterval(
                PerformanceSignposts.RoomSwitchName.resume,
                resumeState,
                "suspended again"
            )
        } catch {
            PerformanceSignposts.roomSwitch.endInterval(
                PerformanceSignposts.RoomSwitchName.resume,
                resumeState,
                "failed"
            )
            activityLog?.log(
                category: .timeline, severity: .error, source: "TimelineViewModel",
                summary: "Failed to resume timeline for \(roomLabel)",
                detail: error.localizedDescription, roomId: roomId
            )
            // Put away meanwhile on purpose: stays so.
            guard suspends == suspendsBefore else { return }
            isLoading = false
            // Left suspended, so a later resume tries again: a conversation
            // whose timeline failed to open would otherwise never show a new
            // message until it was opened again. Tried again here too.
            isSuspended = true
            needsResume = true
            let attempt = resumeFailures
            resumeFailures += 1
            guard attempt < 5 else { return }
            resumeRetry?.cancel()
            resumeRetry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(min(30, 2 << attempt)))
                guard !Task.isCancelled, let self, self.needsResume else { return }
                await self.resume()
            }
        }
    }

    /// Opens the live timeline again from what the SDK has, for a person
    /// who pulls to refresh.
    func reload() async {
        if !isSuspended { suspend() }
        // Still opening for the first time: what it opens is the newest.
        guard isSuspended else { return }
        needsResume = true
        await resume()
    }

    /// Whether it should be showing its live timeline: open, or opening again
    /// after a resume that failed.
    var shouldBeLive: Bool { !isSuspended || needsResume }

    /// Tears down the current timeline: cancels observation tasks, releases SDK handles,
    /// and clears the in-memory timeline items. When `preserveMessages` is true, already
    /// loaded rows stay visible until the replacement timeline delivers its diffs.
    private func teardownTimeline(preserveMessages: Bool = false) {
        clearLiveHints()
        isLoadingFuture = false
        // A load cut short leaves no spinner; the next one shows its own.
        isLoading = false
        openingTimeline?.cancel()
        openingTimeline = nil
        observationTask?.cancel()
        observationTask = nil
        paginationTask?.cancel()
        paginationTask = nil
        replyFetchTask?.cancel()
        replyFetchTask = nil
        timelineHandle = nil
        paginationHandle = nil
        identityHandle = nil
        identityRetry?.cancel()
        sdkTimeline = nil
        setupGeneration &+= 1
        // Retain the latest fully-read intent until a replacement timeline can send it.
        timelineItems = []
        timelineItemIDs = []
        patchState = .init()
        pendingPatches = []
        repair = .none
        repairTask?.cancel()
        repairTask = nil
        lastChangedMessageIDs = nil
        trackingLiveTimeline = false
        if !preserveMessages, !messages.isEmpty {
            messages = []
            messagesVersion &+= 1
        }
        hasReachedStart = false
        hasReachedEnd = true
        isLoadingMore = false
        paginationPermanentlyFailed = false
        fetchedReplyEventIds = []
        replyFetchFailures = [:]
        pendingChangedIndices = IndexSet()
        rebuildGeneration &+= 1
        initialDiffsContinuation?.finish()
        initialDiffsContinuation = nil
        initialDiffsStream = nil
    }

    /// Creates a new SDK timeline with the given focus, subscribes to diffs and pagination status.
    ///
    /// Throws `CancellationError` when the view model was suspended or torn
    /// down while the SDK was building the timeline; nothing is installed then.
    private func setupTimeline(focus: TimelineFocus, prepared: Timeline? = nil) async throws {
        try Task.checkCancellation()
        guard !isSuspended else { throw CancellationError() }
        pendingSetups += 1
        defer { pendingSetups -= 1 }
        if case .live = focus { trackingLiveTimeline = true } else { trackingLiveTimeline = false }
        let label = roomLabel
        let generation = setupGeneration
        let setupState = PerformanceSignposts.roomSwitch.beginInterval(
            PerformanceSignposts.RoomSwitchName.setupTimeline,
            "\(label)"
        )

        // Create a one-shot stream that the diff observer signals once the
        // first batch of diffs has been applied. Consumers (pagination status
        // observer, focusOnEvent) await this so they never clear `isLoading`
        // before any timeline content is available.
        let (diffStream, diffContinuation) = AsyncStream<Void>.makeStream()
        initialDiffsStream = diffStream
        initialDiffsContinuation = diffContinuation

        let config = TimelineConfiguration(
            focus: focus,
            filter: mediaOnly ? .onlyMessage(types: [.image, .video, .file, .audio]) : .all,
            internalIdPrefix: nil,
            dateDividerMode: .daily,
            trackReadReceipts: .allEvents,
            reportUtds: false
        )

        let createState = PerformanceSignposts.roomSwitch.beginInterval(
            PerformanceSignposts.RoomSwitchName.sdkTimelineCreate,
            "\(label)"
        )
        // swiftlint:disable:next identifier_name
        let tl: Timeline
        if let prepared { tl = prepared }
        else { tl = try await room.timelineWithConfiguration(configuration: config) }
        PerformanceSignposts.roomSwitch.endInterval(
            PerformanceSignposts.RoomSwitchName.sdkTimelineCreate,
            createState
        )
        guard generation == setupGeneration, !isSuspended, !Task.isCancelled else { throw CancellationError() }

        sdkTimeline = tl
        observeTimeline(tl)

        // Subscribe to back-pagination status. This is supported on live
        // timelines but may throw on event-focused timelines.
        switch focus {
        case .live:
            do {
                let paginateSubState = PerformanceSignposts.roomSwitch.beginInterval(
                    PerformanceSignposts.RoomSwitchName.paginationSubscribe,
                    "\(label)"
                )
                try await observePaginationStatus(tl, generation: generation)
                PerformanceSignposts.roomSwitch.endInterval(
                    PerformanceSignposts.RoomSwitchName.paginationSubscribe,
                    paginateSubState
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard generation == setupGeneration, !isSuspended, !Task.isCancelled else { throw CancellationError() }
                // Without a subscription there will be no idle event to finish loading.
                isLoading = false
                if ErrorReporter.rejectedRefresh(error.localizedDescription)
                    || ErrorReporter.rejectedToken(error.localizedDescription) {
                    errorReporter.sessionDoubted()
                }
                activityLog?.log(
                    category: .timeline, severity: .error, source: "TimelineViewModel",
                    summary: "Failed to subscribe to pagination status in \(roomLabel)",
                    detail: error.localizedDescription, roomId: roomId
                )
            }
        default:
            break
        }

        guard generation == setupGeneration, !isSuspended, !Task.isCancelled else { throw CancellationError() }
        PerformanceSignposts.roomSwitch.endInterval(
            PerformanceSignposts.RoomSwitchName.setupTimeline,
            setupState
        )
    }

    // MARK: - Private

    /// Waits for the first batch of diffs, or gives up after `timeout`.
    ///
    /// A timeline that never delivers one — an event focus the server has
    /// nothing for, a thread with no visible items — otherwise kept the
    /// spinner up for good.
    private func waitForInitialDiffs(timeout: Duration = .seconds(10)) async {
        guard let stream = initialDiffsStream else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in stream { break } }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Grace period for an empty reset before discarding previously visible rows.
    private static let diffCoalesceInterval: Duration = .milliseconds(200)

    // swiftlint:disable:next identifier_name
    private func observeTimeline(_ tl: Timeline) {
        let buffer = OrderedUpdateBuffer<TimelineDiff>()
        let listener = SDKListener<[TimelineDiff]> { buffer.append($0) }
        let label = roomLabel

        observationTask?.cancel()
        observationTask = Task { [weak self] in

            let addListenerState = PerformanceSignposts.roomSwitch.beginInterval(
                PerformanceSignposts.RoomSwitchName.addListener,
                "\(label)"
            )
            let handle = await tl.addListener(listener: listener)
            guard !Task.isCancelled else { return }
            self?.timelineHandle = handle
            // Identity updates have their own listener. Do not hold queued messages
            // until the identity subscription has completed.
            async let identities: Void? = self?.observeIdentityChanges()

            PerformanceSignposts.roomSwitch.endInterval(
                PerformanceSignposts.RoomSwitchName.addListener,
                addListenerState
            )

            let firstDiffState = PerformanceSignposts.roomSwitch.beginInterval(
                PerformanceSignposts.RoomSwitchName.firstDiffDelivery,
                "\(label)"
            )

            var delayedClear: Task<Void, Never>?
            defer { delayedClear?.cancel() }
            var hasSignaledInitialDiffs = false

            for await _ in buffer.wakeups {
                guard !Task.isCancelled, let self else { break }
                let batches = buffer.take()
                guard !batches.isEmpty else { continue }
                delayedClear?.cancel()
                delayedClear = nil
                for (offset, diffs) in batches.enumerated() {
                    // The first callback is the SDK snapshot. Ignore history,
                    // but include later decryptions of new live events.
                    if hasSignaledInitialDiffs || offset > 0 {
                        for diff in diffs {
                            switch diff {
                            case .append(let items):
                                for item in items {
                                    if let event = item.asEvent() { self.onIncomingMedia?(event, false) }
                                }
                            case .pushBack(let item), .insert(_, let item):
                                if let event = item.asEvent() { self.onIncomingMedia?(event, false) }
                            case .set(_, let item):
                                // Receipt/reaction changes can replace an old row.
                                if let event = item.asEvent() { self.onIncomingMedia?(event, true) }
                            default: break
                            }
                        }
                    }
                    self.applyDiffs(diffs)
                }

                // Signal that the first batch of diffs has been applied so
                // consumers waiting on `initialDiffsStream` can proceed.
                if !hasSignaledInitialDiffs {
                    hasSignaledInitialDiffs = true
                    PerformanceSignposts.roomSwitch.endInterval(
                        PerformanceSignposts.RoomSwitchName.firstDiffDelivery,
                        firstDiffState,
                        "\(batches.count) batches, \(self.timelineItems.count) items"
                    )
                    self.initialDiffsContinuation?.yield()
                    self.initialDiffsContinuation?.finish()
                    self.initialDiffsContinuation = nil
                }

                if self.timelineItems.isEmpty && !self.messages.isEmpty {
                    // Keep cached rows through a transient clear followed by a reset.
                    delayedClear = Task { [weak self] in
                        do { try await Task.sleep(for: Self.diffCoalesceInterval) } catch { return }
                        guard let self, self.timelineItems.isEmpty, !Task.isCancelled else { return }
                        await self.rebuildMessages()
                    }
                } else {
                    // The first frame never waits for a debounce. Diffs arriving
                    // while this awaits are drained together on the next wakeup.
                    await self.rebuildMessages()
                }
            }
            _ = await identities
        }
    }

    /// Maximum number of retry attempts for auto-pagination when the server
    /// is unreachable. Each attempt uses exponential backoff (1s, 2s, 4s).
    private static let maxPaginationRetries = 3

    // swiftlint:disable:next identifier_name
    private func observePaginationStatus(_ tl: Timeline, generation: Int) async throws {
        let (stream, continuation) = AsyncStream<PaginationStatus>.makeStream()
        let listener = SDKListener<PaginationStatus> { status in
            continuation.yield(status)
        }
        let handle = try await tl.subscribeToBackPaginationStatus(listener: listener)
        guard generation == setupGeneration, !isSuspended, !Task.isCancelled else { throw CancellationError() }
        paginationHandle = handle

        paginationTask = Task { [weak self] in
            for await status in stream {
                guard let self, generation == self.setupGeneration, !Task.isCancelled else { break }

                switch status {
                case .idle(let hitStart):
                    self.isLoadingMore = false
                    self.hasReachedStart = hitStart
                    self.activityLog?.log(
                        category: .timeline, severity: .debug, source: "TimelineViewModel",
                        summary: "Pagination idle in \(self.roomLabel) (hitStart: \(hitStart))",
                        roomId: self.roomId
                    )

                    // Auto-paginate if we have few message-like events and
                    // haven't hit start, ensuring enough content to fill the
                    // viewport.  We count only msgLike event items (skipping
                    // state events, membership changes, date dividers, etc.)
                    // because a room with many members can easily have 20+
                    // non-message items but zero actual messages.
                    let canAutoPage = !self.mediaOnly && !hitStart && !self.paginationPermanentlyFailed
                    let msgLikeCount = canAutoPage ? self.viewportMessageCount() : 0
                    // A filtered gallery can have thousands of text-only events between
                    // photos. Let the gallery request older pages instead of blocking on 20.
                    if canAutoPage && msgLikeCount < 20 {
                        let autoPaginateState = PerformanceSignposts.roomSwitch.beginInterval(
                            PerformanceSignposts.RoomSwitchName.autoPaginate,
                            "\(self.roomLabel) (\(msgLikeCount) msgs, need 20)"
                        )
                        // Fetch only enough events to fill the viewport.
                        // The threshold is 20 msgLike items, so request
                        // slightly more to account for non-message events
                        // (state changes, date dividers) that don't count.
                        let needed = UInt16(max(20 - msgLikeCount, 5))
                        let succeeded = await self.paginateBackwardsWithRetry(tl, numEvents: needed)
                        guard generation == self.setupGeneration, !Task.isCancelled else { return }
                        if !succeeded {
                            self.paginationPermanentlyFailed = true
                        }
                        PerformanceSignposts.roomSwitch.endInterval(
                            PerformanceSignposts.RoomSwitchName.autoPaginate,
                            autoPaginateState,
                            "needed \(needed), succeeded: \(succeeded)"
                        )
                    }
                    if self.isLoading && (self.mediaOnly || hitStart || msgLikeCount >= 20 || self.paginationPermanentlyFailed) {
                        // The initial auto-pagination loop has settled — either
                        // we have enough items or hit the room start.  Wait for
                        // the diff observer to deliver at least one batch so
                        // `timelineItems` is populated, then rebuild messages
                        // before clearing the loading flag.
                        if !self.paginationPermanentlyFailed {
                            await self.waitForInitialDiffs(timeout: self.mediaOnly ? .seconds(1) : .seconds(10))
                        }
                        guard generation == self.setupGeneration, !Task.isCancelled else { return }
                        await self.rebuildMessages()
                        guard generation == self.setupGeneration, !Task.isCancelled else { return }
                        self.isLoading = false
                    }
                case .paginating:
                    self.isLoadingMore = true
                    self.activityLog?.log(
                        category: .timeline, severity: .debug, source: "TimelineViewModel",
                        summary: "Paginating backwards in \(self.roomLabel)",
                        roomId: self.roomId
                    )
                }
            }
        }
    }

    /// Only the viewport threshold matters. Stop crossing the SDK boundary
    /// once enough messages are present, even in a long cached timeline.
    private func viewportMessageCount() -> Int {
        var count = 0
        for item in timelineItems.reversed() {
            guard let event = item.asEvent(), case .msgLike = event.content else { continue }
            count += 1
            if count == 20 { break }
        }
        return count
    }

    /// Attempts backward pagination with retry and exponential backoff.
    ///
    /// On transient errors (network unreachable, connection timeout), retries
    /// up to ``maxPaginationRetries`` times with 1s / 2s / 4s delays. On
    /// success or permanent failure, returns without throwing.
    ///
    /// - Returns: `true` if pagination succeeded, `false` if it failed
    ///   permanently (non-transient error or retries exhausted).
    @discardableResult
    private func paginateBackwardsWithRetry(_ timeline: Timeline, numEvents: UInt16 = 100) async -> Bool {
        for attempt in 0 ..< Self.maxPaginationRetries {
            do {
                if attempt > 0 {
                    try await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled else { return false }
                }
                _ = try await timeline.paginateBackwards(numEvents: numEvents)
                return true
            } catch is CancellationError {
                return false
            } catch {
                guard !Task.isCancelled else { return false }
                if ErrorReporter.rejectedRefresh(error.localizedDescription)
                    || ErrorReporter.rejectedToken(error.localizedDescription) {
                    errorReporter.sessionDoubted()
                    return false
                }
                let isTransient = NetworkErrorClassifier.isOfflineShaped(error)
                    || "\(error)".contains("HostUnreachable")
                if isTransient && attempt < Self.maxPaginationRetries - 1 {
                    let delay = Duration.seconds(1 << attempt) // 1s, 2s, 4s
                    activityLog?.log(
                        category: .timeline, severity: .warning, source: "TimelineViewModel",
                        summary: "Pagination attempt \(attempt + 1) failed (transient) in \(roomLabel), retrying in \(1 << attempt)s",
                        detail: error.localizedDescription, roomId: roomId
                    )
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled else { return false }
                } else {
                    activityLog?.log(
                        category: .timeline, severity: .error, source: "TimelineViewModel",
                        summary: "Pagination failed in \(roomLabel)",
                        detail: "\(error)",
                        roomId: roomId
                    )
                    return false
                }
            }
        }
        return false
    }

    // MARK: - Polls

    func respondToPoll(pollStartEventId: String, answerIds: [String]) async {
        guard let sdkTimeline else { return }
        do {
            try await sdkTimeline.sendPollResponse(pollStartEventId: pollStartEventId, answers: answerIds)
            publishChange(.vote, to: pollStartEventId) { $0.values = answerIds }
        } catch {
            errorReporter.report(.messageSendFailed(error.localizedDescription))
        }
    }

    func createPoll(question: String, answers: [String], maxSelections: Int, isDisclosed: Bool) async -> Bool {
        guard let sdkTimeline else { return false }
        do {
            try await sdkTimeline.createPoll(
                question: question,
                answers: answers,
                maxSelections: UInt8(clamping: max(1, maxSelections)),
                pollKind: isDisclosed ? .disclosed : .undisclosed
            )
            return true
        } catch {
            errorReporter.report(.messageSendFailed(error.readableDescription))
            return false
        }
    }

    func endPoll(pollStartEventId: String) async {
        guard let sdkTimeline else { return }
        do {
            try await sdkTimeline.endPoll(pollStartEventId: pollStartEventId, text: "The poll has ended.")
            publishChange(.endPoll, to: pollStartEventId)
        } catch {
            errorReporter.report(.messageSendFailed(error.localizedDescription))
        }
    }

    // MARK: - Identity changes

    /// Watches for members whose encryption identity changes.
    ///
    /// The SDK reports a member whose keys are no longer the ones this
    /// account pinned or verified, and again once the user has accepted the
    /// new ones. Without this, a replaced identity — an account reset, or a
    /// server reading along — went unmentioned, and the room kept
    /// encrypting to it.
    private func observeIdentityChanges(attempt: Int = 0) async {
        let listener = SDKListener<[IdentityStatusChange]> { [weak self] changes in
            Task { @MainActor in await self?.apply(identityChanges: changes) }
        }
        do {
            // Without the member list the SDK reports nothing.
            if room.encryptionState() != .notEncrypted { _ = try await room.members() }
            guard !Task.isCancelled else { return }
            let handle = try await room.subscribeToIdentityStatusChanges(listener: listener)
            // Dropped on the spot if the timeline was suspended meanwhile.
            guard !Task.isCancelled else { return }
            identityHandle = handle
            identityStretch = UUID()
            onIdentityChange?()
        } catch {
            guard !Task.isCancelled else { return }
            identityHandle = nil
            // An unencrypted room has no identities to watch.
            guard room.encryptionState() != .notEncrypted else { return }
            identityRetry?.cancel()
            identityRetry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(min(5 << attempt, 300)))
                guard !Task.isCancelled else { return }
                await self?.observeIdentityChanges(attempt: min(attempt + 1, 6))
            }
        }
    }

    /// Names the stretch of watching in which no identity changed. Nil while a
    /// change is not accepted, or changes are not being watched.
    var settledIdentities: UUID? { identityHandle != nil && identityChanges.isEmpty ? identityStretch : nil }

    /// A change the SDK did not report.
    func noteIdentityChange(_ user: String, wasVerified: Bool) {
        guard !identityChanges.contains(where: { $0.userId == user }) else { return }
        identityChanges.append(IdentityChange(userId: user, displayName: nil, wasVerified: wasVerified))
        identityStretch = UUID()
        onIdentityChange?()
    }

    private func apply(identityChanges changes: [IdentityStatusChange]) async {
        // All are listed before any name is looked up, so a "pinned" that comes
        // meanwhile removes its entry rather than being undone by it, and
        // nothing is sent to one user while another's name is awaited.
        for change in changes {
            switch change.changedTo {
            case .pinViolation, .verificationViolation:
                let wasVerified = change.changedTo == .verificationViolation
                let entry = IdentityChange(userId: change.userId, displayName: nil, wasVerified: wasVerified)
                if let index = identityChanges.firstIndex(where: { $0.userId == change.userId }) {
                    identityChanges[index] = entry
                } else {
                    identityChanges.append(entry)
                }
                identityStretch = UUID()
                onIdentityChange?()
            case .pinned, .verified:
                guard identityChanges.contains(where: { $0.userId == change.userId }) else { continue }
                identityChanges.removeAll { $0.userId == change.userId }
                onIdentityChange?()
            }
        }
        for change in changes {
            switch change.changedTo {
            case .pinViolation, .verificationViolation:
                let wasVerified = change.changedTo == .verificationViolation
                if let displayName = try? await room.member(userId: change.userId).displayName,
                   let index = identityChanges.firstIndex(where: { $0.userId == change.userId && $0.wasVerified == wasVerified }),
                   identityChanges[index].displayName == nil {
                    identityChanges[index] = IdentityChange(userId: change.userId, displayName: displayName, wasVerified: wasVerified)
                }
                activityLog?.log(
                    category: .timeline, severity: .warning, source: "TimelineViewModel",
                    summary: wasVerified ? "Verified identity changed" : "Member identity changed",
                    metadata: ["roomId": roomId, "userId": change.userId]
                )
            case .pinned, .verified: break
            }
        }
    }

    func acknowledgeIdentityChange(userId: String) async {
        do {
            guard let encryption,
                  let identity = try await encryption.userIdentity(userId: userId, fallbackToServer: false) else {
                errorReporter.report(.verificationFailed("Could not load the identity. Please try again."))
                return
            }
            if identity.hasVerificationViolation() {
                try await identity.withdrawVerification()
            } else {
                try await identity.pin()
            }
            if let key = identity.masterKey() { onIdentityAccepted?(userId, key) }
            identityChanges.removeAll { $0.userId == userId }
            identityStretch = UUID()
            onIdentityChange?()
        } catch {
            errorReporter.report(.verificationFailed(error.localizedDescription))
        }
    }

    private func observeTypingNotifications() {
        let (stream, continuation) = AsyncStream<[String]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let listener = SDKListener<[String]> { userIds in
            continuation.yield(userIds)
        }
        typingHandle = room.subscribeToTypingNotifications(listener: listener)

        typingTask?.cancel()
        typingTask = Task { [weak self] in
            // A child task that resolves display names and avatar URLs.
            // Cancelled and replaced each time a new typing notification
            // arrives, so stale resolutions never block clearing the
            // indicator when the SDK sends an empty user list.
            var resolveTask: Task<Void, Never>?

            var previous: [String]?
            for await userIds in stream {
                guard let self, !Task.isCancelled else { break }
                var seen = Set<String>()
                let filtered = userIds.filter { $0 != self.currentUserId && seen.insert($0).inserted }
                guard previous != filtered else { continue }
                previous = filtered
                resolveTask?.cancel()

                // Debounce removal: keep the indicator visible briefly
                // so rapid start/stop cycles don't cause timeline
                // jumpiness. If a new typing notification arrives before
                // the delay expires, `resolveTask?.cancel()` above will
                // prevent the stale clear.
                if filtered.isEmpty {
                    resolveTask = Task {
                        try? await Task.sleep(for: .milliseconds(250))
                        if !Task.isCancelled {
                            self.syncedTypingUsers = []
                        }
                    }
                    continue
                }

                let room = self.room
                let known = self.syncedTypingUsers
                // Show activity immediately, even when profile resolution is slow.
                let initial = filtered.map { id in
                    known.first { $0.id == id } ?? TypingUser(id: id, displayName: id, avatarURL: nil)
                }
                if initial != known { self.syncedTypingUsers = initial }
                resolveTask = Task { [weak self] in
                    var users = initial
                    for (index, userId) in filtered.prefix(3).enumerated() {
                        if users[index].displayName != userId { continue }
                        if Task.isCancelled { return }
                        let name: String
                        if let displayName = try? await room.memberDisplayName(userId: userId), !displayName.isEmpty {
                            name = displayName
                        } else {
                            name = userId
                        }
                        let avatarURL = try? await room.memberAvatarUrl(userId: userId)
                        if Task.isCancelled { return }
                        users[index] = TypingUser(id: userId, displayName: name, avatarURL: avatarURL)
                    }
                    guard !Task.isCancelled, let self, self.syncedTypingUsers == initial, users != initial else { return }
                    self.syncedTypingUsers = users
                }
            }

            resolveTask?.cancel()
        }
    }

    /// Extracts the stable unique ID from a timeline item. This is called
    /// once per item during `applyDiffs` (when we already have the item)
    /// so the mapper can reuse cached messages by index lookup alone.
    ///
    /// Uses the SDK's `uniqueId()` which remains constant across the
    /// local echo → server confirmation transition, preventing structural
    /// updates in the table's diffable data source.
    /// Converts a message ID string into the SDK's ``EventOrTransactionId`` enum.
    ///
    /// Event IDs start with `$`; anything else is treated as a transaction ID
    /// (local echo that hasn't been confirmed by the server yet).
    private func eventOrTransactionId(from messageId: String) -> EventOrTransactionId {
        messageId.hasPrefix("$") ? .eventId(eventId: messageId) : .transactionId(transactionId: messageId)
    }

    private static func extractItemID(_ item: TimelineItem) -> String? {
        guard item.asEvent() != nil else { return nil }
        return item.uniqueId().id
    }

    // swiftlint:disable:next cyclomatic_complexity
    private func applyDiffs(_ diffs: [TimelineDiff]) {
        lastDiffs = .now
        let itemCountBefore = timelineItems.count
        let state = PerformanceSignposts.timeline.beginInterval(
            PerformanceSignposts.TimelineName.applyDiffs,
            "\(diffs.count) diffs, \(itemCountBefore) items"
        )
        var position = 0
        while position < diffs.count {
            let diff = diffs[position]
            position += 1
            // A page of history comes as one message put in front after
            // another: put in together, the timeline moves once, not once each.
            if case .pushFront(let first) = diff {
                var run = [first]
                while position < diffs.count, case .pushFront(let next) = diffs[position] {
                    run.append(next)
                    position += 1
                }
                let added = Array(run.reversed())
                for item in added.reversed() { pendingPatches.append(.insert(0, item)) }
                shiftPendingIndices(by: added.count, from: 0)
                timelineItemIDs.insert(contentsOf: added.map(Self.extractItemID), at: 0)
                timelineItems.insert(contentsOf: added, at: 0)
                markIndicesChanged(0 ..< added.count)
                continue
            }
            switch diff {
            case .reset(let values): pendingPatches.append(.reset(values))
            case .append(let values): pendingPatches.append(.append(values))
            case .pushBack(let value): pendingPatches.append(.append([value]))
            case .pushFront(let value): pendingPatches.append(.insert(0, value))
            case .insert(let index, let value):
                if Int(index) <= timelineItems.count { pendingPatches.append(.insert(Int(index), value)) }
            case .set(let index, let value):
                if Int(index) < timelineItems.count { pendingPatches.append(.set(Int(index), value)) }
            case .remove(let index):
                if Int(index) < timelineItems.count { pendingPatches.append(.remove(Int(index))) }
            case .clear: pendingPatches.append(.reset([]))
            case .popBack:
                if !timelineItems.isEmpty { pendingPatches.append(.remove(timelineItems.count - 1)) }
            case .popFront:
                if !timelineItems.isEmpty { pendingPatches.append(.remove(0)) }
            case .truncate(let length):
                if Int(length) < timelineItems.count {
                    for index in (Int(length)..<timelineItems.count).reversed() { pendingPatches.append(.remove(index)) }
                }
            }
            switch diff {
            case .reset(let values):
                let oldIDs = timelineItemIDs
                let newIDs = values.map(Self.extractItemID)
                timelineItemIDs = newIDs
                timelineItems = values

                if oldIDs.isEmpty {
                    // First load — full remap required.
                    pendingChangedIndices = nil
                } else {
                    // Diff old vs new IDs to avoid a full remap when most
                    // items are unchanged (e.g. room resume with a few
                    // new messages appended).
                    markChangedIndicesForReset(oldIDs: oldIDs, newIDs: newIDs)
                }

            case .append(let values):
                let start = timelineItems.count
                timelineItemIDs.append(contentsOf: values.map(Self.extractItemID))
                timelineItems.append(contentsOf: values)
                markIndicesChanged(start ..< timelineItems.count)

            case .pushBack(let value):
                let idx = timelineItems.count
                timelineItemIDs.append(Self.extractItemID(value))
                timelineItems.append(value)
                markIndexChanged(idx)

            case .pushFront(let value):
                // Inserting at 0 shifts every existing index up by 1.
                shiftPendingIndices(by: 1, from: 0)
                timelineItemIDs.insert(Self.extractItemID(value), at: 0)
                timelineItems.insert(value, at: 0)
                markIndexChanged(0)

            // swiftlint:disable identifier_name
            case .insert(let index, let value):
                let i = Int(index)
                if i <= timelineItems.count {
                    shiftPendingIndices(by: 1, from: i)
                    timelineItemIDs.insert(Self.extractItemID(value), at: i)
                    timelineItems.insert(value, at: i)
                    markIndexChanged(i)
                }

            case .set(let index, let value):
                let i = Int(index)
                if i < timelineItems.count {
                    timelineItemIDs[i] = Self.extractItemID(value)
                    timelineItems[i] = value
                    markIndexChanged(i)
                }

            case .remove(let index):
                let i = Int(index)
                if i < timelineItems.count {
                    timelineItemIDs.remove(at: i)
                    timelineItems.remove(at: i)
                    // Remove this index and shift everything above it down.
                    pendingChangedIndices?.remove(i)
                    shiftPendingIndices(by: -1, from: i + 1)
                    // Mark the new occupant of this index as changed, since
                    // it may now pair with a different neighbor for grouping.
                    if i < timelineItems.count {
                        markIndexChanged(i)
                    }
                }
            // swiftlint:enable identifier_name

            case .clear:
                timelineItemIDs.removeAll()
                timelineItems.removeAll()
                pendingChangedIndices = nil

            case .popBack:
                if !timelineItems.isEmpty {
                    timelineItemIDs.removeLast()
                    timelineItems.removeLast()
                    // No index to mark — the item is gone. Cache will be
                    // pruned naturally when it's absent from the next rebuild.
                }

            case .popFront:
                if !timelineItems.isEmpty {
                    timelineItemIDs.removeFirst()
                    timelineItems.removeFirst()
                    pendingChangedIndices?.remove(0)
                    shiftPendingIndices(by: -1, from: 1)
                    if !timelineItems.isEmpty {
                        markIndexChanged(0)
                    }
                }

            case .truncate(let length):
                let len = Int(length)
                timelineItemIDs = Array(timelineItemIDs.prefix(len))
                timelineItems = Array(timelineItems.prefix(len))
                // Discard any tracked indices beyond the new length.
                if var indices = pendingChangedIndices {
                    indices = indices.filteredIndexSet { $0 < len }
                    pendingChangedIndices = indices
                }
            }
        }
        let itemCountAfter = timelineItems.count
        PerformanceSignposts.timeline.endInterval(
            PerformanceSignposts.TimelineName.applyDiffs,
            state,
            "\(itemCountAfter) items after"
        )

        let diffSummary = diffs.map { diff -> String in
            switch diff {
            case .reset(let v): "reset(\(v.count))"
            case .append(let v): "append(\(v.count))"
            case .pushBack: "pushBack"
            case .pushFront: "pushFront"
            case .insert(let idx, _): "insert(@\(idx))"
            case .set(let idx, _): "set(@\(idx))"
            case .remove(let idx): "remove(@\(idx))"
            case .clear: "clear"
            case .popBack: "popBack"
            case .popFront: "popFront"
            case .truncate(let len): "truncate(\(len))"
            }
        }.joined(separator: ", ")
        let changedDesc = pendingChangedIndices.map { "\($0.count) changed" } ?? "full remap"
        activityLog?.log(
            category: .timeline, severity: .debug, source: "TimelineViewModel",
            summary: "\(diffs.count) diff(s) in \(roomLabel): \(itemCountBefore) → \(itemCountAfter) items",
            detail: "Diffs: \(diffSummary)\nIndices: \(changedDesc)",
            roomId: roomId
        )
    }

    // MARK: - Index Tracking Helpers

    /// Records a single index as changed, initializing the set if needed.
    private func markIndexChanged(_ index: Int) {
        if pendingChangedIndices == nil {
            // nil means "full remap" — no point tracking individual indices.
            return
        }
        pendingChangedIndices?.insert(index)
    }

    /// Records a range of indices as changed.
    private func markIndicesChanged(_ range: Range<Int>) {
        if pendingChangedIndices == nil { return }
        pendingChangedIndices?.insert(integersIn: range)
    }

    /// Shifts all tracked indices >= `from` by `delta` (positive = right, negative = left).
    private func shiftPendingIndices(by delta: Int, from start: Int) {
        guard var indices = pendingChangedIndices else { return }
        let affected = indices.filteredIndexSet { $0 >= start }
        indices.subtract(affected)
        for idx in affected {
            let shifted = idx + delta
            if shifted >= 0 {
                indices.insert(shifted)
            }
        }
        pendingChangedIndices = indices
    }

    /// After a `.reset` diff everything is mapped again. An item with the
    /// same ID as before need not have the same content: it may have been
    /// edited or redacted while the timeline was away, and a message reused
    /// by its ID alone would go on showing what was taken back. The mapping
    /// runs on several cores, so a long timeline affords this.
    private func markChangedIndicesForReset(
        oldIDs: [String?],
        newIDs: [String?]
    ) {
        pendingChangedIndices = nil
    }

    /// Performs an incremental rebuild of messages, mapping only changed items
    /// on a background thread and reusing cached messages for unchanged items.
    ///
    /// This method is `async` so callers that need to wait for the result
    /// (e.g. the initial load path) can `await` it. The throttled diff path
    /// wraps the call in an unstructured `Task` to fire-and-forget.
    private func rebuildMessages() async {
        let itemCount = timelineItems.count
        let changedCount = pendingChangedIndices?.count ?? -1
        let rebuildState = PerformanceSignposts.timeline.beginInterval(
            PerformanceSignposts.TimelineName.rebuildMessages,
            "\(itemCount) items, changed: \(changedCount)"
        )

        let mapper = messageMapper
        // Keep patches until commit so overlapping rebuilds replay every diff.
        let patches = pendingPatches
        let retainedState = patchState
        rebuildGeneration &+= 1
        let generation = rebuildGeneration
        let (mapping, nextState) = await Task.detached {
            var state = retainedState
            let mapping = mapper.mapPatches(patches, state: &state)
            return (mapping, state)
        }.value

        // Discard the result if a newer rebuild was started while we
        // were mapping on the background thread.
        guard generation == rebuildGeneration else {
            PerformanceSignposts.timeline.endInterval(
                PerformanceSignposts.TimelineName.rebuildMessages,
                rebuildState,
                "discarded (stale generation)"
            )
            activityLog?.log(
                category: .timeline, severity: .debug, source: "TimelineViewModel",
                summary: "Rebuild discarded in \(roomLabel) (stale generation \(generation))",
                roomId: roomId
            )
            return
        }

        let bridgeSenders = await trustedBridgeSenders(in: patches)
        guard generation == rebuildGeneration else { return }
        patchState = nextState
        pendingPatches.removeFirst(patches.count)
        pendingChangedIndices = IndexSet()
        // Back on MainActor — apply the result.
        for patch in patches {
            let items: [TimelineItem]
            switch patch {
            case .append(let values), .reset(let values): items = values
            case .insert(_, let item), .set(_, let item): items = [item]
            case .remove: items = []
            }
            for item in items {
                guard let event = item.asEvent(),
                      event.eventTypeRaw == BridgeDeliveryStatus.eventType || event.eventTypeRaw == "m.room.message",
                      bridgeSenders.contains(event.sender) ||
                        (event.eventTypeRaw == BridgeDeliveryStatus.eventType && event.sender == currentUserId),
                      let json = event.lazyProvider.debugInfo().originalJson,
                      let update = BridgeDeliveryStatus.parse(json, trustedSenders: bridgeSenders,
                                                              owner: currentUserId, expectedSender: event.sender) else { continue }
                // Its message may not be loaded yet, as when scrolling back.
                bridgeDelivery.ingest(update)
                if update.retryUntil != nil { scheduleRetryExpiry() }
            }
        }
        applyMappingResult(mapping)
        PerformanceSignposts.timeline.endInterval(
            PerformanceSignposts.TimelineName.rebuildMessages,
            rebuildState,
            "\(mapping.messages.count) messages"
        )
    }

    /// Who may say that a message did not reach the other network: the room's
    /// service members, and a bot of the user's own server that runs the room.
    private func trustedBridgeSenders(in patches: [TimelineMessageMapper.ItemPatch]) async -> Set<String> {
        var needsLookup = false
        for patch in patches {
            let items: [TimelineItem] = switch patch {
            case .append(let values), .reset(let values): values
            case .insert(_, let item), .set(_, let item): [item]
            case .remove: []
            }
            if items.contains(where: { item in
                guard let event = item.asEvent() else { return false }
                return event.eventTypeRaw == BridgeDeliveryStatus.eventType
                    || BridgeDeliveryStatus.mayBeBridgeBot(event.sender, user: currentUserId)
            }) {
                needsLookup = true
                break
            }
        }
        guard needsLookup else { return [] }
        var trusted = Set((try? await room.roomInfo())?.serviceMembers ?? [])
        var asked: Set<String> = []
        for patch in patches {
            let items: [TimelineItem] = switch patch {
            case .append(let values), .reset(let values): values
            case .insert(_, let item), .set(_, let item): [item]
            case .remove: []
            }
            for item in items {
                guard let sender = item.asEvent()?.sender, !trusted.contains(sender),
                      BridgeDeliveryStatus.mayBeBridgeBot(sender, user: currentUserId),
                      asked.insert(sender).inserted else { continue }
                let role = try? await room.suggestedRoleForUser(userId: sender)
                if role == .administrator || role == .creator { trusted.insert(sender) }
            }
        }
        return trusted
    }

    /// Applies a mapping result to the view model's published state.
    /// See ``RepeatedEvents``. One repair at a time.
    private func repairRepeats() {
        guard repairTask == nil else { return }
        repairTask = Task { [weak self] in
            await self?.loadAgain()
            if !Task.isCancelled { self?.repairTask = nil }
        }
    }

    private func loadAgain() async {
        while let delay = repeatedEvents.repairDelay() {
            try? await Task.sleep(for: delay)
            // Not while something is being sent: what the SDK puts into the
            // emptied store by itself would hide the rest from it.
            guard await isQuiet(), !Task.isCancelled, !isSuspended, let timeline = sdkTimeline else { return }
            let generation = setupGeneration
            let shown = messages.suffix(20).map(\.eventID).filter { $0.hasPrefix("$") }
            activityLog?.log(
                category: .timeline, severity: .warning, source: "TimelineViewModel",
                summary: "A message was listed twice; loading the conversation again", roomId: roomId
            )
            repairs += 1
            repair = .loading
            var loaded = false
            do {
                try await room.clearEventCacheStorage()
                hasReachedStart = false
                loaded = await paginateBackwardsWithRetry(timeline, numEvents: 50)
                // Its changes come on their own way.
                try? await Task.sleep(for: .milliseconds(300))
            } catch {
                activityLog?.log(
                    category: .timeline, severity: .error, source: "TimelineViewModel",
                    summary: "The conversation could not be loaded again",
                    detail: error.localizedDescription, roomId: roomId
                )
            }
            guard !Task.isCancelled, generation == setupGeneration else { return }
            repair = .emptied
            await rebuildMessages()
            guard loaded else { return }
            let ids = Set(messages.map(\.eventID))
            if !hasRepeats, repair == .none, ids.isSuperset(of: shown) { return }
        }
    }

    /// Waits until nothing is being sent and nothing has changed for a moment.
    private func isQuiet() async -> Bool {
        for _ in 0..<150 {
            guard !Task.isCancelled else { return false }
            if ContinuousClock.now - lastDiffs > .milliseconds(700),
               !messages.contains(where: { $0.sendState == .notSentYet }) { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private func applyMappingResult(_ mapping: TimelineMessageMapper.MappingResult) {
        // Keep the mapper’s incremental result for ordinary receipts and echoes.
        // Bridge acknowledgements can change a different row from the SDK patch.
        var projected = mapping.messages
        let hasBridgeUpdates = !bridgeDelivery.latest.isEmpty
        if hasBridgeUpdates {
            let now = Self.retryNow
            for index in projected.indices where projected[index].isOutgoing && projected[index].kind != .redacted {
                guard let update = bridgeDelivery.latest[projected[index].eventID] else { continue }
                projected[index].bridgeStatus = bridgeDelivery.display(update, now: now)
                projected[index].bridgeNetwork = update.network
            }
        }

        // What was shown stays until the room is there again.
        switch repair {
        case .none: break
        case .loading: return
        case .emptied:
            guard !projected.isEmpty || messages.isEmpty else { return }
            repair = .none
            // Compared as a whole.
            hasRepeats = true
        }
        let hadRepeats = hasRepeats
        hasRepeats = RepeatedEvents.drop(from: &projected)
        if hasRepeats { repairRepeats() }
        // Rows differ from the mapper's in more than what the patch changed.
        let isPatched = !hasBridgeUpdates && !hasRepeats && !hadRepeats

        let applyState = PerformanceSignposts.timeline.beginInterval(
            PerformanceSignposts.TimelineName.applyMappingResult,
            "\(mapping.messages.count) messages"
        )

        // Suppress the @Observable notification when the mapped messages
        // haven't actually changed. Without this guard, every diff batch
        // replaces the array reference, causing a full SwiftUI body
        // re-evaluation + messageRows rebuild + table update even when
        // no visible data changed (e.g. a .set diff that only touches
        // a read receipt or delivery status).
        let currentCount = messages.count
        let eqState = PerformanceSignposts.timeline.beginInterval(
            PerformanceSignposts.TimelineName.equalityCheck,
            "\(mapping.messages.count) vs \(currentCount)"
        )
        // The count too: the timeline may have been emptied meanwhile.
        let changed = !isPatched ? projected != messages : (mapping.changed || projected.count != messages.count)
        PerformanceSignposts.timeline.endInterval(
            PerformanceSignposts.TimelineName.equalityCheck,
            eqState,
            "changed: \(changed)"
        )

        if changed {
            lastChangedMessageIDs = isPatched ? mapping.changedIDs : nil
            if !uploadProgressByTransaction.isEmpty {
                var active: [String: Double] = [:]
                for index in projected.indices {
                    let id = projected[index].eventID
                    guard let progress = uploadProgressByTransaction[id] else { continue }
                    projected[index].uploadProgress = progress
                    active[id] = progress
                }
                uploadProgressByTransaction = active
            }
            if let account = currentUserId, !mapping.archiveRows.isEmpty {
                let observed = Date.now
                let recordVersions = UserDefaults.standard.bool(forKey: MessageRevisions.key(account))
                Task(priority: .utility) { [roomId, rows = mapping.archiveRows] in
                    if recordVersions {
                        do { try await MessageRevisions.shared.record(rows, room: roomId, account: account, now: observed) }
                        catch { UserDefaults.standard.set(true, forKey: MessageRevisions.key(account) + ".failed") }
                    }
                    await ContentArchive.shared.record(rows, room: roomId, account: account, observed: observed)
                }
            }
            publishEchoes(projected)
            if !liveRows.isEmpty {
                projected = liveRows.merge(into: projected)
                lastChangedMessageIDs = nil
            }
            messages = projected
            messagesVersion &+= 1
            // Progress-only changes cannot introduce a failed send.
            let failed: Bool
            if let ids = mapping.changedIDs {
                failed = ids.contains { id in
                    if let row = mapping.cache[id], case .sendingFailed = row.sendState { return true }
                    return false
                }
            } else {
                failed = projected.contains { if case .sendingFailed = $0.sendState { return true }; return false }
            }
            if failed { onFailedLocalEcho?() }
            activityLog?.log(
                category: .timeline, severity: .debug, source: "TimelineViewModel",
                summary: "Messages updated in \(roomLabel): \(mapping.messages.count) messages (v\(messagesVersion))",
                roomId: roomId
            )
        }

        computeUnreadMarkerIfNeeded(mapping.messages)
        resolveUnfetchedReplies(mapping.unresolvedReplyEventIds)

        PerformanceSignposts.timeline.endInterval(
            PerformanceSignposts.TimelineName.applyMappingResult,
            applyState
        )
    }

    func beginUnreadTracking(count: Int) {
        firstUnreadMessageId = nil
        unreadBoundary = UnreadBoundary(count: count)
        if !isSuspended, sdkTimeline != nil { computeUnreadMarkerIfNeeded(messages) }
    }

    private func computeUnreadMarkerIfNeeded(_ result: [TimelineMessage]) {
        guard trackingLiveTimeline, let id = unreadBoundary.resolve(in: result) else { return }
        firstUnreadMessageId = id
    }

    /// The event as the server sent it (decrypted), and its latest edit.
    func eventSource(eventId: String) async -> (original: String, latestEdit: String?)? {
        guard let item = try? await sdkTimeline?.getEventTimelineItemByEventId(eventId: eventId) else { return nil }
        let info = item.lazyProvider.debugInfo()
        guard let original = info.originalJson else { return nil }
        return (original, info.latestEditJson)
    }

    private func resolveUnfetchedReplies(_ pendingIds: Set<String>) {
        let newFetchIds = pendingIds.subtracting(fetchedReplyEventIds)
        // swiftlint:disable:next identifier_name
        guard !newFetchIds.isEmpty, let tl = sdkTimeline else { return }
        fetchedReplyEventIds.formUnion(newFetchIds)
        let previous = replyFetchTask
        replyFetchTask = Task { [weak self] in
            // Cancelling the newest fetch cancels the ones it waits for.
            await withTaskCancellationHandler {
                await previous?.value
            } onCancel: {
                previous?.cancel()
            }
            for eventId in newFetchIds {
                var wait = 5
                while true {
                    guard !Task.isCancelled else { return }
                    do {
                        try await tl.fetchDetailsForEvent(eventId: eventId)
                        break
                    } catch {
                        guard !Task.isCancelled else { return }
                        // Offline says nothing about the event, and the SDK marks
                        // it failed, so no later update would ask for it again.
                        if NetworkErrorClassifier.isOfflineShaped(error) {
                            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                            wait = min(wait * 2, 60)
                            continue
                        }
                        // Asked for again the next time it is needed, but not
                        // forever: the server may never give the event.
                        guard let self else { return }
                        replyFetchFailures[eventId, default: 0] += 1
                        if replyFetchFailures[eventId, default: 0] < 3 { fetchedReplyEventIds.remove(eventId) }
                        break
                    }
                }
            }
        }
    }
}

/// Resolve once per visit. Older pages may arrive after new live messages,
/// so keep the newest incoming event from the initial page as an anchor.
struct UnreadBoundary {
    private var count: Int
    private var anchor: String?

    init(count: Int) { self.count = count }

    mutating func resolve(in messages: [TimelineMessage]) -> String? {
        guard count > 0 else { return nil }
        var remaining = count
        var reached = anchor == nil
        for message in messages.reversed() {
            if !reached {
                guard message.eventID == anchor else { continue }
                reached = true
            }
            guard !message.isOutgoing, !message.isSystemEvent else { continue }
            if anchor == nil { anchor = message.eventID }
            remaining -= 1
            if remaining == 0 {
                count = 0
                return message.id
            }
        }
        return nil
    }
}
