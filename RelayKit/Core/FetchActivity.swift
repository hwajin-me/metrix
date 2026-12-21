#if os(iOS)
import ActivityKit

nonisolated public struct FetchActivityAttributes: ActivityAttributes, Sendable {
    nonisolated public struct ContentState: Codable, Hashable, Sendable {
        public var roomsDone: Int
        public var roomsTotal: Int
        public var messages: Int
        public var state: String

        public init(roomsDone: Int, roomsTotal: Int, messages: Int, state: String) {
            self.roomsDone = roomsDone
            self.roomsTotal = roomsTotal
            self.messages = messages
            self.state = state
        }
    }
    public init() {}
}
#endif
