#if os(iOS)
import ActivityKit
import Foundation

nonisolated public struct FetchActivityAttributes: ActivityAttributes, Sendable {
    nonisolated public struct ContentState: Codable, Hashable, Sendable {
        public var roomsDone: Int
        public var roomsTotal: Int
        public var messages: Int
        public var state: String
        /// How it ended; nil while under way.
        public var outcome: Outcome?
        public var retryID: String?
        public var filesDone: Int?
        public var filesTotal: Int?
        public var roomName: String?
        public var itemName: String?
        public var avatarJPEG: Data?
        public var detailOnly: Bool?

        /// Base64 and JSON escaping can expand even a small thumbnail.
        public var boundedPreview: Self {
            guard avatarJPEG != nil, (try? JSONEncoder().encode(self).count) ?? Int.max > 3600 else { return self }
            var textOnly = self
            textOnly.avatarJPEG = nil
            return textOnly
        }

        nonisolated public enum Outcome: String, Codable, Hashable, Sendable { case succeeded, stopped }

        /// Estimate one fast page per remaining room. Count actual pagination
        /// advances even before the first room finishes. Reserve final verification.
        public var processingUnits: (done: Int64, total: Int64) {
            let done = Int64(messages) + Int64(roomsDone) * 500
            return (done, done + Int64(max(0, roomsTotal - roomsDone)) * 500 + 1)
        }

        /// How much is done, where it can be told.
        public var fraction: Double? {
            if let filesDone, let filesTotal, filesTotal > 0 { return Double(filesDone) / Double(filesTotal) }
            return roomsTotal > 0 ? min(1, Double(roomsDone) / Double(roomsTotal)) : nil
        }

        public init(roomsDone: Int, roomsTotal: Int, messages: Int, state: String, outcome: Outcome? = nil) {
            self.roomsDone = roomsDone
            self.roomsTotal = roomsTotal
            self.messages = messages
            self.state = state
            self.outcome = outcome
        }
    }
    /// What is under way, such as "Fetching Message History".
    public var title: String
    public init(title: String) { self.title = title }
}
#endif
