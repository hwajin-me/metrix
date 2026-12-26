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

import RelayInterface
import SwiftUI

#if os(macOS)
private struct MainWindowSearchAvailableKey: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    var mainWindowSearchAvailable: Bool? {
        get { self[MainWindowSearchAvailableKey.self] }
        set { self[MainWindowSearchAvailableKey.self] = newValue }
    }
}
#endif

/// The primary navigation view shown after login, with a room list sidebar and detail area.
///
/// ``MainView`` uses a `NavigationSplitView` with the room list in the sidebar and the
/// selected room's detail view (or compose view) in the detail area. An optional inspector
/// panel on the trailing edge shows room info or a selected user's profile.
struct MainView: View { // swiftlint:disable:this type_body_length
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @Environment(AppActions.self) private var appActions
    @Environment(\.callManager) private var callManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.composeDraftStore) private var drafts
    /// Survives relaunches. Not bound to the list directly: a `List(selection:)`
    /// driven by `@AppStorage` loses its highlight the moment the mouse is
    /// released, because the value round-trips through `UserDefaults` and the
    /// list's internal selection tracking does not survive the trip. The model
    /// held the right room the whole time — only the highlight dropped.
    @AppStorage("selectedRoomId") private var persistedRoomId: String?
    /// Whose room ``persistedRoomId`` is: another account, or the demo, does
    /// not open it.
    @AppStorage("selectedRoomOwner") private var persistedRoomOwner: String?

    /// What the list actually binds to.
    @State private var selectedRoomId: String?

    @State private var selectedSpaceId: String?
    @State private var leaveSpaceItem: LeaveSpaceItem?
    @State private var spaceSettingsItem: SpaceSettingsItem?
    @State private var spaceInviteItem: SpaceInviteItem?
    @State private var searchModel: SearchViewModel = SearchViewModel()
    @State private var messageSearchService: (any MessageSearchServiceProtocol)?
    @State private var showingInspector = false
    /// The root of the thread open in the inspector column, if one is.
    @State private var openThreadRootId: String?
    @State private var showingPinnedMessages = false
    @State private var focusedMessageId: String?
    @State private var searchJump: SearchJump?
    @State private var incomingVerificationItem: VerificationItem?
    @State private var previewingLinkedRoom: DirectoryRoom?
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var lastListedRoom: RoomSummary?
    @State private var roomGoneTask: Task<Void, Never>?
    @State private var isJoiningLinkedRoom = false
    @State private var deepLinkTask: Task<Void, Never>?
    /// The link behind the room preview, to follow once the room is joined.
    @State private var previewedLink: MatrixURI?
    /// The user a link named while no conversation was open.
    @State private var linkedUserId: String?
    @State private var inspectorSelectedProfile: UserProfile?
    @State private var inspectorInitialTab: InspectorTab?
    @State private var showCallConfirmation = false
    @State private var pendingCallRoomId: String?
    /// Whether the call awaiting confirmation will publish video. Set by
    /// whichever of the two toolbar buttons was pressed.
    @State private var pendingCallIsVideo = true

    private var hasOngoingCall: Bool { currentRoom?.hasRoomCall ?? false }
    @State private var showPermissionDeniedAlert = false
    @State private var messageSearchTask: Task<Void, Never>?
    @FocusState private var isSearchFocused: Bool

    private func scrollToMessage(_ eventId: String) {
        showingPinnedMessages = false
        focusedMessageId = eventId
    }

    private func showUserProfile(_ profile: UserProfile) {
        inspectorSelectedProfile = profile
        openThreadRootId = nil
        appActions.roomPanel = nil
        showingInspector = true
    }

    @State private var showQuickSwitch = false
    @State private var quickSwitchShowsRecent = false

    var body: some View {
        navigationContent
        .modifier(ConversationPreloading(activeRoomId: selectedRoomId))
        .overlay {
            if showQuickSwitch {
                quickSwitchOverlay
            }
        }
        #if os(macOS)
        .focusedSceneValue(\.mainWindowSearchAvailable, true)
        #endif
        .onAppear {
            appActions.showQuickSwitch = false
            appActions.showRecentRooms = false
            appActions.focusSearch = false
            appActions.showNewMessage = false
            appActions.showCreateRoom = false
            appActions.showCreateSpace = false
            appActions.showJoinRoom = false
            appActions.showRoomDirectory = false
            appActions.showCreatePoll = false
        }
        .onChange(of: appActions.showQuickSwitch) { _, shouldShow in
            if shouldShow {
                appActions.showQuickSwitch = false
                quickSwitchShowsRecent = false
                showQuickSwitch = true
            }
        }
        .onChange(of: appActions.showRecentRooms) { _, shouldShow in
            // Open already, the switcher takes this itself, as a step on.
            guard shouldShow, !showQuickSwitch else { return }
            appActions.showRecentRooms = false
            quickSwitchShowsRecent = true
            showQuickSwitch = true
        }
        .onChange(of: selectedRoomId, initial: true) { _, roomId in
            if searchJump?.roomID != roomId { searchJump = nil }
            if let roomId { RecentRooms.note(roomId, account: matrixService.userId()) }
        }
        // Also on appearing: a share or a notification can ask for a room
        // before this window is there.
        .onChange(of: appActions.profileDestination) { _, target in
            guard let target else { return }
            appActions.profileDestination = nil
            searchModel.dismiss()
            selectedSpaceId = target.space
            selectedRoomId = target.room
        }
        .onChange(of: appActions.pendingRoomId, initial: true) { _, roomId in
            guard let roomId else { return }
            appActions.pendingRoomId = nil
            selectedSpaceId = nil
            selectedRoomId = roomId
        }
    }

    private var quickSwitchOverlay: some View {
        ZStack {
            Color.black.opacity(0.3)
                .ignoresSafeArea()
                .onTapGesture { showQuickSwitch = false }

            VStack {
                QuickRoomSwitchView(
                    selectedRoomId: $selectedRoomId,
                    isPresented: $showQuickSwitch,
                    showsRecent: quickSwitchShowsRecent,
                    onSelectSpace: { space in
                        searchModel.dismiss()
                        selectedSpaceId = space
                        selectedRoomId = nil
                    }
                )
                .padding(.top, 80)
                Spacer()
            }
        }
    }

    // In three parts: as one expression the compiler gives up on it on a
    // slower machine, such as the one that runs the checks.
    private var splitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarColumn
                .navigationSplitViewColumnWidth(
                    min: 240 + spaceRailInset,
                    ideal: 300 + spaceRailInset,
                    max: 520 + spaceRailInset
                )
        } detail: {
            detailContent
                .navigationSplitViewColumnWidth(min: 440, ideal: 540)
                .frame(minHeight: 340)
        }
        .searchable(text: $searchModel.searchText, placement: .sidebar, prompt: "Search")
        .searchFocused($isSearchFocused)
        .searchSuggestions {
            if searchModel.searchText.isEmpty, !RecentSearches.shared.terms.isEmpty {
                Section("Recent Searches") {
                    ForEach(RecentSearches.shared.terms, id: \.self) { term in
                        Text(term).searchCompletion(term)
                    }
                    Button("Clear All") { RecentSearches.shared.removeAll() }
                }
            }
        }
        .onSubmit(of: .search) {
            rememberSearch()
            triggerMessageSearch(immediate: true)
        }
        .navigationTitle("")
        .toolbar { windowToolbarContent }
        .onChange(of: listedRoom?.id, initial: true) { rememberListedRoom(listedRoom) }
    }

    private var searchingSplitView: some View {
        splitView
        .onChange(of: searchModel.messageQuery) {
            if searchModel.messageQuery != nil {
                triggerMessageSearch()
            } else {
                messageSearchTask?.cancel()
                messageSearchService?.cancel()
                searchModel.messageResults = []
                searchModel.hasMoreMessages = false
            }
        }
        .onChange(of: searchModel.isActive) { _, active in
            if active {
                // Capture the current selection so we can restore it on dismiss.
                if searchModel.previousSelectedRoomId == nil {
                    searchModel.previousSelectedRoomId = selectedRoomId
                }
            } else {
                // Closing the search drops its results, not just hides them:
                // they are decrypted messages, and the field's text may stay.
                messageSearchTask?.cancel()
                messageSearchService?.cancel()
                searchModel.messageResults = []
                searchModel.hasMoreMessages = false
                searchModel.isSearchingMessages = false
                if let previousId = searchModel.previousSelectedRoomId {
                    selectedRoomId = previousId
                    searchModel.previousSelectedRoomId = nil
                }
            }
        }
    }

    private var navigationContent: some View {
        searchingSplitView
        .onChange(of: appActions.focusSearch) { _, shouldFocus in
            if shouldFocus {
                appActions.focusSearch = false
                isSearchFocused = true
            }
        }
        .modifier(SheetModifiers(
            incomingVerificationItem: $incomingVerificationItem,
            previewingLinkedRoom: $previewingLinkedRoom,
            leaveSpaceItem: $leaveSpaceItem,
            spaceSettingsItem: $spaceSettingsItem,
            spaceInviteItem: $spaceInviteItem,
            selectedRoomId: $selectedRoomId,
            appActions: appActions,
            matrixService: matrixService,
            errorReporter: errorReporter,
            onJoinLinkedRoom: joinLinkedRoom
        ))
        .sheet(isPresented: Bindable(appActions).showRoomDirectory) {
            RoomDirectoryView(selectedRoomId: $selectedRoomId)
        }
        .onAppear {
            // Restore the room from the last launch into the list's own state.
            if selectedRoomId == nil, persistedRoomOwner == nil || persistedRoomOwner == matrixService.userId() {
                selectedRoomId = persistedRoomId
            }
        }
        .onChange(of: selectedRoomId) { oldRoomId, newRoomId in
            persistedRoomId = newRoomId
            persistedRoomOwner = matrixService.userId()
            // A question about calling the last room no longer applies.
            showCallConfirmation = false
            // A thread belongs to its room, and so does what is listed.
            openThreadRootId = nil
            appActions.roomPanel = nil
            if let oldRoomId {
                matrixService.suspendTimeline(roomId: oldRoomId)
            }
        }
        .onChange(of: appActions.roomPanel) { _, panel in
            guard panel != nil else { return }
            openThreadRootId = nil
            showingInspector = true
        }
        .onChange(of: showingInspector) { _, isShowing in
            guard !isShowing else { return }
            openThreadRootId = nil
            appActions.roomPanel = nil
        }
        .onChange(of: matrixService.rooms.map(\.id)) { old, new in
            // A room left or lost elsewhere is no longer open here. Only one
            // that was listed and went: a room just joined or made is not
            // listed yet.
            if let selectedRoomId, old.contains(selectedRoomId), !new.contains(selectedRoomId), !new.isEmpty {
                self.selectedRoomId = nil
            }
        }
        .onChange(of: matrixService.spaces.map(\.id)) {
            if let selectedSpaceId, !CombinedSpaces.isCombined(selectedSpaceId),
               !matrixService.spaces.contains(where: { $0.id == selectedSpaceId }) {
                self.selectedSpaceId = nil
            }
            leaveCombinedIfGone()
        }
        .onChange(of: CombinedSpaces.shared.groups) { leaveCombinedIfGone() }
        .messageUserPrompt($linkedUserId) { startConversation(with: $0) }
        .onChange(of: matrixService.pendingDeepLink) { _, deepLink in
            guard let deepLink else { return }
            handleDeepLink(deepLink)
        }
        .onAppear {
            if let deepLink = matrixService.pendingDeepLink {
                handleDeepLink(deepLink)
            }
        }
        .alert(
            "Microphone & Camera Access",
            isPresented: $showPermissionDeniedAlert
        ) {
            Button("Open System Settings") {
                NSWorkspace.shared.open(
                    URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
                )
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Metrix needs microphone and camera access to make calls. Grant access in System Settings \u{203A} Privacy & Security.")
        }
        // On the window content, not on the toolbar buttons that raise it: a
        // confirmation attached to a toolbar item cannot be dismissed on
        // macOS 27, and came back on every Cancel until the app was quit.
        .confirmationDialog(
            hasOngoingCall ? "Join Call" : "Start Call",
            isPresented: $showCallConfirmation
        ) {
            Button(hasOngoingCall ? "Join" : "Call") {
                // The room the question was asked about, even if another was opened since.
                if let roomId = pendingCallRoomId, roomId == selectedRoomId {
                    startCall(roomId: roomId, video: pendingCallIsVideo)
                }
            }
        } message: {
            if let name = currentRoom?.name {
                Text(hasOngoingCall ? "Join the call in \(name)?" : "Start a call in \(name)?")
            } else {
                Text(hasOngoingCall ? "Join the call in this room?" : "Start a call in this room?")
            }
        }
    }

    // MARK: - Space Rail

    private var spaceRailView: some View {
        SpaceRail(selectedSpaceId: $selectedSpaceId, onSpaceTapped: {
            selectedRoomId = nil
        }, onCreateSpace: {
            appActions.showCreateSpace = true
        }, onLeaveSpace: { space in
            Task {
                do {
                    let children = try await matrixService.leaveSpace(spaceId: space.id)
                    leaveSpaceItem = LeaveSpaceItem(
                        id: space.id,
                        name: space.name,
                        children: children
                    )
                } catch {
                    errorReporter.report(.roomLeaveFailed(error.readableDescription))
                }
            }
        }, onOpenSettings: { space in
            // The sheet edits a RoomDetails snapshot, so fetch it before
            // presenting rather than showing an empty form that fills in.
            Task {
                guard let details = await matrixService.roomDetails(roomId: space.id) else {
                    errorReporter.report(.roomNotFound(space.name))
                    return
                }
                spaceSettingsItem = SpaceSettingsItem(id: space.id, details: details)
            }
        }, onInvite: { space in
            spaceInviteItem = SpaceInviteItem(id: space.id, name: space.name)
        })
    }

    // MARK: - Sidebar

    /// Extra width the sidebar column needs when the space rail is visible.
    private var spaceRailInset: CGFloat {
        matrixService.spaces.isEmpty ? 0 : SpaceRail.width
    }

    @ViewBuilder
    private var sidebarColumn: some View {
        Group {
            if searchModel.isActive {
                SearchResultsList(
                    rooms: matrixService.rooms,
                    spaceID: selectedSpaceId,
                    searchModel: searchModel,
                    selectedRoomId: Binding(get: { selectedRoomId }, set: { id in
                        guard let id else { return }
                        rememberSearch()
                        searchModel.previousSelectedRoomId = nil
                        selectedRoomId = id
                        searchModel.dismiss()
                        isSearchFocused = false
                    }),
                    onRetry: { triggerMessageSearch(immediate: true) },
                    onLoadMoreMessages: loadMoreMessageResults,
                    onMessageSelected: { roomId, eventId in
                        rememberSearch()
                        // Going to the result, not back to where the search began.
                        searchModel.previousSelectedRoomId = nil
                        searchModel.dismiss()
                        isSearchFocused = false
                        searchJump = SearchJump(roomID: roomId, eventID: eventId)
                        selectedRoomId = roomId
                    }
                )
            } else {
                RoomListView(
                    selectedRoomId: $selectedRoomId,
                    selectedSpaceId: $selectedSpaceId
                )
            }
        }
        .demoBanner(appActions.demo != nil)
        .environment(\.hasSpaceRail, !matrixService.spaces.isEmpty)
        // A row swiped aside slides out of the list's own column: without
        // this it would show through between the spaces.
        .clipShape(LeadingEdge())
        .safeAreaInset(edge: .leading, spacing: 0) {
            if !matrixService.spaces.isEmpty {
                spaceRailView
            }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detailContent: some View {
        if let selectedRoomId, let summary = currentRoom, summary.isInvited, summary.isSpace {
            SpaceInvitePreview(
                invite: summary,
                onAccept: { acceptInvite(summary) },
                onDecline: { declineInvite(summary) }
            )
        } else if let selectedRoomId, let summary = currentRoom, summary.isInvited {
            RoomPreviewView(
                room: DirectoryRoom(
                    roomId: summary.id,
                    name: summary.name,
                    topic: summary.topic,
                    alias: summary.canonicalAlias,
                    avatarURL: summary.avatarURL
                ),
                onJoin: { acceptInvite(summary) },
                onClose: { self.selectedRoomId = nil },
                inviterName: summary.inviterName,
                inviterAvatarURL: summary.inviterAvatarURL,
                onDecline: { declineInvite(summary) },
                showsHeader: false
            )
        } else if let selectedRoomId, let session = RoomWindows.shared.existing(selectedRoomId, in: matrixService) {
            ProgressView().task(id: session.id) {
                guard self.selectedRoomId == selectedRoomId else { return }
                if searchJump?.roomID == selectedRoomId {
                    session.jump = searchJump
                    searchJump = nil
                }
                openWindow(id: "room", value: session.id)
                self.selectedRoomId = nil
            }
        } else if let together = combinedConversations {
            CombinedConversationView(rooms: together) { roomId in
                separateRoomId = roomId
                selectedRoomId = roomId
            }
            // Another person's is another view: no draft carries over.
            .id(Set(together.map(\.id)))
        } else if let selectedRoomId,
                  let summary = currentRoom, !summary.isInvited,
                  let viewModel = matrixService.makeTimelineViewModel(roomId: selectedRoomId) {
            TimelineView(
                roomId: selectedRoomId,
                roomName: summary.name,
                roomAvatarURL: summary.avatarURL,
                viewModel: viewModel,
                focusedMessageId: $focusedMessageId,
                searchJump: $searchJump,
                onUserTap: { profile in showUserProfile(profile) },
                onRoomTap: { link in handleRoomTap(link) },
                isOneToOne: summary.isOneToOne,
                onOpenThread: { rootEventId in
                    openThreadRootId = rootEventId
                    showingInspector = true
                }
            )
            .id("\(selectedRoomId) \(summary.isOneToOne)")
            .focusedSceneValue(\.detachRoom, {
                guard self.selectedRoomId == selectedRoomId, !summary.isSpace,
                      case .loggedIn(let owner) = matrixService.authState else { return }
                let session = RoomWindowSession(owner: owner, roomID: selectedRoomId, service: matrixService,
                                                model: viewModel, drafts: drafts)
                guard let id = RoomWindows.shared.register(session, in: matrixService) else { return }
                self.selectedRoomId = nil
                openWindow(id: "room", value: id)
            })
            .inspector(isPresented: $showingInspector) {
                if let openThreadRootId {
                    ThreadPanel(roomId: selectedRoomId, rootEventId: openThreadRootId) {
                        self.openThreadRootId = nil
                        // Back to the list it was opened from, if it was.
                        if appActions.roomPanel == nil { showingInspector = false }
                    }
                    // Another thread is another panel: its timeline starts over.
                    .id(openThreadRootId)
                    .inspectorColumnWidth(min: 320, ideal: 420, max: 600)
                } else if let panel = appActions.roomPanel {
                    RoomPanelView(roomId: selectedRoomId, panel: panel, onOpenThread: { openThreadRootId = $0 },
                                  onScrollToMessage: { event in
                        guard self.selectedRoomId == selectedRoomId else { return }
                        appActions.roomPanel = nil
                        showingInspector = false
                        searchJump = SearchJump(roomID: selectedRoomId, eventID: event)
                    }) {
                        appActions.roomPanel = nil
                    }
                    .id("\(selectedRoomId) \(panel.rawValue)")
                    .inspectorColumnWidth(min: 300, ideal: 360, max: 600)
                } else {
                    inspectorPanel(roomId: selectedRoomId)
                        .id(selectedRoomId)
                        .inspectorColumnWidth(min: 280, ideal: 320, max: 440)
                }
            }
        } else if let selectedSpaceId,
                  let spaceSummary = matrixService.spaces.first(where: { $0.id == selectedSpaceId }) {
            SpaceDetailView(
                spaceId: selectedSpaceId,
                spaceSummary: spaceSummary,
                selectedRoomId: $selectedRoomId,
                onOpenPanel: { tab in
                    inspectorInitialTab = tab
                    showingInspector = true
                }
            )
            .toolbarFade()
            .inspector(isPresented: $showingInspector) {
                spaceInspectorPanel(spaceId: selectedSpaceId)
                    .id(selectedSpaceId)
                    .inspectorColumnWidth(min: 280, ideal: 320, max: 440)
            }
        } else {
            HomeDashboardView(selectedRoomId: $selectedRoomId)
                .toolbarFade()
        }
    }

    // MARK: - Toolbar

    /// The open room as the room list has it now.
    private var listedRoom: RoomSummary? {
        guard let selectedRoomId else { return nil }
        return matrixService.rooms.first { $0.id == selectedRoomId }
    }

    /// The open room. While the room list is rebuilt, as it is when a long
    /// history loads, the room is briefly not in it: the last known summary
    /// stands in, or the toolbar and the conversation would blink away and
    /// back.
    private var currentRoom: RoomSummary? {
        listedRoom ?? (lastListedRoom?.id == selectedRoomId ? lastListedRoom : nil)
    }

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

    /// Keeps ``currentRoom`` steady; gives a room up once it stays gone.
    private func rememberListedRoom(_ room: RoomSummary?) {
        roomGoneTask?.cancel()
        if let room {
            lastListedRoom = room
        } else if lastListedRoom != nil {
            roomGoneTask = Task {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled, listedRoom == nil { lastListedRoom = nil }
            }
        }
    }

    @ToolbarContentBuilder
    private var windowToolbarContent: some ToolbarContent {
        if let selectedRoomId, let room = currentRoom, room.isInvited {
            ToolbarItem(placement: .navigation) {
                Button("Back", systemImage: "chevron.left") {
                    self.selectedRoomId = nil
                }
                .help("Back to Room List")
            }
            ToolbarItem(placement: .secondaryAction) {
                inviteToolbarCapsule(for: room)
            }
        } else if selectedRoomId != nil, currentRoom != nil {
            ToolbarItem(placement: .principal) {
                toolbarTitle
            }

            ToolbarItemGroup(placement: .primaryAction) {
                callButtons
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                inspectorButton
            }
        } else if selectedRoomId == nil, let space = selectedSpace {
            ToolbarItem(placement: .principal) {
                Button(action: toggleInspector) {
                    HStack(spacing: 8) {
                        AvatarView(
                            name: space.name, mxcURL: space.avatarURL, size: 26,
                            shape: AnyShape(.rect(cornerRadius: Radius.small, style: .continuous)), symbol: space.avatarSymbol
                        )
                        Text(space.name)
                            .font(.headline)
                            .lineLimit(1)
                    }
                    .padding(.trailing, 4)
                }
                .help("Space Info")
            }
            ToolbarItem(placement: .primaryAction) {
                inspectorButton
            }
        }
    }

    /// Once it led somewhere, or was sent off: not every letter typed.
    private func rememberSearch() {
        guard appActions.demo == nil else { return }
        RecentSearches.shared.add(searchModel.searchText)
    }

    private var selectedSpace: RoomSummary? {
        matrixService.spaces.first { $0.id == selectedSpaceId }
    }

    private var inspectorButton: some View {
        Button(showingInspector ? "Hide Info" : "Show Info", systemImage: "info.circle", action: toggleInspector)
            .help(showingInspector ? "Hide Info" : "Show Info")
    }

    /// Over a thread or a list, shows the info instead of closing the column.
    private func toggleInspector() {
        if showingInspector, openThreadRootId != nil || appActions.roomPanel != nil {
            openThreadRootId = nil
            appActions.roomPanel = nil
        } else {
            showingInspector.toggle()
        }
    }

    /// Separate audio and video call buttons, as Element X presents them.
    ///
    /// One button that always published video meant no way to place a voice
    /// call, which is the common case on a laptop.
    @ViewBuilder
    private var callButtons: some View {
        let hasOngoingCall = currentRoom?.hasRoomCall ?? false
        callButton(
            label: hasOngoingCall ? "Join Call" : "Voice Call",
            systemImage: "phone",
            video: false,
            highlighted: hasOngoingCall
        )
        callButton(
            label: hasOngoingCall ? "Join with Video" : "Video Call",
            systemImage: "video",
            video: true,
            highlighted: hasOngoingCall
        )
    }

    /// One of the two call buttons.
    ///
    /// - Parameters:
    ///   - label: Help text and accessibility label.
    ///   - systemImage: The SF Symbol to draw.
    ///   - video: Whether pressing this starts a call that publishes video.
    ///   - highlighted: Whether a call is already running in the room, which
    ///     forces the title to render alongside the icon. The default macOS
    ///     toolbar style hides titles, leaving the pill indistinguishable from
    ///     its idle state.
    private func callButton(
        label: String,
        systemImage: String,
        video: Bool,
        highlighted: Bool
    ) -> some View {
        Button {
            pendingCallIsVideo = video
            pendingCallRoomId = selectedRoomId
            showCallConfirmation = true
        } label: {
            if highlighted {
                Label(label, systemImage: systemImage)
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(Color.accentColor)
            } else {
                Label(label, systemImage: systemImage)
            }
        }
        .help(callManager.isBusy ? String(localized: "Finish the current call first") : label)
        .accessibilityLabel(label)
        .disabled(callManager.isBusy)
    }

    /// Who the conversation is with; a click opens the inspector, as the name
    /// does in Messages.
    @ViewBuilder
    private var toolbarTitle: some View {
        if let room = currentRoom {
            Button(action: toggleInspector) {
                HStack(spacing: 8) {
                    ContactAvatarView(room: room, size: 26)
                    ContactNameText(room: room)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 260)
                        .fixedSize()
                }
                .padding(.trailing, 4)
            }
            .help(showingInspector ? "Hide Info" : "Show Info")
        }
    }

    private func inviteToolbarCapsule(for invite: RoomSummary) -> some View {
        HStack(spacing: 0) {
            AvatarView(name: invite.name,
                       mxcURL: invite.avatarURL,
                       size: 28, symbol: invite.avatarSymbol)
            .padding(.leading, 4)
            Text(invite.name)
                .font(.title3)
                .fontWeight(.semibold)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        }
    }

    // MARK: - Call Handling

    private func startCall(roomId: String, video: Bool) {
        guard !callManager.isBusy else { return }

        Task {
            // If the user has previously denied access to something this call
            // needs, show an alert directing them to System Settings rather
            // than starting a call that will immediately fail. A voice call
            // does not consult the camera permission.
            if MediaPermissions.isDenied(video: video) {
                showPermissionDeniedAlert = true
                return
            }

            // Starting the call, not joining one under way: the other person
            // is rung once it connects.
            let startsCall = !(matrixService.rooms.first { $0.id == roomId }?.hasRoomCall ?? false)
            let openWindowAction = openWindow
            await callManager.join(
                roomId: roomId, video: video, rings: startsCall,
                matrixService: matrixService, errorReporter: errorReporter
            ) {
                openWindowAction(id: "call")
            }
        }
    }

    // MARK: - Deep Link Handling

    /// Handles an incoming ``MatrixURI`` deep link by navigating to the referenced entity.
    private func handleDeepLink(_ uri: MatrixURI) {
        matrixService.pendingDeepLink = nil
        deepLinkTask?.cancel()
        deepLinkTask = Task {
            if linkedUserId != nil || previewingLinkedRoom != nil {
                // What an earlier link showed goes before this one can.
                linkedUserId = nil
                previewingLinkedRoom = nil
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
            }
            if case .user(let userId) = uri {
                // The profile shows beside a conversation; without one, the
                // link can still start one.
                if let currentRoom, !currentRoom.isInvited {
                    showUserProfile(UserProfile(userId: userId))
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

    // MARK: - Room Link Handling

    /// Opens the room or message a link names.
    ///
    /// If the user is already a member of the room, the sidebar selection
    /// navigates to it directly. Otherwise a room preview sheet is shown.
    private func handleRoomTap(_ uri: MatrixURI) {
        guard let joined = matrixService.knownRoom(uri.identifier) else {
            previewedLink = uri
            previewingLinkedRoom = DirectoryRoom(link: uri)
            return
        }
        if joined.isSpace, !joined.isInvited {
            selectedRoomId = nil
            selectedSpaceId = joined.id
            return
        }
        let isOpen = selectedRoomId == joined.id
        selectedRoomId = joined.id
        guard case .event(_, let eventId, _) = uri, !joined.isInvited else { return }
        Task {
            // The conversation has to be on screen to scroll.
            if !isOpen { try? await Task.sleep(for: .milliseconds(300)) }
            guard selectedRoomId == joined.id else { return }
            focusedMessageId = eventId
        }
    }

    private func startConversation(with userId: String) {
        Task {
            do {
                selectedRoomId = try await matrixService.createDirectMessage(userId: userId)
            } catch {
                errorReporter.report(.dmCreationFailed(error.readableDescription))
            }
        }
    }

    /// Joins a room opened from a `matrix.to` link and navigates to it.
    private func joinLinkedRoom(_ room: DirectoryRoom) {
        guard !isJoiningLinkedRoom else { return }
        isJoiningLinkedRoom = true

        Task {
            do {
                let roomId = try await matrixService.joinRoom(idOrAlias: room.alias ?? room.roomId, via: room.via)
                for _ in 0..<40 {
                    if matrixService.rooms.contains(where: { $0.id == roomId }) { break }
                    try await Task.sleep(for: .milliseconds(250))
                }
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
                        try? await Task.sleep(for: .milliseconds(300))
                        guard !Task.isCancelled, selectedRoomId == roomId,
                              matrixService.knownRoom(roomId) != nil else { return }
                        handleRoomTap(link)
                    }
                }
                previewingLinkedRoom = nil
            } catch {
                errorReporter.report(.roomJoinFailed(error.readableDescription))
            }
            isJoiningLinkedRoom = false
        }
    }

    // MARK: - Invite Actions

    /// Accepts an invitation and keeps the room selected so the detail
    /// transitions from the invite preview to the timeline once the
    /// membership changes to `.joined`.
    private func acceptInvite(_ invite: RoomSummary) {
        Task {
            do {
                try await matrixService.acceptInvite(roomId: invite.id)
            } catch {
                errorReporter.report(.roomJoinFailed(error.readableDescription))
            }
        }
    }

    /// Declines an invitation and deselects the room.
    private func declineInvite(_ invite: RoomSummary) {
        selectedRoomId = nil
        Task {
            do {
                try await matrixService.declineInvite(roomId: invite.id)
            } catch {
                errorReporter.report(.roomLeaveFailed(error.readableDescription))
            }
        }
    }

    // MARK: - Message Search

    private func triggerMessageSearch(immediate: Bool = false) {
        messageSearchTask?.cancel()
        messageSearchService?.cancel()
        searchModel.messageResults = []
        searchModel.hasMoreMessages = false
        guard searchModel.messageQuery != nil else { searchModel.isSearchingMessages = false; return }
        let revision = searchModel.revision
        searchModel.isSearchingMessages = true
        messageSearchTask = Task {
            if !immediate { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled, revision == searchModel.revision else { return }
            // Resolve the current client after debounce, including on retry after a session change.
            messageSearchService = matrixService.makeMessageSearchService()
            await searchModel.runSearch(service: messageSearchService, revision: revision, reporter: errorReporter)
        }
    }

    private func loadMoreMessageResults() {
        guard let service = messageSearchService, service.hasMore, !searchModel.isSearchingMessages else { return }
        let revision = searchModel.revision
        searchModel.isSearchingMessages = true
        messageSearchTask = Task {
            await searchModel.runSearch(service: service, revision: revision, more: true, reporter: errorReporter)
        }
    }

    // MARK: - Inspector Panel

    private func inspectorPanel(roomId: String) -> some View {
        TimelineInspectorView(
            roomId: roomId,
            context: .room,
            selectedProfile: $inspectorSelectedProfile,
            onMessageUser: { userId in
                Task {
                    do {
                        let dmRoomId = try await matrixService.createDirectMessage(userId: userId)
                        selectedRoomId = dmRoomId
                        showingInspector = false
                    } catch {
                        errorReporter.report(.dmCreationFailed(error.readableDescription))
                    }
                }
            },
            onScrollToMessage: scrollToMessage
        )
    }

    private func spaceInspectorPanel(spaceId: String) -> some View {
        TimelineInspectorView(
            roomId: spaceId,
            context: .space,
            initialTab: $inspectorInitialTab,
            onMessageUser: { userId in
                Task {
                    do {
                        let dmRoomId = try await matrixService.createDirectMessage(userId: userId)
                        selectedRoomId = dmRoomId
                        showingInspector = false
                    } catch {
                        errorReporter.report(.dmCreationFailed(error.readableDescription))
                    }
                }
            }
        )
    }
}

// MARK: - Sheet Modifiers

/// Groups sheet presentations to reduce the complexity of ``MainView/body``.
private struct SheetModifiers: ViewModifier {
    @Binding var incomingVerificationItem: VerificationItem?
    @Binding var previewingLinkedRoom: DirectoryRoom?
    @Binding var leaveSpaceItem: LeaveSpaceItem?
    @Binding var spaceSettingsItem: SpaceSettingsItem?
    @Binding var spaceInviteItem: SpaceInviteItem?
    @Binding var selectedRoomId: String?
    let appActions: AppActions
    let matrixService: any MatrixServiceProtocol
    let errorReporter: ErrorReporter
    let onJoinLinkedRoom: (DirectoryRoom) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: matrixService.shouldPresentVerificationSheet) { _, shouldPresent in
                guard shouldPresent else { return }
                matrixService.shouldPresentVerificationSheet = false
                Task {
                    // swiftlint:disable:next identifier_name
                    if let vm = try? await matrixService.makeSessionVerificationViewModel(acceptingIncomingRequest: true) {
                        matrixService.pendingVerificationRequest = nil
                        incomingVerificationItem = VerificationItem(viewModel: vm)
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
            .sheet(isPresented: Bindable(appActions).showJoinRoom) {
                JoinRoomSheet(selectedRoomId: $selectedRoomId)
            }
            .sheet(item: $previewingLinkedRoom) { room in
                RoomPreviewView(
                    room: room,
                    onJoin: { onJoinLinkedRoom(room) },
                    onClose: { previewingLinkedRoom = nil }
                )
                .frame(minWidth: 500, idealWidth: 600, minHeight: 400, idealHeight: 500)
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
    }
}

/// Cuts off what is left of the leading edge, and nothing else.
nonisolated private struct LeadingEdge: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY - 1_000, width: rect.width + 1_000, height: rect.height + 2_000))
    }
}

#Preview {
    MainView()
        .environment(\.matrixService, PreviewMatrixService())
        .environment(AppActions())
        .frame(width: 900, height: 600)
}
