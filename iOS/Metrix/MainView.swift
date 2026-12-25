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

import RelayInterface
import RelayKit
import SwiftUI
import ActivityKit

/// The iOS root after sign-in: the room list and the conversation, in a
/// split view that is a navigation stack on iPhone and two columns on iPad.
///
/// The Mac's main view builds a window with an inspector column, a toolbar
/// title capsule and menu commands; here the same shared lists and timeline
/// sit in iOS navigation, and what the Mac puts in side columns opens as
/// sheets.
struct MainView: View {
    @AppStorage(CreationAction.key) private var firstAction = CreationAction.message
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @Environment(AppActions.self) private var appActions
    @Environment(\.callManager) private var callManager
    @Environment(ConversationFocus.self) private var conversationFocus
    @Environment(\.scrollAnchorStore) private var scrollAnchorStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var selectedRoomId: String?
    @State private var checkedRoom: String?
    @State private var mountedPool = MountedConversationPool(capacity: 4)
    @State private var mountedModels: [String: any TimelineViewModelProtocol] = [:]
    @Bindable private var uploads = UploadsRequest.shared
    @State private var showingSpaces = false
    /// Opened by the grabber, the Spaces rise out of it.
    @State private var spacesFromGrabber = false
    @Namespace private var transition
    @State private var spaceAction: SpaceSheetAction?
    @State private var selectedSpaceId: String?
    @State private var focusedMessageId: String?
    @State private var searchJump: SearchJump?
    @State private var isSearching = false
    @State private var showingCalls = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shownDashboard: RoomSummary?
    /// The Space whose settings follow its dashboard.
    @State private var dashboardSettings: RoomSummary?
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar
    @State private var openThread: ThreadSelection?
    @State private var roomInfo: RoomInfoSelection?
    @State private var showingSettings = false
    /// The page Settings opens at, when not at its list.
    @State private var settingsStart: SettingsSheet.Page?
    @State private var incomingVerificationItem: VerificationItem?
    @State private var previewingLinkedRoom: DirectoryRoom?
    @State private var isJoiningLinkedRoom = false
    @State private var deepLinkTask: Task<Void, Never>?
    /// The link behind the room preview, to follow once the room is joined.
    @State private var previewedLink: MatrixURI?
    /// The user a link named while no conversation was open.
    @State private var linkedUserId: String?
    @State private var leaveSpaceItem: LeaveSpaceItem?
    @State private var spaceSettingsItem: SpaceSettingsItem?
    @State private var spaceInviteItem: SpaceInviteItem?

    /// Back to all rooms once none of the combined spaces is left.
    private func leaveCombinedIfGone() {
        if CombinedSpaces.shared.isGone(for: selectedSpaceId, spaces: matrixService.spaces) { selectedSpaceId = nil }
    }

    /// A conversation of combined ones, opened on its own.
    @State private var separateRoomId: String?

    /// One person's conversations in the combined spaces, when the selected
    /// one is among several.
    private var combinedConversations: [RoomSummary]? {
        CombinedSpaces.shared.shown(for: selectedSpaceId, room: currentRoom, separate: separateRoomId, in: matrixService)
    }

    private var currentRoom: RoomSummary? {
        guard let selectedRoomId else { return nil }
        return matrixService.rooms.first { $0.id == selectedRoomId }
    }

    var body: some View {
        directoryAndSettingsSheets
    }

    private var sidebarColumn: some View {
        RoomListColumn(
            selectedRoomId: $selectedRoomId,
            selectedSpaceId: $selectedSpaceId,
            searchJump: $searchJump,
            isSearching: $isSearching
        )
        // Swiped up from above the bottom bar, the Spaces, as the
        // avatar at the top opens them: within the thumb's reach.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Not while searching: what is swiped there is the results.
            if sizeClass == .compact, !isSearching, AppearanceLayout.shared[.showHandle] {
                SpacesSwipeZone(namespace: transition) {
                    spacesFromGrabber = true
                    showingSpaces = true
                }
            }
        }
        .navigationTitle(spaceTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { listToolbar }
        // On iPad, where the list is a column of its own.
        .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 460)
    }

    private var splitView: some View {
        NavigationSplitView(preferredCompactColumn: $compactColumn) {
            sidebarColumn
        } detail: {
            NavigationStack {
                conversation
            }
        }
    }

    private var primaryPresentations: some View {
        splitView
            .task {
                UploadCancellationHook.cancel = { [weak service = matrixService as? MatrixService] in
                    guard let service, !UploadTracker.shared.running.isEmpty else {
                        for activity in Activity<UploadActivityAttributes>.activities {
                            await activity.end(nil, dismissalPolicy: .immediate)
                        }
                        return
                    }
                    await service.cancelUploads()
                }
            }
            .sheet(item: $shownDashboard, onDismiss: openDashboardSettings) { space in
                SpaceDashboardSheet(space: space, selectedRoomId: $selectedRoomId) { dashboardSettings = space }
            }
            .sheet(isPresented: $uploads.isShown) {
                UploadsSheet(service: matrixService as? MatrixService)
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showingSpaces, onDismiss: performSpaceAction) {
                SpacePickerSheet(selected: $selectedSpaceId) { action in
                    spaceAction = action
                    showingSpaces = false
                }
                .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
                .presentationDragIndicator(.visible)
                .modifier(RisesFromGrabber(isOn: spacesFromGrabber, namespace: transition))
            }
            .fullScreenCover(isPresented: $showingCalls) {
                CallsWorkspace(openConversation: { room in
                    setShowingCalls(false)
                    compactColumn = .detail
                    selectedRoomId = room
                }, returnToChatList: {
                    setShowingCalls(false)
                    compactColumn = .sidebar
                    if sizeClass == .compact { selectedRoomId = nil }
                })
                .modifier(ZoomsFromCalls(isOn: !reduceMotion, namespace: transition))
            }
            .callPresentation(callManager, isEnabled: !showingCalls)
    }

    private var workspaceObservers: some View {
        primaryPresentations
            .onChange(of: searchJump?.id) {
                if searchJump != nil {
                    setShowingCalls(false)
                    compactColumn = .detail
                }
            }
            .onChange(of: selectedSpaceId) {
                setShowingCalls(false)
                syncMountedConversations()
            }
            .onChange(of: separateRoomId) { syncMountedConversations() }
            .onChange(of: CombinedSpaces.shared.groups) { leaveCombinedIfGone() }
            .onChange(of: matrixService.spaces.map(\.id)) { leaveCombinedIfGone() }
            .onChange(of: matrixService.rooms.map(\.id)) { syncMountedConversations() }
            .onChange(of: matrixService.userId()) { syncMountedConversations() }
            .onChange(of: (matrixService as? MatrixService)?.timelineCacheRevision) { syncMountedConversations() }
            .onChange(of: showingCalls) { _, visible in
                if !visible { syncMountedConversations() }
            }
    }

    private var sessionAndSelectionObservers: some View {
        workspaceObservers
            .onChange(of: matrixService.authState) { _, state in
                handleAuthStateChange(state)
            }
            .onChange(of: selectedRoomId, initial: true) { _, roomId in
                checkedRoom = nil
                if searchJump?.roomID != roomId { searchJump = nil }
                conversationFocus.roomId = roomId
                syncMountedConversations()
            }
            // A room left stays loaded, within the timeline cache, so it opens
            // again at once.
            .onChange(of: selectedRoomId) {
                openThread = nil
            }
    }

    private var routingObservers: some View {
        sessionAndSelectionObservers
            // Initial too: a share picked up at launch sets it before this view exists.
            .onChange(of: appActions.profileDestination) { _, target in
                guard let target else { return }
                appActions.profileDestination = nil
                _ = closeSheets()
                showingSpaces = false
                setShowingCalls(false)
                compactColumn = .detail
                selectedSpaceId = target.space
                selectedRoomId = target.room
            }
            .onChange(of: appActions.pendingRoomId, initial: true) { _, roomId in
                guard let roomId else { return }
                appActions.pendingRoomId = nil
                if showingCalls {
                    setShowingCalls(false)
                    compactColumn = .detail
                }
                selectedRoomId = roomId
            }
            // Initial too: a link may have launched the app, or waited for sign-in.
            .onChange(of: matrixService.pendingDeepLink, initial: true) { _, link in
                if let link { handleDeepLink(link) }
            }
            .messageUserPrompt($linkedUserId) { messageUser($0) }
            .onChange(of: matrixService.shouldPresentVerificationSheet) { _, shouldPresent in
                guard shouldPresent else { return }
                matrixService.shouldPresentVerificationSheet = false
                Task {
                    if let viewModel = try? await matrixService.makeSessionVerificationViewModel(acceptingIncomingRequest: true) {
                        matrixService.pendingVerificationRequest = nil
                        incomingVerificationItem = VerificationItem(viewModel: viewModel)
                    }
                }
            }
    }

    private var creationAndSpaceSheets: some View {
        routingObservers
            .sheet(item: $incomingVerificationItem) { item in
                VerificationSheet(viewModel: item.viewModel)
            }
            .sheet(isPresented: Bindable(appActions).showNewMessage) {
                NewMessageSheet(selectedRoomId: $selectedRoomId)
            }
            .sheet(isPresented: Bindable(appActions).showCreateRoom) {
                CreateEntitySheet(kind: .room, selectedRoomId: $selectedRoomId)
            }
            .sheet(isPresented: Bindable(appActions).showCreateSpace) {
                CreateEntitySheet(kind: .space)
            }
            .sheet(item: $leaveSpaceItem) { item in
                LeaveSpaceSheet(spaceName: item.name, spaceId: item.id, children: item.children)
            }
            .sheet(item: $spaceSettingsItem) { item in
                SpaceSettingsSheet(spaceId: item.id, details: item.details)
            }
    }

    private var directoryAndSettingsSheets: some View {
        creationAndSpaceSheets
            .sheet(item: $spaceInviteItem) { item in
                InviteToSpaceSheet(spaceId: item.id, spaceName: item.name)
            }
            .sheet(isPresented: Bindable(appActions).showJoinRoom) {
                JoinRoomSheet(selectedRoomId: $selectedRoomId)
            }
            .sheet(isPresented: Bindable(appActions).showRoomDirectory) {
                NavigationStack {
                    RoomDirectoryView(selectedRoomId: $selectedRoomId)
                }
            }
            .sheet(isPresented: $showingSettings, onDismiss: { settingsStart = nil }) { [settingsStart] in
                // Captured, so the page is the one set along with showing it.
                SettingsSheet(start: settingsStart)
            }
            .sheet(item: $previewingLinkedRoom) { room in
                RoomPreviewView(
                    room: room,
                    onJoin: { join(room) },
                    onClose: { previewingLinkedRoom = nil }
                )
            }
    }

    private func handleAuthStateChange(_ state: AuthState) {
        if state == .loggedOut {
            showingCalls = false
            mountedPool.syncAccount(nil)
            mountedModels.removeAll()
            scrollAnchorStore.removeAll()
            TimelineControllerPool.shared.clearAll()
        } else {
            syncMountedConversations()
        }
    }

    // MARK: - Room list

    private var spaceTitle: String {
        if let selectedSpaceId, let space = matrixService.spaces.first(where: { $0.id == selectedSpaceId }) {
            return space.name
        }
        if CombinedSpaces.isCombined(selectedSpaceId) {
            return CombinedSpaces.shared.title(of: selectedSpaceId, spaces: matrixService.spaces)
        }
        return "Messages"
    }

    @ToolbarContentBuilder
    private var listToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                setShowingCalls(false)
                showingSpaces = true
            } label: {
                AccountAvatar()
                    // New messages in another space than the one shown.
                    .overlay(alignment: .topTrailing) { ElsewhereDot(selected: selectedSpaceId) }
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .glassEffect(AppearanceLayout.shared[.profileGlass] ? .regular.interactive() : .identity, in: .circle)
            }
                .buttonStyle(.plain)
                .accessibilityLabel("Account and Spaces")
                .accessibilityIdentifier("spaces.open")
        }
        .sharedBackgroundVisibility(.hidden)
        if let dashboardSpace {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Space Dashboard", systemImage: "square.grid.2x2") { shownDashboard = dashboardSpace }
                    .accessibilityIdentifier("space.dashboard")
            }
        }
        if sizeClass == .compact {
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
            ToolbarSpacer(.fixed, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) { callsButton }
                .matchedTransitionSource(id: Self.callsTransitionID, in: transition)
            ToolbarItem(placement: .bottomBar) { composeButton }
        } else {
            ToolbarItem(placement: .topBarTrailing) { callsButton }
                .matchedTransitionSource(id: Self.callsTransitionID, in: transition)
            ToolbarItem(placement: .topBarTrailing) { composeButton }
        }
    }

    static let callsTransitionID = "calls"

    private var callsButton: some View {
        Button("Calls", systemImage: callManager.internalRTC.isBusy ? "phone.fill" : "phone") {
            setShowingCalls(true)
        }
        .accessibilityIdentifier("calls.open")
    }

    private func setShowingCalls(_ visible: Bool) {
        guard showingCalls != visible else { return }
        if visible { isSearching = false }
        showingCalls = visible
    }

    private func syncMountedConversations() {
        let account = matrixService.userId()
        let accountEvicted = mountedPool.syncAccount(account)
        if !accountEvicted.isEmpty {
            mountedModels.removeAll()
            TimelineControllerPool.shared.clearAll()
        }
        let service = matrixService as? MatrixService
        var staleRooms = Set<String>()
        if let service {
            for id in mountedPool.mountedIDs {
                guard let mounted = mountedModels[id],
                      service.cachedTimelineViewModel(roomId: id) === mounted else {
                    staleRooms.insert(id)
                    continue
                }
            }
        }
        let validRooms = Set(
            matrixService.rooms.lazy
                .filter { $0.membership == .joined && !$0.isInvited && !$0.isSpace }
                .map(\.id)
        )
        let activeSingleRoomId = combinedConversations == nil ? selectedRoomId : nil
        let hasMountedActive = activeSingleRoomId.flatMap { mountedModels[$0] } != nil
        let result = mountedPool.reconcile(
            activeRoomId: activeSingleRoomId,
            validRooms: validRooms,
            staleRooms: staleRooms,
            hasMountedModel: hasMountedActive
        )
        for id in result.evicted {
            mountedModels.removeValue(forKey: id)
            if let account {
                TimelineControllerPool.shared.evict(account: account, roomId: id)
            }
        }
        if let activeSingleRoomId, validRooms.contains(activeSingleRoomId) {
            RecentRooms.note(activeSingleRoomId, account: account)
            if result.needsModelAccess,
               let model = matrixService.makeTimelineViewModel(roomId: activeSingleRoomId) {
                mountedModels[activeSingleRoomId] = model
            }
        }
        let retainedIDs = Set(mountedPool.mountedIDs)
        mountedModels = mountedModels.filter { retainedIDs.contains($0.key) }
    }

    private func resolvedActiveModel(for roomId: String) -> (any TimelineViewModelProtocol)? {
        if let mounted = mountedModels[roomId] {
            if let service = matrixService as? MatrixService {
                if service.cachedTimelineViewModel(roomId: roomId) === mounted {
                    return mounted
                }
            } else {
                return mounted
            }
        }
        if let cached = (matrixService as? MatrixService)?.cachedTimelineViewModel(roomId: roomId) {
            return cached
        }
        return matrixService.makeTimelineViewModel(roomId: roomId)
    }

    private func openDashboardSettings() {
        guard let space = dashboardSettings else { return }
        dashboardSettings = nil
        openSettings(of: space)
    }

    /// The Space the list shows, which has a dashboard of its own.
    private var dashboardSpace: RoomSummary? {
        matrixService.spaces.first { $0.id == selectedSpaceId }
    }

    /// Hold for the full menu, including actions other than the selected shortcut.
    private var composeButton: some View {
        Menu {
            CreationMenuItems(actions: appActions)
        } label: {
            Label(firstAction.title, systemImage: firstAction.symbol)
        } primaryAction: {
            firstAction.perform(appActions)
        }
        .menuOrder(.fixed)
    }

    // MARK: - Conversation

    @ViewBuilder
    private var conversation: some View {
        if let together = combinedConversations {
            CombinedConversationView(rooms: together) { roomId in
                separateRoomId = roomId
                selectedRoomId = roomId
            }
            // Another person's is another view: no draft carries over.
            .id(Set(together.map(\.id)))
        } else if let selectedRoomId, let summary = currentRoom, !summary.isInvited,
                  let activeModel = resolvedActiveModel(for: selectedRoomId) {
            activeConversationView(selectedRoomId: selectedRoomId, summary: summary, activeModel: activeModel)
        } else if let summary = currentRoom, summary.isInvited {
            RoomPreviewView(
                room: DirectoryRoom(roomId: summary.id, name: summary.name, avatarURL: summary.conversationPicture),
                onJoin: {
                    Task {
                        do { try await matrixService.acceptInvite(roomId: summary.id) }
                        catch { errorReporter.report(.roomJoinFailed(error.readableDescription)) }
                    }
                },
                onClose: { selectedRoomId = nil }
            )
        } else if let selectedRoomId {
            if errorReporter.needsSignIn {
                SessionExpiredNotice()
            } else if checkedRoom != selectedRoomId && matrixService.isNetworkConnected {
                ProgressView("Loading conversation…")
                    .task(id: selectedRoomId) {
                        await matrixService.refreshNow()
                        guard !Task.isCancelled, self.selectedRoomId == selectedRoomId else { return }
                        checkedRoom = selectedRoomId
                    }
            } else {
                ContentUnavailableView {
                    Label("Conversation not loaded", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text("Check your connection and make sure you’re still a member.")
                } actions: {
                    Button("Try Again") { checkedRoom = nil }.disabled(!matrixService.isNetworkConnected)
                }
            }
        } else {
            ContentUnavailableView(
                "No Conversation Selected",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Pick a conversation, or start a new one.")
            )
        }
    }

    private func activeConversationView(
        selectedRoomId: String,
        summary: RoomSummary,
        activeModel: any TimelineViewModelProtocol
    ) -> some View {
        mountedTimelineStack(selectedRoomId: selectedRoomId, activeModel: activeModel)
            .conversationHeader(for: summary, onAvatar: {
                let peer = summary.isOneToOne ? summary.directUserId.map {
                    UserProfile(userId: $0, displayName: summary.name, avatarURL: summary.conversationPicture)
                } : nil
                roomInfo = RoomInfoSelection(roomId: selectedRoomId, profile: peer)
            }) {
                roomInfo = RoomInfoSelection(roomId: selectedRoomId, profile: nil)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    CallMenu(roomId: selectedRoomId, hasOngoingCall: summary.hasRoomCall)
                }
            }
            .sheet(item: $openThread) { thread in
                ThreadPanel(roomId: thread.roomId, rootEventId: thread.rootEventId) {
                    openThread = nil
                }
                .presentationDetents([.large])
            }
            .sheet(item: $roomInfo) { info in
                RoomInfoSheet(
                    selection: info,
                    onMessageUser: { userId in messageUser(userId) },
                    onScrollToMessage: { eventId in
                        roomInfo = nil
                        searchJump = SearchJump(roomID: info.roomId, eventID: eventId)
                    },
                    onOpenThread: { rootEventId in
                        roomInfo = nil
                        Task {
                            // One sheet has to go before the next comes.
                            try? await Task.sleep(for: .milliseconds(600))
                            openThread = ThreadSelection(roomId: info.roomId, rootEventId: rootEventId)
                        }
                    },
                    onLeave: { if self.selectedRoomId == info.roomId { self.selectedRoomId = nil } }
                )
            }
    }

    private func mountedTimelineStack(
        selectedRoomId: String,
        activeModel: any TimelineViewModelProtocol
    ) -> some View {
        let displayedIDs: [String] = mountedPool.mountedIDs.contains(selectedRoomId)
            ? mountedPool.mountedIDs
            : mountedPool.mountedIDs + [selectedRoomId]
        return ZStack {
            ForEach(displayedIDs, id: \.self) { roomId in
                mountedTimelineRow(roomId: roomId, selectedRoomId: selectedRoomId, activeModel: activeModel)
            }
        }
    }

    @ViewBuilder
    private func mountedTimelineRow(
        roomId: String,
        selectedRoomId: String,
        activeModel: any TimelineViewModelProtocol
    ) -> some View {
        let isSelected = roomId == selectedRoomId
        let vm: (any TimelineViewModelProtocol)? = {
            if isSelected { return activeModel }
            guard let mounted = mountedModels[roomId] else { return nil }
            if let service = matrixService as? MatrixService,
               service.cachedTimelineViewModel(roomId: roomId) !== mounted {
                return nil
            }
            return mounted
        }()
        if let roomSummary = matrixService.rooms.first(where: { $0.id == roomId }),
           !roomSummary.isInvited,
           let vm {
            TimelineView(
                roomId: roomId,
                roomName: roomSummary.name,
                roomAvatarURL: roomSummary.conversationPicture,
                viewModel: vm,
                focusedMessageId: isSelected ? $focusedMessageId : .constant(nil),
                searchJump: isSelected ? $searchJump : .constant(nil),
                onUserTap: { profile in
                    roomInfo = RoomInfoSelection(roomId: roomId, profile: profile)
                },
                onRoomTap: { link in handleRoomTap(link) },
                isOneToOne: roomSummary.isOneToOne,
                onOpenThread: { rootEventId in
                    openThread = ThreadSelection(roomId: roomId, rootEventId: rootEventId)
                },
                isActive: isSelected && !showingCalls && !showingSpaces && !showingSettings
            )
            .id(MountedTimelineIdentity(roomId: roomId, modelID: ObjectIdentifier(vm)))
            .opacity(isSelected ? 1 : 0)
            .allowsHitTesting(isSelected)
            .accessibilityHidden(!isSelected)
            .zIndex(isSelected ? 1 : 0)
        }
    }

    // MARK: - Actions

    private func messageUser(_ userId: String) {
        Task {
            do {
                let roomId = try await matrixService.createDirectMessage(userId: userId)
                roomInfo = nil
                selectedRoomId = roomId
            } catch {
                errorReporter.report(.dmCreationFailed(error.readableDescription))
            }
        }
    }

    private func openSettings(of space: RoomSummary) {
        // The sheet edits a snapshot of the space, so it is fetched first
        // rather than shown empty and filled in.
        Task {
            guard let details = await matrixService.roomDetails(roomId: space.id) else {
                errorReporter.report(.roomNotFound(space.name))
                return
            }
            spaceSettingsItem = SpaceSettingsItem(id: space.id, details: details)
        }
    }

    private func leave(_ space: RoomSummary) {
        Task {
            do {
                let children = try await matrixService.leaveSpace(spaceId: space.id)
                leaveSpaceItem = LeaveSpaceItem(id: space.id, name: space.name, children: children)
            } catch {
                errorReporter.report(.roomLeaveFailed(error.readableDescription))
            }
        }
    }

    /// Opens what a link from outside the app names.
    private func handleDeepLink(_ uri: MatrixURI) {
        matrixService.pendingDeepLink = nil
        deepLinkTask?.cancel()
        deepLinkTask = Task {
            // Whatever sheet is open would cover the place the link opens, and
            // a new one can only come up once it is gone.
            if closeSheets() { try? await Task.sleep(for: .milliseconds(600)) }
            if case .user(let userId) = uri {
                guard !Task.isCancelled else { return }
                if let currentRoom, !currentRoom.isInvited {
                    roomInfo = RoomInfoSelection(roomId: currentRoom.id, profile: UserProfile(userId: userId))
                } else {
                    linkedUserId = userId
                }
                return
            }
            await matrixService.waitForRooms()
            guard !Task.isCancelled else { return }
            handleRoomTap(uri)
        }
    }

    private func performSpaceAction() {
        defer { spaceAction = nil }
        spacesFromGrabber = false
        switch spaceAction {
        case .profile:
            settingsStart = .account
            showingSettings = true
        case .settings: showingSettings = true
        case .create: appActions.showCreateSpace = true
        case .manage(let space): openSettings(of: space)
        case .invite(let space): spaceInviteItem = SpaceInviteItem(id: space.id, name: space.name)
        case .leave(let space): leave(space)
        case nil: break
        }
    }

    /// - Returns: Whether any was open.
    private func closeSheets() -> Bool {
        let wasOpen = showingSpaces || showingSettings || shownDashboard != nil || roomInfo != nil || openThread != nil || previewingLinkedRoom != nil || linkedUserId != nil
            || leaveSpaceItem != nil || spaceSettingsItem != nil || spaceInviteItem != nil
            || appActions.showNewMessage || appActions.showCreateRoom || appActions.showCreateSpace
            || appActions.showJoinRoom || appActions.showRoomDirectory
        spaceAction = nil
        showingSpaces = false
        showingSettings = false
        shownDashboard = nil
        roomInfo = nil
        openThread = nil
        linkedUserId = nil
        previewingLinkedRoom = nil
        leaveSpaceItem = nil
        spaceSettingsItem = nil
        spaceInviteItem = nil
        appActions.showNewMessage = false
        appActions.showCreateRoom = false
        appActions.showCreateSpace = false
        appActions.showJoinRoom = false
        appActions.showRoomDirectory = false
        return wasOpen
    }

    private func handleRoomTap(_ uri: MatrixURI) {
        guard let joined = matrixService.knownRoom(uri.identifier) else {
            previewedLink = uri
            previewingLinkedRoom = DirectoryRoom(link: uri)
            return
        }
        if showingCalls {
            setShowingCalls(false)
            compactColumn = .detail
        }
        if joined.isSpace, !joined.isInvited {
            selectedRoomId = nil
            selectedSpaceId = joined.id
            compactColumn = .sidebar
            return
        }
        selectedRoomId = joined.id
        if case .event(_, let eventId, _) = uri, !joined.isInvited {
            searchJump = SearchJump(roomID: joined.id, eventID: eventId)
        } else {
            searchJump = nil
        }
    }

    private func join(_ room: DirectoryRoom) {
        guard !isJoiningLinkedRoom else { return }
        isJoiningLinkedRoom = true
        Task {
            do {
                let roomId = try await matrixService.joinAndWait(room)
                previewingLinkedRoom = nil
                let preview = previewedLink.flatMap { $0.identifier == room.roomId ? $0 : nil }
                let link = (preview ?? .roomId(id: roomId, via: [])).joined(as: roomId)
                if matrixService.knownRoom(roomId) != nil {
                    handleRoomTap(link)
                } else {
                    // A slow sync: the room shows once it is in, and the link
                    // is followed then, unless the user has moved on.
                    selectedRoomId = roomId
                    deepLinkTask?.cancel()
                    deepLinkTask = Task {
                        await matrixService.waitForRoom(roomId, seconds: 120)
                        guard !Task.isCancelled, selectedRoomId == roomId,
                              matrixService.knownRoom(roomId) != nil else { return }
                        handleRoomTap(link)
                    }
                }
            } catch {
                errorReporter.report(.roomJoinFailed(error.readableDescription))
            }
            isJoiningLinkedRoom = false
        }
    }
}

/// A thread open over the conversation.
struct ThreadSelection: Identifiable {
    let roomId: String
    let rootEventId: String
    var id: String { rootEventId }
}

/// The room's info sheet, opened on the room or on one of its members.
struct RoomInfoSelection: Identifiable {
    let roomId: String
    let profile: UserProfile?
    var id: String { roomId + (profile?.userId ?? "") }
}

/// On the button that opens the spaces: a dot for unread messages in
/// another space than the one shown. Its own view, following only the
/// unread index, so the list around it is not redrawn for every message.
private struct ElsewhereDot: View {
    @Environment(\.matrixService) private var matrixService
    let selected: String?

    var body: some View {
        let unread = SpaceUnreadIndex.shared.snapshot.elsewhere(selected: selected) { spaces in
            !spaces.isDisjoint(with: CombinedSpaces.shared.spaces(in: selected))
        }
        // Always a view, empty or not, so the task below runs.
        ZStack {
            Color.clear
            UnreadDot(unread: unread, size: UIArea.list.size(10))
            if unread.color != nil { Circle().stroke(.background, lineWidth: 1.5) }
        }
        .frame(width: UIArea.list.size(10), height: UIArea.list.size(10))
        .offset(x: 2, y: -2)
            .accessibilityElement()
            .accessibilityLabel(unread.roomCount > 0 ? Text("New messages in other spaces") : Text(""))
            .accessibilityHidden(unread.roomCount == 0)
            .task(id: ObjectIdentifier(matrixService)) { await SpaceUnreadIndex.shared.follow(matrixService) }
    }
}

/// The account's own photo, or its initials, on the button that opens the
/// account and spaces menu, as Messages and Mail show the person signed in.
private struct AccountAvatar: View {
    @Environment(\.matrixService) private var matrixService
    @State private var name = ""
    @State private var avatarURL: String?

    var body: some View {
        AvatarView(name: name.isEmpty ? (matrixService.userId() ?? "?") : name,
                   mxcURL: avatarURL, size: AppearanceLayout.shared[.profileSize], colorID: matrixService.userId())
            .accessibilityLabel("Account and Spaces")
            // Again as sync comes and goes, so a photo changed in the
            // settings or on another device shows up.
            .task(id: matrixService.syncState) {
                name = await matrixService.userDisplayName() ?? ""
                avatarURL = await matrixService.userAvatarURL()
            }
    }
}

private enum SpaceSheetAction {
    case settings, profile, create, manage(RoomSummary), invite(RoomSummary), leave(RoomSummary)
}

private struct SpacePickerSheet: View {
    @Environment(\.matrixService) private var service
    @Environment(\.dismiss) private var dismiss
    @Binding var selected: String?
    let perform: (SpaceSheetAction) -> Void
    @State private var name = ""
    @State private var avatar: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { perform(.profile) } label: { HStack(spacing: UIArea.list.gap(14)) {
                        let id = service.userId() ?? ""
                        AvatarView(name: name.isEmpty ? id : name, mxcURL: avatar, size: UIArea.list.size(44), colorID: id)
                        VStack(alignment: .leading, spacing: UIArea.list.gap(3)) {
                            Text(name.isEmpty ? id : name).font(.headline).lineLimit(2)
                            if !name.isEmpty {
                                Text(id).font(.subheadline).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            if let server = service.homeserverAddress() { ServerAliasLabel(server: server) }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }.contentShape(.rect) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens your profile settings")
                    .accessibilityIdentifier("spaces.profile")
                    .listRowInsets(Self.rowInsets)
                    OwnStatusButton()
                        .listRowInsets(Self.rowInsets)
                }
                Section {
                    choice(nil)
                    // Spaces shown together, such as the ones for SMS and RCS.
                    // Set up in Settings, under Behavior.
                    let snapshot = SpaceUnreadIndex.shared.snapshot
                    ForEach(CombinedSpaces.shared.groups) { combinedChoice($0, unread: snapshot.together($0.spaces)) }
                    let unread = snapshot.bySpace
                    ForEach(service.spaces) { space in choice(space, unread: unread[space.id]) }
                    // Laid out as the rows above it, not as a list label,
                    // whose symbol and title sit elsewhere.
                    Button { perform(.create) } label: {
                        HStack(spacing: UIArea.list.gap(12)) {
                            Image(systemName: "plus").fontWeight(.medium).frame(width: Self.picture, height: Self.picture)
                            Text("New Space…")
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .foregroundStyle(.tint)
                    .buttonStyle(.plain)
                    .listRowInsets(Self.rowInsets)
                }
                if let space = service.spaces.first(where: { $0.id == selected }) {
                    Section(space.name) {
                        Button("Space Settings…", systemImage: "gearshape") { perform(.manage(space)) }
                        Button("Invite to Space…", systemImage: "person.badge.plus") { perform(.invite(space)) }
                        Button("Leave Space", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                            perform(.leave(space))
                        }
                    }
                }
            }
            .navigationTitle("Spaces")
            .navigationBarTitleDisplayMode(.inline)
            .listSectionSpacing(.compact)
            // Rows as tall as their content, as in Settings: not the roomy default.
            .environment(\.defaultMinListRowHeight, 44)
            .contentMargins(.top, 8, for: .scrollContent)
            .toolbar {
                // In the bar, not floating over the list, whose last rows it
                // covered at half height.
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { perform(.settings) }
                        .accessibilityIdentifier("spaces.settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .accessibilityIdentifier("spaces.close")
                }
            }
        }
        .task(id: service.userId()) {
            let user = service.userId()
            name = await service.userDisplayName() ?? ""
            let photo = await service.userAvatarURL()
            guard !Task.isCancelled, user == service.userId() else { return }
            avatar = photo
        }
    }

    private func combinedChoice(_ group: CombinedSpaces.Group, unread: SpaceUnread) -> some View {
        let active = selected == group.id
        return Button {
            selected = group.id
            dismiss()
        } label: {
            HStack(spacing: UIArea.list.gap(12)) {
                Image(systemName: "square.stack.3d.down.right.fill").foregroundStyle(.tint)
                    .frame(width: Self.picture, height: Self.picture)
                Text(CombinedSpaces.shared.title(of: group, spaces: service.spaces))
                    .fontWeight(active ? .semibold : .regular).lineLimit(2)
                Spacer(minLength: 0)
                if AppearanceLayout.shared[.spaceBadges] { SpaceUnreadBadge(unread: unread) }
                if active { Image(systemName: "checkmark").font(.headline).foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(Self.rowInsets)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("spaces.combined")
    }

    private func choice(_ space: RoomSummary?, unread: SpaceUnread? = nil) -> some View {
        let active = selected == space?.id
        return Button {
            selected = space?.id
            dismiss()
        } label: {
            HStack(spacing: UIArea.list.gap(12)) {
                if let space {
                    AvatarView(name: space.name, mxcURL: space.avatarURL, size: Self.picture, symbol: space.avatarSymbol)
                } else {
                    Image(systemName: "bubble.left.and.bubble.right.fill").foregroundStyle(.tint)
                        .frame(width: Self.picture, height: Self.picture)
                }
                Text(space?.name ?? String(localized: "All Messages"))
                    .fontWeight(active ? .semibold : .regular).lineLimit(2)
                Spacer(minLength: 0)
                // New messages in a space show here, without opening it.
                if AppearanceLayout.shared[.spaceBadges] { SpaceUnreadBadge(unread: unread) }
                if active { Image(systemName: "checkmark").font(.headline).foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(Self.rowInsets)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    /// A little closer than Settings' own rows: 40 points tall, picture and all.
    private static var picture: CGFloat { UIArea.spaces.size(28) }
    private static var rowInsets: EdgeInsets {
        let gap = UIArea.spaces.gap(6)
        return EdgeInsets(top: gap, leading: 20, bottom: gap, trailing: 20)
    }
}

/// A Space's dashboard: its recent messages, people, photos, files and rooms.
private struct SpaceDashboardSheet: View {
    let space: RoomSummary
    @Binding var selectedRoomId: String?
    /// Its settings and members, once this sheet is gone.
    let onSettings: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            // A conversation picked here opens in the app beneath.
            SpaceDetailView(spaceId: space.id, spaceSummary: space, selectedRoomId: Binding {
                selectedRoomId
            } set: { roomId in
                selectedRoomId = roomId
                if roomId != nil { dismiss() }
            }, onOpenPanel: { _ in
                onSettings()
                dismiss()
            })
            .navigationTitle(space.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .accessibilityIdentifier("dashboard.close")
                }
            }
        }
    }
}

private struct ZoomsFromCalls: ViewModifier {
    let isOn: Bool
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if isOn {
            content.navigationTransition(.zoom(sourceID: MainView.callsTransitionID, in: namespace))
        } else {
            content
        }
    }
}

private struct RisesFromGrabber: ViewModifier {
    let isOn: Bool
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if isOn {
            content.navigationTransition(.zoom(sourceID: SpacesSwipeZone.sourceID, in: namespace))
        } else {
            content
        }
    }
}

/// A grabber above the search field: swiped up, or tapped, it opens the Spaces.
/// The swipe may start on the search field too, where the thumb is.
///
/// It follows the finger, growing into a glass pill that says what it opens,
/// and the Spaces rise out of that pill.
private struct SpacesSwipeZone: View {
    let namespace: Namespace.ID
    let open: () -> Void
    /// How far up the finger is.
    @State private var lift: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let sourceID = "spaces"
    /// Lifted this far, letting go opens the Spaces.
    private static let threshold: CGFloat = 36

    /// 0 at rest, 1 where letting go opens the Spaces.
    private var progress: CGFloat { min(1, lift / Self.threshold) }

    var body: some View {
        let grown = reduceMotion ? 0 : progress
        let width = AppearanceLayout.shared[.handleWidth]
        Label("Spaces", systemImage: "square.stack.fill")
            .font(.subheadline.weight(.semibold))
            .fixedSize()
            .opacity(max(0, grown * 2 - 1))
            .scaleEffect(0.7 + 0.3 * grown)
            .frame(width: width + (110 - width) * grown, height: 5 + 31 * grown)
            .background { Capsule().fill(.secondary.opacity(0.6 * (1 - grown))) }
            .glassEffect(grown > 0 ? .regular : .identity, in: .capsule)
            .matchedTransitionSource(id: Self.sourceID, in: namespace)
            // Slower the further it goes, as anything pulled past its end.
            .offset(y: -30 * (1 - exp(-lift / 60)))
            // At the foot of its room, so it sits by the search field. Not the
            // whole bar's width, so a row scrolling past beside it is not
            // taken for it, nor over the last row, which keeps its taps.
            .frame(width: 180, height: 30, alignment: .bottom)
            .contentShape(.rect)
            .background {
                BottomSwipe { up in
                    withAnimation(.interactiveSpring(response: 0.22, dampingFraction: 0.8)) { lift = up }
                } ended: { up, speed in
                    withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.38, dampingFraction: 0.72)) { lift = 0 }
                    if up > Self.threshold || (up > 12 && speed > 300) { open() }
                }
            }
            .onTapGesture(perform: open)
            .sensoryFeedback(.impact(weight: .light), trigger: progress == 1) { _, reached in
                reached && AppearanceLayout.shared[.handleHaptics]
            }
            .accessibilityElement()
            .accessibilityLabel("Spaces")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open() }
            .accessibilityIdentifier("spaces.swipe")
    }
}

private struct UploadsSheet: View {
    let service: MatrixService?
    @Environment(\.dismiss) private var dismiss
    private var tracker: UploadTracker { .shared }

    /// The conversation an upload goes to; its ID begins with the room's.
    private func roomName(of upload: String) -> String {
        let name = service?.rooms.first { upload.hasPrefix($0.id + "/") }?.name
        return name.map { String(localized: "Attachment to \($0)") } ?? String(localized: "Attachment")
    }

    var body: some View {
        NavigationStack {
            List {
                if tracker.running.isEmpty {
                    Text("All uploads are over.")
                } else {
                    ForEach(tracker.running) { upload in
                        VStack(alignment: .leading, spacing: UIArea.list.gap(8)) {
                            HStack {
                                Text(roomName(of: upload.id)).lineLimit(1)
                                Spacer(minLength: 8)
                                if let fraction = upload.fraction {
                                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            if let fraction = upload.fraction { ProgressView(value: fraction) }
                            if let error = tracker.errors[upload.id] { Text(error).font(.caption) }
                            Button(tracker.cancelling.contains(upload.id) ? "Cancelling…" : "Cancel") {
                                Task { await service?.cancelUpload(upload.id) }
                            }
                            .frame(minWidth: 44, minHeight: 44)
                            .accessibilityLabel("Cancel upload")
                            .disabled(service == nil || tracker.cancelling.contains(upload.id))
                        }
                    }
                    Button("Cancel All") {
                        Task {
                            await service?.cancelUploads()
                        }
                    }
                    .frame(minHeight: 44)
                    .accessibilityLabel("Cancel all uploads")
                    .disabled(service == nil || !tracker.cancelling.isEmpty)
                }
            }
            .navigationTitle("Uploads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
