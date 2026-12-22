#if os(iOS)
import ActivityKit

nonisolated public struct FetchActivityAttributes: ActivityAttributes, Sendable {
    nonisolated public struct ContentState: Codable, Hashable, Sendable {
        public var roomsDone: Int
        public var roomsTotal: Int
        public var messages: Int
        public var state: String
        /// How it ended; nil while under way.
        public var outcome: Outcome?

        nonisolated public enum Outcome: String, Codable, Hashable, Sendable { case succeeded, stopped }

        /// How much is done, where it can be told.
        public var fraction: Double? {
            roomsTotal > 0 ? min(1, Double(roomsDone) / Double(roomsTotal)) : nil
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
