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

/// Dedicated search surface shared by both sidebar layouts.
struct SearchResultsList: View {
    let rooms: [RoomSummary]
    var spaceID: String? = nil
    @Bindable var searchModel: SearchViewModel
    @Binding var selectedRoomId: String?
    var onRetry: () -> Void = {}
    let onLoadMoreMessages: () -> Void
    let onMessageSelected: (_ roomId: String, _ eventId: String) -> Void

    private var scope: SearchViewModel.Scope { searchModel.scope }

    private let previewLimit = 3
    @State private var showAllRooms = false
    @State private var showAllMessages = false
    @State private var index = RoomSearchIndex()
    @State private var matches: (query: RoomSearchQuery, offsets: [Int])?
    @Environment(\.errorReporter) private var errorReporter
    @Environment(\.dynamicTypeSize) private var typeSize

    private var scopePicker: some View {
        Picker("Search in", selection: $searchModel.scope) {
            ForEach(SearchViewModel.Scope.allCases, id: \.self) { item in
                Text(LocalizedStringKey(item.rawValue)).tag(item)
            }
        }
        .labelsHidden()
    }

    #if os(macOS)
    /// Each as wide as its name, where equal segments would not fit a sidebar.
    private var scopeChips: some View {
        HStack(spacing: UIArea.search.gap(4)) {
            ForEach(SearchViewModel.Scope.allCases, id: \.self) { item in
                let isSelected = scope == item
                Button { searchModel.scope = item } label: {
                    Text(LocalizedStringKey(item.rawValue))
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .padding(.horizontal, UIArea.search.gap(10))
                        .padding(.vertical, UIArea.search.gap(4))
                        .background(isSelected ? AnyShapeStyle(.fill.secondary) : AnyShapeStyle(.clear), in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search in")
    }
    #endif

    var body: some View {
        let eligible = scope == .messages ? [] : RoomSearchQuery.eligible(rooms, space: spaceID)
        VStack(spacing: 0) {
            Group {
                #if os(macOS)
                scopeChips
                #else
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize {
                        scopePicker.pickerStyle(.segmented)
                    }
                    scopePicker.pickerStyle(.menu)
                }
                #endif
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, UIArea.search.gap(12))
            .padding(.vertical, UIArea.search.gap(8))
            #if os(iOS)
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea(edges: .top))
            #endif
            if scope == .media {
                MediaSearchPane(rooms: eligible, initialRoom: selectedRoomId,
                                text: searchModel.searchText, select: onMessageSelected)
            } else {
                results(eligible)
            }
        }
        .task(id: scope == .media || scope == .messages) {
            if scope == .media || scope == .messages {
                matches = nil
                await index.clear()
            }
        }
        .onChange(of: spaceID) { showAllRooms = false; showAllMessages = false }
        .onChange(of: searchModel.searchText) {
            showAllRooms = false
            showAllMessages = false
        }
    }

    private func results(_ eligible: [RoomSummary]) -> some View {
        let query = scope == .messages ? nil : RoomSearchQuery(text: searchModel.searchText, rooms: eligible.map(RoomSearchQuery.Entry.init))
        // Offsets are valid only for this exact ordered snapshot. Use the live
        // models for display and avoid building a dictionary for a three-row preview.
        let ready = matches?.query == query
        let offsets = ready ? (matches?.offsets ?? []) : []
        return List(selection: $selectedRoomId) {
            if scope != .messages {
                if !offsets.isEmpty {
                    Section {
                        let visible = (showAllRooms || scope == .rooms ? offsets[...] : offsets.prefix(previewLimit)).map { eligible[$0] }
                        ForEach(visible) { room in
                            roomRow(room)
                        }
                    } header: {
                        header("Rooms", count: offsets.count, showsAll: $showAllRooms)
                    }
                    .disabled(!ready)
                } else if scope == .rooms, !ready {
                    ProgressView().frame(maxWidth: .infinity)
                } else if scope == .rooms, ready {
                    ContentUnavailableView.search(text: searchModel.searchText)
                }
            }
            if scope != .rooms {
                let names = RoomSearchQuery.messageRoomNames(
                    Set(searchModel.messageResults.lazy.map(\.roomId)), in: rooms, space: spaceID
                )
                messagesSection(names)
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .contentMargins(.top, 8, for: .scrollContent)
        .scrollDismissesKeyboard(.interactively)
        .environment(\.defaultMinListRowHeight, 48)
        #else
        .listStyle(.sidebar)
        #endif
        .task(id: query) {
            guard let query else { return }
            let offsets = await index.search(query)
            guard !Task.isCancelled else { return }
            matches = (query, offsets)
        }
    }

    /// A section's name and, where it is cut short, the way to all of it.
    private func header(_ title: LocalizedStringKey, count: Int, showsAll: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            if scope == .all, count > previewLimit {
                Button(showsAll.wrappedValue ? "Show Less" : "See All \(count)") {
                    withAnimation { showsAll.wrappedValue.toggle() }
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
        }
        .textCase(nil)
        .padding(.trailing, UIArea.search.gap(8))
    }

    private func roomRow(_ room: RoomSummary) -> some View {
        HStack(spacing: UIArea.search.gap(10)) {
            AvatarView(name: room.name, mxcURL: room.avatarURL, size: UIArea.search.size(32), symbol: room.avatarSymbol)
            VStack(alignment: .leading, spacing: 1) {
                Text(SearchHighlight.mark(searchModel.searchText, in: room.name))
                    .lineLimit(1)
                if room.lastMessage != nil {
                    RoomPreviewLine(room: room)
                } else if let detail = room.topic ?? room.directUserId {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            #if os(iOS)
            if room.name != searchModel.searchText, !room.name.isEmpty {
                Button {
                    searchModel.searchText = room.name
                } label: {
                    Image(systemName: "arrow.up.left").foregroundStyle(.tint)
                        .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Complete search with \(room.name)")
            }
            #endif
        }
        .padding(.vertical, UIArea.search.gap(3))
        .contentShape(.rect)
        .tag(room.id)
    }

    // MARK: - Messages Section

    @ViewBuilder
    private func failureRow(_ failure: SearchViewModel.Failure) -> some View {
        VStack(alignment: .leading, spacing: UIArea.search.gap(8)) {
            if failure == .expired || errorReporter.needsSignIn {
                Label("Session expired", systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(.headline)
                SignInAgainButton().buttonStyle(.bordered)
            } else {
                Group {
                    switch failure {
                    case .partial:
                        Label("Showing matches from open conversations", systemImage: "clock")
                    case .nextPage:
                        Label("Couldn’t load more results", systemImage: "exclamationmark.circle")
                    default:
                        Label("Message search unavailable", systemImage: "exclamationmark.circle")
                    }
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                Button(action: failure == .nextPage ? onLoadMoreMessages : onRetry) {
                    Label("Try Again", systemImage: "arrow.clockwise")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
        .padding(.vertical, UIArea.search.gap(4))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func messagesSection(_ roomNames: [String: String]) -> some View {
        let messages = searchModel.messageResults.filter { roomNames[$0.roomId] != nil }
        Section {
            if searchModel.isSearchingMessages {
                HStack(spacing: UIArea.search.gap(10)) {
                    ProgressView().controlSize(.small)
                    Text("Searching…").font(.callout)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .listRowSeparator(.hidden)
                .accessibilityElement(children: .combine)
            }

            if let failure = searchModel.failure, !searchModel.isSearchingMessages {
                failureRow(failure)
            }

            if !messages.isEmpty {
                let visible = showAllMessages || scope == .messages
                    ? messages
                    : Array(messages.prefix(previewLimit))
                ForEach(visible) { result in
                    MessageSearchRow(result: result, query: searchModel.searchText, roomTitle: roomNames[result.roomId]) {
                        onMessageSelected(result.roomId, result.eventId)
                    }
                }
                if searchModel.canLoadMore,
                   scope == .messages || showAllMessages || messages.count <= previewLimit {
                    Button {
                        onLoadMoreMessages()
                    } label: {
                        Text("Load More Results")
                            .font(.callout)
                            .foregroundStyle(.tint)
                    }
                    .buttonStyle(.plain)
                    .disabled(searchModel.isSearchingMessages)
                }
            } else if !searchModel.isSearchingMessages {
                if searchModel.canLoadMore {
                    Button("Load More Results", action: onLoadMoreMessages)
                        .listRowSeparator(.hidden)
                } else if searchModel.failure == nil {
                    Label("No messages found.", systemImage: "magnifyingglass")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .listRowSeparator(.hidden)
                }
            }
        } header: {
            header("Messages", count: messages.count, showsAll: $showAllMessages)
        } footer: {
            if searchModel.failure == nil && EastAsianSearch.usesInitials(searchModel.searchText) {
                Text("Initial consonants search the messages loaded in conversations you opened recently.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !searchModel.isSearchingMessages && searchModel.failure == nil {
                Text("Only messages this \(PlatformActions.deviceName) has received are searched.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Previews

#Preview("With Results") {
    @Previewable @State var selected: String?

    SearchResultsList(
        rooms: Array(PreviewMatrixService.sampleRooms.prefix(5)),
        searchModel: {
            let m = SearchViewModel()
            m.searchText = "test"
            m.messageResults = PreviewMessageSearchService.sampleResults
            return m
        }(),
        selectedRoomId: $selected,
        onLoadMoreMessages: {},
        onMessageSelected: { _, _ in }
    )
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 300, height: 500)
}

#Preview("Searching") {
    @Previewable @State var selected: String?

    SearchResultsList(
        rooms: Array(PreviewMatrixService.sampleRooms.prefix(2)),
        searchModel: {
            let m = SearchViewModel()
            m.searchText = "test"
            m.isSearchingMessages = true
            return m
        }(),
        selectedRoomId: $selected,
        onLoadMoreMessages: {},
        onMessageSelected: { _, _ in }
    )
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 300, height: 500)
}

#Preview("No Results") {
    @Previewable @State var selected: String?

    SearchResultsList(
        rooms: [],
        searchModel: {
            let m = SearchViewModel()
            m.searchText = "zzzzz"
            return m
        }(),
        selectedRoomId: $selected,
        onLoadMoreMessages: {},
        onMessageSelected: { _, _ in }
    )
    .frame(width: 300, height: 500)
}
