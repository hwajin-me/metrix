import Foundation
import RelayInterface

/// Takes the names and addresses out of an activity log that leaves the app.
/// The same person or room keeps the same stand-in, so the log still reads.
struct ActivityLogRedactor {
    private let names: [(name: String, id: String)]
    private var standIns: [String: String] = [:]
    private var counts: [String: Int] = [:]

    /// `rooms` has the names by room ID, a direct chat's being a person's.
    init(rooms: [String: String]) {
        names = rooms.map { ($0.value, $0.key) }.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
            // The longest first: a name can be part of another.
            .sorted { ($0.name.count, $1.id) > ($1.name.count, $0.id) }
    }

    static func redact(_ events: [ActivityEvent], rooms: [String: String]) -> [ActivityEvent] {
        var rooms = rooms
        // A room renamed or left since is still in the log by its old name.
        var former: [String: String] = [:]
        for event in events {
            guard let name = event.metadata["roomName"] else { continue }
            let id = event.roomId ?? name
            if rooms[id] == nil { rooms[id] = name } else if rooms[id] != name { former[id + "/" + name] = name }
        }
        var redactor = Self(rooms: rooms.merging(former) { first, _ in first })
        return events.map { redactor.redact($0) }
    }

    private mutating func redact(_ event: ActivityEvent) -> ActivityEvent {
        ActivityEvent(
            id: event.id, timestamp: event.timestamp, category: event.category, severity: event.severity,
            source: event.source, summary: redact(event.summary), detail: event.detail.map { redact($0) },
            roomId: event.roomId.map { standIn(for: $0, kind: "room") },
            metadata: Dictionary(uniqueKeysWithValues: event.metadata.map { key, value in (key, redact(value, of: key)) }))
    }

    private mutating func redact(_ value: String, of key: String) -> String {
        switch key {
        case "userId", "expected", "actual": standIn(for: value, kind: "user")
        case "roomId", "roomName": roomStandIn(value)
        case "deviceId": standIn(for: value, kind: "device")
        case "homeserver": standIn(for: value, kind: "server")
        default: redact(value)
        }
    }

    private mutating func roomStandIn(_ value: String) -> String {
        standIn(for: names.first { $0.name == value }.map { room($0.id) } ?? value, kind: "room")
    }

    /// The ID without the old name ``redact(_:rooms:)`` put behind it.
    private func room(_ id: String) -> String { id.split(separator: "/").first.map(String.init) ?? id }

    private mutating func redact(_ text: String) -> String {
        // The Mac's user is often called what the person is.
        var text = text.replacing(/\/Users\/[^\/\s]+/, with: "~")
        // With a server (`@user:server`), or without one, as events and newer rooms.
        for match in text.matches(of: /[@!#$][^\s:"',()\[\]<>]+:[A-Za-z0-9.\-]+(?::[0-9]+)?|[!$][A-Za-z0-9_\-]{20,}/).reversed() {
            let id = String(match.output)
            let kind = switch id.first { case "@": "user"; case "$": "event"; default: "room" }
            text.replaceSubrange(match.range, with: standIn(for: id, kind: kind))
        }
        for match in text.matches(of: /(https?|wss?):\/\/([^\s\/"'<>)\]]+)[^\s"'<>)\]]*/).reversed() {
            text.replaceSubrange(match.range, with: "\(match.output.1)://" + standIn(for: String(match.output.2), kind: "server"))
        }
        for (name, id) in names where text.contains(name) {
            // Whole words: a room called "a" is not every a.
            let pattern = "(?<!\\w)" + NSRegularExpression.escapedPattern(for: name) + "(?!\\w)"
            text = text.replacingOccurrences(of: pattern, with: standIn(for: room(id), kind: "room"), options: .regularExpression)
        }
        return text
    }

    private mutating func standIn(for value: String, kind: String) -> String {
        if let known = standIns[value] { return known }
        counts[kind, default: 0] += 1
        let new = "\(kind)-\(counts[kind]!)"
        standIns[value] = new
        return new
    }
}
