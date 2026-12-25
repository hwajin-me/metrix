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

/// A quick-switch overlay for rapidly navigating between rooms.
///
/// Triggered by ⌘K, this view presents a floating panel with a search field
/// and a filtered list of joined rooms. The user can type to filter, use arrow
/// keys to navigate, and press Return to switch to the selected room.
struct QuickRoomSwitchView: View {
    @Environment(\.matrixService) private var matrixService
    @Binding var selectedRoomId: String?
    @Binding var isPresented: Bool
    /// Lists the conversations opened last, newest first, until something
    /// is typed. The one before the open one is chosen to begin with, so
    /// that ⌘E and Return go back to it.
    var showsRecent = false
    /// Opens a Space found by name. Without it, Spaces are not offered.
    var onSelectSpace: ((String) -> Void)?
    @Environment(AppActions.self) private var appActions

    @State private var filterText = ""
    @State private var highlightedIndex = 0
    /// The room under the highlight: the list may change while it is open.
    @State private var highlightedRoomId: String?
    @FocusState private var isTextFieldFocused: Bool

    private var filteredRooms: [RoomSummary] {
        let rooms = matrixService.rooms.filter { !$0.isInvited && !$0.isSpace }
        if filterText.isEmpty {
            guard showsRecent else { return rooms }
            let byId = Dictionary(rooms.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return RecentRooms.ids(account: matrixService.userId()).compactMap { byId[$0] }
        }
        let spaces = onSelectSpace == nil ? [] : matrixService.spaces.filter { !$0.isInvited }
        return RoomSearch.rank(rooms + spaces, for: filterText)
    }

    var body: some View {
        // Ranked once for each update, not once for each use.
        let rooms = filteredRooms
        VStack(spacing: 0) {
            filterField
            if rooms.isEmpty {
                ContentUnavailableView.search(text: filterText)
                    .frame(height: 200)
            } else {
                roomList(rooms)
            }
        }
        .frame(maxWidth: 560)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.scaled(28)))
        .shadow(color: .black.opacity(0.2), radius: 30, y: 12)
        .padding(.horizontal, UIArea.search.gap(16))
        .onAppear {
            highlightedIndex = initialIndex
            isTextFieldFocused = true
        }
        .onChange(of: filterText) {
            highlightedIndex = 0
            // Also when the index was 0 already: the room there is another now.
            highlightedRoomId = filteredRooms.first?.id
        }
        // ⌘E again steps through the list, as ⌘Tab does through apps.
        .onChange(of: appActions.showRecentRooms) { _, again in
            guard again else { return }
            appActions.showRecentRooms = false
            moveHighlight(by: 1, wraps: true)
        }
    }

    /// Where the highlight starts: past the open conversation, which heads
    /// the recent ones.
    private var initialIndex: Int {
        let rooms = filteredRooms
        return showsRecent && rooms.count > 1 && rooms.first?.id == selectedRoomId ? 1 : 0
    }

    // MARK: - Filter Field

    private var filterField: some View {
        HStack(spacing: UIArea.search.gap(8)) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(showsRecent ? "Recent Conversations" : "Quick Switch\u{2026}", text: $filterText)
                .textFieldStyle(.plain)
                .font(.title2)
                .focused($isTextFieldFocused)
                .onSubmit { confirmSelection() }
                .onKeyPress(.upArrow) { moveHighlight(by: -1); return .handled }
                .onKeyPress(.downArrow) { moveHighlight(by: 1); return .handled }
                .onKeyPress(.escape) { dismiss(); return .handled }
        }
        .padding(.horizontal, UIArea.search.gap(20))
        .padding(.vertical, UIArea.search.gap(16))
    }

    // MARK: - Room List

    private func roomList(_ rooms: [RoomSummary]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rooms.enumerated(), id: \.element.id) { index, room in
                        let active = highlightedRoomId.map { $0 == room.id } ?? (index == highlightedIndex)
                        Button { selectRoom(room) } label: {
                            QuickSwitchRow(room: room, isHighlighted: active).contentShape(.rect)
                        }
                        .id(room.id)
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .padding(.horizontal, UIArea.search.gap(10))
                .padding(.bottom, UIArea.search.gap(10))
            }
            .scrollIndicators(.hidden)
            // As tall as what it lists, up to seven and a half rows.
            .frame(height: min(CGFloat(rooms.count) * QuickSwitchRow.height + 10, QuickSwitchRow.height * 7.5))
            .onChange(of: highlightedRoomId) { _, id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
            .onChange(of: highlightedIndex, initial: true) { _, newIndex in
                guard newIndex >= 0, newIndex < rooms.count else {
                    highlightedRoomId = nil
                    return
                }
                highlightedRoomId = rooms[newIndex].id
            }
        }
    }

    // MARK: - Actions

    private func moveHighlight(by offset: Int, wraps: Bool = false) {
        let rooms = filteredRooms
        guard !rooms.isEmpty else { return }
        let current = rooms.firstIndex { $0.id == highlightedRoomId } ?? min(highlightedIndex, rooms.count - 1)
        let next = wraps ? (current + offset + rooms.count) % rooms.count : max(0, min(rooms.count - 1, current + offset))
        highlightedIndex = next
        highlightedRoomId = rooms[next].id
    }

    private func confirmSelection() {
        let rooms = filteredRooms
        // The room that was highlighted, wherever a sync has moved it since.
        if let highlightedRoomId, let room = rooms.first(where: { $0.id == highlightedRoomId }) {
            selectRoom(room)
        } else if highlightedIndex >= 0, highlightedIndex < rooms.count {
            selectRoom(rooms[highlightedIndex])
        }
    }

    private func selectRoom(_ room: RoomSummary) {
        if room.isSpace {
            onSelectSpace?(room.id)
        } else {
            selectedRoomId = room.id
        }
        dismiss()
    }

    private func dismiss() {
        isPresented = false
    }
}

// MARK: - Quick Switch Row

/// A single row in the quick-switch overlay, showing the room avatar, name,
/// and an optional canonical alias as the subtitle.
private struct QuickSwitchRow: View {
    let room: RoomSummary
    let isHighlighted: Bool

    static let height: CGFloat = 48

    var body: some View {
        HStack(spacing: UIArea.search.gap(12)) {
            ContactAvatarView(room: room, size: UIArea.search.size(32))

            VStack(alignment: .leading, spacing: 2) {
                Text(room.name)
                    .font(.body)
                    .fontWeight(.medium)
                    .lineLimit(1)

                if let alias = room.canonicalAlias {
                    Text(alias)
                        .font(.caption)
                        .opacity(0.7)
                        .lineLimit(1)
                }
            }

            Spacer()

            if isHighlighted {
                Image(systemName: "return")
                    .font(.caption)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, UIArea.search.gap(12))
        .frame(height: Self.height)
        .background(isHighlighted ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), in: .rect(cornerRadius: Radius.large, style: .continuous))
        .foregroundStyle(isHighlighted ? .white : .primary)
    }
}

// MARK: - Previews

#Preview("Quick Room Switch") {
    QuickRoomSwitchView(selectedRoomId: .constant(nil), isPresented: .constant(true))
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 600, height: 500)
}
