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

import os
import RelayInterface
import SwiftUI

/// The sidebar list of joined rooms with unread indicators, search filtering, and swipe-to-leave.
///
/// Pending invite rows appear at the top of the list, above joined rooms.
struct RoomListView: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @Environment(AppActions.self) private var appActions
    @Binding var selectedRoomId: String?
    @Binding var selectedSpaceId: String?
    /// The people whose other conversations are shown under their row.
    @State private var expandedPeople: Set<String> = []
    @AppStorage("roomSortOrder") private var sortOrder: RoomSortOrder = .lastMessage
    @AppStorage("roomSortDirection") private var sortDirection: RoomSortDirection = .descending
    @AppStorage("roomTypeFilter") private var typeFilter: RoomTypeFilter = .all
    @AppStorage("showArchivedRooms") private var showArchivedRooms = false
    /// Lists the hidden conversations in place of the others. Not kept:
    /// the list opens on what is not hidden.
    @State private var showsHiddenRooms = false
    /// The conversation a contact is being chosen for.
    @State private var contactPickerRoom: RoomSummary?
    @AppStorage(PinnedStyle.storageKey) private var pinnedStyle: PinnedStyle = .messages
    @AppStorage(PinnedOrder.storageKey) private var pinnedOrder = PinnedOrder()
    @State private var roomToLeave: RoomSummary?
    @State private var showLeaveConfirmation = false
    @State private var verificationItem: VerificationItem?
    @State private var inviteToDecline: RoomSummary?
    @State private var showDeclineConfirmation = false
    #if os(iOS)
    @State private var hasShownRooms = false
    #endif

    /// How the rows move as rooms come, go and change places.
    private var listAnimation: Animation? {
        #if os(iOS)
        hasShownRooms ? .default : nil
        #else
        .default
        #endif
    }

    var body: some View {
        // Compute filtered results once per body evaluation to avoid
        // redundant filter + O(n log n) sort passes. Previously each
        // access to pinnedRooms / unpinnedRooms recomputed filteredRooms.
        let invites = pendingInvites
        let filtered = filteredRooms
        let pinned = arrangePinned(filtered.filter(\.isFavourite))
        // Low-priority rooms keep their order among themselves, after the rest.
        // Conversations with one person from Contacts share a row.
        let (unpinned, folded) = ContactGrouping.group(
            filtered.filter { !$0.isFavourite && !$0.isLowPriority }
                + filtered.filter { !$0.isFavourite && $0.isLowPriority },
            ownServer: matrixService.ownServer
        )

        List(selection: $selectedRoomId) {
            #if os(iOS)
            statusBanners
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
            #endif
            if !invites.isEmpty {
                Section {
                    ForEach(invites) { invite in
                        InviteListRow(
                            room: invite,
                            onAccept: { await acceptInvite(invite) },
                            onDecline: { confirmDecline(invite) }
                        )
                        .tag(invite.id)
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

            if !pinned.isEmpty, pinnedStyle != .list {
                PinnedRooms(
                    rooms: pinned, style: pinnedStyle, order: $pinnedOrder, selectedRoomId: $selectedRoomId
                ) { room in
                    Button("Unpin", systemImage: "pin.slash") { toggleFavourite(room) }
                    Divider()
                    roomFlagMenuItems(room)
                    #if os(iOS)
                    muteSwipeButton(room)
                    #endif
                    Button("Leave", systemImage: "door.right.hand.open", role: .destructive) { confirmLeave(room) }
                }
            } else if !pinned.isEmpty {
                Section {
                    ForEach(pinned) { room in
                        RoomListRow(room: room)
                            .phoneRowInsets()
                            .tag(room.id)
                            .swipeActions(edge: .trailing) {
                                    swipeTrailingButtons(room)
                            }
                            #if os(iOS)
                            .swipeActions(edge: .leading) { leadingSwipeButtons(room) }
                            #endif
                            .contextMenu {
                                Button(
                                    room.isFavourite ? "Unpin" : "Pin",
                                    systemImage: room.isFavourite ? "pin.slash" : "pin",
                                    action: { toggleFavourite(room) }
                                )
                                roomFlagMenuItems(room)
                                Divider()
                                Button("Leave", systemImage: "door.right.hand.open", role: .destructive, action: { confirmLeave(room) })
                            }
                    }
                } header: {
                    Text("Pinned")
                }
            }

            Section {
                ForEach(unpinned) { room in
                    unpinnedRow(room, folded: folded)
                    // The others with this person: shown on request, and
                    // always while one of them is unread or open, so nothing
                    // new hides behind the first.
                    if let others = folded[room.id],
                       expandedPeople.contains(room.id)
                        || others.contains(where: { $0.notificationCount > 0 || $0.isMarkedUnread || $0.id == selectedRoomId }) {
                        ForEach(others) { other in
                            unpinnedRow(other, folded: [:])
                                .padding(.leading, 16)
                        }
                    }
                }
            } header: {
                if !invites.isEmpty || !pinned.isEmpty {
                    Text("Rooms")
                }
            }
        }
        #if os(iOS)
        .listStyle(.plain)
        #endif
        .animation(listAnimation, value: pinned.map(\.id))
        .animation(listAnimation, value: unpinned.map(\.id))
        #if os(iOS)
        // The rooms the list opens with appear in place; only the changes
        // that follow move.
        .onChange(of: filtered.isEmpty, initial: true) { _, isEmpty in
            if !isEmpty { hasShownRooms = true }
        }
        #endif
        .animation(.default, value: invites.map(\.id))
        .focusSectionOnMac()
        .syncsSettings()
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
        .overlay {
            if matrixService.rooms.isEmpty {
                if matrixService.hasLoadedRooms {
                    ContentUnavailableView(
                        "No Rooms",
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text("Join a room to start chatting.")
                    )
                } else {
                    ProgressView("Syncing...")
                }
            }
        }
        .onChange(of: appActions.roomStep) { oldValue, newValue in
            stepSelection(by: newValue - oldValue)
        }
        #if os(macOS)
        .safeAreaInset(edge: .bottom, spacing: 0) { VStack(spacing: 0) { statusBanners } }
        #endif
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
            Text("Are you sure you want to leave \"\(room.name)\"? You'll need to be re-invited or rejoin manually.")
        }
        .alert("Decline Invitation", isPresented: $showDeclineConfirmation, presenting: inviteToDecline) { invite in
            Button("Cancel", role: .cancel) {}
            Button("Decline", role: .destructive, action: { declineInvite(invite) })
        } message: { invite in
            Text("Decline the invitation to \"\(invite.name)\"? You'll need to be re-invited to join later.")
        }
    }

    /// Above the rows on iOS, where the search field has the bottom.
    @ViewBuilder
    private var statusBanners: some View {
        OfflineBanner()
        SessionVerificationBanner(verificationItem: $verificationItem)
    }

    // MARK: - Public Rooms Directory

    private var roomDirectoryButton: some View {
        Menu {
            Button("New Message\u{2026}") {
                appActions.showNewMessage = true
            }
            Button("Create Room\u{2026}") {
                appActions.showCreateRoom = true
            }
            Button("Join Room\u{2026}") {
                appActions.showJoinRoom = true
            }
            Divider()
            Button("Public Rooms\u{2026}") {
                appActions.showRoomDirectory = true
            }
        } label: {
            Label("Public Rooms Directory", systemImage: "plus.bubble")
        }
        .help("Public Rooms Directory")
    }

    // MARK: - Sort Menu

    private var sortMenu: some View {
        Menu {
            Section("Sort By") {
                ForEach(RoomSortOrder.allCases, id: \.self) { order in
                    Toggle(isOn: Binding(
                        get: { sortOrder == order },
                        set: { isOn in
                            if isOn {
                                withAnimation { sortOrder = order }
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
                    set: { _ in withAnimation { sortDirection = .ascending } }
                )) {
                    Label("Ascending", systemImage: "arrow.up")
                }

                Toggle(isOn: Binding(
                    get: { sortDirection == .descending },
                    set: { _ in withAnimation { sortDirection = .descending } }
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
                                withAnimation { typeFilter = filter }
                            }
                        }
                    )) {
                        Label(filter.label, systemImage: filter.icon)
                    }
                }
            }

            Section {
                PinnedStylePicker()
                ListSizePicker().pickerStyle(.menu)
            }

            Section {
                Toggle(isOn: $showArchivedRooms.animation()) {
                    Label("Archived Rooms", systemImage: "archivebox")
                }
                Toggle(isOn: $showsHiddenRooms.animation()) {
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
            withAnimation {
                HiddenRooms.shared.set(room.id, hidden: !isHidden, account: matrixService.userId())
                if !isHidden, selectedRoomId == room.id { selectedRoomId = nil }
            }
        }
        .tint(.gray)
    }

    /// Linking a conversation to a contact, or taking a contact off it.
    @ViewBuilder
    private func contactMenuItems(_ room: RoomSummary) -> some View {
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
    private func unpinnedRow(_ room: RoomSummary, folded: [String: [RoomSummary]]) -> some View {
        RoomListRow(room: room, foldedCount: folded[room.id]?.count ?? 0) {
            withAnimation {
                if expandedPeople.remove(room.id) == nil { expandedPeople.insert(room.id) }
            }
        }
        .phoneRowInsets()
        .tag(room.id)
                        .swipeActions(edge: .trailing) {
                            swipeTrailingButtons(room)
                        }
                        #if os(iOS)
                        .swipeActions(edge: .leading) { leadingSwipeButtons(room) }
                        #endif
                        .contextMenu {
                            if let others = folded[room.id] {
                                Section("Other Conversations with This Person") {
                                    ForEach(others) { other in
                                        Button(other.name) { selectedRoomId = other.id }
                                    }
                                }
                            }
                            contactMenuItems(room)
                            Button(
                                room.isFavourite ? "Unpin" : "Pin",
                                systemImage: room.isFavourite ? "pin.slash" : "pin",
                                action: { toggleFavourite(room) }
                            )
                            roomFlagMenuItems(room)
                            Divider()
                            Button("Leave", systemImage: "door.right.hand.open", role: .destructive, action: { confirmLeave(room) })
                        }
    }

    private func confirmLeave(_ room: RoomSummary) {
        roomToLeave = room
        showLeaveConfirmation = true
    }

    private func leaveRoom(_ room: RoomSummary) {
        if selectedRoomId == room.id {
            selectedRoomId = nil
        }
        Task {
            do {
                try await matrixService.leaveRoom(id: room.id)
            } catch {
                errorReporter.report(.roomLeaveFailed(error.readableDescription))
            }
        }
    }

    /// Async so callers can show progress for the whole operation. The row's
    /// Join button awaits this, so returning early would clear its spinner
    /// before the join finished.
    private func acceptInvite(_ invite: RoomSummary) async {
        do {
            try await matrixService.acceptInvite(roomId: invite.id)
            // Wait briefly for the room list to sync, then select the room.
            try? await Task.sleep(for: .milliseconds(500))
            if let joined = matrixService.rooms.first(where: { $0.id == invite.id }) {
                selectedRoomId = joined.id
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
                let sendReceipt = UserDefaults.standard.object(forKey: "safety.sendReadReceipts") as? Bool ?? true
                Task { await matrixService.markAsRead(roomId: room.id, sendPublicReceipt: sendReceipt) }
            }
            .tint(.blue)
        } else {
            Button("Unread", systemImage: "envelope.badge") { setMarkedUnread(room, true) }
                .tint(.blue)
        }
        Button(room.isFavourite ? "Unpin" : "Pin", systemImage: room.isFavourite ? "pin.slash" : "pin") {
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
        if room.isMarkedUnread || room.notificationCount > 0 {
            Button("Mark as Read", systemImage: "envelope.open") {
                let sendReceipt = UserDefaults.standard.object(forKey: "safety.sendReadReceipts") as? Bool ?? true
                Task { await matrixService.markAsRead(roomId: room.id, sendPublicReceipt: sendReceipt) }
            }
        } else {
            Button("Mark as Unread", systemImage: "envelope.badge") { setMarkedUnread(room, true) }
        }
        let isHidden = HiddenRooms.shared.isHidden(room.id, account: matrixService.userId())
        Button(isHidden ? "Unhide Conversation" : "Hide Conversation", systemImage: isHidden ? "eye" : "eye.slash") {
            withAnimation {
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
                    errorReporter.report(.pinFailed(error.readableDescription))
                }
            }
        }
    }

    private func setMarkedUnread(_ room: RoomSummary, _ value: Bool) {
        Task {
            do {
                try await matrixService.setMarkedUnread(roomId: room.id, isMarkedUnread: value)
            } catch {
                errorReporter.report(.pinFailed(error.readableDescription))
            }
        }
    }

    private func toggleFavourite(_ room: RoomSummary) {
        Task {
            do {
                try await matrixService.setFavourite(roomId: room.id, isFavourite: !room.isFavourite)
            } catch {
                errorReporter.report(.pinFailed(error.readableDescription))
            }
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

private extension View {
    /// The unread dot stands in the margin, as in Messages.
    @ViewBuilder
    func phoneRowInsets() -> some View {
        #if os(iOS)
        listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 16))
        #else
        self
        #endif
    }
}

// MARK: - Filtering & Sorting

extension RoomListView {
    /// Rooms with a pending invitation, shown at the top of the sidebar.
    fileprivate var pendingInvites: [RoomSummary] {
        matrixService.rooms.filter { $0.isInvited }
    }

    private static let perfSignposter = OSSignposter(
        subsystem: "us.myong.metrix.performance",
        category: "RoomList"
    )

    /// Moves the selection by `step` rows through the sidebar's current
    /// order, pinned rooms first, wrapping at either end.
    private func stepSelection(by step: Int) {
        let filtered = filteredRooms
        let ordered = arrangePinned(filtered.filter(\.isFavourite))
            + filtered.filter { !$0.isFavourite && !$0.isLowPriority }
            + filtered.filter { !$0.isFavourite && $0.isLowPriority }
        guard !ordered.isEmpty else { return }
        let current = ordered.firstIndex { $0.id == selectedRoomId } ?? (step > 0 ? -1 : 0)
        let next = ((current + step) % ordered.count + ordered.count) % ordered.count
        selectedRoomId = ordered[next].id
    }

    /// The list sorts pinned rooms as any others; the layouts keep them in place.
    private func arrangePinned(_ rooms: [RoomSummary]) -> [RoomSummary] {
        pinnedStyle == .list ? rooms : pinnedOrder.arrange(rooms)
    }

    /// All joined rooms with the current space, type, search filter, and sort applied.
    private var filteredRooms: [RoomSummary] {
        let state = Self.perfSignposter.beginInterval(
            "filterRooms" as StaticString,
            "\(matrixService.rooms.count) total"
        )
        var rooms = matrixService.rooms.filter { !$0.isInvited }

        // Hidden conversations are listed only when asked for, and then alone.
        let hidden = HiddenRooms.shared.ids(account: matrixService.userId())
        if showsHiddenRooms || !hidden.isEmpty {
            rooms = rooms.filter { hidden.contains($0.id) == showsHiddenRooms }
        }

        // Apply space filter.
        if let selectedSpaceId {
            rooms = rooms.filter { $0.parentSpaceIds.contains(selectedSpaceId) }
        }

        // Apply type filter.
        switch typeFilter {
        case .all:
            break
        case .rooms:
            rooms = rooms.filter { !$0.isDirect }
        case .directMessages:
            rooms = rooms.filter { $0.isDirect }
        }

        // Exclude tombstoned (upgraded) rooms unless the user has opted
        // to see archived rooms.
        if !showArchivedRooms {
            rooms = rooms.filter { $0.successorRoomId == nil }
        }

        // Apply sort.
        rooms.sort(by: roomComparator)

        Self.perfSignposter.endInterval(
            "filterRooms" as StaticString,
            state,
            "\(rooms.count) after filter+sort"
        )
        return rooms
    }



    /// A reusable comparator for sorting rooms by the current sort settings.
    private var roomComparator: (RoomSummary, RoomSummary) -> Bool {
        { lhs, rhs in
            // Muted rooms always sort to the bottom, regardless of direction.
            if lhs.isMuted != rhs.isMuted {
                return rhs.isMuted
            }

            let result: ComparisonResult
            switch sortOrder {
            case .lastMessage:
                // Muted rooms don't participate in recency sort; order alphabetically.
                if lhs.isMuted {
                    result = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                } else {
                    switch (lhs.lastMessageTimestamp, rhs.lastMessageTimestamp) {
                    // swiftlint:disable:next identifier_name
                    case (.some(let l), .some(let r)):
                        result = l < r ? .orderedAscending : (l > r ? .orderedDescending : .orderedSame)
                    case (.some, .none):
                        // A room without a time yet counts as oldest. Equal to
                        // every other room, as it was, the order had no
                        // answer: equal to two rooms that were not equal.
                        return true
                    case (.none, .some):
                        return false
                    case (.none, .none):
                        // Among themselves they keep the order the server
                        // gave, which the sort leaves alone.
                        result = .orderedSame
                    }
                }
            case .name:
                result = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            }

            return sortDirection == .ascending
                ? result == .orderedAscending
                : result == .orderedDescending
        }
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
