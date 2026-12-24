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
import RelayKit
import SwiftUI

/// One person's conversations in the combined spaces, as one: their
/// messages in the order they came, each marked with the space it came
/// through. A reply goes to the conversation that heard from them last.
struct CombinedConversationView: View {
    /// Newest first: the first is the one that heard from them last.
    let rooms: [RoomSummary]
    /// Opens one conversation of them on its own.
    var openSeparately: (String) -> Void = { _ in }

    @Environment(\.matrixService) private var service
    @State private var models: [String: any TimelineViewModelProtocol] = [:]
    @State private var isLoading = true
    /// At the newest message, and back there after sending.
    @State private var position = ScrollPosition(edge: .bottom)
    /// Whether the newest message is in view: only then does a new one
    /// bring the view along, and not while reading further up.
    @State private var atBottom = true
    @State private var loadingEarlier = false

    @State private var visibilityTokens: [String: UUID] = [:]

    struct Entry: Identifiable {
        let message: TimelineMessage
        let roomId: String
        var id: String { roomId + "/" + message.id }
    }

    var body: some View {
        let all = entries
        let names = sourceNames
        let replyRoom = Self.replyRoom(in: all, rooms: rooms.filter { models[$0.id] != nil })
        ScrollView {
            LazyVStack(alignment: .leading, spacing: UIArea.message.gap(6)) {
                if models.values.contains(where: { !$0.hasReachedStart }) {
                    Button("Load Earlier Messages", systemImage: "arrow.up.circle") {
                        Task { await loadEarlier(anchor: all.first?.id) }
                    }
                    .disabled(loadingEarlier || isLoading)
                    .buttonStyle(.borderless)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, UIArea.message.gap(8))
                }
                ForEach(all) { entry in
                    VStack(alignment: entry.message.isOutgoing ? .trailing : .leading, spacing: 2) {
                        MessageView(message: entry.message)
                        Text(names[entry.roomId] ?? "")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, UIArea.message.gap(12))
                    }
                    .frame(maxWidth: .infinity, alignment: entry.message.isOutgoing ? .trailing : .leading)
                    // The space it came through is read with the message.
                    .accessibilityElement(children: .combine)
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, UIArea.message.gap(12))
            .padding(.horizontal, UIArea.message.gap(8))
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        // Earlier messages come in above without moving what is read.
        .defaultScrollAnchor(atBottom && !loadingEarlier ? .bottom : .top, for: .sizeChanges)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 60
        } action: { _, isAtBottom in
            atBottom = isAtBottom
        }
        .onChange(of: all.last?.id) {
            if atBottom && !loadingEarlier { position.scrollTo(edge: .bottom) }
        }
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            // Empty only once every conversation is read to its start.
            if all.isEmpty, isLoading || models.values.allSatisfy(\.hasReachedStart) {
                if isLoading {
                    ProgressView()
                } else {
                    ContentUnavailableView("No Messages", systemImage: "bubble.left.and.bubble.right",
                                           description: Text("Messages in these conversations show here."))
                }
            }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            // Its own view, so typing redraws the field, not every message.
            CombinedComposer(target: replyRoom.map { ($0.id, names[$0.id] ?? $0.name) }) {
                roomId, text in
                let sent = await send(text, to: roomId)
                if sent { withAnimation { position.scrollTo(edge: .bottom) } }
                return sent
            }
        }
        .navigationTitle(rooms.first?.name ?? "")
        .toolbar {
            ToolbarItem {
                Menu("Open Separately", systemImage: "rectangle.split.3x1") {
                    ForEach(rooms) { room in
                        Button(names[room.id] ?? room.name) { openSeparately(room.id) }
                    }
                }
            }
        }
        .onDisappear {
            for token in visibilityTokens.values {
                (service as? MatrixService)?.trackTimeline(token, roomId: nil)
            }
            visibilityTokens.removeAll()
        }
        // Reordering the same rooms must not restart the listeners.
        .task(id: Set(rooms.map(\.id))) { await load() }
    }

    /// All the conversations' messages, oldest first.
    private var entries: [Entry] {
        Self.merge(models.mapValues { $0.messages })
    }

    static func merge(_ timelines: [String: [TimelineMessage]]) -> [Entry] {
        timelines.flatMap { roomId, messages in
            messages.filter { !$0.eventID.isEmpty || $0.isOutgoing }.map { Entry(message: $0, roomId: roomId) }
        }
        // Stable sort preserves SDK order within a room, including local echo replacement.
        .sorted {
            ($0.message.timestamp, $0.roomId) < ($1.message.timestamp, $1.roomId)
        }
    }

    /// The conversation a reply goes to: the one whose last message from the
    /// person is newest, or else the one active last.
    static func replyRoom(in entries: [Entry], rooms: [RoomSummary]) -> RoomSummary? {
        let byID = Dictionary(rooms.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Follow the displayed order, skipping outgoing messages and bridge notices.
        for entry in entries.reversed() where !entry.message.isOutgoing {
            guard let room = byID[entry.roomId] else { continue }
            if let person = room.directUserId, person != entry.message.senderID { continue }
            return room
        }
        return rooms.first
    }

    /// What each conversation came through: its space's name.
    private var sourceNames: [String: String] {
        let spaces = service.spaces
        // A room listed twice, as while the list is being updated, must not trap.
        return Dictionary(rooms.map { room in
            (room.id, CombinedSpaces.shared.source(of: room, spaces: spaces)?.name ?? room.name)
        }, uniquingKeysWith: { first, _ in first })
    }

    private func load() async {
        var made: [String: any TimelineViewModelProtocol] = [:]
        // Asked of the app each time: it keeps a few timelines, and one it let
        // go would show no new messages.
        guard !Task.isCancelled else { return }
        isLoading = true
        for room in rooms where visibilityTokens[room.id] == nil {
            let token = UUID()
            visibilityTokens[room.id] = token
            (service as? MatrixService)?.trackTimeline(token, roomId: room.id)
        }
        for room in rooms {
            if let model = service.makeTimelineViewModel(roomId: room.id) {
                made[room.id] = model
            }
        }
        models = made
        defer { isLoading = false }
        await together(made.values.map { model in { await model.loadTimeline() } })
    }

    private func loadEarlier(anchor: String?) async {
        guard !loadingEarlier, !isLoading else { return }
        // The button is above the first row. Other rooms can insert below it,
        // so preserving distance from the bottom would move the reader.
        if let anchor { position.scrollTo(id: anchor, anchor: .top) }
        loadingEarlier = true
        defer { loadingEarlier = false }
        await together(models.values.filter { !$0.hasReachedStart }.map { model in { await model.loadMoreHistory() } })
    }

    /// Runs the loads side by side: each waits on its own room.
    private func together(_ work: [@MainActor () async -> Void]) async {
        let tasks = work.map { load in Task { @MainActor in await load() } }
        for task in tasks { await task.value }
    }

    /// Sends through the given conversation. False when it was not sent.
    private func send(_ text: String, to roomId: String) async -> Bool {
        // The app keeps a few timelines at a time: one let go meanwhile is
        // made again before sending through it.
        var model = models[roomId]
        if let current = service.makeTimelineViewModel(roomId: roomId), current !== model {
            await current.loadTimeline()
            models[roomId] = current
            model = current
        }
        // A combined conversation has several possible destinations. Resolve
        // explicit full IDs against only the room selected at submission.
        var mentions: [Mention] = []
        if text.contains("@"), text.contains(":") {
            let candidates = text.split(whereSeparator: \.isWhitespace).filter { $0.hasPrefix("@") && $0.contains(":") }
            if !candidates.isEmpty {
                guard let members = try? await service.fetchJoinedMembers(roomId: roomId) else { return false }
                let names = Dictionary(members.map { ($0.userId, $0.displayName ?? $0.userId) }, uniquingKeysWith: { first, _ in first })
                for word in candidates {
                    let id = String(word)
                    guard let name = names[id] else { continue }
                    mentions.append(Mention(offset: word.startIndex.utf16Offset(in: text), userId: id, displayName: name))
                }
            }
        }
        let message = ComposeViewModel.outgoingMessage(text: text, mentions: mentions)
        return await model?.send(text: message.text, inReplyTo: nil, mentionedUserIds: message.recipients) ?? false
    }
}

/// The message field of a combined conversation, and where a reply goes.
private struct CombinedComposer: View {
    /// The conversation a reply goes to, and what it came through.
    let target: (id: String, name: String)?
    @State private var draftTarget: (id: String, name: String)?
    private var destination: (id: String, name: String)? { draftTarget ?? target }
    let send: (String, String) async -> Bool

    @State private var draft = ""
    @State private var isSending = false
    @State private var sendFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: UIArea.message.gap(4)) {
            if let target = destination {
                Text("Replying through \(target.name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: UIArea.message.gap(8)) {
                TextField("Message or @user:server", text: Binding(
                    get: { draft },
                    set: { value in
                        if value.isEmpty || draft.isEmpty { draftTarget = value.isEmpty ? nil : target }
                        draft = value
                    }
                ), axis: .vertical)
                    .disabled(isSending || destination == nil)
                    .textFieldStyle(.plain)
                    .lineLimit(1...5)
                    .padding(.horizontal, UIArea.message.gap(12))
                    .padding(.vertical, UIArea.message.gap(8))
                    .background(.fill.tertiary, in: .rect(cornerRadius: Radius.scaled(18), style: .continuous))
                    .onSubmit(submit)
                Button("Send", systemImage: "arrow.up.circle.fill", action: submit)
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
                    .disabled(isSending || destination == nil || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(.horizontal, UIArea.message.gap(12))
        .padding(.vertical, UIArea.message.gap(6))
        .alert("Message not sent", isPresented: $sendFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending, let target = destination else { return }
        isSending = true
        Task {
            let sent = await send(target.id, text)
            isSending = false
            if sent {
                draft = ""
                draftTarget = nil
            } else {
                sendFailed = true
            }
        }
    }
}
