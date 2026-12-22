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

/// The room list, or, while a search is typed, the rooms and messages that
/// match it: the Mac's sidebar search, in the search field under the title.
struct RoomListColumn: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @Environment(AppActions.self) private var appActions

    @Binding var selectedRoomId: String?
    @Binding var selectedSpaceId: String?
    @Binding var searchJump: SearchJump?
    @Binding var isSearching: Bool

    @State private var searchModel = SearchViewModel()
    @State private var messageSearchService: (any MessageSearchServiceProtocol)?
    @State private var messageSearchTask: Task<Void, Never>?

    /// Once it led somewhere, or was sent off: not every letter typed.
    private func rememberSearch() {
        guard appActions.demo == nil else { return }
        RecentSearches.shared.add(searchModel.searchText)
    }

    var body: some View {
        ZStack {
            if searchModel.isActive {
                SearchResultsList(
                    rooms: matrixService.rooms,
                    spaceID: selectedSpaceId,
                    searchModel: searchModel,
                    selectedRoomId: $selectedRoomId,
                    onRetry: { triggerMessageSearch(immediate: true) },
                    onLoadMoreMessages: loadMoreMessageResults,
                    onMessageSelected: { roomId, eventId in
                        rememberSearch()
                        searchJump = SearchJump(roomID: roomId, eventID: eventId)
                        selectedRoomId = roomId
                        isSearching = false
                        searchModel.dismiss()
                    }
                )
            } else if isSearching, searchModel.searchText.isEmpty, !RecentSearches.shared.terms.isEmpty {
                RecentSearchesList { searchModel.searchText = $0 }
            } else {
                RoomListView(selectedRoomId: $selectedRoomId, selectedSpaceId: $selectedSpaceId)
            }
        }
        .listStyle(.plain)
        .demoBanner(appActions.demo != nil)
        .searchable(text: $searchModel.searchText, isPresented: $isSearching, prompt: "Search")
        .onSubmit(of: .search) { rememberSearch(); triggerMessageSearch(immediate: true) }
        .onChange(of: selectedRoomId) { _, chosen in
            if chosen != nil { rememberSearch() }
        }
        .onChange(of: searchModel.messageQuery) {
            if searchModel.messageQuery != nil {
                triggerMessageSearch()
            } else {
                clearMessageResults()
            }
        }
        // Closing the search drops its results, not just hides them: they
        // are decrypted messages.
        .onChange(of: isSearching) { _, searching in
            if !searching { searchModel.dismiss(); clearMessageResults() }
        }
        // ⌘F, from the menu bar or a hardware keyboard.
        .onChange(of: appActions.focusSearch) { _, shouldFocus in
            guard shouldFocus else { return }
            appActions.focusSearch = false
            isSearching = true
        }
    }

    private func clearMessageResults() {
        messageSearchTask?.cancel()
        messageSearchService?.cancel()
        searchModel.messageResults = []
        searchModel.hasMoreMessages = false
        searchModel.isSearchingMessages = false
    }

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

}
