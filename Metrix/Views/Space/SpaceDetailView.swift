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

/// A breadcrumb entry in the space hierarchy navigation path.
struct SpaceBreadcrumb: Equatable {
    let spaceId: String
    let name: String
}

/// The dashboard of a space: what it is, what waits in it, and its rooms.
///
/// Opening a sub-space goes deeper into the hierarchy, with a breadcrumb bar
/// for the way back up.
struct SpaceDetailView: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    let spaceId: String
    let spaceSummary: RoomSummary
    @Binding var selectedRoomId: String?

    /// Opens the panel beside the dashboard on one of its tabs.
    var onOpenPanel: ((InspectorTab) -> Void)?

    @State private var path: [SpaceBreadcrumb] = []
    @State private var navigationGeneration = 0
    @State private var viewModel: (any SpaceHierarchyViewModelProtocol)?
    @State private var hasLoaded = false
    /// The next page of rooms did not come, and waits to be asked for.
    @State private var isMoreStuck = false
    @State private var leaveSpaceItem: LeaveSpaceItem?
    @State private var showAddRoomSheet = false
    @State private var showInviteSheet = false
    @State private var childToRemove: SpaceChild?
    @State private var showCreateSubSpaceSheet = false
    @State private var filter = RoomFilter.all
    @State private var feed = RoomFeed<SpaceFeedQuery, SpaceDigest>()
    @State private var insights = SpaceInsights(spaceId: "")

    #if os(iOS)
    private static let margin: CGFloat = 16
    #else
    private static let margin: CGFloat = 24
    #endif

    private enum RoomFilter: Hashable { case all, unread, mentions, joinable }

    /// The space ID currently being displayed (last in path, or root).
    private var currentSpaceId: String {
        path.last?.spaceId ?? spaceId
    }

    var body: some View {
        let children = viewModel?.children ?? []
        // On a long room list, made at a steady pace rather than at every
        // message in any of the space's rooms.
        let query = SpaceFeedQuery(spaceId: currentSpaceId, children: children.map(\.roomId))
        let isLarge = matrixService.rooms.count > RoomFeedPace.largeList
        let digest = isLarge ? feed.value(for: query) ?? SpaceDigest(joinedRooms(children))
            : SpaceDigest(joinedRooms(children))
        let rooms = digest.rooms
        let recent = digest.recent
        let mentions = digest.mentions

        ScrollView {
            VStack(alignment: .leading, spacing: UIArea.spaces.gap(24)) {
                if !path.isEmpty { breadcrumbBar }
                header

                DashboardTiles {
                    DashboardTile(title: "Unread", value: digest.messageTotal, symbol: "bubble.left.fill", color: .blue) { filter = .unread }
                    DashboardTile(title: "Mentions", value: digest.mentionTotal, symbol: "at", color: .red) { filter = .mentions }
                    DashboardTile(
                        title: "Rooms", value: children.count { $0.roomType != .space }, symbol: "number", color: .green
                    ) { filter = .all }
                    DashboardTile(
                        title: "Members", value: Int(clamping: viewModel?.spaceMemberCount ?? 0), symbol: "person.2.fill", color: .orange,
                        action: path.isEmpty ? onOpenPanel.map { open in { open(.members) } } : nil
                    )
                }

                if let account = matrixService.userId() {
                    MessageHistoryButton(account: account, roomIDs: Set(rooms.keys))
                }
                DashboardSection(title: "Needs Attention", rooms: Array(mentions.prefix(5)), selectedRoomId: $selectedRoomId)

                // What this device kept shows at once, before the server answers.
                if !hasLoaded && children.isEmpty {
                    ProgressView("Loading rooms\u{2026}")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, UIArea.spaces.gap(24))
                } else if children.isEmpty {
                    emptySpace
                } else {
                    SpaceRecentMessagesCard(rooms: Array(recent.prefix(5)), selectedRoomId: $selectedRoomId)
                    SpacePeopleCard(people: insights.people, selectedRoomId: $selectedRoomId)
                    SpacePhotosCard(photos: insights.photos, selectedRoomId: $selectedRoomId)
                    SpaceFilesCard(files: insights.files, selectedRoomId: $selectedRoomId)
                    subSpaces(children.filter { $0.roomType == .space })
                    roomList(children.filter { $0.roomType != .space }, joined: rooms)
                }
            }
            .padding(Self.margin)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .task(id: SpaceFeedKey(service: ObjectIdentifier(matrixService), query: query, isLarge: isLarge)) {
            guard isLarge else { return feed.stop() }
            let service = matrixService
            let spaceId = query.spaceId
            let listed = Set(query.children)
            let token = feed.follow(query) { SpaceDigest(Self.joinedRooms(in: service.rooms, listed: listed, spaceId: spaceId)) }
            // Followed while shown only.
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            feed.stop(following: token)
        }
        // The cards, from the rooms most recently active: gathered again only
        // when those change, and a while after, not at every message.
        .task(id: Array(recent.prefix(SpaceInsights.roomsSampled).map(\.id))) {
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            await insights.load(rooms: Array(rooms.values), service: matrixService)
        }
        .task(id: currentSpaceId) {
            // Another space's cards never show under this one's name.
            if insights.hasLoaded(for: currentSpaceId) == false { insights = SpaceInsights(spaceId: currentSpaceId) }
            hasLoaded = false
            isMoreStuck = false
            let vm = matrixService.makeSpaceHierarchyViewModel(spaceId: currentSpaceId)
            viewModel = vm
            await vm?.load()
            // Another space is loading by now, and is not empty for it.
            guard !Task.isCancelled else { return }
            hasLoaded = true
        }
        .onChange(of: path) { navigationGeneration += 1 }
        .onChange(of: selectedRoomId) { navigationGeneration += 1 }
        .onChange(of: spaceId) {
            navigationGeneration += 1
            // Reset path when a different top-level space is selected in the rail
            path = []
            filter = .all
        }
        .sheet(item: $leaveSpaceItem) { item in
            LeaveSpaceSheet(spaceName: item.name, spaceId: item.id, children: item.children)
        }
        .sheet(isPresented: $showInviteSheet) {
            InviteToSpaceSheet(spaceId: currentSpaceId, spaceName: viewModel?.spaceName ?? currentDisplayName)
        }
        .sheet(isPresented: $showAddRoomSheet, onDismiss: refresh) {
            AddRoomToSpaceSheet(
                spaceId: currentSpaceId,
                spaceName: viewModel?.spaceName ?? currentDisplayName,
                existingChildIds: Set(viewModel?.children.map(\.roomId) ?? [])
            )
        }
        .sheet(isPresented: $showCreateSubSpaceSheet, onDismiss: refresh) {
            CreateEntitySheet(
                kind: .subSpace(
                    parentId: currentSpaceId,
                    parentName: viewModel?.spaceName ?? currentDisplayName
                )
            )
        }
        .confirmationDialog(
            "Remove \(childToRemove?.name ?? "") from this space?",
            isPresented: Binding(
                get: { childToRemove != nil },
                set: { if !$0 { childToRemove = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let child = childToRemove {
                    removeChild(child)
                    childToRemove = nil
                }
            }
        } message: {
            Text("The room will be removed from the space hierarchy. Members can still access it directly.")
        }
    }

    /// The rooms of this space the account is in, by ID.
    private func joinedRooms(_ children: [SpaceChild]) -> [String: RoomSummary] {
        Self.joinedRooms(in: matrixService.rooms, listed: Set(children.map(\.roomId)), spaceId: currentSpaceId)
    }

    private static func joinedRooms(in all: [RoomSummary], listed: Set<String>, spaceId: String) -> [String: RoomSummary] {
        Dictionary(
            all.filter { !$0.isInvited && !$0.isSpace && (listed.contains($0.id) || $0.parentSpaceIds.contains(spaceId)) }
                .map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: UIArea.spaces.gap(16)) {
            HStack(alignment: .center, spacing: UIArea.spaces.gap(16)) {
                AvatarView(
                    name: viewModel?.spaceName ?? currentDisplayName,
                    mxcURL: viewModel?.spaceAvatarURL ?? (path.isEmpty ? spaceSummary.avatarURL : nil),
                    size: UIArea.spaces.size(72),
                    shape: AnyShape(.rect(cornerRadius: Radius.large, style: .continuous)), symbol: "square.grid.2x2.fill"
                )
                VStack(alignment: .leading, spacing: UIArea.spaces.gap(3)) {
                    Text(viewModel?.spaceName ?? currentDisplayName)
                        .font(.largeTitle)
                        .bold()
                        .lineLimit(2)
                    Text(spaceFacts)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)

            if let topic = viewModel?.spaceTopic ?? (path.isEmpty ? spaceSummary.topic : nil), !topic.isEmpty {
                Text(topic)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }

            if let viewModel { actions(viewModel) }
        }
    }

    @ScaledMetric(relativeTo: .body) private var actionLabelHeight: CGFloat = 20

    /// On a narrow screen the icons go first, then the words, and no word is
    /// broken in two.
    private func actions(_ viewModel: any SpaceHierarchyViewModelProtocol) -> some View {
        ViewThatFits(in: .horizontal) {
            actionRow(viewModel).labelStyle(.titleAndIcon)
            actionRow(viewModel).labelStyle(.titleOnly)
            actionRow(viewModel).labelStyle(.iconOnly)
        }
    }

    private func actionRow(_ viewModel: any SpaceHierarchyViewModelProtocol) -> some View {
        HStack(spacing: UIArea.spaces.gap(10)) {
            if viewModel.isJoined {
                Button("Invite", systemImage: "person.badge.plus") { showInviteSheet = true }
                if viewModel.canManageChildren {
                    Menu("Add", systemImage: "plus") { addActions }
                        .menuIndicator(.hidden)
                }
                if path.isEmpty {
                    if let onOpenPanel {
                        Button("Settings", systemImage: "gearshape") { onOpenPanel(.general) }
                    }
                    Menu {
                        Button("Leave Space\u{2026}", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                            leaveCurrentSpace()
                        }
                    } label: {
                        // As tall as the text buttons beside it: a menu takes
                        // the height of its glyph unless its label is as tall.
                        Image(systemName: "ellipsis")
                            .frame(minHeight: actionLabelHeight)
                            .accessibilityLabel("More")
                    }
                    .menuIndicator(.hidden)
                }
            } else {
                Button("Join", systemImage: "plus", action: joinCurrentSpace)
                    .buttonStyle(.borderedProminent)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
    }

    @ViewBuilder
    private var addActions: some View {
        Button("Add Existing Room\u{2026}", systemImage: "plus.square.on.square") { showAddRoomSheet = true }
        Button("Create Sub-Space\u{2026}", systemImage: "square.stack.3d.up") { showCreateSubSpaceSheet = true }
    }

    // MARK: - Rooms

    private var emptySpace: some View {
        ContentUnavailableView {
            Label("No Rooms", systemImage: "square.stack.3d.up.slash")
        } description: {
            Text("This space doesn\u{2019}t have any rooms yet.")
        } actions: {
            if viewModel?.canManageChildren == true {
                Button("Add Room\u{2026}", systemImage: "plus") { showAddRoomSheet = true }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, UIArea.spaces.gap(24))
    }

    @ViewBuilder
    private func subSpaces(_ spaces: [SpaceChild]) -> some View {
        if !spaces.isEmpty {
            VStack(alignment: .leading, spacing: UIArea.spaces.gap(8)) {
                Text("Sub-Spaces")
                    .font(.headline)
                    .padding(.horizontal, UIArea.spaces.gap(4))
                    .accessibilityAddTraits(.isHeader)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: UIArea.spaces.gap(10))], spacing: UIArea.spaces.gap(10)) {
                    ForEach(spaces) { child in
                        row(child, summary: nil)
                            .groupedCard()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func roomList(_ all: [SpaceChild], joined: [String: RoomSummary]) -> some View {
        let shown = all.filter { child in
            switch filter {
            case .all: true
            case .unread: joined[child.roomId]?.isUnreadForBadge == true
            case .mentions: (joined[child.roomId]?.unreadMentionTotal ?? 0) > 0
            case .joinable: !child.isJoined
            }
        }
        if !all.isEmpty || !joined.isEmpty {
            DashboardCard(title: "Rooms") {
                Picker("Show", selection: $filter) {
                    Text("All").tag(RoomFilter.all)
                    Text("Unread").tag(RoomFilter.unread)
                    Text("Mentions").tag(RoomFilter.mentions)
                    Text("Not Joined").tag(RoomFilter.joinable)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            } rows: {
                let listed = Set(all.map(\.roomId))
                let nested = joined.values.filter {
                    !listed.contains($0.id) && ((filter == .unread && $0.isUnreadForBadge) ||
                        (filter == .mentions && $0.unreadMentionTotal > 0))
                }.sorted { $0.name < $1.name }
                if !nested.isEmpty {
                    DashboardSection(title: "In Subspaces", rooms: nested, selectedRoomId: $selectedRoomId)
                }
                if shown.isEmpty && nested.isEmpty {
                    Text(filter == .mentions ? "No unread mentions." : filter == .unread ? "Nothing unread here." : "You\u{2019}re in every room of this space.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, UIArea.spaces.gap(24))
                }
                ForEach(shown) { row($0, summary: joined[$0.roomId]) }
            }
        }
        if let viewModel, !viewModel.isAtEnd {
            Group {
                if isMoreStuck {
                    Button("Load More Rooms") { isMoreStuck = false }
                        .buttonStyle(.borderless)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .task(id: viewModel.children.count) {
                            // The first page may still be on its way.
                            while viewModel.isLoading {
                                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                            }
                            let count = viewModel.children.count
                            await viewModel.loadMore()
                            // Nothing came: offered, not awaited forever.
                            if !Task.isCancelled, !viewModel.isAtEnd, viewModel.children.count == count { isMoreStuck = true }
                        }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, UIArea.spaces.gap(8))
        }
    }

    private func row(_ child: SpaceChild, summary: RoomSummary?) -> some View {
        SpaceChildRow(
            child: child, summary: summary,
            onJoin: child.isJoined ? nil : { if let viewModel { joinChild(child, viewModel: viewModel) } },
            onTap: { handleChildTap(child) }
        )
        .contextMenu {
            if viewModel?.canManageChildren == true {
                Button("Remove from Space", systemImage: "minus.circle", role: .destructive) { childToRemove = child }
            }
        }
    }

    /// How many members and rooms, as one line.
    private var spaceFacts: String {
        var facts: [String] = []
        if let members = viewModel?.spaceMemberCount, members > 0 {
            facts.append(members == 1 ? "1 member" : "\(members) members")
        }
        if let rooms = viewModel?.children.count(where: { $0.roomType != .space }), rooms > 0 {
            facts.append(rooms == 1 ? "1 room" : "\(rooms) rooms")
        }
        return facts.isEmpty ? "Space" : facts.joined(separator: " · ")
    }

    /// The display name for the current level.
    private var currentDisplayName: String {
        path.last?.name ?? spaceSummary.name
    }

    // MARK: - Breadcrumb

    private var breadcrumbBar: some View {
        HStack(spacing: UIArea.spaces.gap(4)) {
            Button(spaceSummary.name) {
                navigateToLevel(0)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)

            ForEach(path.indices, id: \.self) { index in
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                if index == path.count - 1 {
                    Text(path[index].name)
                        .foregroundStyle(.primary)
                } else {
                    Button(path[index].name) {
                        navigateToLevel(index + 1)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
            }

            Spacer()
        }
        .font(.subheadline)
    }

    // MARK: - Actions

    private func joinCurrentSpace() {
        guard let viewModel else { return }
        Task {
            do {
                try await viewModel.joinRoom(roomId: currentSpaceId)
            } catch {
                errorReporter.report(.roomJoinFailed(error.readableDescription))
            }
        }
    }

    private func leaveCurrentSpace() {
        Task {
            do {
                let children = try await matrixService.leaveSpace(spaceId: spaceId)
                leaveSpaceItem = LeaveSpaceItem(
                    id: spaceId,
                    name: spaceSummary.name,
                    children: children
                )
            } catch {
                errorReporter.report(.roomLeaveFailed(error.readableDescription))
            }
        }
    }

    /// A room may have been added.
    private func refresh() {
        guard let viewModel else { return }
        Task { await viewModel.refresh(without: nil) }
    }

    private func removeChild(_ child: SpaceChild) {
        let viewModel = viewModel
        let spaceId = currentSpaceId
        Task {
            do {
                try await matrixService.removeChildFromSpace(childId: child.roomId, spaceId: spaceId)
                await viewModel?.refresh(without: child.roomId)
            } catch {
                errorReporter.report(.roomSettingsFailed(error.readableDescription))
            }
        }
    }

    private func handleChildTap(_ child: SpaceChild) {
        if child.roomType == .space {
            // Always allow browsing into sub-spaces, joined or not
            path.append(SpaceBreadcrumb(spaceId: child.roomId, name: child.name))
        } else if child.isJoined {
            selectedRoomId = child.roomId
        }
    }

    private func navigateToLevel(_ level: Int) {
        if level == 0 {
            path = []
        } else {
            path = Array(path.prefix(level))
        }
    }

    private func joinChild(_ child: SpaceChild, viewModel: any SpaceHierarchyViewModelProtocol) {
        let generation = navigationGeneration
        let origin = currentSpaceId
        let selection = selectedRoomId
        Task {
            do {
                try await viewModel.joinRoom(roomId: child.roomId)
                try await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, generation == navigationGeneration,
                      origin == currentSpaceId, selection == selectedRoomId else { return }
                if child.roomType == .space {
                    // Browse into the newly joined sub-space
                    path.append(SpaceBreadcrumb(spaceId: child.roomId, name: child.name))
                } else {
                    selectedRoomId = child.roomId
                }
            } catch {
                errorReporter.report(.roomJoinFailed(error.readableDescription))
            }
        }
    }
}

// MARK: - Previews

#Preview {
    SpaceDetailView(
        spaceId: "!space-work:matrix.org",
        spaceSummary: RoomSummary(
            id: "!space-work:matrix.org",
            name: "Work",
            topic: "Work-related rooms and discussions",
            isSpace: true
        ),
        selectedRoomId: .constant(nil)
    )
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 600, height: 600)
}
#Preview("No Rooms") {
    let service = PreviewMatrixService()
    service.previewSpaceChildren = []

    return SpaceDetailView(
        spaceId: "!space-empty:matrix.org",
        spaceSummary: RoomSummary(
            id: "!space-empty:matrix.org",
            name: "Empty Space",
            topic: "A space with no rooms",
            isSpace: true
        ),
        selectedRoomId: .constant(nil)
    )
    .environment(\.matrixService, service)
    .frame(width: 600, height: 600)
}


private struct SpaceFeedQuery: Equatable {
    let spaceId: String
    let children: [String]
}

private struct SpaceFeedKey: Equatable {
    let service: ObjectIdentifier
    let query: SpaceFeedQuery
    let isLarge: Bool
}

/// What a space's dashboard shows of its rooms, found in one go.
private struct SpaceDigest {
    let rooms: [String: RoomSummary]
    let recent: [RoomSummary]
    let mentions: [RoomSummary]
    let unread: [RoomSummary]
    let messageTotal: Int
    let mentionTotal: Int

    init(_ rooms: [String: RoomSummary]) {
        self.rooms = rooms
        recent = rooms.values
            .filter { $0.lastMessageTimestamp != nil && !$0.isMuted }
            .sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }
        mentions = rooms.values.filter { $0.unreadMentionTotal > 0 }.sorted { $0.name < $1.name }
        unread = rooms.values.filter { $0.isUnreadForBadge }
        messageTotal = unread.reduce(0) { $0 + $1.unreadMessageTotal }
        mentionTotal = mentions.reduce(0) { $0 + $1.unreadMentionTotal }
    }
}
