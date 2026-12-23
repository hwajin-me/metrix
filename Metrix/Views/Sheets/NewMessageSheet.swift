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

/// Starts a direct conversation with someone, found by name or by Matrix ID.
///
/// Until now a conversation could only be started with someone who already
/// shared a room. The homeserver's user directory answers a name with the
/// people it knows; a full `@user:server` ID works whether or not the
/// directory lists them.
struct NewMessageSheet: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.errorReporter) private var errorReporter

    @Environment(AppActions.self) private var appActions

    @Binding var selectedRoomId: String?

    @State private var query = ""
    @State private var results: [UserSearchResult] = []
    @State private var isSearching = false
    @State private var searchFailed = false
    @State private var isOpening = false
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var isFieldFocused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A complete Matrix ID typed by hand, offered even when the directory
    /// does not list it.
    private var typedUserId: String? {
        let id = trimmedQuery
        guard id.hasPrefix("@"), id.contains(":"), id.count > 3,
              !results.contains(where: { $0.userId == id }) else { return nil }
        return id
    }

    var body: some View {
        SheetStack(title: "New Message") {
            VStack(spacing: 0) {
                #if os(macOS)
                searchField
                    .padding(.horizontal, UIArea.pages.gap(12))
                    .frame(height: UIArea.pages.size(32))
                    .background(.fill.tertiary, in: .capsule)
                    .padding(.horizontal, UIArea.pages.gap(20))
                    .padding(.vertical, UIArea.pages.gap(8))
                #endif
                List {
                    #if os(iOS)
                    searchField
                    #endif
                    if trimmedQuery.isEmpty {
                        Section {
                            startRow("New Room", systemImage: "square.and.pencil") { appActions.showCreateRoom = true }
                            startRow("Join Room", systemImage: "person.badge.plus") { appActions.showJoinRoom = true }
                            startRow("Public Rooms", systemImage: "globe") { appActions.showRoomDirectory = true }
                        }
                        let people = matrixService.rooms.filter { $0.isDirect && $0.membership == .joined && !$0.isSpace }
                        if !people.isEmpty { Section("Suggestions") {
                            ForEach(people) { room in
                                Button {
                                    selectedRoomId = room.id
                                    dismiss()
                                } label: {
                                    HStack {
                                        ContactAvatarView(room: room, size: UIArea.pages.size(40))
                                        ContactNameText(room: room)
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint("Opens the conversation")
                            }
                        } }
                    } else {
                        resultsList
                    }
                }
                .disabled(isOpening)
                #if os(iOS)
                .listSectionSpacing(.compact)
                .contentMargins(.top, 12, for: .scrollContent)
                .scrollDismissesKeyboard(.interactively)
                #endif
            }
        }
        .sheetFrame(width: 440, height: 500)
        .onAppear { isFieldFocused = true }
        .onDisappear { searchTask?.cancel() }
    }

    private func startRow(
        _ title: LocalizedStringKey,
        systemImage: String,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button { presentNext(action) } label: {
            HStack(spacing: UIArea.pages.gap(10)) {
                Image(systemName: systemImage)
                    .foregroundStyle(.tint)
                    .frame(width: UIArea.pages.size(40), height: UIArea.pages.size(32))
                    .background(.tint.quaternary, in: .capsule)
                    .accessibilityHidden(true)
                Text(title)
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func presentNext(_ action: @escaping @MainActor () -> Void) {
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            action()
        }
    }

    private var searchField: some View {
        HStack {
            Text("To:").foregroundStyle(.secondary)
            TextField("Name or Matrix ID", text: $query, prompt: Text("Name or @user:server"))
                .textFieldStyle(.plain)
                .focused($isFieldFocused)
                .autocorrectionDisabled()
                .onSubmit { openFirst() }
            if isSearching {
                ProgressView()
                    .controlSize(.small)
            }
        }
        #if os(iOS)
        .font(.body)
        .frame(minHeight: 44)
        .textInputAutocapitalization(.never)
        #endif
        .onChange(of: query) { scheduleSearch() }
    }

    @ViewBuilder
    private var resultsList: some View {
        if results.isEmpty && typedUserId == nil {
            if errorReporter.needsSignIn {
                SignInAgainButton()
            } else if searchFailed {
                VStack(alignment: .leading, spacing: UIArea.pages.gap(6)) {
                    Text("Directory search unavailable").font(.headline)
                    Button("Try Again", systemImage: "arrow.clockwise") { scheduleSearch() }
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                }
            } else if trimmedQuery.count < 2 {
                Text("Enter at least two characters to search the directory.").foregroundStyle(.secondary)
            } else if !isSearching {
                ContentUnavailableView.search(text: trimmedQuery)
            }
        } else {
            Group {
                if let typedUserId {
                    UserResultRow(user: UserSearchResult(userId: typedUserId, displayName: nil, avatarURL: nil)) {
                        open(userId: typedUserId)
                    }
                }
                ForEach(results) { user in
                    UserResultRow(user: user) { open(userId: user.userId) }
                }
            }
            .disabled(isOpening)
        }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        searchFailed = false
        // What was found belongs to what was typed before.
        results = []
        let term = trimmedQuery
        guard term.count >= 2 else {
            results = []
            isSearching = false
            return
        }
        isSearching = true
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            do {
                let found = try await matrixService.searchUsers(term: term, limit: 20)
                guard !Task.isCancelled, term == trimmedQuery else { return }
                let me = matrixService.userId()
                results = found.filter { $0.userId != me }
            } catch {
                guard !Task.isCancelled, term == trimmedQuery else { return }
                searchFailed = true
            }
            isSearching = false
        }
    }

    private func openFirst() {
        if let typedUserId {
            open(userId: typedUserId)
        } else if !isSearching, let first = results.first {
            open(userId: first.userId)
        }
    }

    private func open(userId: String) {
        guard !isOpening else { return }
        isOpening = true
        Task {
            do {
                let roomId = try await matrixService.createDirectMessage(userId: userId)
                selectedRoomId = roomId
                dismiss()
            } catch {
                errorReporter.report(.dmCreationFailed(error.readableDescription))
                isOpening = false
            }
        }
    }
}

private struct UserResultRow: View {
    let user: UserSearchResult
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: UIArea.pages.gap(10)) {
                AvatarView(name: user.displayName ?? user.userId, mxcURL: user.avatarURL, size: UIArea.pages.size(40), colorID: user.userId)
                VStack(alignment: .leading, spacing: 2) {
                    Text(user.displayName ?? user.userId)
                        .lineLimit(1)
                    if user.displayName != nil {
                        Text(user.userId)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Starts a conversation")
    }
}
