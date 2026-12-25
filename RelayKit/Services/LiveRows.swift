import Foundation
import RelayInterface

/// What arrived over the data channel while its Matrix events are on the way:
/// new messages, shown as rows, and changes, shown on the messages they are
/// for. Each gives way to the first matching event that has not already
/// replaced another, or is undone if none comes.
nonisolated struct LiveRows {
    private struct Entry {
        let row: TimelineMessage
        /// Events already shown when this arrived.
        let known: Set<String>
        let expires: ContinuousClock.Instant
        /// When it was sent, never later than its arrival.
        let sent: Date
    }

    private struct Change {
        let message: LiveMessage
        let sender: String
        /// May delete others' messages.
        let moderates: Bool
        let expires: ContinuousClock.Instant
    }

    private static let maximumRows = 30
    private static let maximumRowsPerSender = 10
    private static let maximumChanges = 200
    private static let maximumChangesPerSender = 40
    private static let maximumPictureBytes = 40 * 1024 * 1024
    /// Allows for sender and server clocks that differ a little.
    private static let skew: TimeInterval = 15

    private var entries: [Entry] = []
    private var changes: [Change] = []
    /// Rows as Matrix has them, by event, while a change is shown on them.
    private var originals: [String: (matrix: TimelineMessage, shown: TimelineMessage)] = [:]
    private var replacedBy = Set<String>()
    private var seen = Set<String>()
    /// Withdrawn before they were here: a picture takes longer than the word
    /// that it was discarded.
    private var withdrawn: [String: ContinuousClock.Instant] = [:]
    private(set) var pictures: [String: Data] = [:]

    var isEmpty: Bool { entries.isEmpty && changes.isEmpty }

    static func isLive(_ row: TimelineMessage) -> Bool { row.isLive }

    /// The timeline as Matrix has it, given what is shown.
    func matrix(from shown: [TimelineMessage]) -> [TimelineMessage] {
        shown.compactMap { row in
            if row.isLive { return nil }
            guard let original = originals[row.eventID], original.shown == row else { return row }
            return original.matrix
        }
    }

    /// Something other than a change was written on a shown row. Without this
    /// the row would no longer be known as one with a change on it.
    mutating func note(_ event: String, _ edit: (inout TimelineMessage) -> Void) {
        guard var original = originals[event] else { return }
        edit(&original.matrix)
        edit(&original.shown)
        originals[event] = original
    }

    /// Returns false when there is nothing new to show.
    mutating func add(_ message: LiveMessage, picture: Data, from sender: String, moderates: Bool = false,
                      after messages: [TimelineMessage],
                      now: Date = .now, clock: ContinuousClock.Instant = .now) -> Bool {
        if message.kind.isChange {
            guard changes.count < Self.maximumChanges,
                  changes.filter({ $0.sender == sender }).count < Self.maximumChangesPerSender,
                  seen.insert(sender + message.id).inserted else { return false }
            // The last word counts, as with the events.
            changes.removeAll {
                $0.sender == sender && $0.message.kind == message.kind
                    && (message.kind == .receipt || $0.message.target == message.target)
                    && (message.kind != .reaction || $0.message.values == message.values)
            }
            changes.append(Change(message: message, sender: sender, moderates: moderates, expires: clock.advanced(by: .seconds(30))))
            return true
        }
        guard entries.count < Self.maximumRows,
              entries.filter({ $0.row.senderID == sender }).count < Self.maximumRowsPerSender, seen.insert(sender + message.id).inserted,
              pictures.values.reduce(picture.count, { $0 + $1.count }) <= Self.maximumPictureBytes else { return false }
        if let until = withdrawn.removeValue(forKey: sender + "|" + (message.media?.name ?? message.body)), until > clock { return false }
        // Never the sender's ID, which another sender could repeat.
        let unique = UUID().uuidString
        let known = messages.last { $0.senderID == sender }
        var media: TimelineMessage.MediaInfo?
        if let info = message.media {
            let url = info.url ?? TimelineViewModel.livePicturePrefix + unique
            media = .init(mxcURL: url, mediaSourceJSON: info.source, filename: info.name, mimetype: info.mimetype,
                          width: info.width, height: info.height, size: info.size ?? (picture.isEmpty ? nil : UInt64(picture.count)),
                          caption: message.body.isEmpty || message.kind == .sticker ? nil : message.body, duration: info.duration,
                          isVoiceMessage: info.isVoice ?? false, waveform: info.waveform)
            if !picture.isEmpty { pictures[url] = picture }
        }
        let reply = message.replyTo.flatMap { target in messages.last { $0.eventID == target } }
        var row = TimelineMessage(
            id: TimelineMessage.livePrefix + unique, senderID: sender, senderDisplayName: known?.senderDisplayName,
            senderAvatarURL: known?.senderAvatarURL, body: message.media?.name ?? message.body, timestamp: now,
            isOutgoing: false, kind: Self.kind(message.kind), mediaInfo: media,
            replyDetail: reply.map {
                .init(eventID: $0.eventID, senderID: $0.senderID, senderDisplayName: $0.senderDisplayName, body: $0.body)
            }
        )
        row.formattedBody = message.formattedBody
        row.threadRootEventID = message.thread
        row.location = message.geoURI.map { .init(geoURI: $0, description: message.body.isEmpty ? nil : message.body) }
        row.poll = message.poll.map {
            .init(question: message.body, answers: $0.answers.map { .init(id: $0.id, text: $0.text, voterIDs: []) },
                  maxSelections: $0.maxSelections, isDisclosed: $0.isDisclosed, endedAt: nil)
        }
        row.hasUnresolvedReply = message.replyTo != nil && reply == nil
        entries.append(Entry(row: row, known: Set(messages.suffix(64).map(\.eventID)),
                             expires: clock.advanced(by: .seconds(media == nil ? 30 : 90)),
                             sent: min(now, max(Date(timeIntervalSince1970: message.sent), now.addingTimeInterval(-120)))))
        return true
    }

    private static func kind(_ kind: LiveMessage.Kind) -> TimelineMessage.Kind {
        switch kind {
        case .emote: .emote
        case .notice: .notice
        case .image: .image
        case .video: .video
        case .audio: .audio
        case .file: .file
        case .sticker: .sticker
        case .location: .location
        case .poll: .poll
        default: .text
        }
    }

    /// The sender discarded it before it became an event.
    mutating func withdraw(_ text: String, from sender: String, clock: ContinuousClock.Instant = .now) -> Bool {
        guard let index = entries.lastIndex(where: { $0.row.senderID == sender && ($0.row.mediaInfo?.filename ?? $0.row.body) == text }) else {
            if withdrawn.count >= 64 { withdrawn.removeAll() }
            withdrawn[sender + "|" + text] = clock.advanced(by: .seconds(60))
            return false
        }
        forget(entries.remove(at: index).row)
        return true
    }

    /// The timeline as Matrix has it with whatever is still waiting.
    mutating func merge(into messages: [TimelineMessage]) -> [TimelineMessage] {
        originals = [:]
        guard !isEmpty else { return messages }
        let recent = messages.suffix(64)
        var waiting: [Entry] = []
        for entry in entries {
            if let event = recent.first(where: { matches($0, entry) }) {
                replacedBy.insert(event.eventID)
                forget(entry.row)
            } else {
                waiting.append(entry)
            }
        }
        entries = waiting
        var shown = messages
        changes.removeAll { change in Self.apply(change.message, from: change.sender, moderates: change.moderates, to: &shown) }
        if !changes.isEmpty {
            for (matrix, row) in zip(messages, shown) where matrix != row { originals[row.eventID] = (matrix, row) }
        }
        return shown + entries.map(\.row)
    }

    /// Returns true once Matrix shows the change itself, or never will.
    private static func apply(_ message: LiveMessage, from sender: String, moderates: Bool, to rows: inout [TimelineMessage]) -> Bool {
        guard let target = message.target, let index = rows.lastIndex(where: { $0.eventID == target }) else { return false }
        switch message.kind {
        case .edit:
            guard rows[index].senderID == sender, [.text, .emote, .notice].contains(rows[index].kind) else { return true }
            if rows[index].body == message.body { return true }
            rows[index].body = message.body
            rows[index].formattedBody = message.formattedBody
            rows[index].attributedBody = nil
            rows[index].isEdited = true
        case .reaction:
            guard let key = message.values?.first, rows[index].kind != .redacted else { return true }
            let group = rows[index].reactions.firstIndex { $0.key == key }
            let has = group.map { rows[index].reactions[$0].senderIDs.contains(sender) } ?? false
            guard has == (message.isRemoved == true) else { return true }
            var senders = group.map { rows[index].reactions[$0].senderIDs } ?? []
            if has { senders.removeAll { $0 == sender } } else { senders.append(sender) }
            let mine = group.map { rows[index].reactions[$0].highlightedByCurrentUser } ?? false
            let changed = TimelineMessage.ReactionGroup(key: key, count: senders.count, senderIDs: senders, highlightedByCurrentUser: mine)
            if let group {
                if senders.isEmpty { rows[index].reactions.remove(at: group) } else { rows[index].reactions[group] = changed }
            } else {
                rows[index].reactions.append(changed)
            }
        case .redaction:
            guard rows[index].kind != .redacted, rows[index].senderID == sender || moderates else { return true }
            rows[index].kind = .redacted
            rows[index].body = "This message was deleted"
            rows[index].formattedBody = nil
            rows[index].attributedBody = nil
            rows[index].mediaInfo = nil
            rows[index].location = nil
            rows[index].poll = nil
            rows[index].reactions = []
        case .vote:
            guard let poll = rows[index].poll, !poll.hasEnded, let values = message.values, values.count <= poll.maxSelections else { return true }
            let chosen = Set(values).intersection(poll.answers.map(\.id))
            guard poll.answers.contains(where: { $0.voterIDs.contains(sender) != chosen.contains($0.id) }) else { return true }
            rows[index].poll = .init(question: poll.question, answers: poll.answers.map { answer in
                .init(id: answer.id, text: answer.text,
                      voterIDs: answer.voterIDs.filter { $0 != sender } + (chosen.contains(answer.id) ? [sender] : []))
            }, maxSelections: poll.maxSelections, isDisclosed: poll.isDisclosed, endedAt: nil)
        case .endPoll:
            guard let poll = rows[index].poll, !poll.hasEnded, rows[index].senderID == sender || moderates else { return true }
            rows[index].poll = .init(question: poll.question, answers: poll.answers, maxSelections: poll.maxSelections,
                                     isDisclosed: poll.isDisclosed, endedAt: min(.now, Date(timeIntervalSince1970: message.sent)))
        case .receipt:
            let before = rows.lastIndex { $0.readByUserIds.contains(sender) }
            guard before.map({ $0 < index }) ?? true, rows[index].senderID != sender else { return true }
            if let before { rows[before].readByUserIds.removeAll { $0 == sender } }
            rows[index].readByUserIds.append(sender)
        default: return true
        }
        return false
    }

    private func matches(_ event: TimelineMessage, _ entry: Entry) -> Bool {
        let row = entry.row
        guard event.senderID == row.senderID, event.eventID.hasPrefix("$"), !replacedBy.contains(event.eventID), event.kind == row.kind,
              !entry.known.contains(event.eventID) || event.timestamp > entry.sent.addingTimeInterval(-Self.skew) else { return false }
        switch row.kind {
        case .image, .video, .audio, .file: return event.mediaInfo?.filename == row.mediaInfo?.filename
        case .sticker: return event.mediaInfo?.mxcURL == row.mediaInfo?.mxcURL
        case .location: return event.location?.geoURI == row.location?.geoURI
        case .poll: return event.poll?.question == row.poll?.question
        default: return event.body == row.body
        }
    }

    mutating func expire(clock: ContinuousClock.Instant = .now) -> Bool {
        let expired = entries.filter { $0.expires <= clock }, before = changes.count
        for entry in expired { forget(entry.row) }
        entries.removeAll { $0.expires <= clock }
        changes.removeAll { $0.expires <= clock }
        return !expired.isEmpty || changes.count != before
    }

    private mutating func forget(_ row: TimelineMessage) {
        if let url = row.mediaInfo?.mxcURL { pictures[url] = nil }
    }

    mutating func removeAll() {
        entries.removeAll()
        changes.removeAll()
        originals.removeAll()
        pictures.removeAll()
        replacedBy.removeAll()
        seen.removeAll()
        withdrawn.removeAll()
    }
}
