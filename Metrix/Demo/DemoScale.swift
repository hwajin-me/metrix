import Foundation

/// Indexed synthetic data. No user content or network access. A page is generated
/// on demand and both replica traversals share the same immutable source.
nonisolated enum DemoScale {
    static let spaces = 200_000
    static let rooms = spaces * 10
    static let messages = rooms * 100

    enum Kind: Int, CaseIterable, Sendable {
        case text, reaction, deleted, edited, file, image, video, voice, reply, unread
    }
    struct Event: Identifiable, Sendable {
        let id: Int
        let room: Int
        let kind: Kind
        let sender: Int
        let reader: Int?
        let target: Int?
        var space: Int { room / 10 }
        var group: Bool { room % 5 != 0 }
        var detail: String {
            switch kind {
            case .deleted: "Deleted · #\(id)"
            case .edited: "Original \(id) → Edited \(id)"
            case .reaction: "👍 → #\(target!)"
            case .reply: "Reply → #\(target!)"
            case .file: "Document-\(id).pdf"
            case .image: "Photo-\(id).jpg"
            case .video: "Video-\(id).mp4"
            case .voice: "Voice-\(id).m4a"
            default: "Message \(id)"
            }
        }
    }

    static func event(_ id: Int) -> Event {
        precondition((0..<messages).contains(id))
        let room = id / 100
        let kind = Kind(rawValue: id % 10)!
        let members = room % 5 == 0 ? 2 : 8
        let base = room * 8
        return Event(id: id, room: room, kind: kind, sender: base + id % members,
                     reader: kind == .unread ? nil : base + (id + 1) % members,
                     target: kind == .reply || kind == .reaction ? id - id % 10 : nil)
    }

    struct Summary: Equatable, Sendable {
        var count = 0
        var checksum: UInt64 = 0
        var kinds = Array(repeating: 0, count: Kind.allCases.count)
        var groups = 0
        var users = 0
        var readers = 0
        var valid: Bool {
            count == messages && groups == 1_600_000 && users == 13_600_000 &&
            readers == 180_000_000 && kinds.allSatisfy { $0 == messages / 10 }
        }
    }

    enum Failure: Error { case missing, mismatch }
    // Commit only complete blocks. An interrupted block is safe to replay.
    @concurrent static func scan(from start: Summary = Summary(), reverse: Bool,
        until end: Int = messages, progress: @Sendable (Summary) async -> Void = { _ in }) async throws -> Summary {
        var summary = start
        guard start.count >= 0, start.count <= end, end <= messages else { throw Failure.missing }
        while summary.count < end {
            try Task.checkCancellation()
            let limit = min(end, summary.count + 100_000)
            for offset in summary.count..<limit {
                let id = reverse ? messages - 1 - offset : offset
                let row = event(id)
                guard row.id == id, row.room == id / 100, row.space == id / 1000,
                      row.sender / 8 == row.room, row.target.map({ $0 < id && $0 / 100 == row.room }) ?? true
                else { throw Failure.missing }
                if id % 100 == 0 {
                    summary.groups += row.group ? 1 : 0
                    summary.users += row.group ? 8 : 2
                }
                summary.kinds[row.kind.rawValue] += 1
                summary.readers += row.reader == nil ? 0 : 1
                var key = UInt64(id) &* 0x9e3779b97f4a7c15
                key ^= UInt64(row.sender) << 32 ^ UInt64(row.reader ?? 0)
                key ^= UInt64(row.target ?? 0) << 8 ^ UInt64(row.kind.rawValue)
                summary.checksum &+= (key ^ (key >> 29)) &* 0xbf58476d1ce4e5b9
            }
            summary.count = limit
            await progress(summary)
        }
        return summary
    }
}
