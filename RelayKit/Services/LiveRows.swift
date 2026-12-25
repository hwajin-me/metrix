import Foundation
import RelayInterface

/// Messages shown from the data channel while their Matrix events are on the
/// way. Each gives way to the first matching event that has not already
/// replaced another, or disappears if none comes.
nonisolated struct LiveRows {
    private struct Entry {
        let row: TimelineMessage
        /// Events already shown when this arrived.
        let known: Set<String>
        let expires: ContinuousClock.Instant
        /// When it was sent, never later than its arrival.
        let sent: Date
    }

    private static let maximumRows = 30
    private static let maximumRowsPerSender = 10
    private static let maximumPictureBytes = 40 * 1024 * 1024
    /// Allows for sender and server clocks that differ a little.
    private static let skew: TimeInterval = 15

    private var entries: [Entry] = []
    private var replacedBy = Set<String>()
    private var seen = Set<String>()
    private(set) var pictures: [String: Data] = [:]

    var isEmpty: Bool { entries.isEmpty }

    static func isLive(_ row: TimelineMessage) -> Bool { row.isLive }

    /// Returns false when there is nothing new to show.
    mutating func add(_ message: LiveMessage, picture: Data, from sender: String, after messages: [TimelineMessage],
                      now: Date = .now, clock: ContinuousClock.Instant = .now) -> Bool {
        guard entries.count < Self.maximumRows,
              entries.filter({ $0.row.senderID == sender }).count < Self.maximumRowsPerSender, seen.insert(sender + message.id).inserted,
              pictures.values.reduce(picture.count, { $0 + $1.count }) <= Self.maximumPictureBytes else { return false }
        // Never the sender's ID, which another sender could repeat.
        let unique = UUID().uuidString
        let id = TimelineMessage.livePrefix + unique
        let known = messages.last { $0.senderID == sender }
        var media: TimelineMessage.MediaInfo?
        if let info = message.picture {
            let url = TimelineViewModel.livePicturePrefix + unique
            media = .init(mxcURL: url, filename: info.name, mimetype: info.mimetype, width: info.width,
                          height: info.height, size: UInt64(picture.count),
                          caption: message.body.isEmpty ? nil : message.body)
            pictures[url] = picture
        }
        let reply = message.replyTo.flatMap { target in messages.last { $0.eventID == target } }
        var row = TimelineMessage(
            id: id, senderID: sender, senderDisplayName: known?.senderDisplayName,
            senderAvatarURL: known?.senderAvatarURL, body: message.picture?.name ?? message.body, timestamp: now,
            isOutgoing: false, kind: media == nil ? .text : .image, mediaInfo: media,
            replyDetail: reply.map {
                .init(eventID: $0.eventID, senderID: $0.senderID, senderDisplayName: $0.senderDisplayName, body: $0.body)
            }
        )
        row.hasUnresolvedReply = message.replyTo != nil && reply == nil
        entries.append(Entry(row: row, known: Set(messages.suffix(64).map(\.eventID)), expires: clock.advanced(by: .seconds(media == nil ? 30 : 90)),
                             sent: min(now, max(Date(timeIntervalSince1970: message.sent), now.addingTimeInterval(-120)))))
        return true
    }

    /// The sender discarded it before it became an event.
    mutating func withdraw(_ text: String, from sender: String) -> Bool {
        guard let index = entries.lastIndex(where: { $0.row.senderID == sender && $0.row.body == text }) else { return false }
        forget(entries.remove(at: index).row)
        return true
    }

    /// The event timeline with whatever is still waiting after it.
    mutating func merge(into messages: [TimelineMessage]) -> [TimelineMessage] {
        guard !entries.isEmpty else { return messages }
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
        return messages + entries.map(\.row)
    }

    private func matches(_ event: TimelineMessage, _ entry: Entry) -> Bool {
        let row = entry.row
        guard event.senderID == row.senderID, event.eventID.hasPrefix("$"), !replacedBy.contains(event.eventID),
              !entry.known.contains(event.eventID) || event.timestamp > entry.sent.addingTimeInterval(-Self.skew),
              (event.kind == .image) == (row.kind == .image) else { return false }
        return row.kind == .image ? event.mediaInfo?.filename == row.mediaInfo?.filename : event.body == row.body
    }

    mutating func expire(clock: ContinuousClock.Instant = .now) -> Bool {
        let expired = entries.filter { $0.expires <= clock }
        for entry in expired { forget(entry.row) }
        entries.removeAll { $0.expires <= clock }
        return !expired.isEmpty
    }

    private mutating func forget(_ row: TimelineMessage) {
        if let url = row.mediaInfo?.mxcURL { pictures[url] = nil }
    }

    mutating func removeAll() {
        entries.removeAll()
        pictures.removeAll()
        replacedBy.removeAll()
        seen.removeAll()
    }
}
