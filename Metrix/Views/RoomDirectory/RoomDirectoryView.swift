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

/// A browsable public rooms directory presented as a sheet.
///
/// ``RoomDirectoryView`` loads popular rooms from the homeserver on appear and
/// provides a search field for finding rooms by name or alias. Joining a room
/// dismisses the sheet and selects it in the sidebar.
struct RoomDirectoryView: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @Environment(\.dismiss) private var dismiss

    /// Bound to the sidebar's selected room ID. Set on successful join.
    @Binding var selectedRoomId: String?

    @State private var viewModel: (any RoomDirectoryViewModelProtocol)?
    @State private var query = ""
    @State private var searchTask: Task<Void, Never>?
    @State private var isJoining = false
    @State private var joiningRoomId: String?
    @State private var joinTask: Task<Void, Never>?

    var body: some View {
        #if os(macOS)
        SheetStack(title: "Public Rooms", search: $query, searchPrompt: "Name or alias") {
            page
        }
        .sheetFrame(width: 540, height: 560)
        #else
        page
            .navigationTitle("Public Rooms")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search Public Rooms")
            .onSubmit(of: .search) { performSearch() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .close) { dismiss() }
                }
            }
        #endif
    }

    private var page: some View {
        directoryContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: query) { _, newValue in
                debounceSearch(newValue)
            }
            // Closed while joining: the room still joins, but does not take
            // over the conversation that is open by then.
            .onDisappear { joinTask?.cancel() }
            .onAppear {
                // Once: coming back from a result keeps the search there was.
                guard viewModel == nil else { return }
                viewModel = matrixService.makeRoomDirectoryViewModel()
                searchTask?.cancel()
                searchTask = Task {
                    await viewModel?.search(query: query.isEmpty ? nil : query)
                }
            }
    }

    // MARK: - Directory Content

    @ViewBuilder
    private var directoryContent: some View {
        if let viewModel {
            if viewModel.rooms.isEmpty && viewModel.isSearching {
                ProgressView("Searching public rooms\u{2026}")
            } else if viewModel.rooms.isEmpty, let failure = viewModel.failure {
                ContentUnavailableView {
                    Label("Couldn\u{2019}t Load Public Rooms", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Try Again", action: performSearch)
                }
            } else if viewModel.rooms.isEmpty && !viewModel.isSearching {
                if query.isEmpty {
                    ContentUnavailableView(
                        "No Public Rooms Found",
                        systemImage: "building.2",
                        description: Text("No public rooms are available on this server.")
                    )
                } else {
                    ContentUnavailableView.search(text: query)
                }
            } else {
                roomList(viewModel)
            }
        } else {
            ContentUnavailableView(
                "Public Rooms Directory Unavailable",
                systemImage: "building.2",
                description: Text("Sign in to browse the public rooms directory.")
            )
        }
    }

    // MARK: - Room List

    private func roomList(_ viewModel: any RoomDirectoryViewModelProtocol) -> some View {
        List {
            Section {
                ForEach(viewModel.rooms) { room in
                    DirectoryRoomRow(
                        room: room,
                        isJoining: joiningRoomId == room.roomId,
                        onJoin: { joinRoom(room) }
                    )
                }

                if viewModel.failure != nil {
                    // By hand: the row below asks again as soon as it shows.
                    Button("Couldn\u{2019}t load more. Try Again") {
                        Task { await viewModel.loadMore() }
                    }
                } else if !viewModel.rooms.isEmpty, !viewModel.isAtEnd, !viewModel.isSearching {
                    HStack {
                        Spacer()
                        ProgressView()
                            .controlSize(.small)
                        Spacer()
                    }
                    .id(viewModel.rooms.count)
                    .onAppear {
                        Task { await viewModel.loadMore() }
                    }
                }
            } header: {
                Text(query.trimmingCharacters(in: .whitespaces).isEmpty
                     ? "Popular"
                     : "Results")
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #endif
    }

    // MARK: - Search Logic

    private func debounceSearch(_ text: String) {
        searchTask?.cancel()
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            performSearch()
        }
    }

    private func performSearch() {
        searchTask?.cancel()
        searchTask = Task {
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            await viewModel?.search(query: trimmed.isEmpty ? nil : trimmed)
        }
    }

    // MARK: - Join

    private func joinRoom(_ room: DirectoryRoom) {
        guard !isJoining else { return }
        isJoining = true
        joiningRoomId = room.roomId

        joinTask = Task {
            do {
                let idOrAlias = room.alias ?? room.roomId
                try await matrixService.joinRoom(idOrAlias: idOrAlias)

                let deadline = ContinuousClock.now + .seconds(10)
                while true {
                    try Task.checkCancellation()
                    if let joined = matrixService.rooms.first(where: {
                        $0.id == room.roomId || (room.alias != nil && $0.canonicalAlias == room.alias)
                    }) {
                        selectedRoomId = joined.id
                        break
                    }
                    guard ContinuousClock.now < deadline else {
                        throw NSError(domain: "RoomJoin", code: 1, userInfo: [
                            NSLocalizedDescriptionKey: "The room was joined, but has not appeared yet. Please try again shortly."
                        ])
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
                dismiss()
            } catch is CancellationError {
                // The directory was closed.
            } catch {
                errorReporter.report(.roomJoinFailed(error.readableDescription))
            }
            isJoining = false
            joiningRoomId = nil
        }
    }
}

// MARK: - Directory Room Row

/// A single row in the directory list showing the room avatar, name, topic,
/// member count, and a join button.
private struct DirectoryRoomRow: View {
    let room: DirectoryRoom
    var isJoining: Bool = false
    let onJoin: () -> Void

    var body: some View {
        HStack(spacing: UIArea.search.gap(12)) {
            avatar

            VStack(alignment: .leading, spacing: 2) {
                Text(room.name ?? room.alias ?? room.roomId)
                    .fontWeight(.medium)
                    .lineLimit(1)

                subtitle
                if room.memberCount > 0 {
                    Text("^[\(room.memberCount) member](inflect: true)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }

            joinButton
        }
        .padding(.vertical, UIArea.search.gap(4))
    }

    @ViewBuilder
    private var avatar: some View {
        if room.isSpace {
            AvatarView(
                name: room.name ?? room.roomId,
                mxcURL: room.avatarURL,
                size: UIArea.search.size(40),
                shape: AnyShape(.rect(cornerRadius: Radius.scaled(40) * 0.28)), symbol: "square.grid.2x2.fill"
            )
        } else {
            AvatarView(
                name: room.name ?? room.roomId,
                mxcURL: room.avatarURL,
                size: UIArea.search.size(40)
            )
        }
    }

    private var subtitle: some View {
        Group {
            if let topic = room.topic, !topic.isEmpty {
                Text(topic)
            } else if let alias = room.alias {
                Text(alias)
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    @ViewBuilder
    private var joinButton: some View {
        if isJoining {
            ProgressView()
                .controlSize(.small)
        } else {
            Button("Join", action: onJoin)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .accessibilityLabel("Join \(room.name ?? room.alias ?? room.roomId)")
        }
    }
}

// MARK: - Previews

#Preview("Public Rooms") {
    @Previewable @State var selected: String?

    RoomDirectoryView(selectedRoomId: $selected)
        .environment(\.matrixService, PreviewMatrixService())
}
