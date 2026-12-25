import Foundation

/// Messages of the sync that a room's unread count can be trusted to include.
/// The SDK hands over the message first and the count after it, with nothing
/// to say which count belongs to which message: so only after a while.
nonisolated struct SettledEvents {
    static let settle: TimeInterval = 5
    private static let perRoom = 16, rooms = 600

    private var noted: [String: [(id: String, at: Date)]] = [:]

    mutating func note(_ id: String, room: String, at date: Date) {
        guard noted[room]?.contains(where: { $0.id == id }) != true else { return }
        noted[room] = Array((noted[room, default: []] + [(id, date)]).suffix(Self.perRoom))
        if noted.count > Self.rooms, let other = noted.keys.first(where: { $0 != room }) { noted[other] = nil }
    }

    func ids(at now: Date) -> [String: [String]] {
        noted.compactMapValues { events in
            let ids = events.filter { now.timeIntervalSince($0.at) >= Self.settle }.map(\.id)
            return ids.isEmpty ? nil : ids
        }
    }
}
