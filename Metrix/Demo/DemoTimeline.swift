// DemoTimeline.swift

import Foundation
import RelayInterface

/// A conversation of the demo: what is sent shows at once, is read, and gets
/// an answer a moment later.
@Observable
final class DemoTimeline: TimelineViewModelProtocol {
    private(set) var messages: [TimelineMessage]
    private(set) var messagesVersion: UInt = 0
    let isLoading = false
    let isLoadingMore = false
    let hasReachedStart = true
    let hasReachedEnd = true
    var firstUnreadMessageId: String?
    private(set) var typingUsers: [TypingUser] = []
    private(set) var timelineFocus: TimelineFocusState = .live

    /// Called after the messages change.
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored private let room: DemoRoom
    @ObservationIgnored private var threadRoot: String?
    @ObservationIgnored private let isThread: Bool
    @ObservationIgnored private var answering: Task<Void, Never>?
    @ObservationIgnored private var answers = 0

    init(room: DemoRoom) {
        self.room = room
        messages = room.messages
        isThread = false
    }

    init(threadIn room: DemoRoom) {
        self.room = room
        messages = []
        isThread = true
    }

    func beginUnreadTracking(count: Int) {
        guard count > 0, count <= messages.count else { return }
        firstUnreadMessageId = messages[messages.count - count].id
    }

    func loadTimeline() async {}

    func loadThreadTimeline(rootEventId: String) async {
        threadRoot = rootEventId
        messages = room.messages.filter { $0.id == rootEventId } + (room.threads[rootEventId] ?? [])
        for index in messages.indices { messages[index].threadSummary = nil }
        messagesVersion &+= 1
    }

    func loadMoreHistory() async {}
    func loadMoreFuture() async {}
    func focusOnEvent(eventId: String) async {
        guard messages.contains(where: { $0.eventID == eventId || $0.id == eventId }) else { return }
        timelineFocus = .focusedOnEvent(eventId)
    }
    func returnToLive() async { timelineFocus = .live }
    func sendFullyReadReceipt(upTo eventId: String) async {}

    func send(text: String, inReplyTo eventId: String?, mentionedUserIds: [String]) async -> Bool {
        append(message(text, replyingTo: eventId))
        answer()
        return true
    }

    /// Sample attachments show in the demo; the person's own files are left
    /// where they are.
    func sendAttachment(url: URL, caption: String?, inReplyTo: String?) async -> Bool {
        append(message("📎 " + (caption ?? url.lastPathComponent), replyingTo: inReplyTo))
        answer()
        return true
    }

    func sendVoiceMessage(
        url: URL, duration: TimeInterval, waveform: [UInt16], mimeType: String, inReplyTo: String?
    ) async -> Bool {
        append(message("🎤 Voice message", replyingTo: inReplyTo))
        return true
    }

    func edit(messageId: String, newText: String, mentionedUserIds: [String]) async -> Bool {
        change(messageId) {
            $0.body = newText
            $0.isEdited = true
        }
        return true
    }

    func toggleReaction(messageId: String, key: String) async {
        let me = DemoMatrixService.accountId
        change(messageId) { message in
            var senders = message.reactions.first { $0.key == key }?.senderIDs ?? []
            if senders.contains(me) { senders.removeAll { $0 == me } } else { senders.append(me) }
            let group = TimelineMessage.ReactionGroup(
                key: key, count: senders.count, senderIDs: senders, highlightedByCurrentUser: senders.contains(me)
            )
            if let index = message.reactions.firstIndex(where: { $0.key == key }) {
                if senders.isEmpty { message.reactions.remove(at: index) } else { message.reactions[index] = group }
            } else {
                message.reactions.append(group)
            }
        }
    }

    func redact(messageId: String, reason: String?) async {
        change(messageId) {
            $0.kind = .redacted
            $0.body = "This message was deleted"
            $0.mediaInfo = nil
            $0.reactions = []
        }
    }

    func retrySend(messageId: String) async { change(messageId) { $0.sendState = nil } }

    func cancelSend(messageId: String) async {
        messages.removeAll { $0.id == messageId }
        changed()
    }

    func pin(eventId: String) async {
        if !room.summary.pinnedEventIds.contains(eventId) { room.summary.pinnedEventIds.append(eventId) }
    }

    func unpin(eventId: String) async { room.summary.pinnedEventIds.removeAll { $0 == eventId } }

    func respondToPoll(pollStartEventId: String, answerIds: [String]) async {
        let me = DemoMatrixService.accountId
        change(pollStartEventId) { message in
            guard let poll = message.poll else { return }
            message.poll = TimelineMessage.Poll(
                question: poll.question,
                answers: poll.answers.map { answer in
                    let others = answer.voterIDs.filter { $0 != me }
                    return .init(id: answer.id, text: answer.text, voterIDs: answerIds.contains(answer.id) ? others + [me] : others)
                },
                maxSelections: poll.maxSelections, isDisclosed: poll.isDisclosed, endedAt: poll.endedAt
            )
        }
    }

    // MARK: - Changes

    private func message(_ text: String, replyingTo eventId: String?) -> TimelineMessage {
        let quoted = messages.first { $0.eventID == eventId && eventId != nil }
        return TimelineMessage(
            id: "$demo-\(UUID().uuidString)", senderID: DemoMatrixService.accountId, senderDisplayName: "You",
            body: text, timestamp: .now, isOutgoing: true,
            replyDetail: quoted.map {
                .init(eventID: $0.eventID, senderID: $0.senderID, senderDisplayName: $0.displayName, body: $0.body)
            }
        )
    }

    private func append(_ message: TimelineMessage) {
        messages.append(message)
        if isThread, let threadRoot { room.threads[threadRoot, default: []].append(message) }
        changed()
    }

    private func change(_ id: String, _ edit: (inout TimelineMessage) -> Void) {
        guard let index = messages.firstIndex(where: { $0.id == id || $0.eventID == id }) else { return }
        edit(&messages[index])
        changed()
    }

    private func changed() {
        messagesVersion &+= 1
        onChange()
    }

    /// Someone in the room reads what was sent, types, and answers.
    private func answer() {
        guard let peer = room.people.first else { return }
        answering?.cancel()
        answering = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, !Task.isCancelled else { return }
            if let last = self.messages.last, last.isOutgoing { self.change(last.id) { $0.readByUserIds = [peer.id] } }
            self.typingUsers = [TypingUser(id: peer.id, displayName: peer.name)]
            try? await Task.sleep(for: .seconds(1.6))
            self.typingUsers = []
            guard !Task.isCancelled else { return }
            let lines = room.answers
            self.append(TimelineMessage(
                id: "$demo-\(UUID().uuidString)", senderID: peer.id, senderDisplayName: peer.name,
                body: lines[self.answers % lines.count], timestamp: .now, isOutgoing: false
            ))
            self.answers += 1
        }
    }
}
