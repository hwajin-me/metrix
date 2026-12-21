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
import SwiftUI

/// The iOS root after sign-in: the room list and the conversation, in a
/// split view that is a navigation stack on iPhone and two columns on iPad.
///
/// The Mac's main view builds a window with an inspector column, a toolbar
/// title capsule and menu commands; here the same shared lists and timeline
/// sit in iOS navigation, and what the Mac puts in side columns opens as
/// sheets.
struct MainView: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @Environment(AppActions.self) private var appActions
    @Environment(\.callManager) private var callManager
    @Environment(ConversationFocus.self) private var conversationFocus
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var selectedRoomId: String?
    @State private var showingSpaces = false
    @State private var spaceAction: SpaceSheetAction?
    @State private var selectedSpaceId: String?
    @State private var focusedMessageId: String?
    @State private var searchJump: SearchJump?
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar
    @State private var openThread: ThreadSelection?
    @State private var roomInfo: RoomInfoSelection?
    @State private var showingSettings = false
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
        NavigationSplitView(preferredCompactColumn: $compactColumn) {
            RoomListColumn(
                selectedRoomId: $selectedRoomId,
                selectedSpaceId: $selectedSpaceId,
                searchJump: $searchJump
            )
                .navigationTitle(spaceTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbar { listToolbar }
                // Swiped up from above the bottom bar, the Spaces, as the
                // avatar at the top opens them: within the thumb's reach.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if sizeClass == .compact {
                        SpacesSwipeZone { showingSpaces = true }
                    }
                }
                // On iPad, where the list is a column of its own.
                .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 460)
        } detail: {
            NavigationStack {
                conversation
            }
        }
        .sheet(isPresented: $showingSpaces, onDismiss: performSpaceAction) {
            SpacePickerSheet(selected: $selectedSpaceId) { action in
                spaceAction = action
                showingSpaces = false
            }
            .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .callPresentation(callManager)
        .onChange(of: searchJump?.id) {
            if searchJump != nil { compactColumn = .detail }
        }
        .onChange(of: CombinedSpaces.shared.spaceIDs) { leaveCombinedIfGone() }
        .onChange(of: matrixService.spaces.map(\.id)) { leaveCombinedIfGone() }
        .onChange(of: selectedRoomId, initial: true) { _, roomId in
            if searchJump?.roomID != roomId { searchJump = nil }
            conversationFocus.roomId = roomId
        }
        // A room left stays loaded, within the timeline cache, so it opens
        // again at once.
        .onChange(of: selectedRoomId) {
            openThread = nil
        }
        // Once the rooms are known, the latest ones and those with unread
        // messages load in the background, so they open at once too.
        .task(id: matrixService.rooms.isEmpty) {
            guard !matrixService.rooms.isEmpty else { return }
            let rooms = matrixService.rooms.lazy.filter { !$0.isSpace && !$0.isInvited }
            let unread = Array(rooms.filter { $0.notificationCount > 0 || $0.highlightCount > 0 || $0.isMarkedUnread }.prefix(9).map(\.id))
            let recent = Array(rooms.prefix(6).map(\.id))
            var seen = Set<String>()
            let ids = (recent + unread).filter { $0 != selectedRoomId && seen.insert($0).inserted }
            await matrixService.prewarmTimelines(roomIds: ids)
        }
        // Initial too: a share picked up at launch sets it before this view exists.
        .onChange(of: appActions.profileDestination) { _, target in
            guard let target else { return }
            appActions.profileDestination = nil
            _ = closeSheets()
            showingSpaces = false
            compactColumn = .detail
            selectedSpaceId = target.space
            selectedRoomId = target.room
        }
        .onChange(of: appActions.pendingRoomId, initial: true) { _, roomId in
            guard let roomId else { return }
            appActions.pendingRoomId = nil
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
        .sheet(isPresented: $showingSettings) {
            SettingsSheet()
        }
        .sheet(item: $previewingLinkedRoom) { room in
            RoomPreviewView(
                room: room,
                onJoin: { join(room) },
                onClose: { previewingLinkedRoom = nil }
            )
        }
    }

    // MARK: - Room list

    private var spaceTitle: String {
        if let selectedSpaceId, let space = matrixService.spaces.first(where: { $0.id == selectedSpaceId }) {
            return space.name
        }
        if selectedSpaceId == CombinedSpaces.selectionID {
            return CombinedSpaces.shared.title(spaces: matrixService.spaces)
        }
        return "Messages"
    }

    @ToolbarContentBuilder
    private var listToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { showingSpaces = true } label: {
                AccountAvatar()
                    // New messages in another space than the one shown.
                    .overlay(alignment: .topTrailing) { ElsewhereDot(selected: selectedSpaceId) }
            }
                .accessibilityLabel("Account and Spaces")
                .accessibilityIdentifier("spaces.open")
        }
        if sizeClass == .compact {
            // Search and the new message within the thumb's reach, as in
            // Messages.
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
            ToolbarSpacer(.fixed, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) { composeButton }
        } else {
            ToolbarItem(placement: .topBarTrailing) { composeButton }
        }
    }

    /// A tap writes to someone; holding it offers what else can be started.
    private var composeButton: some View {
        Menu {
            Button("New Message", systemImage: "square.and.pencil") { appActions.showNewMessage = true }
            Button("New Room", systemImage: "person.3") { appActions.showCreateRoom = true }
            Button("Join Room", systemImage: "number") { appActions.showJoinRoom = true }
            Button("Public Rooms", systemImage: "globe") { appActions.showRoomDirectory = true }
        } label: {
            Label("New Message", systemImage: "square.and.pencil")
        } primaryAction: {
            appActions.showNewMessage = true
        }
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
           let viewModel = matrixService.makeTimelineViewModel(roomId: selectedRoomId) {
            TimelineView(
                roomId: selectedRoomId,
                roomName: summary.name,
                roomAvatarURL: summary.avatarURL,
                viewModel: viewModel,
                focusedMessageId: $focusedMessageId,
                searchJump: $searchJump,
                onUserTap: { profile in
                    roomInfo = RoomInfoSelection(roomId: selectedRoomId, profile: profile)
                },
                onRoomTap: { link in handleRoomTap(link) },
                isOneToOne: summary.isOneToOne,
                onOpenThread: { rootEventId in
                    openThread = ThreadSelection(roomId: selectedRoomId, rootEventId: rootEventId)
                }
            )
            .id(selectedRoomId)
            .conversationHeader(for: summary, onAvatar: {
                let peer = summary.isOneToOne ? summary.directUserId.map {
                    UserProfile(userId: $0, displayName: summary.name, avatarURL: summary.avatarURL)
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
        } else if let summary = currentRoom, summary.isInvited {
            RoomPreviewView(
                room: DirectoryRoom(roomId: summary.id, name: summary.name, avatarURL: summary.avatarURL),
                onJoin: {
                    Task {
                        do { try await matrixService.acceptInvite(roomId: summary.id) }
                        catch { errorReporter.report(.roomJoinFailed(error.readableDescription)) }
                    }
                },
                onClose: { selectedRoomId = nil }
            )
        } else {
            ContentUnavailableView(
                "No Conversation Selected",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Pick a conversation, or start a new one.")
            )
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
        switch spaceAction {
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
        let wasOpen = showingSpaces || showingSettings || roomInfo != nil || openThread != nil || previewingLinkedRoom != nil || linkedUserId != nil
            || leaveSpaceItem != nil || spaceSettingsItem != nil || spaceInviteItem != nil
            || appActions.showNewMessage || appActions.showCreateRoom || appActions.showCreateSpace
            || appActions.showJoinRoom || appActions.showRoomDirectory
        spaceAction = nil
        showingSpaces = false
        showingSettings = false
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
            selected == CombinedSpaces.selectionID && !spaces.isDisjoint(with: CombinedSpaces.shared.spaceIDs)
        }
        // Always a view, empty or not, so the task below runs.
        ZStack {
            Color.clear
            UnreadDot(unread: unread, size: 10)
            if unread.color != nil { Circle().stroke(.background, lineWidth: 1.5) }
        }
        .frame(width: 10, height: 10)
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
                   mxcURL: avatarURL, size: 30, colorID: matrixService.userId())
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
    case settings, create, manage(RoomSummary), invite(RoomSummary), leave(RoomSummary)
}

private struct SpacePickerSheet: View {
    @Environment(\.matrixService) private var service
    @Environment(\.dismiss) private var dismiss
    @Binding var selected: String?
    let perform: (SpaceSheetAction) -> Void
    @State private var name = ""
    @State private var avatar: String?
    @State private var combining = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        let id = service.userId() ?? ""
                        AvatarView(name: name.isEmpty ? id : name, mxcURL: avatar, size: 50, colorID: id)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(name.isEmpty ? id : name).font(.headline).lineLimit(2)
                            if !name.isEmpty {
                                Text(id).font(.subheadline).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            if let server = service.homeserverAddress() { ServerAliasLabel(server: server) }
                        }
                    }.padding(.vertical, 4)
                    // Tapping one's own profile sets one's status.
                    OwnStatusButton()
                        .frame(minHeight: 44)
                }
                Section {
                    choice(nil)
                    // Spaces shown together, such as the ones for SMS and RCS.
                    if CombinedSpaces.shared.isConfigured { combinedChoice }
                    Button(
                        CombinedSpaces.shared.isConfigured ? "Edit Combined Spaces…" : "Combine Spaces…",
                        systemImage: "square.stack.3d.down.right"
                    ) { combining = true }
                        .frame(minHeight: 36)
                        .disabled(service.spaces.isEmpty)
                    let unread = SpaceUnreadIndex.shared.snapshot.bySpace
                    ForEach(service.spaces) { space in choice(space, unread: unread[space.id]) }
                    Button("New Space…", systemImage: "plus") { perform(.create) }
                        .frame(minHeight: 36)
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
            .sheet(isPresented: $combining) { CombinedSpacesEditor() }
            .listSectionSpacing(.compact)
            .contentMargins(.top, 8, for: .scrollContent)
            .safeAreaBar(edge: .bottom, spacing: 0) {
                Button { perform(.settings) } label: {
                    Label("Settings", systemImage: "gearshape")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.glass)
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            .toolbar {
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

    private var combinedChoice: some View {
        let active = selected == CombinedSpaces.selectionID
        return Button {
            selected = CombinedSpaces.selectionID
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "square.stack.3d.down.right.fill").foregroundStyle(.tint)
                    .frame(width: 34, height: 34)
                Text(CombinedSpaces.shared.title(spaces: service.spaces))
                    .fontWeight(active ? .semibold : .regular).lineLimit(2)
                Spacer(minLength: 0)
                if active { Image(systemName: "checkmark").font(.headline).foregroundStyle(.tint) }
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("spaces.combined")
    }

    private func choice(_ space: RoomSummary?, unread: SpaceUnread? = nil) -> some View {
        let active = selected == space?.id
        return Button {
            selected = space?.id
            dismiss()
        } label: {
            HStack(spacing: 12) {
                if let space {
                    AvatarView(name: space.name, mxcURL: space.avatarURL, size: 34, symbol: space.avatarSymbol)
                } else {
                    Image(systemName: "bubble.left.and.bubble.right.fill").foregroundStyle(.tint)
                        .frame(width: 34, height: 34)
                }
                Text(space?.name ?? String(localized: "All Messages"))
                    .fontWeight(active ? .semibold : .regular).lineLimit(2)
                Spacer(minLength: 0)
                // New messages in a space show here, without opening it.
                if let unread { UnreadCountBadge(unread: unread) }
                if active { Image(systemName: "checkmark").font(.headline).foregroundStyle(.tint) }
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// A grabber above the bottom bar: swiped up, or tapped, it opens the Spaces.
private struct SpacesSwipeZone: View {
    let open: () -> Void
    /// Back at rest by itself when the system takes the drag away, as for a
    /// call or the swipe home.
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.3, dampingFraction: 0.7)))
    private var pull: CGFloat = 0

    var body: some View {
        Capsule()
            .fill(.secondary.opacity(0.7))
            .frame(width: 36, height: 5)
            .offset(y: pull)
            // Wide and tall enough to find with a thumb, yet not the whole
            // bar, so a row scrolling past beside it is not taken for it.
            .frame(width: 180, height: 44)
            .contentShape(.rect)
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .updating($pull) { value, pull, _ in
                        pull = max(-14, min(0, value.translation.height / 3))
                    }
                    .onEnded { value in
                        let swipedUp = value.translation.height < -24 || value.predictedEndTranslation.height < -80
                        if swipedUp { open() }
                    }
            )
            .onTapGesture(perform: open)
            .sensoryFeedback(.impact(weight: .light), trigger: pull == -14) { _, reached in reached }
            .padding(.bottom, 2)
            .accessibilityElement()
            .accessibilityLabel("Spaces")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open() }
            .accessibilityIdentifier("spaces.swipe")
    }
}

