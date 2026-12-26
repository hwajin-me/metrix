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
import os
import RelayInterface
import RelayKit
import SwiftUI

/// The sidebar list of joined rooms with unread indicators, search filtering, and swipe-to-leave.
///
/// Pending invite rows appear at the top of the list, above joined rooms.
struct RoomListView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @Environment(AppActions.self) private var appActions
    @Binding var selectedRoomId: String?
    @Binding var selectedSpaceId: String?
    var pendingLeaves: PendingRoomLeaves = .shared
    /// The people whose other conversations are shown under their row.
    @State private var expandedPeople: Set<String> = []
    @AppStorage(MenuAppearance.inlineFilters) private var inlineFilters = true
    @AppStorage("roomSortOrder") private var sortOrder: RoomSortOrder = .lastMessage
    @AppStorage("roomSortDirection") private var sortDirection: RoomSortDirection = .descending
    @State private var unreadOnly = false
    @AppStorage("roomTypeFilter") private var typeFilter: RoomTypeFilter = .all
    @AppStorage("showArchivedRooms") private var showArchivedRooms = false
    /// Lists the hidden conversations in place of the others. Not kept:
    /// the list opens on what is not hidden.
    @State private var showsHiddenRooms = false
    /// The conversation a contact is being chosen for.
    @State private var contactPickerRoom: RoomSummary?
    @AppStorage(PinnedStyle.storageKey) private var pinnedStyle: PinnedStyle = .messages
    @AppStorage(PinnedOrder.storageKey) private var pinnedOrder = PinnedOrder()
    @AppStorage(SpaceMark.key) private var spaceMark = SpaceMark.standard
    @State private var pinnedWidth: CGFloat = 0
    @State private var roomToLeave: RoomSummary?
    @State private var showLeaveConfirmation = false
    /// The open conversation that was left, opened again by Undo.
    @State private var selectionBeforeLeaving: String?
    @State private var verificationItem: VerificationItem?
    @State private var pace = ReorderPace()
    @State private var ordering = RoomListOrdering.Cache()
    @State private var spaceIndex = RoomSpaceIndex()
    /// How many rows of the main section are made; more as the list is scrolled.
    @State private var rowLimit = RoomListSections.windowStep
    @State private var feed = RoomFeed<RoomListQuery, RoomListSnapshot>(isSame: RoomListSnapshot.sameOrder)
    @State private var holds = RoomListHolds()
    @Environment(\.visibleConversations) private var preparation
    @State private var inviteToDecline: RoomSummary?
    @State private var showDeclineConfirmation = false
    /// A conversation the user is about to report as spam.
    @State private var spamRoom: RoomSummary?
    private func conversationList(invites: [RoomSummary], pinned: [RoomSummary], rows: [RoomListSections.Row],
                                  total: Int, folded: [String: [RoomSummary]], spaces: SpaceMarks) -> some View {
        List(selection: $selectedRoomId) {
            if unreadOnly {
                Button("Show All Conversations", systemImage: "line.3.horizontal.decrease.circle.fill") { unreadOnly = false }
                    .listRowSeparator(.hidden)
            }
            invitesSection(invites)

            if let owner = matrixService.userId(), selectedSpaceId == nil, !showsHiddenRooms, !unreadOnly,
               typeFilter == .all {
                PinnedPeopleRow(owner: owner, spaces: spaces, selection: $selectedRoomId).id(owner)
            }
            pinnedSection(pinned, spaces: spaces)

            roomsSection(rows: rows, total: total, folded: folded, spaces: spaces)
        }
    }

    @ViewBuilder
    private func emptyListOverlay(showNoMatches: Bool) -> some View {
        if matrixService.rooms.isEmpty {
            if errorReporter.needsSignIn {
                ContentUnavailableView("Sign In Again", systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("Your session expired. Sign in to resume syncing."))
            } else if case .error = matrixService.syncState {
                ContentUnavailableView("Sync Stopped", systemImage: "exclamationmark.triangle",
                    description: Text("Retry sync to load your conversations."))
            } else if matrixService.syncState == .offline {
                ContentUnavailableView(
                    "Waiting for Connection",
                    systemImage: matrixService.isNetworkConnected ? "server.rack" : "wifi.slash",
                    description: Text("Your conversations will appear when sync resumes. Metrix will retry automatically.")
                )
            } else if matrixService.hasLoadedRooms {
                ContentUnavailableView(
                    "No Rooms",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Join a room to start chatting.")
                )
            } else {
                ProgressView("Syncing...")
            }
        } else if showNoMatches {
            ContentUnavailableView("No Matching Rooms", systemImage: "bubble.left.and.bubble.right",
                description: Text("Choose another Space or check your room filters."))
                .allowsHitTesting(false)
        }
    }

    var body: some View {
        let query = roomListQuery
        let isLarge = matrixService.rooms.count > RoomFeedPace.largeList
        // A large list keeps its last snapshot until the paced one for a new
        // query arrives, rather than reading every room here or flashing empty.
        let snapshot = feed.value(for: query) ?? feed.value ?? query.snapshot(of: matrixService)
        let sections = snapshot.sections
        let invites = sections.invites
        let pinned = arrangePinned(sections.pinned)
        let (unpinned, folded) = (snapshot.unpinned, snapshot.folded)

        let (rows, total) = RoomListSections.visibleRows(unpinned, folded: folded, expanded: expandedPeople,
                                                         selection: selectedRoomId, limit: rowLimit)
        let order = rows.map(\.id)
        let glide = pace.animates(order) && !reduceMotion && !holds.isHeld
        let spaces = SpaceMarks(matrixService.spaces, mark: spaceMark, selected: selectedSpaceId)

        conversationList(invites: invites, pinned: pinned, rows: rows, total: total, folded: folded, spaces: spaces)
        #if os(iOS)
        .scrollIndicators(.visible, axes: .vertical)
        #endif
        .animation(glide ? .smooth(duration: 0.24) : nil, value: order)
        .overlay {
            emptyListOverlay(showNoMatches: selectedSpaceId != nil && feed.value(for: query) != nil &&
                invites.isEmpty && pinned.isEmpty && total == 0 && !unreadOnly)
        }
        // Pulled down: the sync and the open conversations brought up to date,
        // with the trackpad on the Mac too.
        .pullToRefresh { @MainActor in await matrixService.refreshNow() }
        // Rows stay where they are while the list moves; new places come after.
        .onScrollPhaseChange { _, phase in
            preparation?.scrolling = phase.isScrolling
            holds.scroll(phase.isScrolling) { feed.hold(holds.isHeld) }
        }
        // A list that goes away mid-scroll never says it stopped.
        .onDisappear {
            preparation?.scrolling = false
            holds.release()
            feed.hold(false)
        }
        .background {
            if let preparation {
                Color.clear.onChange(of: pinned.map(\.id) + rows.map(\.id), initial: true) { _, order in
                    preparation.order = order
                }
            }
        }
        #if os(iOS)
        // Nor under a finger: a row that moved would lose its tap.
        .gesture(TouchHold { down in
            holds.touch(down) { feed.hold(holds.isHeld) }
        })
        .listStyle(.plain)
        // A bar of the list's own: rows blur away under it and the title, as
        // they do in Messages, rather than being cut off.
        .safeAreaBar(edge: .top, spacing: 0) {
            statusBanners
                .padding(.horizontal, UIArea.list.gap(4))
                .frame(maxWidth: .infinity)
                .transaction { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
        }
        #endif
        // Sync snapshots do not animate the entire list.
        .focusSectionOnMac()
        .syncsSettings()
        .onChange(of: pinDelivery, initial: true) { _, request in
            guard let owner = request.owner, request.ready else { return }
            ConversationPins.shared.flush(owner: owner, service: matrixService) { reason in
                errorReporter.report(.pinFailed(reason))
            }
        }
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarTrailing) { sortMenu }
            #else
            ToolbarItemGroup(placement: .automatic) {
                roomDirectoryButton
                sortMenu
            }
            #endif
        }
        .onChange(of: query) { old, new in
            // Pinning or hiding one room must not discard already loaded pages.
            var previous = old
            previous.pinChanges = new.pinChanges
            previous.hidden = new.hidden
            if previous != new { rowLimit = RoomListSections.windowStep }
        }
        .task(id: RoomFeedKey(service: ObjectIdentifier(matrixService), query: query, isLarge: isLarge)) {
            let service = matrixService
            feed.interval = isLarge ? RoomFeedPace.interval(rooms: service.rooms.count) : RoomFeedPace.burst
            feed.follow(query) { query.snapshot(of: service, ordering: ordering, index: spaceIndex) }
        }
        .onChange(of: appActions.roomStep) { oldValue, newValue in
            let order = RoomListSections.navigationOrder(pinned: pinned, shown: unpinned, folded: folded,
                                                         expanded: expandedPeople, selection: selectedRoomId)
            stepSelection(by: newValue - oldValue, in: order)
        }
        .onChange(of: appActions.nextUnreadRequest) {
            // Folded and not yet loaded rows too: unread ones must be reachable.
            let order = RoomListSections.navigationOrder(pinned: pinned, shown: unpinned, folded: folded,
                                                         expanded: Set(folded.keys), selection: selectedRoomId)
            if let next = RoomListSections.nextUnread(after: selectedRoomId, in: order) { selectedRoomId = next }
        }
        #if os(macOS)
        .safeAreaInset(edge: .bottom, spacing: 0) { statusBanners }
        #endif
        .task(id: matrixService.userId()) {
            pendingLeaves.attach(to: matrixService) { [errorReporter] _, error in
                errorReporter.report(.roomLeaveFailed(error.readableDescription))
            }
        }
        .sheet(item: $contactPickerRoom) { room in
            ContactPickerSheet(room: room)
        }
        .sheet(item: $verificationItem) { item in
            VerificationSheet(viewModel: item.viewModel)
        }
        .alert("Leave Room", isPresented: $showLeaveConfirmation, presenting: roomToLeave) { room in
            Button("Cancel", role: .cancel) {}
            Button("Leave", role: .destructive, action: { leaveRoom(room) })
        } message: { room in
            Text("Are you sure you want to leave \"\(room.name)\"? You can undo this for 10 seconds. After that you'll need to be re-invited or rejoin manually.")
        }
        .alert(
            "Report Spam and Block",
            isPresented: Binding(get: { spamRoom != nil }, set: { if !$0 { spamRoom = nil } }),
            presenting: spamRoom
        ) { room in
            Button("Cancel", role: .cancel) {}
            Button("Report and Block", role: .destructive) { reportSpam(room) }
        } message: { room in
            Text(SpamReport.explanation(for: room))
        }
        .alert("Decline Invitation", isPresented: $showDeclineConfirmation, presenting: inviteToDecline) { invite in
            Button("Cancel", role: .cancel) {}
            Button("Decline", role: .destructive, action: { declineInvite(invite) })
        } message: { invite in
            Text("Decline the invitation to \"\(invite.name)\"? You'll need to be re-invited to join later.")
        }
    }

    /// Above the rows on iOS, where the search field has the bottom.
    private var statusBanners: some View {
        GlassEffectContainer {
            VStack(spacing: 0) { statusNotices }
        }
    }

    /// Invites, pinned rooms and the rest each have their own view: Xcode 26
    /// cannot type-check the whole list in time.
    @ViewBuilder
    private func invitesSection(_ invites: [RoomSummary]) -> some View {
        if !invites.isEmpty {
            Section {
                ForEach(invites) { invite in
                    InviteListRow(
                        room: invite,
                        onAccept: { await acceptInvite(invite) },
                        onDecline: { confirmDecline(invite) }
                    )
                    .tag(invite.id)
                    .contextMenu {
                        Button("Decline", systemImage: "xmark") { confirmDecline(invite) }
                        Button("Report Spam and Block", systemImage: "hand.raised", role: .destructive) {
                            spamRoom = invite
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Decline", systemImage: "xmark", role: .destructive) {
                            confirmDecline(invite)
                        }
                        Button("Accept", systemImage: "checkmark") {
                            Task { await acceptInvite(invite) }
                        }
                    }
                }
            } header: {
                Text("Invites")
            }
        }
    }

    @ViewBuilder
    private func pinnedSection(_ pinned: [RoomSummary], spaces: SpaceMarks) -> some View {
        if !pinned.isEmpty, pinnedStyle != .list {
            PinnedRooms(
                rooms: pinned, style: pinnedStyle, spaces: spaces, order: $pinnedOrder, selectedRoomId: $selectedRoomId,
                width: $pinnedWidth
            ) { room in
                Button("Unpin", systemImage: "pin.slash") { toggleFavourite(room) }
                contactMenuItems(room)
                Divider()
                roomFlagMenuItems(room)
                #if os(iOS)
                muteSwipeButton(room)
                #endif
                Button("Leave", systemImage: "door.right.hand.open", role: .destructive) { confirmLeave(room) }
            }
            .id(pinnedStyle.layoutID(count: pinned.count, width: pinnedWidth, mark: spaceMark,
                                      scale: AppearanceLayout.shared[.pinsSize], gap: AppearanceLayout.shared[.pinsGap]))
        } else if !pinned.isEmpty {
            Section {
                ForEach(pinned) { room in
                    RoomListRow(room: room, space: spaces.space(of: room))
                        .listRowSeparator(AppearanceLayout.shared[.listSeparators] ? .visible : .hidden)
                        .phoneRowInsets()
                        .tag(room.id)
                        .swipeActions(edge: .trailing) {
                                swipeTrailingButtons(room)
                        }
                        #if os(iOS)
                        .swipeActions(edge: .leading) { leadingSwipeButtons(room) }
                        #endif
                        .roomActionsPreview(room) {
                            Button(
                                isPinned(room) ? "Unpin" : "Pin",
                                systemImage: isPinned(room) ? "pin.slash" : "pin",
                                action: { toggleFavourite(room) }
                            )
                            contactMenuItems(room)
                            roomFlagMenuItems(room)
                            Divider()
                            Button("Leave", systemImage: "door.right.hand.open", role: .destructive, action: { confirmLeave(room) })
                        }
                }
            } header: {
                Text("Pinned")
            }
        }
    }

    private func extendRoomWindow(from visibleCount: Int, total: Int) {
        let next = min(total, visibleCount + RoomListSections.windowStep)
        guard next > rowLimit else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { rowLimit = next }
    }

    /// The rooms not pinned.
    private func roomsSection(rows: [RoomListSections.Row], total: Int, folded: [String: [RoomSummary]], spaces: SpaceMarks) -> some View {
        let prefetchID = rows.count < total ? rows.dropLast(24).last?.id : nil
        return Section {
            // One view for each element: with a number that varies, the
            // list makes every row to learn how many there are.
            ForEach(rows) { row in
                unpinnedRow(row, folded: row.isChild ? [] : folded[row.id] ?? [], space: spaces.space(of: row.room))
                    .onAppear {
                        if row.id == prefetchID { extendRoomWindow(from: rows.count, total: total) }
                    }
            }
            if rows.count < total {
                // Drawn as the list nears its end: the next rooms join it.
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                    .onAppear { extendRoomWindow(from: rows.count, total: total) }
            }
        }
        #if os(iOS)
        .listSectionSeparator(.hidden)
        #endif
    }

    @ViewBuilder
    private var statusNotices: some View {
        if errorReporter.needsSignIn {
            SessionExpiredNotice()
        } else {
            OfflineBanner()
            SessionVerificationBanner(verificationItem: $verificationItem)
        }
        LeaveUndoNotice(onUndo: undoLeave)
    }

    // MARK: - Public Rooms Directory

    private var roomDirectoryButton: some View {
        Menu {
            CreationMenuItems(actions: appActions)
        } label: {
            Label("New or Join", systemImage: "plus.bubble")
        }
        .menuOrder(.fixed)
        .help("New or Join")
    }

    // MARK: - Sort Menu

    @ViewBuilder
    private var sortAndFilterSections: some View {
        Section("Sort By") {
            ForEach(RoomSortOrder.allCases, id: \.self) { order in
                Toggle(isOn: Binding(
                    get: { sortOrder == order },
                    set: { isOn in
                        if isOn {
                            withAnimation(reduceMotion ? nil : .default) { sortOrder = order }
                        }
                    }
                )) {
                    Label(order.label, systemImage: order.icon)
                }
            }
        }

        Section("Order") {
            Toggle(isOn: Binding(
                get: { sortDirection == .ascending },
                set: { _ in withAnimation(reduceMotion ? nil : .default) { sortDirection = .ascending } }
            )) {
                Label("Ascending", systemImage: "arrow.up")
            }

            Toggle(isOn: Binding(
                get: { sortDirection == .descending },
                set: { _ in withAnimation(reduceMotion ? nil : .default) { sortDirection = .descending } }
            )) {
                Label("Descending", systemImage: "arrow.down")
            }
        }

        Section("Show") {
            ForEach(RoomTypeFilter.allCases, id: \.self) { filter in
                Toggle(isOn: Binding(
                    get: { typeFilter == filter },
                    set: { isOn in
                        if isOn {
                            withAnimation(reduceMotion ? nil : .default) { typeFilter = filter }
                        }
                    }
                )) {
                    Label(filter.label, systemImage: filter.icon)
                }
            }
        }
    }

    private var sortMenu: some View {
        Menu {
            Toggle("Unread Only", systemImage: "envelope.badge", isOn: $unreadOnly)
            if inlineFilters {
                sortAndFilterSections
            } else {
                Menu("Sort and Filter", systemImage: "arrow.up.arrow.down") { sortAndFilterSections }
            }

            Section {
                PinnedStylePicker()
                ListLayoutPresets().pickerStyle(.menu)
                SpaceMarkPicker().pickerStyle(.menu)
            }

            Section {
                Toggle(isOn: $showArchivedRooms.animation(reduceMotion ? nil : .default)) {
                    Label("Archived Rooms", systemImage: "archivebox")
                }
                Toggle(isOn: $showsHiddenRooms.animation(reduceMotion ? nil : .default)) {
                    Label("Hidden Conversations", systemImage: "eye.slash")
                }
            }
        } label: {
            Label("Sort and Filter", systemImage: "line.3.horizontal.decrease")
        }
        .menuIndicator(.hidden)
    }
}

// MARK: - Actions

extension RoomListView {
    /// What a swipe towards the leading edge offers. On the Mac that is
    /// hiding alone: a swipe there shows one tall button for each action,
    /// which a sidebar has no room for, and leaving is in the menu.
    @ViewBuilder
    private func swipeTrailingButtons(_ room: RoomSummary) -> some View {
        #if os(iOS)
        Button("Leave", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive, action: { confirmLeave(room) })
        muteSwipeButton(room)
        #endif
        let isHidden = HiddenRooms.shared.isHidden(room.id, account: matrixService.userId())
        Button(isHidden ? "Unhide" : "Hide", systemImage: isHidden ? "eye" : "eye.slash") {
            withAnimation(reduceMotion ? nil : .default) {
                HiddenRooms.shared.set(room.id, hidden: !isHidden, account: matrixService.userId())
                if !isHidden, selectedRoomId == room.id { selectedRoomId = nil }
            }
        }
        .tint(.gray)
    }

    /// Linking a conversation to a contact, or taking a contact off it.
    @ViewBuilder
    private func contactMenuItems(_ room: RoomSummary) -> some View {
        if let owner = matrixService.userId(), room.isOneToOne, let id = room.directUserId, id != owner {
            PersonPinButton(owner: owner, person: .init(id: id, name: room.name))
        }
        let ownServer = matrixService.ownServer
        if let person = ContactLinks.suggestion(for: room, ownServer: ownServer) {
            Button("Link to \(person.name)", systemImage: "person.crop.circle.badge.plus") {
                ContactLinks.link(room, to: person)
            }
        } else if ContactLinks.person(for: room, ownServer: ownServer) != nil {
            Button("Don't Show Contact", systemImage: "person.crop.circle.badge.minus") {
                ContactLinks.unlink(room)
            }
        }
        if ContactsDirectory.shared.enabled, ContactsDirectory.shared.isAuthorized, !room.isSpace {
            Button("Choose Contact\u{2026}", systemImage: "person.crop.circle") { contactPickerRoom = room }
        }
    }

    /// One conversation of the main section, with its actions.
    ///
    /// The list calls this for every conversation, shown or not, so it only
    /// puts views together: what they look up, they look up when drawn.
    private func unpinnedRow(_ row: RoomListSections.Row, folded: [RoomSummary], space: RoomSummary?) -> some View {
        let room = row.room
        return RoomListItem(room: room, foldedCount: folded.count, space: space, isChild: row.isChild) {
            withAnimation(reduceMotion ? nil : .default) {
                if expandedPeople.remove(room.id) == nil { expandedPeople.insert(room.id) }
            }
        } menu: {
            if !folded.isEmpty {
                Section("Other Conversations with This Person") {
                    ForEach(folded) { other in
                        Button(other.name) { selectedRoomId = other.id }
                    }
                }
            }
            Button(
                isPinned(room) ? "Unpin" : "Pin",
                systemImage: isPinned(room) ? "pin.slash" : "pin",
                action: { toggleFavourite(room) }
            )
            readMenuItem(room)
            Menu("Manage Conversation", systemImage: "slider.horizontal.3") {
                conversationManagementItems(room)
            }
            if room.isDirect || (!room.isSpace && ContactsDirectory.shared.enabled && ContactsDirectory.shared.isAuthorized) {
                Menu("Contact", systemImage: "person.crop.circle") {
                    contactMenuItems(room)
                }
            }
            Divider()
            Button("Report Spam and Block", systemImage: "hand.raised", role: .destructive) { spamRoom = room }
            Button("Leave", systemImage: "door.right.hand.open", role: .destructive, action: { confirmLeave(room) })
        }
        .phoneRowInsets()
        .swipeActions(edge: .trailing) { Deferred { swipeTrailingButtons(room) } }
        #if os(iOS)
        .swipeActions(edge: .leading) { Deferred { leadingSwipeButtons(room) } }
        #endif
    }

    /// Reports the conversation to the server's admins as spam, blocks the
    /// person behind it, and leaves it, or declines it if it is an invite.
    /// Each step is tried even when one before it fails: leaving matters most.
    private func reportSpam(_ shown: RoomSummary) {
        // As it is now: who sent an invite may have become known since the
        // alert was shown.
        let room = matrixService.rooms.first { $0.id == shown.id } ?? shown
        let wasSelected = selectedRoomId == room.id
        if wasSelected { selectedRoomId = nil }
        let person = SpamReport.person(in: room)
        Task {
            var reported = true
            do {
                try await matrixService.reportRoom(roomId: room.id, reason: SpamReport.reason)
            } catch {
                reported = false
            }
            if let person {
                do {
                    try await matrixService.ignoreUser(userId: person)
                } catch {
                    errorReporter.report(.reportFailed("Couldn’t block user: \(error.readableDescription)"))
                }
            }
            var left = true
            do {
                if room.isInvited {
                    try await matrixService.declineInvite(roomId: room.id)
                } else {
                    try await matrixService.leaveRoom(id: room.id)
                }
            } catch {
                left = false
                // As declining an invite reports it elsewhere in the list.
                errorReporter.report(.roomLeaveFailed(error.readableDescription))
                if wasSelected, selectedRoomId == nil { selectedRoomId = room.id }
            }
            if !reported {
                errorReporter.report(.reportFailed(left
                    ? String(localized: "The server did not take the report. You still left the conversation.")
                    : String(localized: "The server did not take the report.")))
            }
        }
    }

    private func confirmLeave(_ room: RoomSummary) {
        roomToLeave = room
        showLeaveConfirmation = true
    }

    /// Hidden now, left on the server once the time to undo is over.
    private func leaveRoom(_ room: RoomSummary) {
        guard let account = matrixService.userId() else { return }
        do {
            try pendingLeaves.leave(roomId: room.id, name: room.name, account: account)
            if selectedRoomId == room.id {
                selectionBeforeLeaving = room.id
                selectedRoomId = nil
            }
        } catch {
            errorReporter.report(.roomLeaveFailed(error.localizedDescription))
        }
    }

    private func undoLeave(_ roomId: String) {
        guard pendingLeaves.undo(roomId: roomId, account: matrixService.userId()) else { return }
        // Back to the conversation, unless another was opened.
        guard selectionBeforeLeaving == roomId else { return }
        if selectedRoomId == nil { selectedRoomId = roomId }
        selectionBeforeLeaving = nil
    }

    /// Async so callers can show progress for the whole operation. The row's
    /// Join button awaits this, so returning early would clear its spinner
    /// before the join finished.
    private func acceptInvite(_ invite: RoomSummary) async {
        let before = selectedRoomId
        do {
            try await matrixService.acceptInvite(roomId: invite.id)
            // Opens the room once the list has it, unless another was opened meanwhile.
            for _ in 0..<50 {
                guard selectedRoomId == before || selectedRoomId == invite.id else { return }
                if matrixService.rooms.contains(where: { $0.id == invite.id && $0.membership == .joined }) {
                    selectedRoomId = invite.id
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        } catch {
            errorReporter.report(.roomJoinFailed(error.readableDescription))
        }
    }

    #if os(iOS)
    // MARK: - Swipe Actions on iOS

    /// Read and pin, on the leading edge, as Messages and Mail have them.
    @ViewBuilder
    private func leadingSwipeButtons(_ room: RoomSummary) -> some View {
        if room.notificationCount > 0 || room.highlightCount > 0 || room.isMarkedUnread {
            Button("Read", systemImage: "envelope.open") {
                let sendReceipt = ConversationPreferences.publicReceipts(account: matrixService.userId(), room: room.id)
                markRead(room, sendReceipt)
            }
            .tint(.blue)
            .disabled(!matrixService.canSendReadMarkers)
        } else {
            Button("Unread", systemImage: "envelope.badge") { setMarkedUnread(room, true) }
                .tint(.blue)
        }
        Button(isPinned(room) ? "Unpin" : "Pin", systemImage: isPinned(room) ? "pin.slash" : "pin") {
            toggleFavourite(room)
        }
        .tint(.yellow)
    }

    /// Mute, beside Leave: the room keeps its messages and stops notifying.
    private func muteSwipeButton(_ room: RoomSummary) -> some View {
        Button(room.isMuted ? "Unmute" : "Mute", systemImage: room.isMuted ? "bell" : "bell.slash") {
            Task {
                do {
                    if room.isMuted {
                        try await matrixService.restoreDefaultRoomNotificationMode(roomId: room.id)
                    } else {
                        try await matrixService.setRoomNotificationMode(roomId: room.id, mode: .mute)
                    }
                } catch {
                    errorReporter.report(.notificationSettingsFailed(error.readableDescription))
                }
            }
        }
        .tint(.indigo)
    }
    #endif

    /// Mark unread or read, and low priority: the room tags and flags
    /// Messages-style clients offer beside Pin.
    @ViewBuilder
    private func roomFlagMenuItems(_ room: RoomSummary) -> some View {
        readMenuItem(room)
        conversationManagementItems(room)
    }

    @ViewBuilder
    private func readMenuItem(_ room: RoomSummary) -> some View {
        if room.isMarkedUnread || room.notificationCount > 0 || room.highlightCount > 0 {
            Button("Mark as Read", systemImage: "envelope.open") {
                let sendReceipt = ConversationPreferences.publicReceipts(account: matrixService.userId(), room: room.id)
                markRead(room, sendReceipt)
            }
            // Offline nothing can be marked read.
            .disabled(!matrixService.canSendReadMarkers)
        } else {
            Button("Mark as Unread", systemImage: "envelope.badge") { setMarkedUnread(room, true) }
        }
    }

    @ViewBuilder
    private func conversationManagementItems(_ room: RoomSummary) -> some View {
        Button("Copy Link", systemImage: "link") {
            PlatformActions.copy(RoomSummary.matrixToURL(
                alias: room.canonicalAlias, id: room.id, via: RoomSummary.server(ofUser: matrixService.userId())
            ).absoluteString)
        }
        let isHidden = HiddenRooms.shared.isHidden(room.id, account: matrixService.userId())
        Button(isHidden ? "Unhide Conversation" : "Hide Conversation", systemImage: isHidden ? "eye" : "eye.slash") {
            withAnimation(reduceMotion ? nil : .default) {
                HiddenRooms.shared.set(room.id, hidden: !isHidden, account: matrixService.userId())
                if !isHidden, selectedRoomId == room.id { selectedRoomId = nil }
            }
        }
        Button(
            room.isLowPriority ? "Remove from Low Priority" : "Low Priority",
            systemImage: room.isLowPriority ? "arrow.up.circle" : "arrow.down.circle"
        ) {
            Task {
                do {
                    try await matrixService.setLowPriority(roomId: room.id, isLowPriority: !room.isLowPriority)
                } catch {
                    errorReporter.report(.priorityUpdateFailed(error.localizedDescription))
                }
            }
        }
    }

    private func markRead(_ room: RoomSummary, _ sendReceipt: Bool) {
        Task {
            guard await matrixService.markAsReadSuccessfully(roomId: room.id, sendPublicReceipt: sendReceipt) else { return }
            DeliveredNotifications.remove(forRoom: room.id)
        }
    }

    private func setMarkedUnread(_ room: RoomSummary, _ value: Bool) {
        Task {
            do {
                try await matrixService.setMarkedUnread(roomId: room.id, isMarkedUnread: value)
            } catch {
                errorReporter.report(.unreadUpdateFailed(error.localizedDescription))
            }
        }
    }

    private struct PinDelivery: Equatable {
        let owner: String?
        let ready: Bool
        let changes: [String: Bool]
    }

    private var pinDelivery: PinDelivery {
        let owner = matrixService.userId()
        return PinDelivery(owner: owner, ready: matrixService.isNetworkConnected && matrixService.syncState != .offline && !errorReporter.needsSignIn,
                           changes: owner.map { ConversationPins.shared.changes($0) } ?? [:])
    }

    private func isPinned(_ room: RoomSummary) -> Bool {
        pinDelivery.changes[room.id] ?? room.isFavourite
    }

    private func toggleFavourite(_ room: RoomSummary) {
        ConversationPins.shared.toggle(room, service: matrixService)
        // A context menu can dismiss without ending the list's touch hold.
        // Apply the requested section change even during that hold.
        let query = roomListQuery
        let service = matrixService
        feed.follow(query) { query.snapshot(of: service, ordering: ordering, index: spaceIndex) }
        if let owner = pinDelivery.owner, pinDelivery.ready {
            ConversationPins.shared.flush(owner: owner, service: service) { errorReporter.report(.pinFailed($0)) }
        }
    }

    private func confirmDecline(_ invite: RoomSummary) {
        inviteToDecline = invite
        showDeclineConfirmation = true
    }

    private func declineInvite(_ invite: RoomSummary) {
        Task {
            do {
                try await matrixService.declineInvite(roomId: invite.id)
            } catch {
                errorReporter.report(.roomLeaveFailed(error.readableDescription))
            }
        }
    }
}

/// A row of the list with its menu. A view of its own, so that the menu is
/// made for the rows on screen alone.
private struct RoomListItem<Items: View>: View {
    let room: RoomSummary
    let foldedCount: Int
    let space: RoomSummary?
    let isChild: Bool
    let onToggleFolded: () -> Void
    @ViewBuilder let menu: () -> Items

    var body: some View {
        RoomListRow(room: room, foldedCount: foldedCount, onToggleFolded: onToggleFolded, space: space)
            .listRowSeparator(AppearanceLayout.shared[.listSeparators] ? .visible : .hidden)
            .padding(.leading, isChild ? 16 : 0)
            .roomActionsPreview(room, items: menu)
    }
}

/// Makes its content when it is drawn.
private struct Deferred<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

private extension View {
    @ViewBuilder
    func roomActionsPreview<Items: View>(_ room: RoomSummary, @ViewBuilder items: () -> Items) -> some View {
        #if os(iOS)
        contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: Radius.extraLarge, style: .continuous))
            .contextMenu(menuItems: items) {
                RoomActionsPreviewCard(room: room)
            }
        #else
        contextMenu(menuItems: items)
        #endif
    }

    /// The unread dot stands in the margin, as in Messages.
    @ViewBuilder
    func phoneRowInsets() -> some View {
        #if os(iOS)
        listRowInsets(EdgeInsets(top: 3, leading: 0, bottom: 3, trailing: 16))
            .listRowBackground(Color.clear)
        #else
        self
        #endif
    }
}

// MARK: - Filtering & Sorting

extension RoomListView {
    private static let perfSignposter = OSSignposter(
        subsystem: "us.myong.metrix.performance",
        category: "RoomList"
    )

    /// Moves the selection by `step` rows through the sidebar's current
    /// order, pinned rooms first, wrapping at either end.
    private func stepSelection(by step: Int, in ordered: [RoomSummary]) {
        guard !ordered.isEmpty else { return }
        let current = ordered.firstIndex { $0.id == selectedRoomId } ?? (step > 0 ? -1 : 0)
        let next = ((current + step) % ordered.count + ordered.count) % ordered.count
        selectedRoomId = ordered[next].id
    }

    /// The list sorts pinned rooms as any others; the layouts keep them in place.
    private func arrangePinned(_ rooms: [RoomSummary]) -> [RoomSummary] {
        pinnedStyle == .list ? rooms : pinnedOrder.arrange(rooms)
    }

    private var roomListQuery: RoomListQuery {
        RoomListQuery(hidden: HiddenRooms.shared.ids(account: matrixService.userId()), showsHidden: showsHiddenRooms,
                      space: selectedSpaceId, unreadOnly: unreadOnly, type: typeFilter, archived: showArchivedRooms,
                      order: sortOrder, direction: sortDirection, ownServer: matrixService.ownServer,
                      combined: CombinedSpaces.shared.spaces(in: selectedSpaceId), pinChanges: pinDelivery.changes)
    }
}

/// Build the parent lookup once per room list. Switching between Spaces
/// should only examine the selected rooms. Invites are global, and their
/// order is independent of the joined conversations.
@MainActor @Observable
final class RoomSpaceIndex {
    @ObservationIgnored private weak var owner: (any MatrixServiceProtocol)?
    @ObservationIgnored private var groups = [String: [RoomSummary]]()
    @ObservationIgnored private var invites = [RoomSummary]()
    @ObservationIgnored private var dirty = OSAllocatedUnfairLock(initialState: true)
    private var revision = 0

    func rooms(in space: String, service: any MatrixServiceProtocol) -> [RoomSummary] {
        _ = revision
        if owner !== service || dirty.withLock({ $0 }) {
            owner = service
            let flag = OSAllocatedUnfairLock(initialState: false)
            dirty = flag
            groups.removeAll(keepingCapacity: true)
            invites.removeAll(keepingCapacity: true)
            withObservationTracking {
                for room in service.rooms {
                    if room.isInvited {
                        invites.append(room)
                    } else {
                        for parent in room.parentSpaceIds {
                            groups[parent, default: []].append(room)
                        }
                    }
                }
            } onChange: { [weak self] in
                // Observation fires before mutation. Mark stale immediately
                // for a same-turn query, and notify the paced feed afterwards.
                flag.withLock { $0 = true }
                Task { @MainActor [weak self] in
                    guard let self, dirty.withLock({ $0 }) else { return }
                    groups.removeAll()
                    invites.removeAll()
                    revision &+= 1
                }
            }
        }
        let members = groups[space] ?? []
        return invites.isEmpty ? members : invites + members
    }
}

/// What the list is asked to show.
struct RoomListQuery: Equatable {
    var hidden: Set<String>
    var showsHidden: Bool
    var space: String?
    var unreadOnly: Bool
    var type: RoomTypeFilter
    var archived: Bool
    var order: RoomSortOrder
    var direction: RoomSortDirection
    var ownServer: String?
    /// The spaces shown together, when ``space`` is their selection.
    var combined: Set<String> = []
    var pinChanges: [String: Bool] = [:]

    func snapshot(of service: any MatrixServiceProtocol, ordering: RoomListOrdering.Cache? = nil,
                  index: RoomSpaceIndex? = nil) -> RoomListSnapshot {
        let isCombined = CombinedSpaces.isCombined(space)
        let rooms: [RoomSummary]
        if let space, !isCombined, let index, service.rooms.count > RoomFeedPace.largeList {
            rooms = index.rooms(in: space, service: service)
        } else {
            rooms = service.rooms
        }
        let sections = RoomListSections(rooms, hidden: hidden, showsHidden: showsHidden,
                                        space: isCombined ? nil : space, within: isCombined ? combined : nil,
                                        unreadOnly: unreadOnly, type: type, archived: archived,
                                        order: order, direction: direction, ordering: ordering, pinChanges: pinChanges)
        // Combined, one person's conversations are one row: the others open with it.
        let (unpinned, folded) = isCombined
            ? (CombinedSpaces.group(sections.regular, ownServer: ownServer).shown, [:])
            : ContactGrouping.group(sections.regular, ownServer: ownServer)
        return RoomListSnapshot(sections: sections, unpinned: unpinned, folded: folded)
    }
}

/// The list's rooms in order, sorted into its sections.
struct RoomListSnapshot {
    let sections: RoomListSections
    let unpinned: [RoomSummary]
    let folded: [String: [RoomSummary]]

    /// The same rooms in the same places. Rows show their rooms' own changes.
    static func sameOrder(_ old: RoomListSnapshot, _ new: RoomListSnapshot) -> Bool {
        func same(_ lhs: [RoomSummary], _ rhs: [RoomSummary]) -> Bool {
            lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0 === $1 }
        }
        return same(old.sections.invites, new.sections.invites)
            && same(old.sections.pinned, new.sections.pinned)
            && same(old.unpinned, new.unpinned)
            && old.folded.count == new.folded.count
            && old.folded.allSatisfy { id, rooms in
                new.folded[id].map { same(rooms, $0) } ?? false
            }
    }
}

struct RoomFeedKey: Equatable {
    let service: ObjectIdentifier
    let query: RoomListQuery
    let isLarge: Bool
}

/// Why the list keeps its places for now.
@MainActor
final class RoomListHolds {
    var isScrolling = false
    private(set) var isTouched = false
    private var letGo: Task<Void, Never>?
    private var settle: Task<Void, Never>?

    var isHeld: Bool { isScrolling || isTouched }

    func scroll(_ active: Bool, changed: @escaping @MainActor () -> Void) {
        settle?.cancel()
        if active {
            isScrolling = true
            changed()
        } else if isScrolling {
            // Let the final deceleration and edge bounce finish before
            // publishing the next ordering snapshot.
            settle = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                guard let self else { return }
                self.isScrolling = false
                changed()
            }
        }
    }

    /// - Parameter changed: Called once it holds, and once it lets go: a
    ///   moment after the finger lifts, when the tap has been taken.
    func touch(_ down: Bool, changed: @escaping @MainActor () -> Void) {
        letGo?.cancel()
        if down {
            isTouched = true
            changed()
        } else {
            letGo = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                self?.isTouched = false
                changed()
            }
        }
    }

    func release() {
        letGo?.cancel()
        settle?.cancel()
        isScrolling = false
        isTouched = false
    }
}

enum RoomFeedPace {
    /// Rooms beyond which the list is ordered by a ``RoomFeed``.
    static let largeList = 300
    static let interval: Duration = .milliseconds(250)
    /// For a shorter list. After a quiet moment a change shows at once; while
    /// many come together the rows rest this long between moves, since one
    /// that moves as it is tapped does not open.
    static let burst: Duration = .milliseconds(500)

    /// How often a list of `rooms` is ordered again: a quarter of a second up
    /// to a few hundred rooms, then more slowly, up to a second. Each row shows
    /// its own room's changes as they come; only places wait.
    static func interval(rooms: Int) -> Duration {
        rooms <= largeList ? interval : .milliseconds(min(1_000, max(250, rooms / 2)))
    }
}

/// What a long list shows, worked out from the account at most a few times a
/// second. Ordering thousands of rooms, and comparing the list made of them,
/// costs tens of milliseconds, and a busy account changes its rooms many times
/// a second. Worked out here rather than in a view's body, the view follows
/// only the result, not every room read for it. A short list waits
/// only while changes come in a burst. Notifications do not go
/// through here.
@Observable
final class RoomFeed<Query: Equatable, Value> {
    private(set) var value: Value?
    private var query: Query?
    @ObservationIgnored private var make: (() -> Value)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var madeAt: ContinuousClock.Instant?
    @ObservationIgnored private var isPending = false
    /// Whether changes wait, as while the list scrolls, and whether one came.
    @ObservationIgnored private var isHeld = false
    @ObservationIgnored private var missed = false
    /// The least time between two values.
    @ObservationIgnored var interval: Duration = RoomFeedPace.interval
    @ObservationIgnored private let isSame: (@MainActor (Value, Value) -> Bool)?

    /// - Parameter isSame: Whether a new value changes nothing that a view of
    ///   the old one shows by itself.
    init(isSame: (@MainActor (Value, Value) -> Bool)? = nil) {
        self.isSame = isSame
    }

    /// The value, if it was made for this query.
    func value(for query: Query) -> Value? {
        self.query == query ? value : nil
    }

    /// Makes the value for `query` now, and again after what it read changes.
    /// - Returns: This following's token, for ``stop(following:)``.
    @discardableResult
    func follow(_ query: Query, make: @escaping () -> Value) -> Int {
        generation &+= 1
        self.query = query
        self.make = make
        isPending = false
        missed = false
        // The first value comes now even while held: only changes wait.
        update(generation, held: false)
        return generation
    }

    /// Stops the following `token` names only: one started since goes on.
    func stop(following token: Int) {
        if generation == token { stop() }
    }

    /// Holds changes back while `held`, as while the list moves under a
    /// finger, and makes the value they missed once let go.
    func hold(_ held: Bool) {
        guard held != isHeld else { return }
        isHeld = held
        guard !held, missed else { return }
        missed = false
        changed(generation)
    }

    func stop() {
        generation &+= 1
        make = nil
        query = nil
        if value != nil { value = nil }
    }

    private func update(_ current: Int, held: Bool? = nil) {
        guard current == generation, let make else { return }
        isPending = false
        guard !(held ?? isHeld) else {
            missed = true
            return
        }
        #if os(macOS)
        // A table tracks a click in an event loop of its own, where this can
        // run too: rows moved from under it then have crashed AppKit.
        if held == nil, NSEvent.pressedMouseButtons != 0 {
            guard !isPending else { return }
            isPending = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                self?.update(current)
            }
            return
        }
        #endif
        let new = withObservationTracking(make) { [weak self] in
            Task { @MainActor in self?.changed(current) }
        }
        madeAt = .now
        // Each room's row follows the room itself: only a new order is news
        // to the list.
        if let value, let same = isSame, same(value, new) { return }
        value = new
    }

    private func changed(_ current: Int) {
        guard current == generation, !isPending else { return }
        let interval = interval
        let waited = madeAt.map { ContinuousClock.now - $0 } ?? interval
        guard waited < interval else { return update(current) }
        isPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: interval - waited)
            self?.update(current)
        }
    }
}

/// Whether rows glide to their new places. While many conversations are busy
/// each move would start over the last, with rows lying over one another, and in
/// a long list most of them happen out of sight.
final class ReorderPace {
    private var order: [String] = []
    private var changedAt: ContinuousClock.Instant?
    private var isAnimated = true

    func animates(_ new: [String], at now: ContinuousClock.Instant = .now) -> Bool {
        guard new != order else { return isAnimated }
        // A new Space or a search replaces the list. Only animate an actual
        // reorder, and leave enough quiet time for its animation to settle.
        isAnimated = new.count <= 300 && (changedAt.map { now - $0 > .milliseconds(650) } ?? true)
            && (order.isEmpty || (order.count == new.count && Set(order) == Set(new)))
        order = new
        changedAt = now
        return isAnimated
    }
}

struct RoomListSections {
    private(set) var invites: [RoomSummary] = []
    private(set) var pinned: [RoomSummary] = []
    private(set) var regular: [RoomSummary] = []

    init(_ rooms: [RoomSummary], hidden: Set<String>, showsHidden: Bool, space: String?, within: Set<String>? = nil, unreadOnly: Bool,
         type: RoomTypeFilter, archived: Bool, order: RoomSortOrder, direction: RoomSortDirection,
         ordering: RoomListOrdering.Cache? = nil, pinChanges: [String: Bool] = [:]) {
        var joined: [RoomSummary] = []
        // A Space usually holds a small fraction of the account. Avoid a
        // full-size buffer and unrelated room observations on each switch.
        if space == nil, within == nil { joined.reserveCapacity(rooms.count) }
        for room in rooms {
            switch room.membership {
            case .invited:
                if !showsHidden { invites.append(room) }
                continue
            case .joined: break
            case .left, .banned: continue
            }
            if let space, !room.parentSpaceIds.contains(space) { continue }
            if let within, room.parentSpaceIds.isDisjoint(with: within) { continue }
            guard !room.isSpace else { continue }
            if (showsHidden || !hidden.isEmpty), hidden.contains(room.id) != showsHidden { continue }
            if unreadOnly && !Self.unread(room) { continue }
            if type != .all, room.isDirect != (type == .directMessages) { continue }
            if !archived && room.successorRoomId != nil { continue }
            joined.append(room)
        }
        var low: [RoomSummary] = []
        regular.reserveCapacity(joined.count)
        let sorted = ordering?.ordered(joined, by: order, direction: direction)
            ?? RoomListOrdering.ordered(joined, by: order, direction: direction)
        for room in sorted {
            if pinChanges[room.id] ?? room.isFavourite { pinned.append(room) }
            else if room.isLowPriority { low.append(room) }
            else { regular.append(room) }
        }
        regular.append(contentsOf: low)
    }

    private static func unread(_ room: RoomSummary) -> Bool {
        room.isMarkedUnread || room.notificationCount > 0 || room.highlightCount > 0
    }

    static func visibleChildren(of id: String, folded: [String: [RoomSummary]], expanded: Set<String>,
                                selection: String?) -> [RoomSummary]? {
        guard let others = folded[id],
              expanded.contains(id) || others.contains(where: { unread($0) || $0.id == selection }) else { return nil }
        return others
    }

    /// One line of the main section.
    struct Row: Identifiable {
        let room: RoomSummary
        /// One of the others with the person of the row above it.
        let isChild: Bool
        var id: String { room.id }
    }

    /// The others with a person are shown on request, and always while one of
    /// them is unread or open, so nothing new hides behind the first.
    static func rows(_ shown: [RoomSummary], folded: [String: [RoomSummary]], expanded: Set<String>,
                     selection: String?) -> [Row] {
        guard !folded.isEmpty else { return shown.map { Row(room: $0, isChild: false) } }
        return shown.flatMap { room in
            [Row(room: room, isChild: false)]
                + (visibleChildren(of: room.id, folded: folded, expanded: expanded, selection: selection) ?? [])
                .map { Row(room: $0, isChild: true) }
        }
    }

    static let windowStep = 200

    /// Without folded conversations the count is known before constructing
    /// any rows. Map only the part of the list SwiftUI will receive.
    static func visibleRows(_ shown: [RoomSummary], folded: [String: [RoomSummary]],
                            expanded: Set<String>, selection: String?, limit: Int) -> ([Row], Int) {
        if folded.isEmpty {
            let reach = selection.flatMap { id in shown.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
            return (shown.prefix(max(limit, reach)).map { Row(room: $0, isChild: false) }, shown.count)
        }
        // Count expanded groups without allocating rows for the entire list.
        // A selection beyond the window still needs the prefix up to that child.
        var total = 0
        var reach = 0
        for room in shown {
            total += 1
            if let selection, room.id == selection { reach = total }
            guard let children = visibleChildren(of: room.id, folded: folded, expanded: expanded,
                                                  selection: selection) else { continue }
            if let selection, let index = children.firstIndex(where: { $0.id == selection }) {
                reach = total + index + 1
            }
            total += children.count
        }
        let count = min(total, max(limit, reach))
        var result: [Row] = []
        result.reserveCapacity(count)
        for room in shown {
            guard result.count < count else { break }
            result.append(Row(room: room, isChild: false))
            guard let children = visibleChildren(of: room.id, folded: folded, expanded: expanded,
                                                  selection: selection) else { continue }
            for child in children.prefix(count - result.count) {
                result.append(Row(room: child, isChild: true))
            }
        }
        return (result, total)
    }

    /// The first rows of a long list, and as many more as reach the open room.
    /// Each change to the list costs SwiftUI time for every row it holds,
    /// made or not; the rest are added as the list is scrolled.
    static func window(_ rows: [Row], limit: Int, selection: String?) -> [Row] {
        guard rows.count > limit else { return rows }
        let reach = selection.flatMap { id in rows.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
        return Array(rows.prefix(max(limit, reach)))
    }

    static func navigationOrder(pinned: [RoomSummary], shown: [RoomSummary], folded: [String: [RoomSummary]],
                                expanded: Set<String>, selection: String?) -> [RoomSummary] {
        pinned + rows(shown, folded: folded, expanded: expanded, selection: selection).map(\.room)
    }

    /// The first conversation below the open one with something unread,
    /// carrying on from the top.
    static func nextUnread(after selection: String?, in ordered: [RoomSummary]) -> String? {
        let start = selection.flatMap { id in ordered.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
        return (ordered[start...] + ordered[..<start]).first {
            $0.id != selection && ($0.isMarkedUnread || $0.notificationCount > 0 || $0.highlightCount > 0)
        }?.id
    }
}

enum RoomListOrdering {
    /// A value key keeps observation and string comparisons out of date sorting.
    /// SDK position is the final tie breaker, including undated rooms.
    private struct Key: Equatable {
        let identity: ObjectIdentifier
        let position: Int
        let bucket: Int
        let timestamp: Date?
        let name: String?

        init(_ room: RoomSummary, position: Int, order: RoomSortOrder) {
            identity = ObjectIdentifier(room)
            self.position = position
            let value = room.listOrder
            bucket = value.muted ? 2 : (order == .lastMessage && value.timestamp != nil ? 0 : 1)
            timestamp = bucket == 0 ? value.timestamp : nil
            name = bucket == 2 || order == .name ? room.name : nil
        }

        func precedes(_ other: Key, ascending: Bool) -> Bool {
            if bucket != other.bucket { return bucket < other.bucket }
            if let timestamp, let rhs = other.timestamp, timestamp != rhs {
                return ascending ? timestamp < rhs : timestamp > rhs
            }
            if let name, let rhs = other.name {
                let comparison = name.localizedCaseInsensitiveCompare(rhs)
                if comparison != .orderedSame {
                    return comparison == (ascending ? .orderedAscending : .orderedDescending)
                }
            }
            return position < other.position
        }
    }

    /// Owned by the view, rather than global: accounts and queries cannot share state.
    /// Membership/SDK-order changes and broad updates use a full value-key sort.
    final class Cache {
        private var keys: [Key] = []
        private var indices: [Int] = []
        private var previousOrder: RoomSortOrder?
        private var previousDirection: RoomSortDirection?

        func ordered(_ rooms: [RoomSummary], by order: RoomSortOrder,
                     direction: RoomSortDirection) -> [RoomSummary] {
            let next = rooms.enumerated().map { Key($0.element, position: $0.offset, order: order) }
            let compatible = previousOrder == order && previousDirection == direction
                && keys.count == next.count
                && zip(keys, next).allSatisfy { $0.identity == $1.identity }
            let changed = compatible ? next.indices.filter { next[$0] != keys[$0] } : []
            let ascending = direction == .ascending
            if !keys.isEmpty, next.count > keys.count, previousOrder == order,
               previousDirection == direction, next.prefix(keys.count).elementsEqual(keys) {
                // The SDK appended another page. Binary-search only the new
                // keys, copying runs of the sorted prefix without comparing them.
                let page = (keys.count..<next.count).sorted { next[$0].precedes(next[$1], ascending: ascending) }
                var merged: [Int] = []
                merged.reserveCapacity(next.count)
                var start = 0
                for index in page {
                    var lower = start
                    var upper = indices.count
                    while lower < upper {
                        let middle = (lower + upper) / 2
                        if next[indices[middle]].precedes(next[index], ascending: ascending) {
                            lower = middle + 1
                        } else {
                            upper = middle
                        }
                    }
                    merged.append(contentsOf: indices[start..<lower])
                    merged.append(index)
                    start = lower
                }
                merged.append(contentsOf: indices[start...])
                indices = merged
            } else if compatible && changed.count <= max(8, rooms.count / 32) {
                if !changed.isEmpty {
                    let moved = Set(changed)
                    indices.removeAll { moved.contains($0) }
                    for index in changed {
                        var lower = 0
                        var upper = indices.count
                        while lower < upper {
                            let middle = (lower + upper) / 2
                            if next[indices[middle]].precedes(next[index], ascending: ascending) {
                                lower = middle + 1
                            } else {
                                upper = middle
                            }
                        }
                        indices.insert(index, at: lower)
                    }
                }
            } else {
                indices = next.indices.sorted { next[$0].precedes(next[$1], ascending: ascending) }
            }
            keys = next
            previousOrder = order
            previousDirection = direction
            return indices.map { rooms[$0] }
        }
    }

    static func ordered(_ rooms: [RoomSummary], by order: RoomSortOrder, direction: RoomSortDirection) -> [RoomSummary] {
        guard rooms.count > 1 else { return rooms }
        let ascending = direction == .ascending
        let byName = order == .name
        var dated: [(index: Int, time: Date)] = []
        var remaining: [RoomSummary] = []
        var muted: [RoomSummary] = []
        if !byName { dated.reserveCapacity(rooms.count) }
        for (index, room) in rooms.enumerated() {
            let key = room.listOrder
            if key.muted {
                muted.append(room)
            } else if !byName, let time = key.timestamp {
                dated.append((index, time))
            } else {
                remaining.append(room)
            }
        }
        // Sort only the compact date/index pairs. Ties retain SDK order.
        dated.sort { ascending ? $0.time < $1.time : $0.time > $1.time }
        let desired: ComparisonResult = ascending ? .orderedAscending : .orderedDescending
        if byName { remaining.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == desired } }
        muted.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == desired }
        var result = dated.map { rooms[$0.index] }
        result.append(contentsOf: remaining)
        result.append(contentsOf: muted)
        return result
    }
}

// MARK: - Previews

#Preview("Room Rows") {
    @Previewable @State var sel: String?
    @Previewable @State var space: String?
    RoomListView(
        selectedRoomId: $sel,
        selectedSpaceId: $space
    )
    .environment(\.matrixService, PreviewMatrixService())
    .environment(AppActions())
    .frame(width: 300, height: 400)
}

#Preview("Empty State") {
    RoomListView(
        selectedRoomId: .constant(nil),
        selectedSpaceId: .constant(nil)
    )
    .environment(AppActions())
    .frame(width: 300, height: 400)
}

/// What reporting a conversation as spam does, and to whom.
enum SpamReport {
    /// For the server's admins, in the words they read: not localized.
    static let reason = "Spam"

    /// The person to block: the one who sent the invite, or the other person
    /// in a conversation of two. In a group, nobody: one member's spam is
    /// reported in the message's own menu.
    static func person(in room: RoomSummary) -> String? {
        room.isInvited ? room.inviterUserId : (room.isOneToOne ? room.directUserId : nil)
    }

    static func explanation(for room: RoomSummary) -> String {
        let leaving = room.isInvited
            ? String(localized: "the invitation is declined")
            : String(localized: "you leave the conversation")
        guard let person = person(in: room) else {
            return String(localized: "\(room.name) is reported to your server's admins as spam, and \(leaving).")
        }
        // By name where it is known; the ID tells two of one name apart.
        let name = room.isInvited ? room.inviterName : room.name
        let who = name.map { $0 == person ? person : "\($0) (\(person))" } ?? person
        return String(localized: "\(room.name) is reported to your server's admins as spam, \(who) is blocked so you no longer see their messages or invites, and \(leaving).")
    }
}

/// Observe only the rows on screen. The list itself never depends on these
/// changes, so scrolling does not rebuild or re-sort the room list.
@Observable @MainActor
final class VisibleConversations {
    var scrolling = false
    var order: [String] = []
    private var visible: [UUID: String] = [:]

    func update(_ token: UUID, roomID: String?) {
        if visible[token] != roomID { visible[token] = roomID }
    }

    var visibleSet: Set<String> {
        scrolling ? [] : Set(visible.values)
    }

    var candidates: [String] {
        let ids = visibleSet
        guard !ids.isEmpty else { return [] }
        return order.filter(ids.contains) + ids.subtracting(order).sorted()
    }
}

extension EnvironmentValues {
    @Entry var visibleConversations: VisibleConversations?
}

struct ConversationVisibility: ViewModifier {
    let room: RoomSummary
    @Environment(\.visibleConversations) private var rooms
    @State private var token = UUID()

    func body(content: Content) -> some View {
        if let rooms {
            content
                .onScrollVisibilityChange(threshold: 0.2) { visible in
                    rooms.update(token, roomID: visible && room.membership == .joined && !room.isSpace ? room.id : nil)
                }
                .onDisappear { rooms.update(token, roomID: nil) }
        } else {
            content
        }
    }
}

/// Lives above the split view so a compact navigation push or a hidden
/// sidebar doesn't cancel preparation of recent conversations.
struct ConversationPreloading: ViewModifier {
    let activeRoomId: String?
    @State private var rooms = VisibleConversations()
    @AppStorage(ConversationPreloadRule.key) private var rule = ConversationPreloadRule.standard

    func body(content: Content) -> some View {
        content
            .environment(\.visibleConversations, rule.usesVisibleRooms ? rooms : nil)
            .background {
                ConversationPreparation(rooms: rooms, activeRoomId: activeRoomId, rule: rule)
            }
    }
}

private struct ConversationPreparation: View {
    private struct PreparationKey: Equatable {
        let account: String?
        let active: String?
        let ids: [String]
        let enabled: Bool
    }

    let rooms: VisibleConversations
    let activeRoomId: String?
    let rule: ConversationPreloadRule
    @Environment(\.scenePhase) private var scene
    @Environment(\.matrixService) private var service
    @Environment(\.errorReporter) private var errors
    @AppStorage(ConversationPreloadRule.countKey) private var count = ConversationPreloadRule.defaultCount

    private var plan: PreparationKey {
        let account = service.userId()
        guard rule != .off, scene == .active, let account, service.authState == .loggedIn(userId: account),
              !errors.needsSignIn, service.isNetworkConnected, SystemConditions.shared.now.mayPrefetch,
              let matrix = service as? MatrixService else {
            return PreparationKey(account: account, active: activeRoomId, ids: [], enabled: false)
        }
        let prior = RecentRooms.ids(account: account)
        let visible = rule.usesVisibleRooms ? rooms.candidates : []
        // Look up only the short candidate list. Avoid scanning the full
        // account's rooms on every scroll, preview or receipt update.
        let valid = Set((prior + visible).filter { id in
            guard let room = matrix.publishedRoom(id) else { return false }
            return room.membership == .joined && !room.isSpace
        })
        let ids = ConversationPrefetchPlanner.candidates(
            visibleInOrder: visible, priorRooms: prior, validRooms: valid,
            activeRoomId: activeRoomId, limit: count, rule: rule
        )
        return PreparationKey(account: account, active: activeRoomId, ids: ids, enabled: true)
    }

    var body: some View {
        let key = plan
        let preserving: Set<String> = activeRoomId.map { [$0] } ?? []
        Color.clear.allowsHitTesting(false)
            .background {
                if key.enabled, let matrix = service as? MatrixService {
                    ForEach(key.ids, id: \.self) { id in
                        if let model = matrix.cachedTimelineViewModel(roomId: id) {
                            PreparedConversationRows(roomId: id, model: model)
                                .id(ObjectIdentifier(model))
                        }
                    }
                }
            }
            .task(id: key, priority: .utility) {
                guard !Task.isCancelled else { return }
                guard key.enabled else {
                    service.cancelPrewarming(preserving: preserving)
                    return
                }
                if !key.ids.isEmpty {
                    do { try await Task.sleep(for: .milliseconds(350)) }
                    catch { return }
                }
                guard !Task.isCancelled, scene == .active, service.userId() == key.account else { return }
                await service.prewarmTimelines(roomIds: key.ids, preserving: preserving)
            }
            .onDisappear { service.cancelPrewarming(preserving: preserving) }
    }
}

/// Only immutable message data is grouped. No composer, receipts, media
/// views or scroll-position handlers run for a speculative conversation.
private struct PreparedConversationRows: View {
    let roomId: String
    let model: any TimelineViewModelProtocol
    @AppStorage("behavior.showMembershipEvents") private var membership = true
    @AppStorage("behavior.showStateEvents") private var state = true
    @AppStorage(ReaderFilter.bridgeKey) private var hideBridges = true
    @AppStorage(ReaderFilter.customKey) private var hiddenReaders = ""
    @AppStorage(TimeHeaderSpacing.key) private var timeHeaders = TimeHeaderSpacing.standard

    var body: some View {
        let overrides = RoomBehaviorStore.shared.overrides(for: roomId)
        let key = TimelineRowCache.Key(
            version: model.messagesVersion, reachedStart: model.hasReachedStart,
            membership: overrides.showMembershipEvents ?? membership, state: overrides.showStateEvents ?? state,
            readerFilter: ReaderFilter(hideBridges: hideBridges, custom: hiddenReaders), timeHeaders: timeHeaders
        )
        Color.clear.task(id: key, priority: .utility) {
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { return }
            guard !Task.isCancelled, model.timelineFocus == .live, !model.messages.isEmpty,
                  model.messagesVersion == key.version, SystemConditions.shared.now.mayPrefetch else { return }
            await TimelineRowCache.shared(for: model).preload(key, messages: model.messages) {
                model.messagesVersion == key.version && model.hasReachedStart == key.reachedStart
            }
        }
    }
}
