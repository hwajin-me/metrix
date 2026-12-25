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

#if os(macOS)
import AppKit
#endif

import OSLog
import RelayInterface
import enum RelayKit.ConversationPreferences
import class RelayKit.ContentArchive
import class RelayKit.MessageRevisions
import class RelayKit.MatrixService
#if os(macOS)
import class RelayKit.ScreenAttendance
#endif
import class RelayKit.SystemConditions
import SwiftUI
import UniformTypeIdentifiers

private let logger = Logger(subsystem: "Relay", category: "Timeline")

struct SearchJump: Equatable {
    let roomID: String
    let eventID: String
    let id = UUID()
}

/// Keep only a position, never a room or account. A reorder, leave, or
/// room switch must validate the ID before returning a live summary.
@MainActor
final class TimelineRoomLookup {
    private var index: Int?

    func summary(_ id: String, in rooms: [RoomSummary]) -> RoomSummary? {
        if let index, rooms.indices.contains(index), rooms[index].id == id { return rooms[index] }
        index = rooms.firstIndex { $0.id == id }
        return index.map { rooms[$0] }
    }
}

/// The main chat view for a selected room, displaying the message timeline and compose bar.
///
/// ``TimelineView`` loads the room timeline, supports backward pagination, manages
/// scroll anchoring, handles typing notifications, and provides context menus and
/// emoji reaction popovers for individual messages.
struct TimelineView: View { // swiftlint:disable:this type_body_length
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @Environment(\.composeDraftStore) private var composeDraftStore
    @Environment(\.scrollAnchorStore) private var scrollAnchorStore
    /// What floats over the conversation's top, below the title bar.
    @Environment(\.timelineTopInset) private var topInset
    @Environment(\.usesGlassTheme) private var usesGlassTheme

    /// The Matrix room identifier for the displayed room.
    let roomId: String

    /// The display name of the room, shown in navigation context.
    let roomName: String
    private let oneToOne: Bool

    /// The `mxc://` URL of the room's avatar, if available.
    var roomAvatarURL: String?

    /// The view model managing the room's timeline state and actions.
    @State var viewModel: any TimelineViewModelProtocol

    /// A binding that, when set to a message event ID, causes the timeline to scroll
    /// to that message. Used by ``PinnedMessagesView`` to jump to pinned messages.
    @Binding var focusedMessageId: String?
    @Binding private var searchJump: SearchJump?
    @State private var timelineReady = false
    @State private var showLoadingIndicator = false
    @State private var showEmptyConversation = false
    @State private var missingResult = false
    @State private var retryEventID: String?

    /// Called when a user's profile should be shown (e.g. after double-tapping an avatar).
    var onUserTap: ((UserProfile) -> Void)?

    /// Called when the user clicks a Matrix room or message link.
    var onRoomTap: ((MatrixURI) -> Void)?

    /// When `true`, the timeline is displayed in a read-only mode suitable for
    /// room previews. The compose bar, reply/edit overlays, typing notifications,
    /// read receipts, and drag-and-drop are all disabled.
    var readOnly: Bool = false

    /// When set, this timeline shows the thread rooted at that event, not
    /// the room: it loads differently, keeps its own draft, and offers no
    /// further threading.
    var threadRootEventId: String?

    /// Opens a thread in the thread panel. Parameter: the root's event ID.
    var onOpenThread: ((String) -> Void)?

    /// Whether this conversation is currently active on screen. Inactive
    /// mounted conversations pause UI updates, animations, prefetching,
    /// typing notices, and read-receipt advancement.
    var isActive: Bool = true

    /// The compose view model for this room, retrieved from the draft store
    /// so unsent drafts survive room switches. Initialized as a temporary
    /// placeholder; the actual draft is loaded from the store in `.task`.
    @State private var compose = ComposeViewModel()
    @State private var messageToDelete: TimelineMessage?
    @State private var messageToReport: TimelineMessage?
    @State private var selectionTarget: MessageSelection?
    @State private var historyTarget: TimelineMessage?
    @State private var readerTarget: TimelineMessage?
    @State private var readerProfileToOpen: UserProfile?
    @State private var messageToForward: TimelineMessage?
    @State private var messageSource: MessageSource?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppActions.self) private var appActions

    @State private var tableProxy = TimelineTableProxy()
    @State private var isNearBottom = true
    @State private var timelineArrival: TimelineArrival?
    @State private var returningToLatest = false
    @State private var returnToLatestTask: Task<Void, Never>?
    @State private var seenLiveEdge: String?
    @AppStorage(TimelineArrivalPreferences.styleKey) private var timelineBadge = ListUnreadStyle.count
    @AppStorage(TimelineArrivalPreferences.previewKey) private var showTimelinePreview = true
    @AppStorage(NotificationPreview.key) private var timelinePreviewPrivacy = NotificationPreview.standard
    @AppStorage(TimelineArrivalPreferences.colorKey) private var timelineDotRGB = TimelineArrivalPreferences.defaultColor
    /// When the last page of newer messages was loaded.
    @State private var reachedEndAt = Date.distantPast
    @State private var composeBarHeight: CGFloat = 0
    @State private var identityBannerHeight: CGFloat = 0
    private var isTypingRevealed: Bool { !viewModel.typingUsers.isEmpty }
    @State private var pendingScrollToBottom = false
    @State private var showUnreadMarker = true
    @State private var unreadMarkerDismissTask: Task<Void, Never>?
    @State private var archiveOwner: String?
    @State private var fullyReadDebounceTask: Task<Void, Never>?
    @State private var lastFullyReadEventId: String?
    @State private var isTimelineVisible = false
    @State private var isRestoringAnchor = false
    @State private var isNearTopOfHistory = false
    @State private var pendingJumpToLatestAfterLive = false
    @State private var historyPrefetcher = TimelineHistoryPrefetcher()
    @State private var userScrollGeneration: UInt = 0
    @State private var resumeTask: Task<Void, Never>?
    @State private var visibilityToken = UUID()
    /// The furthest message read while offline, sent when back online.
    @State private var offlineFullyReadEventId: String?
    @State private var isDirectRoom = false
    @State private var roomPermissions: RoomPermissions?
    private var highlightedMessageId: String? {
        get { timelineActionsRef.highlight.eventID }
        nonmutating set { timelineActionsRef.highlight.eventID = newValue }
    }
    @State private var memberRefreshTask: Task<Void, Never>?
    /// A jump to a replied-to message that had to be loaded first.
    @State private var replyJump: Task<Void, Never>?
    @State private var rowCache: TimelineViewRowCache
    @State private var isTimelineDropTargeted = false
    @State private var timelineActionsRef: TimelineActions
    @State private var roomLookup = TimelineRoomLookup()
    @State private var successorRoomId: String?
    @State private var reactionPickerMessageId: String?
    @State private var reactionPickerBubbleFrame: CGRect = .zero
    @State private var reactionPickerIsOutgoing = false
    init(
        roomId: String,
        roomName: String,
        roomAvatarURL: String? = nil,
        viewModel: any TimelineViewModelProtocol,
        focusedMessageId: Binding<String?>,
        searchJump: Binding<SearchJump?> = .constant(nil),
        onUserTap: ((UserProfile) -> Void)? = nil,
        onRoomTap: ((MatrixURI) -> Void)? = nil,
        readOnly: Bool = false,
        isOneToOne: Bool = false,
        threadRootEventId: String? = nil,
        onOpenThread: ((String) -> Void)? = nil,
        isActive: Bool = true
    ) {
        let actions = TimelineActions(readOnly: readOnly)
        actions.isOneToOne = isOneToOne
        _timelineActionsRef = State(wrappedValue: actions)
        self.roomId = roomId
        self.roomName = roomName
        self.oneToOne = isOneToOne
        self.roomAvatarURL = roomAvatarURL
        _viewModel = State(wrappedValue: viewModel)
        // The rows made the last time this timeline was shown: going back
        // to a conversation shows them without grouping it all again.
        _rowCache = State(wrappedValue: TimelineViewRowCache(cache: TimelineRowCache.shared(for: viewModel)))
        _focusedMessageId = focusedMessageId
        _searchJump = searchJump
        self.onUserTap = onUserTap
        self.onRoomTap = onRoomTap
        self.readOnly = readOnly
        self.threadRootEventId = threadRootEventId
        self.onOpenThread = onOpenThread
        self.isActive = isActive
    }

    @AppStorage(ReaderFilter.bridgeKey) private var hideBridgeReaders = true
    @AppStorage(ReaderFilter.customKey) private var hiddenReaderIDs = ""
    private var readerFilter: ReaderFilter {
        ReaderFilter(hideBridges: hideBridgeReaders, custom: hiddenReaderIDs)
    }

    private var rowSnapshot: TimelineRowCache.Snapshot {
        rowCache.snapshot(.init(version: viewModel.messagesVersion, reachedStart: viewModel.hasReachedStart,
                                membership: showMembershipEvents, state: showStateEvents, readerFilter: readerFilter,
                                timeHeaders: timeHeaders),
                          changedIDs: viewModel.lastChangedMessageIDs, messages: viewModel.messages)
    }

    private var cachedMessageRows: [MessageRow] { rowSnapshot.rows }

    private struct TimelineUpdate: Equatable {
        let version: UInt
        let newest: String?
    }

    private var timelineUpdate: TimelineUpdate {
        TimelineUpdate(version: viewModel.messagesVersion, newest: cachedMessageRows.last?.newestEventID)
    }

    private var sendReadReceipts: Bool {
        ConversationPreferences.publicReceipts(account: matrixService.userId(), room: roomId)
    }
    @Environment(\.scenePhase) private var typingScenePhase
    #if os(macOS)
    @Environment(\.controlActiveState) private var windowActivity
    private var canReadInWindow: Bool { windowActivity == .key && ScreenAttendance.shared.isAttended }
    #else
    private var canReadInWindow: Bool { true }
    #endif
    @AppStorage("safety.manualRead") private var manualRead = false
    @AppStorage("safety.sendTypingNotifications") private var sendTypingNotifications = true
    @AppStorage(MediaPreviewMode.key) private var mediaPreviewMode = MediaPreviewMode.standard
    @AppStorage(TimeHeaderSpacing.key) private var timeHeaders = TimeHeaderSpacing.standard
    @AppStorage(ConversationGround.Depth.key)
    private var conversationGroundDepth = ConversationGround.Depth.standard
    @AppStorage(LinkPreviewSetting.key) private var globalShowURLPreviews = LinkPreviewSetting.standard
    @AppStorage("behavior.alwaysLoadNewest") private var alwaysLoadNewest = false
    @AppStorage("behavior.showMembershipEvents") private var globalShowMembershipEvents = true
    @AppStorage("behavior.showStateEvents") private var globalShowStateEvents = true
    #if os(macOS)
    @AppStorage("labs.timelineUseLazyVStack") private var timelineUseLazyVStack = false
    #else
    private let timelineUseLazyVStack = false
    #endif

    @State private var lazyVStackScrollPosition = ScrollPosition(idType: String.self, edge: .bottom)

    private var roomOverrides: RoomBehaviorOverrides {
        RoomBehaviorStore.shared.overrides(for: roomId)
    }

    private var showURLPreviews: Bool {
        roomOverrides.showURLPreviews ?? globalShowURLPreviews
    }

    private var showMembershipEvents: Bool {
        roomOverrides.showMembershipEvents ?? globalShowMembershipEvents
    }

    private func updateIdentityBannerHeight(_ height: CGFloat) {
        guard height != identityBannerHeight else { return }
        identityBannerHeight = height
        if !timelineUseLazyVStack {
            tableProxy.setContentInsets(NSEdgeInsets(
                top: height + topInset, left: 0, bottom: composeBarHeight + 4, right: 0
            ))
        }
    }

    /// Drafts are kept per room; a thread keeps its own beside the room's.
    private var draftKey: String {
        threadRootEventId.map { "\(roomId)#thread:\($0)" } ?? roomId
    }

    private var showStateEvents: Bool {
        roomOverrides.showStateEvents ?? globalShowStateEvents
    }

    private var shouldAutoRevealMedia: Bool {
        if matrixService is DemoMatrixService { return roomOverrides.showMediaPreviews ?? true }
        return MediaPreviewMode.shows(roomOverrides.showMediaPreviews ?? mediaPreviewMode.reveals(isPrivate: isDirectRoom))
    }

    var body: some View {
        timelineContent
            .modifier(messageExtras)
    }

    private var messageExtras: MessageExtras {
        var step: ((Int) -> Void)?
        if !readOnly { step = { stepReply($0) } }
        return MessageExtras(compose: compose, messages: viewModel.messages,
                             stepReply: step, source: $messageSource)
    }

    private var timelineContent: some View {
        timelineHandlers
            .onChange(of: canAnnounceTyping) { configureTyping() }
            // Back online with the conversation in view: what was read
            // offline is recorded now.
            .onChange(of: matrixService.canSendReadMarkers) { _, can in
                guard can else { return }
                if let pending = offlineFullyReadEventId {
                    advanceFullyReadMarker(to: pending)
                }
                markAsReadIfNeeded()
            }
        .task(id: timelineActionsRef.highlight.arrivals) {
            guard let target = highlightedMessageId else { return }
            do { try await Task.sleep(for: .seconds(2.2)) } catch { return }
            if highlightedMessageId == target { highlightedMessageId = nil }
        }
        .task(id: timelineReady ? searchJump?.id : nil) {
            guard timelineReady, let jump = searchJump, jump.roomID == roomId else { return }
            userScrollGeneration &+= 1
            replyJump?.cancel()
            pendingScrollToBottom = false
            if !viewModel.messages.contains(where: { $0.eventID == jump.eventID }) {
                await viewModel.focusOnEvent(eventId: jump.eventID)
            }
            guard !Task.isCancelled, searchJump == jump else { return }
            let found = await scrollToEventWhenAvailable(jump.eventID)
            guard !Task.isCancelled, searchJump == jump else { return }
            retryEventID = found ? nil : jump.eventID
            missingResult = !found
            searchJump = nil
        }
        .alert("Message unavailable", isPresented: $missingResult) {
            if let retryEventID, !errorReporter.needsSignIn {
                Button("Try Again") { focusedMessageId = retryEventID }
            }
            Button("OK", role: .cancel) { retryEventID = nil }
        } message: {
            if errorReporter.needsSignIn {
                Text("Sign in again to load messages that aren’t on this device.")
            } else {
                Text("The original message couldn’t be loaded. Check your connection or try again after syncing.")
            }
        }
        .onChange(of: focusedMessageId) {
            guard let eventId = focusedMessageId else { return }
            userScrollGeneration &+= 1
            focusedMessageId = nil
            missingResult = false
            pendingScrollToBottom = false
            retryEventID = eventId
            replyJump?.cancel()
            replyJump = Task {
                if !viewModel.messages.contains(where: { $0.eventID == eventId }) {
                    await viewModel.focusOnEvent(eventId: eventId)
                }
                guard !Task.isCancelled else { return }
                let found = await scrollToEventWhenAvailable(eventId)
                if !Task.isCancelled, !found { missingResult = true }
            }
        }
        .alert("Delete Message", isPresented: isDeleteAlertShown) {
            Button("Delete", role: .destructive) {
                if let message = messageToDelete {
                    Task { await viewModel.redact(messageId: message.eventID, reason: nil) }
                }
                messageToDelete = nil
            }
            Button("Cancel", role: .cancel) {
                messageToDelete = nil
            }
        } message: {
            Text("Are you sure you want to delete this message? This cannot be undone.")
        }
        .onChange(of: manualRead) { _, manual in
            if manual {
                fullyReadDebounceTask?.cancel()
                offlineFullyReadEventId = nil
            }
        }
        .sheet(item: $selectionTarget) { MessageSelectionSheet(text: $0.text) }
        .sheet(item: $historyTarget) { target in
            if let owner = matrixService.userId() {
                RevisionSheet(account: owner, room: roomId, event: target.eventID).id(owner)
            }
        }
        .sheet(item: $readerTarget, onDismiss: {
            guard let profile = readerProfileToOpen else { return }
            readerProfileToOpen = nil
            onUserTap?(profile)
        }) { target in
            ReaderList(ids: MessageReaders.all(for: target, in: viewModel.messages, filter: readerFilter),
                       profiles: timelineActionsRef.readerProfiles,
                       openProfile: onUserTap == nil ? nil : { userID in
                           readerProfileToOpen = timelineActionsRef.readerProfiles.byID[userID].map(UserProfile.init(member:))
                               ?? UserProfile(userId: userID)
                           readerTarget = nil
                       })
        }
        .sheet(item: $messageToForward) { message in
            ForwardMessageSheet(message: message, fromRoomId: roomId)
        }
        .sheet(item: $messageToReport) { message in
            ReportContentSheet(message: message, roomId: roomId)
        }
        .focusedValue(\.editLastMessage, editLastMessageAction)
    }

    // Split from `body`, which Xcode 26 cannot type-check in time as one
    // expression.
    private var timelineHandlers: some View {
        messageList
            // The conversation used to sit on plain white, which left the
            // compose bar — a translucent material — with nothing to be
            // translucent against, so the field it contains had no visible
            // edge at all.
            //
            .background {
                ConversationGround(depth: conversationGroundDepth)
                    .overlay {
                        if let owner = matrixService.userId() {
                            let key = ConversationPreferences.key(account: owner, room: roomId)
                            RoomBackdrop(key: key).id(key)
                        }
                    }
                    .reachesUnderBars()
                    #if os(macOS)
                    .onChange(of: usesGlassTheme, initial: true) { tableProxy.setToolbarFade(usesGlassTheme) }
                    #endif
            }
            .opacity(successorRoomId != nil ? 0.5 : 1)
            .threadList(roomId: roomId, isThread: threadRootEventId != nil, onOpenThread: onOpenThread)
            .environment(\.mediaAutoReveal, shouldAutoRevealMedia)
            .environment(\.gifAnimationOverride, isActive ? roomOverrides.animateGIFs : GIFAnimationMode.never.rawValue)
            .environment(\.webPAnimationOverride, isActive ? roomOverrides.animateWebP : GIFAnimationMode.never.rawValue)
            // An overlay, like the compose bar below, with its height fed to
            // the list as a content inset. A safe-area inset here reached the
            // table's scroll view as an automatic inset and sent its layout
            // into a loop.
            .overlay(alignment: .top) {
                if !viewModel.identityChanges.isEmpty {
                    IdentityChangeBanner(changes: viewModel.identityChanges) { userId in
                        await viewModel.acknowledgeIdentityChange(userId: userId)
                    }
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        updateIdentityBannerHeight(height)
                    }
                    .padding(.top, topInset)
                }
            }
            .onChange(of: topInset, initial: true) {
                guard !timelineUseLazyVStack else { return }
                tableProxy.setContentInsets(NSEdgeInsets(
                    top: identityBannerHeight + topInset, left: 0, bottom: composeBarHeight + 4, right: 0
                ))
            }
            .onChange(of: appActions.showCreatePoll) {
            guard appActions.showCreatePoll, !readOnly, threadRootEventId == nil else { return }
            appActions.showCreatePoll = false
            compose.isShowingPollComposer = true
        }
        .onChange(of: viewModel.identityChanges.isEmpty) {
                if viewModel.identityChanges.isEmpty {
                    updateIdentityBannerHeight(0)
                }
            }
            // The inline reply banner leaves the timeline and latest button
            // interactive while the user composes a response.
            .overlay(alignment: .bottom) {
                if successorRoomId != nil || (!readOnly && (roomPermissions?.canSendMessages ?? true)) {
                    TimelineBottomBar(
                        compose: compose,
                        viewModel: viewModel,
                        roomId: roomId,
                        threadRootEventId: threadRootEventId,
                        successorRoomId: successorRoomId,
                        onRoomTap: onRoomTap,
                        onSendWillScroll: {
                            pendingScrollToBottom = true
                            showUnreadMarker = false
                        },
                        onHeightChanged: { height in
                            let previous = composeBarHeight
                            let changed = height != previous
                            composeBarHeight = height
                            if !timelineUseLazyVStack {
                                tableProxy.setContentInsets(NSEdgeInsets(
                                    top: identityBannerHeight + topInset, left: 0, bottom: height + 4, right: 0
                                ))
                            }
                            // Only scroll to bottom when the bar grows
                            // (e.g. typing indicator appearing). When it
                            // shrinks, the content margin reduction naturally
                            // keeps the scroll position stable.
                            if changed, height > previous, shouldFollowLatest {
                                if timelineUseLazyVStack {
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                                        lazyVStackScrollPosition.scrollTo(edge: .bottom)
                                    }
                                } else {
                                    #if os(macOS)
                                    tableProxy.scrollToBottom(animated: true)
                                    #endif
                                }
                            }
                        }
                    )
                    #if os(macOS)
                    .background {
                        if !isNearBottom {
                            // Keep older messages legible up to the composer,
                            // then fade them out behind the glass controls.
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0),
                                    .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.96), location: 0.22)
                                ],
                                startPoint: .top, endPoint: .bottom
                            )
                            .padding(.top, -12)
                            .allowsHitTesting(false)
                        }
                    }
                    #endif
                }
            }
            .overlay(alignment: .bottom) {
                ZStack {
                    if !viewModel.typingUsers.isEmpty {
                        TypingIndicatorRowView(users: viewModel.typingUsers,
                                               isAnimating: isActive && !reduceMotion && canReadInWindow && typingScenePhase == .active)
                            .transition(.opacity)
                    }
                }
                .allowsHitTesting(false)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isTypingRevealed)
                .padding(.bottom, composeBarHeight)
            }
            .onChange(of: isTypingRevealed) { _, shouldShow in
                // Scroll to keep the bottom visible when the typing
                // indicator changes the content margin.
                if shouldShow, isNearBottom, timelineUseLazyVStack {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                        lazyVStackScrollPosition.scrollTo(edge: .bottom)
                    }
                }
            }
            .onDrop(
                of: ComposeViewModel.dropTypes,
                isTargeted: dropTargeting
            ) { providers in
                guard !readOnly else { return false }
                guard !providers.isEmpty else { return false }
                compose.handleDropProviders(providers, errorReporter: errorReporter)
                return true
            }
            .overlay {
                if !readOnly, isTimelineDropTargeted {
                    ZStack {
                        Rectangle()
                            .fill(.ultraThinMaterial)
                            .ignoresSafeArea()

                        VStack(spacing: UIArea.message.gap(8)) {
                            Image(systemName: "square.and.arrow.down")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("Drop files to attach")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
        .onChange(of: oneToOne) { _, value in
            timelineActionsRef.isOneToOne = value
        }
        .task(id: roomId) {
            // Fetching room details can require network I/O. It must not gate
            // cached rows, the live timeline or a jump from search.
            let details = await matrixService.roomDetails(roomId: roomId)
            guard !Task.isCancelled else { return }
            roomPermissions = details?.permissions
            timelineActionsRef.permissions = roomPermissions
        }
        .task(id: draftKey) {
            guard !readOnly, threadRootEventId == nil else { return }
            let draft = composeDraftStore.draft(for: draftKey)
            await draft.restoreDraftIfNeeded(roomId: roomId, matrixService: matrixService)
            #if DEBUG && os(iOS)
            draft.stagePhotoFixturesIfRequested(errorReporter)
            #endif
        }
        .task {
            timelineReady = false
            archiveOwner = matrixService.userId()
            if !readOnly {
                compose = composeDraftStore.draft(for: draftKey)
                configureTyping()
            }

            // Bind the timeline action callbacks once. The closures capture
            // @State / @Environment references which remain valid for the
            // lifetime of this view.
            configureTimelineActions()
            compose.editLastHandler = {
                guard let edit = editLastMessageAction else { return false }
                edit()
                return true
            }
            // Cache room summary properties — avoids O(n) room scan on every body evaluation.
            let roomSummary = roomLookup.summary(roomId, in: matrixService.rooms)
            isDirectRoom = roomSummary?.isDirect ?? false
            successorRoomId = roomSummary?.successorRoomId

            if !readOnly, threadRootEventId == nil, let roomSummary {
                viewModel.beginUnreadTracking(count: Int(clamping: roomSummary.lastKnownUnreadCount))
            }

            if let threadRootEventId {
                await viewModel.loadThreadTimeline(rootEventId: threadRootEventId)
                guard !Task.isCancelled, !readOnly else { return }
                await refreshMembers()
                return
            }

            await openAtReadingPosition()
            // Whatever ended that, a scroll by the user or a jump from search,
            // the conversation is open: read marks, the saved position and the
            // members for mentions all wait for this.
            guard archiveOwner == matrixService.userId() else { return }
            guard !Task.isCancelled, !readOnly else { return }
            timelineReady = true
            noteVisibleLiveEdge()
            evaluateHistoryPrefetch()

            // Only mark as read when the user can see the latest messages.
            // If we restored to a saved scroll position mid-history, wait
            // until they scroll to the bottom (handled by onNearBottomChanged).
            if searchJump?.roomID != roomId { markAsReadIfNeeded() }

            // Fetch room members for mention autocomplete
            await refreshMembers()

        }
        .onAppear {
            isTimelineVisible = true
            if isActive, threadRootEventId == nil {
                (matrixService as? MatrixService)?.trackTimeline(visibilityToken, roomId: roomId)
            }
            historyPrefetcher.configure(account: matrixService.userId(), roomId: roomId, focus: viewModel.timelineFocus, active: isActive)
            historyPrefetcher.syncHasReachedStart(viewModel.hasReachedStart)
            if isActive, let pending = offlineFullyReadEventId { advanceFullyReadMarker(to: pending) }
        }
        .onChange(of: isActive, initial: true) { oldActive, nowActive in
            historyPrefetcher.configure(account: matrixService.userId(), roomId: roomId, focus: viewModel.timelineFocus, active: nowActive)
            historyPrefetcher.syncHasReachedStart(viewModel.hasReachedStart)
            #if os(iOS)
            if !timelineUseLazyVStack {
                tableProxy.setActive(nowActive)
            }
            #endif
            if !nowActive {
                if oldActive {
                    saveReadingPosition(persistToArchive: true)
                    if !readOnly { compose.setTypingSink(nil) }
                    if !readOnly, threadRootEventId == nil {
                        compose.persistDraft(roomId: roomId, matrixService: matrixService)
                    }
                }
                (matrixService as? MatrixService)?.trackTimeline(visibilityToken, roomId: nil)
                resumeTask?.cancel()
                resumeTask = nil
                returnToLatestTask?.cancel()
                returnToLatestTask = nil
                returningToLatest = false
                pendingJumpToLatestAfterLive = false
                timelineArrival = nil
                fullyReadDebounceTask?.cancel()
                unreadMarkerDismissTask?.cancel()
                memberRefreshTask?.cancel()
                replyJump?.cancel()
            } else {
                if isTimelineVisible, threadRootEventId == nil {
                    (matrixService as? MatrixService)?.trackTimeline(visibilityToken, roomId: roomId)
                }
                configureTyping()
                if let pending = offlineFullyReadEventId { advanceFullyReadMarker(to: pending) }
                if timelineReady {
                    resumeTask?.cancel()
                    resumeTask = Task { await viewModel.loadTimeline() }
                    markAsReadIfNeeded()
                    evaluateHistoryPrefetch()
                }
            }
        }
        .onChange(of: matrixService.userId()) { _, newAccount in
            historyPrefetcher.configure(account: newAccount, roomId: roomId, focus: viewModel.timelineFocus, active: isActive)
        }
        .onChange(of: viewModel.hasReachedStart) { _, reached in
            historyPrefetcher.syncHasReachedStart(reached)
        }
        .onChange(of: matrixService.isNetworkConnected) { _, connected in
            if connected {
                historyPrefetcher.noteConnectivityRestored()
            }
        }
        .onDisappear {
            saveReadingPosition(persistToArchive: true)
            (matrixService as? MatrixService)?.trackTimeline(visibilityToken, roomId: nil)
            historyPrefetcher.cancel()
            resumeTask?.cancel()
            resumeTask = nil
            isTimelineVisible = false
            returnToLatestTask?.cancel()
            returnToLatestTask = nil
            returningToLatest = false
            pendingJumpToLatestAfterLive = false
            timelineArrival = nil
            fullyReadDebounceTask?.cancel()
            replyJump?.cancel()
            if !readOnly {
                compose.setTypingSink(nil)
                compose.editLastHandler = nil
            }
            if !readOnly, threadRootEventId == nil {
                compose.persistDraft(roomId: roomId, matrixService: matrixService)
            }
            memberRefreshTask?.cancel()
            unreadMarkerDismissTask?.cancel()
            viewModel.firstUnreadMessageId = nil
        }
        .onChange(of: typingScenePhase) { _, phase in
            if phase != .active { saveReadingPosition(persistToArchive: true) }
            if phase != .active, !readOnly, threadRootEventId == nil {
                compose.persistDraft(roomId: roomId, matrixService: matrixService)
            }
        }
        #if os(macOS)
        .onChange(of: canReadInWindow) { _, active in
            if active { markAsReadIfNeeded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            if !readOnly, threadRootEventId == nil {
                compose.persistDraft(roomId: roomId, matrixService: matrixService)
            }
        }
        #endif
        .onChange(of: roomLookup.summary(roomId, in: matrixService.rooms)?.successorRoomId) { _, newValue in
            successorRoomId = newValue
        }
        .onChange(of: viewModel.firstUnreadMessageId) { oldValue, newValue in
            // The marker stays where it is until the user leaves the room or
            // sends something, like Messages and Mail: a line that vanished
            // after five seconds was gone before a long catch-up reached it.
            guard oldValue == nil, newValue != nil else { return }
            showUnreadMarker = true
        }
        .onChange(of: rowSnapshot.membershipCount) {
            guard isActive, !readOnly else { return }
            // A membership event appeared in the timeline (join, leave, etc.).
            // Debounce slightly so rapid-fire events (e.g. a server burst) only
            // trigger one refresh.
            memberRefreshTask?.cancel()
            memberRefreshTask = Task {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                await refreshMembers()
            }
        }
    }

    /// Loads the live timeline, then goes back to where the user had read to.
    /// Ends early once the user scrolls or a search result is to be shown.
    private func openAtReadingPosition() async {
        // Always load the live timeline first — it is reliable and fast.
        let initialUserScrollGen = userScrollGeneration
        isRestoringAnchor = true
        defer { isRestoringAnchor = false }
        await viewModel.loadTimeline()
        guard !Task.isCancelled else { return }

        // Briefly allow the SDK's initial cached live snapshot to arrive
        // before deciding whether a deep saved anchor needs focusOnEvent.
        if viewModel.messages.isEmpty, viewModel.isLoading {
            let waitLimit = ContinuousClock.now + .milliseconds(600)
            while !Task.isCancelled, viewModel.messages.isEmpty, viewModel.isLoading,
                  ContinuousClock.now < waitLimit {
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard !Task.isCancelled else { return }
        }

        if searchJump?.roomID != roomId, !readOnly, !alwaysLoadNewest,
           userScrollGeneration == initialUserScrollGen, let owner = archiveOwner {
            let cached = scrollAnchorStore.anchor(account: owner, roomId: roomId)
            let archived = await ContentArchive.shared.snapshot(.position, account: owner, room: roomId)
            guard !Task.isCancelled, owner == matrixService.userId(),
                  userScrollGeneration == initialUserScrollGen,
                  searchJump?.roomID != roomId else { return }
            let archivedAnchor = archived.flatMap { position -> ScrollAnchor? in
                guard let event = position.event else { return nil }
                return ScrollAnchor(eventId: event, isNearBottom: position.atBottom == true, updated: position.updated)
            }
            let saved = ScrollAnchor.resolve(cached: cached, archived: archivedAnchor)
            let reusedDeepPosition: Bool = {
                #if os(iOS)
                if !timelineUseLazyVStack, !tableProxy.currentIsNearBottom { return true }
                #endif
                return false
            }()
            if reusedDeepPosition {
                isNearBottom = false
            } else {
                let plan = ScrollAnchor.resolveInitialPlan(
                    saved: saved,
                    messages: viewModel.messages,
                    userHasScrolled: userScrollGeneration != initialUserScrollGen
                )
                switch plan {
                case .none:
                    if timelineUseLazyVStack, isNearBottom, userScrollGeneration == initialUserScrollGen {
                        pendingScrollToBottom = true
                    }
                case .saved(let primary, let offset, let fallbacks):
                    if !viewModel.messages.contains(where: { $0.eventID == primary }) {
                        await viewModel.focusOnEvent(eventId: primary)
                    }
                    guard !Task.isCancelled, owner == matrixService.userId(),
                          userScrollGeneration == initialUserScrollGen,
                          searchJump?.roomID != roomId else { return }
                    var restored = await scrollToEventWhenAvailable(
                        primary,
                        restoring: true,
                        offset: offset,
                        expectedUserScrollGeneration: initialUserScrollGen
                    )
                    if !restored, userScrollGeneration == initialUserScrollGen {
                        for fallback in fallbacks {
                            guard viewModel.messages.contains(where: { $0.eventID == fallback }) else { continue }
                            if await scrollToEventWhenAvailable(
                                fallback,
                                restoring: true,
                                offset: nil,
                                expectedUserScrollGeneration: initialUserScrollGen
                            ) {
                                restored = true
                                break
                            }
                            guard userScrollGeneration == initialUserScrollGen else { break }
                        }
                    }
                    if !restored, userScrollGeneration == initialUserScrollGen {
                        let fullyRead = await matrixService.fullyReadEventId(roomId: roomId)
                        guard !Task.isCancelled, owner == matrixService.userId(),
                              userScrollGeneration == initialUserScrollGen,
                              searchJump?.roomID != roomId else { return }
                        if let fullyRead, fullyRead != primary, !fallbacks.contains(fullyRead) {
                            if !viewModel.messages.contains(where: { $0.eventID == fullyRead }) {
                                await viewModel.focusOnEvent(eventId: fullyRead)
                            }
                            guard !Task.isCancelled, owner == matrixService.userId(),
                                  userScrollGeneration == initialUserScrollGen,
                                  searchJump?.roomID != roomId else { return }
                            restored = await scrollToEventWhenAvailable(
                                fullyRead,
                                restoring: true,
                                offset: nil,
                                expectedUserScrollGeneration: initialUserScrollGen
                            )
                        }
                    }
                    if userScrollGeneration == initialUserScrollGen {
                        if restored {
                            #if os(iOS)
                            isNearBottom = timelineUseLazyVStack ? false : tableProxy.currentIsNearBottom
                            #else
                            isNearBottom = false
                            #endif
                        } else {
                            isNearBottom = true
                        }
                    }
                case .fullyReadFallback:
                    let fullyRead = await matrixService.fullyReadEventId(roomId: roomId)
                    guard !Task.isCancelled, owner == matrixService.userId(),
                          userScrollGeneration == initialUserScrollGen,
                          searchJump?.roomID != roomId else { return }
                    if let fullyRead {
                        if !viewModel.messages.contains(where: { $0.eventID == fullyRead }) {
                            await viewModel.focusOnEvent(eventId: fullyRead)
                        }
                        guard !Task.isCancelled, owner == matrixService.userId(),
                              userScrollGeneration == initialUserScrollGen,
                              searchJump?.roomID != roomId else { return }
                        if await scrollToEventWhenAvailable(
                            fullyRead,
                            restoring: true,
                            offset: nil,
                            expectedUserScrollGeneration: initialUserScrollGen
                        ), userScrollGeneration == initialUserScrollGen {
                            #if os(iOS)
                            isNearBottom = timelineUseLazyVStack ? false : tableProxy.currentIsNearBottom
                            #else
                            isNearBottom = false
                            #endif
                        }
                    } else if timelineUseLazyVStack, isNearBottom, userScrollGeneration == initialUserScrollGen {
                        pendingScrollToBottom = true
                    }
                }
            }
        }
    }

    // Kept out of `body`, which Xcode 26 cannot type-check in time with
    // them inline.
    private var isDeleteAlertShown: Binding<Bool> {
        Binding(
            get: { messageToDelete != nil },
            set: { if !$0 { messageToDelete = nil } }
        )
    }

    private var dropTargeting: Binding<Bool> {
        Binding(
            get: { isTimelineDropTargeted },
            set: { targeted in
                guard !readOnly else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    isTimelineDropTargeted = targeted
                }
            }
        )
    }

    // MARK: - Message List

    /// The message list area containing the timeline renderer, overlays,
    /// and shared scroll/pagination change handlers.
    private var messageList: some View {
        timelineRenderer
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: "timeline")
            .overlay(alignment: .top) { loadingMoreOverlay }
            .onChange(of: timelineUpdate) { previous, current in
                guard isActive, previous.version != current.version, current.newest != nil else { return }
                let previousLastID = previous.newest
                let newLastID = current.newest
                guard searchJump?.roomID != roomId else { return }

                // A user scroll can supersede an initial load or a queued send.
                // Receipt and reaction updates do not consume a pending send.
                if pendingScrollToBottom, newLastID != previousLastID {
                    pendingScrollToBottom = false
                    scrollToBottom(animated: previousLastID != nil && !viewModel.isLoading)
                    noteVisibleLiveEdge()
                    return markAsReadIfNeeded()
                }
                // UIKit pins the tail inside the snapshot transaction.
                // A second animated scroll races the next SDK batch.
                #if os(macOS)
                if newLastID != previousLastID, viewModel.timelineFocus == .live,
                   !viewModel.isLoadingMore, shouldFollowLatest {
                    scrollToBottom(animated: previousLastID != nil && !viewModel.isLoading)
                }
                #endif

                if newLastID != previousLastID {
                    noteVisibleLiveEdge()
                    markAsReadIfNeeded()
                }
                evaluateHistoryPrefetch()
            }
            .onChange(of: viewModel.timelineFocus) {
                historyPrefetcher.configure(account: matrixService.userId(), roomId: roomId, focus: viewModel.timelineFocus, active: isActive)
                historyPrefetcher.syncHasReachedStart(viewModel.hasReachedStart)
                if viewModel.timelineFocus == .live {
                    timelineArrival = nil
                    if !pendingJumpToLatestAfterLive {
                        pendingScrollToBottom = true
                    }
                    markAsReadIfNeeded()
                }
            }
            .onChange(of: viewModel.isLoadingMore) {
                // After back-pagination settles, re-check whether a read
                // receipt is needed. During pagination the scroll geometry
                // may report nearBottom = false due to content size changes,
                // causing markAsRead calls to be skipped. Once loading
                // finishes and the scroll settles back at the bottom, this
                // handler ensures the room is marked as read.
                if !viewModel.isLoadingMore {
                    markAsReadIfNeeded()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: applicationDidBecomeActiveNotification)) { _ in
                markAsReadIfNeeded()
            }
            .onChange(of: latestRoomMessage) { previous, current in
                guard isActive, timelineReady, isTimelineVisible, let previous, let current,
                      previous.roomID == current.roomID,
                      current.message.timestamp != previous.message.timestamp
                        || current.message.sender != previous.message.sender
                        || current.message.body != previous.message.body,
                      current.message.sender != matrixService.userId(),
                      viewModel.timelineFocus != .live || !isNearBottom else { return }
                timelineArrival = current
            }
            .onChange(of: isNearBottom) { _, nearBottom in
                if nearBottom, viewModel.timelineFocus == .live {
                    noteVisibleLiveEdge()
                    timelineArrival = nil
                }
            }
            .overlay(alignment: .bottomTrailing) { scrollToBottomButton }
            .overlay { loadingOrEmptyOverlay }
            // A reset or first pagination pass can briefly report an empty
            // room. Delay only the placeholder, never the arriving messages.
            .task(id: emptyConversation) {
                showEmptyConversation = false
                guard emptyConversation else { return }
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                showEmptyConversation = true
            }
            .task(id: viewModel.isLoading && viewModel.messages.isEmpty) {
                showLoadingIndicator = false
                guard viewModel.isLoading, viewModel.messages.isEmpty else { return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                showLoadingIndicator = true
            }
            .overlay {
                if reactionPickerMessageId != nil {
                    ReactionPickerOverlay(
                        bubbleFrame: reactionPickerBubbleFrame,
                        isOutgoing: reactionPickerIsOutgoing,
                        onSelect: { emoji in
                            if let messageId = reactionPickerMessageId {
                                RecentEmojiStore.shared.recordUsage(emoji)
                                timelineActionsRef.toggleReaction(messageId, emoji)
                            }
                        },
                        onDismiss: {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                                reactionPickerMessageId = nil
                            }
                        }
                    )
                }
            }
    }

    /// Populates the stable ``TimelineActions`` instance with the current
    /// closures and values. Called once from `.task` to bind the callbacks
    /// that capture `@State` / `@Environment` references. Because the
    /// instance identity is stable, re-injecting it into the environment
    /// does not invalidate child views.
    private func configureTimelineActions() {
        let actions = timelineActionsRef
        actions.isMessagePinned = { [matrixService, roomId, roomLookup] event in
            roomLookup.summary(roomId, in: matrixService.rooms)?.pinnedEventIds.contains(event) == true
        }
        actions.openSpaceLink = { url in
            guard let owner = matrixService.userId(),
                  let room = roomLookup.summary(roomId, in: matrixService.rooms),
                  let rule = SpaceLinkRule.match(url, spaces: room.parentSpaceIds, rules: SpaceLinkRule.load(owner)) else { return false }
            rule.open(url)
            return true
        }
        actions.historyAvailable = {
            guard let account = matrixService.userId() else { return false }
            let key = MessageRevisions.key(account)
            return UserDefaults.standard.bool(forKey: key) || UserDefaults.standard.bool(forKey: key + ".saved")
        }
        actions.showHistory = { historyTarget = $0 }
        actions.showReaders = { readerTarget = $0 }
        actions.toggleReaction = { messageId, key in
            guard !messageId.hasPrefix(TimelineMessage.livePrefix) else { return }
            guard !self.readOnly else { return }
            Task { await self.viewModel.toggleReaction(messageId: messageId, key: key) }
        }
        actions.retrySend = { messageId in
            Task { await self.viewModel.retrySend(messageId: messageId) }
        }
        actions.cancelSend = { messageId in
            Task { await self.viewModel.cancelSend(messageId: messageId) }
        }
        actions.tapReply = { self.focusedMessageId = $0 }
        actions.reply = { message in
            guard !self.readOnly, !message.isLive else { return }
            withAnimation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.15)) {
                self.compose.replyingTo = message
            }
        }
        actions.avatarDoubleTap = { message in
            self.onUserTap?(UserProfile(message: message))
        }
        actions.userTap = { userId in
            let member = self.compose.members.first(where: { $0.userId == userId })
            let profile = member.map { UserProfile(member: $0) }
                ?? UserProfile(userId: userId)
            self.onUserTap?(profile)
        }
        actions.roomTap = onRoomTap
        actions.mediaNeighbours.roomId = roomId
        actions.mediaNeighbours.timeline = viewModel
        actions.mediaNeighbours.service = matrixService
        actions.mediaNeighbours.openMessage = { [focus = $focusedMessageId] event in
            focus.wrappedValue = event
        }
        actions.openThread = { rootEventId in
            onOpenThread?(rootEventId)
        }
        actions.inThread = threadRootEventId != nil
        actions.respondToPoll = { pollId, answerIds in
            Task { await viewModel.respondToPoll(pollStartEventId: pollId, answerIds: answerIds) }
        }
        actions.endPoll = { pollId in
            Task { await viewModel.endPoll(pollStartEventId: pollId) }
        }
        actions.contextAction = { action in
            self.handleContextAction(action)
        }
        actions.presentReactionPicker = { messageId, bubbleFrame, isOutgoing in
            guard !self.readOnly else { return }
            // `bubbleFrame` is in global coordinates; the overlay converts it.
            self.reactionPickerBubbleFrame = bubbleFrame
            self.reactionPickerIsOutgoing = isOutgoing
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                self.reactionPickerMessageId = messageId
            }
        }
        actions.updateReactionPickerFrame = { messageId, bubbleFrame in
            // Track the bubble only while its picker is open, so the picker
            // follows the message across layout changes (e.g. window resize).
            guard messageId == self.reactionPickerMessageId else { return }
            self.reactionPickerBubbleFrame = bubbleFrame
        }
        actions.permissions = roomPermissions
        actions.currentUserID = matrixService.userId()
    }

    private func saveReadingPosition(persistToArchive: Bool = true) {
        guard timelineReady, !isRestoringAnchor, !readOnly, threadRootEventId == nil, searchJump?.roomID != roomId,
              let owner = archiveOwner, owner == matrixService.userId() else { return }
        let now = Date()
        let anchor: ScrollAnchor
        #if os(iOS)
        if !timelineUseLazyVStack {
            if let captured = tableProxy.topVisibleAnchor() {
                anchor = ScrollAnchor(
                    eventId: captured.eventId,
                    isNearBottom: isNearBottom,
                    updated: now,
                    offset: isNearBottom ? nil : captured.offset,
                    fallbackEventIds: captured.fallbacks
                )
            } else if isNearBottom, let event = viewModel.messages.last?.eventID {
                anchor = ScrollAnchor(eventId: event, isNearBottom: true, updated: now)
            } else {
                return
            }
        } else {
            guard let event = lazyVStackScrollPosition.viewID(type: String.self).flatMap({ id in
                viewModel.messages.first(where: { $0.id == id })?.eventID
            }) ?? (isNearBottom ? viewModel.messages.last?.eventID : nil) else { return }
            anchor = ScrollAnchor(eventId: event, isNearBottom: isNearBottom, updated: now)
        }
        #else
        guard let eventId = (timelineUseLazyVStack
            ? lazyVStackScrollPosition.viewID(type: String.self).flatMap { id in
                viewModel.messages.first(where: { $0.id == id })?.eventID
            }
            : tableProxy.topVisibleEventId()) ?? (isNearBottom ? viewModel.messages.last?.eventID : nil)
        else { return }
        anchor = ScrollAnchor(eventId: eventId, isNearBottom: isNearBottom, updated: now)
        #endif
        // A live row's ID means nothing later or on another device. Those rows
        // are always last, so the event before them stands for the place.
        let isLive = anchor.eventId.hasPrefix(TimelineMessage.livePrefix)
        let event = isLive
            ? viewModel.messages.last { !$0.isLive }?.eventID : anchor.eventId
        guard let event else { return }
        scrollAnchorStore.save(account: owner, roomId: roomId, anchor: ScrollAnchor(
            eventId: event, isNearBottom: anchor.isNearBottom, updated: anchor.updated, offset: isLive ? nil : anchor.offset,
            fallbackEventIds: anchor.fallbackEventIds.filter { !$0.hasPrefix(TimelineMessage.livePrefix) }))
        guard persistToArchive else { return }
        let atBottom = anchor.isNearBottom
        Task(priority: .utility) { [roomId] in
            await ContentArchive.shared.savePosition(account: owner, room: roomId, event: event, atBottom: atBottom, date: now)
        }
    }

    #if os(iOS)
    private var loadsHistoryByHand: Bool {
        historyPrefetcher.isPausedForNoProgress || !SystemConditions.shared.now.mayPrefetch
    }
    #endif

    private func evaluateHistoryPrefetch() {
        #if os(iOS)
        guard isActive, !readOnly, !timelineUseLazyVStack, SystemConditions.shared.now.mayPrefetch else { return }
        let vm = viewModel
        let metrics = tableProxy.viewportMetrics()
        let snapshot = TimelineHistoryPrefetcher.ViewportSnapshot(
            distanceToTop: metrics?.distanceToTop ?? 0,
            viewportHeight: metrics?.viewportHeight ?? 0,
            topVisibleRowIndex: metrics?.topVisibleRowIndex,
            rowCount: metrics?.rowCount ?? vm.messages.count,
            hasReachedStart: vm.hasReachedStart,
            isLive: vm.timelineFocus == .live,
            isNearBottom: isNearBottom
        )
        historyPrefetcher.configure(account: matrixService.userId(), roomId: roomId, focus: vm.timelineFocus, active: isActive)
        historyPrefetcher.syncHasReachedStart(vm.hasReachedStart)
        historyPrefetcher.requestIfNeeded(
            snapshot: snapshot,
            focus: vm.timelineFocus,
            currentState: { (vm.messages.count, vm.messages.first?.eventID, vm.hasReachedStart) },
            fetch: { await vm.prefetchMoreHistory() }
        )
        #endif
    }

    private func requestManualHistoryPagination() {
        #if os(iOS)
        guard isActive, !readOnly, !timelineUseLazyVStack, !viewModel.hasReachedStart else { return }
        historyPrefetcher.configure(account: matrixService.userId(), roomId: roomId, focus: viewModel.timelineFocus, active: isActive)
        historyPrefetcher.syncHasReachedStart(viewModel.hasReachedStart)
        let vm = viewModel
        historyPrefetcher.requestManualPagination(
            focus: vm.timelineFocus,
            currentState: { (vm.messages.count, vm.messages.first?.eventID, vm.hasReachedStart) },
            fetch: { await vm.loadMoreHistory() }
        )
        #endif
    }

    #if os(iOS)
    private var initialRestoreAnchor: (id: String, offset: CGFloat?)? {
        guard !readOnly, threadRootEventId == nil, !alwaysLoadNewest,
              searchJump?.roomID != roomId,
              let owner = matrixService.userId(),
              let anchor = scrollAnchorStore.anchor(account: owner, roomId: roomId),
              !anchor.isNearBottom,
              let target = anchor.resolvedTarget(in: viewModel.messages),
              let row = cachedMessageRows.first(where: { $0.message.eventID == target.eventId })
        else { return nil }
        return (id: row.id, offset: target.offset)
    }

    private var heightCacheKey: (account: String, roomId: String)? {
        guard threadRootEventId == nil, !readOnly, let owner = matrixService.userId() else { return nil }
        return (account: owner, roomId: roomId)
    }
    #endif

    /// Marks the room as read when the user can see the latest messages.
    /// Guards on near-bottom, app-active, and non-read-only state.
    private func noteVisibleLiveEdge() {
        guard isActive, timelineReady, isTimelineVisible, viewModel.timelineFocus == .live, isNearBottom else { return }
        seenLiveEdge = timelineUpdate.newest
    }

    private func markAsReadIfNeeded() {
        // The end of what was loaded around an old message is not the end of
        // the conversation, and this marks all of it.
        guard isActive, !manualRead, canReadInWindow, !readOnly, threadRootEventId == nil, isNearBottom, viewModel.timelineFocus == .live, PlatformActions.isAppActive,
              matrixService.canSendReadMarkers else { return }
        Task {
            guard isActive, !manualRead, isTimelineVisible, isNearBottom, canReadInWindow, await matrixService.markAsReadSuccessfully(roomId: roomId, sendPublicReceipt: sendReadReceipts) else { return }
            DeliveredNotifications.remove(forRoom: roomId)
        }
    }

    /// Called while scrolling close to the last message.
    ///
    /// Loads newer messages, and once there are none, goes from the messages
    /// around an event back to the live timeline: only that one gets new
    /// messages. Not right after the last page, whose rows may still be on
    /// their way and are yet to be read.
    private func loadMoreFuture() {
        guard !viewModel.isLoading else { return }
        if viewModel.hasReachedEnd {
            guard viewModel.timelineFocus != .live,
                  Date.now.timeIntervalSince(reachedEndAt) > 1 else { return }
            Task { await viewModel.returnToLive() }
            return
        }
        Task {
            await viewModel.loadMoreFuture()
            if viewModel.hasReachedEnd { reachedEndAt = .now }
        }
    }

    /// Whether the renderers need not ask for anything newer.
    private var isAtLiveEnd: Bool {
        viewModel.hasReachedEnd && viewModel.timelineFocus == .live
    }

    @ViewBuilder
    private var timelineRenderer: some View {
        if timelineUseLazyVStack {
            TimelineLazyVStackView(
                rows: cachedMessageRows,
                rowsRevision: rowSnapshot.revision,
                showUnreadMarker: showUnreadMarker,
                firstUnreadMessageId: viewModel.firstUnreadMessageId,
                highlightedMessageId: highlightedMessageId,
                showURLPreviews: showURLPreviews,
                actions: timelineActionsRef,
                onNearBottomChanged: { nearBottom in
                    if !nearBottom { pendingScrollToBottom = false }
                    isNearBottom = nearBottom
                    markAsReadIfNeeded()
                },
                onPaginateBackward: {
                    guard !viewModel.isLoadingMore, !viewModel.hasReachedStart else { return }
                    Task { await viewModel.loadMoreHistory() }
                },
                onPaginateForward: { loadMoreFuture() },
                onNewestVisibleRow: { row in
                    advanceFullyReadMarker(to: row.message.eventID)
                },
                onScrollSettled: { markAsReadIfNeeded() },
                isLoadingMore: viewModel.isLoadingMore,
                hasReachedEnd: isAtLiveEnd,
                isLive: viewModel.timelineFocus == .live,
                bottomContentMargin: composeBarHeight + 4,
                topContentMargin: identityBannerHeight,
                typingIndicatorShown: isTypingRevealed,
                scrollPosition: $lazyVStackScrollPosition
            )
        } else {
            #if os(iOS)
            TimelineTableViewRepresentable(
                changedIDs: rowSnapshot.changedIDs,
                messagesVersion: rowSnapshot.revision,
                heightCacheKey: heightCacheKey,
                isActive: isActive,
                initialRestoreAnchor: initialRestoreAnchor,
                rows: cachedMessageRows,
                hasReachedEnd: isAtLiveEnd,
                isLive: viewModel.timelineFocus == .live,
                showUnreadMarker: showUnreadMarker,
                firstUnreadMessageId: viewModel.firstUnreadMessageId,
                highlightedMessageId: highlightedMessageId,
                showURLPreviews: showURLPreviews,
                actions: timelineActionsRef,
                typingIndicatorShown: isTypingRevealed,
                onAppear: { row in advanceFullyReadMarker(to: row.message.eventID) },
                onNearBottomChanged: { nearBottom in
                    if !nearBottom { pendingScrollToBottom = false }
                    isNearBottom = nearBottom
                    markAsReadIfNeeded()
                },
                onNearTopChanged: { nearTop in
                    isNearTopOfHistory = nearTop
                },
                onViewportChanged: {
                    evaluateHistoryPrefetch()
                },
                onUserScrollGesture: {
                    userScrollGeneration &+= 1
                    historyPrefetcher.noteUserScroll()
                },
                onScrollSettled: {
                    saveReadingPosition(persistToArchive: false)
                    evaluateHistoryPrefetch()
                },
                onPaginateBackward: {
                    if loadsHistoryByHand {
                        requestManualHistoryPagination()
                    } else {
                        evaluateHistoryPrefetch()
                    }
                },
                onPaginateForward: { loadMoreFuture() },
                scrollProxy: tableProxy
            )
            .ignoresSafeArea()
            #else
            TimelineTableViewRepresentable(
                changedIDs: rowSnapshot.changedIDs,
                messagesVersion: rowSnapshot.revision,
                rows: cachedMessageRows,
                hasReachedEnd: isAtLiveEnd,
                isLive: viewModel.timelineFocus == .live,
                showUnreadMarker: showUnreadMarker,
                firstUnreadMessageId: viewModel.firstUnreadMessageId,
                highlightedMessageId: highlightedMessageId,
                showURLPreviews: showURLPreviews,
                actions: timelineActionsRef,
                typingIndicatorShown: isTypingRevealed,
                onAppear: { row in advanceFullyReadMarker(to: row.message.eventID) },
                onNearBottomChanged: { nearBottom in
                    if !nearBottom { pendingScrollToBottom = false }
                    isNearBottom = nearBottom
                    markAsReadIfNeeded()
                },
                onPaginateBackward: {
                    guard !viewModel.isLoadingMore, !viewModel.hasReachedStart else { return }
                    Task { await viewModel.loadMoreHistory() }
                },
                onPaginateForward: { loadMoreFuture() },
                scrollProxy: tableProxy
            )
            .ignoresSafeArea()
            #endif
        }
    }

    @ViewBuilder
    private var loadingMoreOverlay: some View {
        #if os(iOS)
        let shouldShow = viewModel.isLoadingMore && !viewModel.isLoading && !viewModel.messages.isEmpty
            && (timelineUseLazyVStack || isNearTopOfHistory)
        #else
        let shouldShow = viewModel.isLoadingMore && !viewModel.isLoading && !viewModel.messages.isEmpty
        #endif
        if shouldShow {
            ProgressView()
                .controlSize(.small)
                .padding(UIArea.message.gap(8))
                .glassEffect(.regular, in: .circle)
                .padding(.vertical, UIArea.message.gap(8))
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
        } else {
            #if os(iOS)
            if isActive && !readOnly && !timelineUseLazyVStack
                && isNearTopOfHistory
                && loadsHistoryByHand
                && !viewModel.hasReachedStart
                && !viewModel.isLoading
                && !viewModel.isLoadingMore
                && !viewModel.messages.isEmpty {
                Button("Load Earlier Messages", systemImage: "arrow.up.circle") {
                    requestManualHistoryPagination()
                }
                .font(.footnote.weight(.medium))
                .buttonStyle(.glass)
                .padding(.top, topInset + identityBannerHeight + UIArea.message.gap(8))
                .frame(maxWidth: .infinity)
            }
            #endif
        }
    }

    private struct TimelineArrival: Equatable {
        let roomID: String
        let message: RoomSummary.ChatMessagePreview
    }

    private var latestRoomMessage: TimelineArrival? {
        guard threadRootEventId == nil, !readOnly,
              let message = roomLookup.summary(roomId, in: matrixService.rooms)?.latestChatMessage else { return nil }
        return TimelineArrival(roomID: roomId, message: message)
    }

    private var timelineUnreadCount: UInt {
        guard threadRootEventId == nil, !readOnly else { return 0 }
        if viewModel.timelineFocus == .live {
            if isNearBottom { return 0 }
            if let seenLiveEdge, timelineUpdate.newest == seenLiveEdge { return 0 }
        }
        return roomLookup.summary(roomId, in: matrixService.rooms)?.notificationCount ?? 0
    }

    @ViewBuilder
    private var timelineArrivalPreview: some View {
        if showTimelinePreview, let arrival = timelineArrival, arrival.roomID == roomId {
            let preview = timelinePreviewPrivacy.banner(roomName: roomName, author: arrival.message.author,
                                                        message: arrival.message.body, isDirect: oneToOne)
            VStack(alignment: .leading, spacing: 2) {
                Text(preview.title).font(.caption.bold()).lineLimit(1)
                Text(preview.body).font(.caption).lineLimit(2)
            }
            .padding(8)
            .frame(maxWidth: 240, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .allowsHitTesting(false)
        }
    }

    // MARK: - Scroll to bottom button

    @ViewBuilder
    private var scrollToBottomButton: some View {
        if viewModel.timelineFocus != .live || !isNearBottom {
            HStack(alignment: .bottom, spacing: 8) {
                timelineArrivalPreview
                jumpToLatestButton
            }
            .padding(.bottom, max(56, composeBarHeight + 16))
            .padding(.trailing, UIArea.message.gap(16))
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var jumpToLatestButton: some View {
        let count = timelineUnreadCount
        return Button {
            userScrollGeneration &+= 1
            if viewModel.timelineFocus != .live {
                guard !returningToLatest else { return }
                returningToLatest = true
                pendingJumpToLatestAfterLive = true
                returnToLatestTask = Task {
                    await viewModel.returnToLive()
                    guard !Task.isCancelled else { return }
                    returningToLatest = false
                    returnToLatestTask = nil
                    if isTimelineVisible, isActive, viewModel.timelineFocus == .live {
                        pendingJumpToLatestAfterLive = false
                        jumpToLatest()
                    } else {
                        pendingJumpToLatestAfterLive = false
                    }
                }
            } else {
                jumpToLatest()
            }
        } label: {
            Group {
                if returningToLatest {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: viewModel.timelineFocus != .live ? "arrow.uturn.down" : "arrow.down")
                        .font(.body.weight(.semibold))
                }
            }
            .frame(width: UIArea.message.size(28), height: UIArea.message.size(28))
        }
        .disabled(returningToLatest)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel(viewModel.timelineFocus != .live ? "Return to Latest Messages" : "Scroll to Latest Messages")
        .accessibilityValue(count > 0 ? Text("^[\(count) unread message](inflect: true)") : Text(""))
        .overlay(alignment: .topTrailing) {
            if count > 0 && timelineBadge != .hidden {
                TimelineUnreadBadge(count: count, style: timelineBadge, rgb: timelineDotRGB)
                    .offset(x: 5, y: -5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var emptyConversation: Bool {
        viewModel.messages.isEmpty && !viewModel.isLoading && !viewModel.isLoadingMore
    }

    @ViewBuilder
    private var loadingOrEmptyOverlay: some View {
        if viewModel.messages.isEmpty && errorReporter.needsSignIn {
            ContentUnavailableView {
                Label("Session expired", systemImage: "person.crop.circle.badge.exclamationmark")
            } description: {
                Text("Sign in again to load this conversation.")
            } actions: {
                SignInAgainButton().buttonStyle(.borderedProminent)
            }
        } else if viewModel.isLoading && viewModel.messages.isEmpty && showLoadingIndicator {
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if emptyConversation && showEmptyConversation {
            ContentUnavailableView(
                "No Messages Yet",
                systemImage: "text.bubble",
                description: Text("Send a message to get the conversation started.")
            )
        }
    }

    private var canAnnounceTyping: Bool {
        isActive && canReadInWindow && !readOnly && sendTypingNotifications && typingScenePhase == .active && matrixService.isNetworkConnected
    }

    private func configureTyping() {
        guard canAnnounceTyping else { compose.setTypingSink(nil); return }
        compose.setTypingSink { [matrixService, roomId] active in
            Task { await matrixService.sendTypingNotice(roomId: roomId, isTyping: active) }
        }
    }

    private var shouldFollowLatest: Bool {
        #if os(iOS)
        if !timelineUseLazyVStack { return tableProxy.pinnedToLatest }
        #endif
        return isNearBottom
    }

    // MARK: - Scroll Dispatch

    /// Scrolls to the bottom of the timeline, dispatching to the active
    /// renderer (NSTableView or LazyVStack).
    private func jumpToLatest() {
        #if os(iOS)
        if !timelineUseLazyVStack {
            tableProxy.jumpToLatest()
            return
        }
        #endif
        scrollToBottom()
    }

    private func scrollToBottom(animated: Bool = true) {
        if timelineUseLazyVStack {
            if animated {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    lazyVStackScrollPosition.scrollTo(edge: .bottom)
                }
            } else {
                lazyVStackScrollPosition.scrollTo(edge: .bottom)
            }
        } else {
            tableProxy.scrollToBottom(animated: animated)
        }
    }

    /// Scrolls to a specific row by message ID, dispatching to the active
    /// renderer.
    private func scrollToRow(id: String, animated: Bool = true) {
        if timelineUseLazyVStack {
            if animated {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) {
                    lazyVStackScrollPosition.scrollTo(id: id, anchor: .center)
                }
            } else {
                lazyVStackScrollPosition.scrollTo(id: id, anchor: .center)
            }
        } else {
            tableProxy.scrollToRow(id: id, animated: animated)
        }
    }

    // MARK: - Scroll-to-Event Helpers

    /// Wait for both the event model and the rendered row. The event model
    /// can update one observation cycle before the row cache, so treating
    /// that short gap as a missing message caused intermittent false alerts.
    @discardableResult
    private func scrollToEventWhenAvailable(
        _ eventId: String,
        restoring: Bool = false,
        offset: CGFloat? = nil,
        expectedUserScrollGeneration: UInt? = nil
    ) async -> Bool {
        if let expected = expectedUserScrollGeneration, userScrollGeneration != expected {
            return false
        }
        // A failed SDK focus leaves the live timeline in place and reports its
        // own error. Do not wait another twelve seconds for a nonexistent row.
        if viewModel.timelineFocus != .focusedOnEvent(eventId),
           !viewModel.messages.contains(where: { $0.eventID == eventId }), !viewModel.isLoading {
            return false
        }
        let deadline = ContinuousClock.now + .seconds(12)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if let expected = expectedUserScrollGeneration, userScrollGeneration != expected {
                return false
            }
            if let message = viewModel.messages.first(where: { $0.eventID == eventId }) {
                if cachedMessageRows.contains(where: { $0.id == message.id }) {
                    if let expected = expectedUserScrollGeneration, userScrollGeneration != expected {
                        return false
                    }
                    #if os(iOS)
                    if !timelineUseLazyVStack {
                        let positioned = restoring ? tableProxy.restoreTopAnchor(id: message.id, offset: offset, animated: false)
                            : tableProxy.scrollToRow(id: message.id, animated: !reduceMotion)
                        guard positioned else {
                            do { try await Task.sleep(for: .milliseconds(40)) } catch { return false }
                            continue
                        }
                    } else {
                        scrollToRow(id: message.id)
                    }
                    #else
                    if timelineUseLazyVStack {
                        scrollToRow(id: message.id, animated: !restoring)
                    } else if !tableProxy.scrollToRow(id: message.id, animated: !restoring) {
                        do { try await Task.sleep(for: .milliseconds(40)) } catch { return false }
                        continue
                    }
                    #endif
                    if restoring { return true }
                    // Once the scroll has brought it in, so the lift is seen.
                    try? await Task.sleep(for: .milliseconds(reduceMotion ? 0 : 280))
                    guard !Task.isCancelled else { return true }
                    highlightedMessageId = eventId
                    return true
                }
            }
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return false }
        }
        return false
    }

    // MARK: - Fully-Read Marker

    /// Debounces fully-read receipt advancement as messages appear on screen.
    /// Only advances forward (to later messages in the timeline), never backward.
    ///
    /// This sends the `m.fully_read` receipt which tracks the user's read position
    /// across devices. It is separate from `markAsRead` which sends `m.read` to
    /// clear the room's unread badge.
    private var canAdvanceFullyRead: Bool {
        isActive && !manualRead && canReadInWindow && isTimelineVisible && !readOnly && threadRootEventId == nil
            && typingScenePhase == .active && PlatformActions.isAppActive
    }

    private func advanceFullyReadMarker(to eventId: String) {
        guard canAdvanceFullyRead else { return }
        guard eventId.hasPrefix("$"), eventId != lastFullyReadEventId else { return }
        // Only advance if this event is later in the timeline than the last
        // marker. Searched from the end, where the marker nearly always is:
        // this runs for every row that scrolls into view.
        if let lastId = lastFullyReadEventId,
           let later = viewModel.messages.last(where: { $0.eventID == lastId || $0.eventID == eventId }),
           later.eventID == lastId {
            return
        }

        if let pending = offlineFullyReadEventId, pending != eventId,
           let later = viewModel.messages.last(where: { $0.eventID == pending || $0.eventID == eventId }),
           later.eventID == pending { return }

        // Offline nothing is recorded: the furthest read is kept, and sent
        // once back online.
        guard matrixService.canSendReadMarkers else {
            keepOffline(eventId)
            return
        }
        keepOffline(eventId)
        fullyReadDebounceTask?.cancel()
        fullyReadDebounceTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, canAdvanceFullyRead else { return }
            // Gone offline meanwhile: kept for when it is back.
            guard matrixService.canSendReadMarkers else {
                keepOffline(eventId)
                return
            }
            await viewModel.sendFullyReadReceipt(upTo: eventId)
            if !Task.isCancelled, viewModel.acknowledgedFullyReadEventID == eventId {
                lastFullyReadEventId = eventId
                if offlineFullyReadEventId == eventId { offlineFullyReadEventId = nil }
            }
        }
    }

    /// Keeps the furthest of what was read offline.
    private func keepOffline(_ eventId: String) {
        if let kept = offlineFullyReadEventId,
           let later = viewModel.messages.last(where: { $0.eventID == kept || $0.eventID == eventId }),
           later.eventID == kept {
            return
        }
        offlineFullyReadEventId = eventId
    }

    // MARK: - Edit Last Message

    /// Returns a closure that starts editing the current user's most recent
    /// text message, or `nil` when the compose bar is hidden or no editable
    /// message exists.
    private var editLastMessageAction: (() -> Void)? {
        guard !readOnly else { return nil }
        guard let message = viewModel.messages.last(where: { $0.isOutgoing && $0.kind == .text }) else {
            return nil
        }
        return {
            handleContextAction(.edit(message))
        }
    }

    // MARK: - Reply From the Keyboard

    /// Moves the reply to an older (-1) or newer (+1) message; past the
    /// newest there is no reply.
    private func stepReply(_ step: Int) {
        guard compose.editingMessage == nil else { return }
        let current = compose.replyingTo?.eventID
        if let target = Self.replyTarget(from: current, step: step, in: viewModel.messages) {
            handleContextAction(.reply(target))
            scrollToRow(id: target.id)
        } else if current != nil, step > 0 {
            compose.cancelReply()
        }
    }

    static func replyTarget(from current: String?, step: Int, in messages: [TimelineMessage]) -> TimelineMessage? {
        let candidates = messages.filter { !$0.isSystemEvent && $0.kind != .redacted && $0.eventID.hasPrefix("$") }
        guard let index = candidates.firstIndex(where: { $0.eventID == current }) else {
            return step < 0 ? candidates.last : nil
        }
        let next = max(0, index + step)
        return next < candidates.count ? candidates[next] : nil
    }

    // MARK: - Context Action Handler

    private func handleContextAction(_ action: TimelineRowContextAction) {
        if readOnly {
            switch action {
            case .reply, .replyInThread, .edit, .togglePin, .delete: return
            default: break
            }
        }
        switch action {
        case .reply(let message):
            guard !message.isLive else { return }
            withAnimation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.15)) {
                compose.replyingTo = message
            }
        case .replyInThread(let message):
            onOpenThread?(message.eventID)
        case .forward(let message):
            messageToForward = message
        case .selectText(let text):
            selectionTarget = MessageSelection(text: text)
        case .copy(let text):
            PlatformActions.copy(text)
        case .copyLink(let eventId):
            let server = RoomSummary.server(ofUser: matrixService.userId())
            PlatformActions.copy(RoomSummary.matrixToURL(roomId: roomId, eventId: eventId, via: server).absoluteString)
        case .viewSource(let eventId):
            Task {
                if let source = await viewModel.eventSource(eventId: eventId) {
                    messageSource = MessageSource(original: source.original, latestEdit: source.latestEdit)
                }
            }
        case .togglePin(let eventId):
            let isPinned = roomLookup.summary(roomId, in: matrixService.rooms)?
                .pinnedEventIds.contains(eventId) ?? false
            Task {
                if isPinned {
                    await viewModel.unpin(eventId: eventId)
                } else {
                    await viewModel.pin(eventId: eventId)
                }
            }
        case .edit(let message):
            compose.beginEdit(message)
        case .saveMedia(let message):
            guard let mediaInfo = message.mediaInfo else { break }
            Task {
                do {
                    try await MediaFileHelper.saveToFile(
                        mediaInfo: mediaInfo, matrixService: matrixService,
                        contentTypes: Self.contentTypes(for: message)
                    )
                } catch {
                    errorReporter.report(.mediaSaveFailed(
                        filename: mediaInfo.filename,
                        reason: error.readableDescription
                    ))
                }
            }
        case .report(let message):
            messageToReport = message
        case .delete(let message):
            messageToDelete = message
        }
    }

    /// Resolves allowed UTTypes for saving a media message to disk.
    private static func contentTypes(for message: TimelineMessage) -> [UTType] {
        switch message.kind {
        case .image:
            return [.image]
        case .video:
            return [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        case .audio:
            return [.audio, .mp3, .mpeg4Audio, .wav, .aiff]
        default:
            if let mime = message.mediaInfo?.mimetype, let type = UTType(mimeType: mime) {
                return [type]
            }
            let ext = ((message.mediaInfo?.filename ?? "") as NSString).pathExtension
            if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
                return [type]
            }
            return [.data]
        }
    }

    // (Backward pagination is now handled by TimelineTableViewController's
    // scroll detection, not by a sentinel view.)

    // MARK: - Filtering

    private func refreshMembers() async {
        let members = await matrixService.roomMembers(roomId: roomId)
        guard !Task.isCancelled else { return }
        if let summary = roomLookup.summary(roomId, in: matrixService.rooms) {
            let peer = summary.directUserId
            let avatar = (summary.isOneToOne || members.count == 2)
                ? members.first(where: { $0.userId == peer })?.avatarURL : nil
            if let peer, let avatar, !avatar.isEmpty {
                if summary.memberPicture?.userID != peer || summary.memberPicture?.url != avatar {
                    summary.memberPicture = (peer, avatar)
                }
            } else if !members.isEmpty, summary.memberPicture != nil {
                summary.memberPicture = nil
            }
        }
        compose.members = members
        timelineActionsRef.readerProfiles.byID = Dictionary(members.map { ($0.userId, $0) },
                                                            uniquingKeysWith: { _, latest in latest })
    }


}

extension EnvironmentValues {
    /// The height of what floats over the top of a conversation.
    @Entry var timelineTopInset: CGFloat = 0
}

private extension View {
    /// The iPhone's conversation runs to the edges of the screen, the Mac's
    /// under the toolbar.
    func reachesUnderBars() -> some View {
        #if os(iOS)
        ignoresSafeArea()
        #else
        ignoresSafeArea(edges: .top)
        #endif
    }
}

/// Hints describe one published version; skipped versions require a full rebuild.
@MainActor
private final class TimelineViewRowCache {
    private let cache: TimelineRowCache
    private var version: UInt?

    init(cache: TimelineRowCache = TimelineRowCache()) {
        self.cache = cache
    }

    func snapshot(_ key: TimelineRowCache.Key, changedIDs: Set<String>?,
                  messages: @autoclosure () -> [TimelineMessage]) -> TimelineRowCache.Snapshot {
        let consecutive = version.map { $0 &+ 1 == key.version } ?? false
        let snapshot = cache.snapshot(key, changedIDs: consecutive ? changedIDs : nil, messages: messages())
        version = key.version
        return snapshot
    }
}

/// Keyboard replies, a restored draft's reply and the source sheet, apart from
/// a body the compiler already struggles with.
private struct MessageExtras: ViewModifier {
    let compose: ComposeViewModel
    let messages: [TimelineMessage]
    let stepReply: ((Int) -> Void)?
    @Binding var source: MessageSource?

    func body(content: Content) -> some View {
        content
            .focusedValue(\.stepReply, stepReply)
            .onChange(of: compose.pendingReplyEventId) { compose.resolvePendingReply(in: messages) }
            .onChange(of: compose.editingMessage == nil) { compose.resolvePendingReply(in: messages) }
            .onChange(of: messages.count) { compose.resolvePendingReply(in: messages) }
            .sheet(item: $source) { MessageSourceSheet(source: $0) }
    }
}
