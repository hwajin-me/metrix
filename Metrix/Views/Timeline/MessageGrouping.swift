// Copyright 2026 Link Dupont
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

import Foundation
import RelayInterface

// MARK: - Grouping Info

/// Precomputed layout metadata for a single message within the timeline.
/// Built once per body evaluation by ``MessageRowBuilder/buildRows(for:hasReachedStart:)``
/// so the `ForEach` body doesn't need index-based lookups.
nonisolated struct MessageGroupInfo: Equatable, Sendable {
    var readerPreview: [String] = []
    var summarizesReadersInNextRow = false
    var hasReaders: Bool { summarizesReadersInNextRow || !readerPreview.isEmpty }
    var isFirst = false
    var showDateHeader = false
    var showGroupSpacer = false
    var isLastInGroup = true
    var showSenderName = false

    /// Whether this message's reply-to target is the immediately preceding
    /// message in the timeline. When `true`, the reply preview bubble can
    /// be omitted since the original message is already visible directly above.
    var replyIsAdjacentAbove = false

    nonisolated static func == (lhs: MessageGroupInfo, rhs: MessageGroupInfo) -> Bool {
        lhs.isFirst == rhs.isFirst
            && lhs.readerPreview == rhs.readerPreview
            && lhs.summarizesReadersInNextRow == rhs.summarizesReadersInNextRow
            && lhs.showDateHeader == rhs.showDateHeader
            && lhs.showGroupSpacer == rhs.showGroupSpacer
            && lhs.isLastInGroup == rhs.isLastInGroup
            && lhs.showSenderName == rhs.showSenderName
            && lhs.replyIsAdjacentAbove == rhs.replyIsAdjacentAbove
    }

    static let `default` = MessageGroupInfo()
}

/// A message bundled with its precomputed layout metadata, used as the
/// element type for the `ForEach` to avoid capturing the full groupInfo
/// dictionary or messages array in each row's closure.
nonisolated struct MessageRow: Identifiable, Equatable, Sendable {
    let message: TimelineMessage
    var info: MessageGroupInfo
    let isPaginationTrigger: Bool

    /// When non-nil, this row represents a collapsed group of consecutive
    /// system events. The ``message`` field holds the first event in the
    /// run (used for ID stability and date header computation).
    let collapsedSystemEvents: [TimelineMessage]?

    init(message: TimelineMessage, info: MessageGroupInfo, isPaginationTrigger: Bool, collapsedSystemEvents: [TimelineMessage]? = nil) {
        self.message = message
        self.info = info
        self.isPaginationTrigger = isPaginationTrigger
        self.collapsedSystemEvents = collapsedSystemEvents
    }

    var id: String { message.id }
    var newestEventID: String { collapsedSystemEvents?.last?.eventID ?? message.eventID }

    /// Whether the row may need another height than `other` did: anything but
    /// who sent it looking different, or who has read it.
    nonisolated func mayDifferInHeight(from other: MessageRow) -> Bool {
        func layout(_ row: MessageRow) -> (TimelineMessage, MessageGroupInfo) {
            var message = row.message
            message.senderAvatarURL = nil
            message.readByUserIds = []
            var info = row.info
            // The end of an outgoing run only changes the bubble's corner.
            // Incoming runs also toggle the sender picture.
            if message.isOutgoing { info.isLastInGroup = false }
            info.readerPreview = info.readerPreview.isEmpty ? [] : [""]
            info.summarizesReadersInNextRow = false
            return (message, info)
        }
        return self != other
            && (layout(self) != layout(other) || collapsedSystemEvents != other.collapsedSystemEvents)
    }

    nonisolated static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.message == rhs.message
            && lhs.info == rhs.info
            && lhs.isPaginationTrigger == rhs.isPaginationTrigger
            && lhs.collapsedSystemEvents == rhs.collapsedSystemEvents
    }
}

/// Reuse TimelineRowCache's array. The tables need display order and
/// constant-time ID lookup, not a second allocation of every MessageRow.
nonisolated struct TimelineRowOrder: RandomAccessCollection {
    let source: [MessageRow]
    private(set) var ids: [String] = []
    private var positions: [String: Int] = [:]
    private var offsets: [Int] = []
    private let newestFirst: Bool

    @MainActor init(_ source: [MessageRow] = [], newestFirst: Bool = false) {
        self.source = source
        self.newestFirst = newestFirst
        positions.reserveCapacity(source.count)
        ids.reserveCapacity(source.count)
        offsets.reserveCapacity(source.count)
        for offset in source.indices {
            let id = source[offset].id
            if let position = positions[id] {
                // Keep the latest value at the first displayed position.
                offsets[position] = offset
            } else {
                positions[id] = ids.count
                ids.append(id)
                offsets.append(offset)
            }
        }
        // Resolve duplicates before reversing so both platforms keep an
        // edited message in its original chronological position.
        if newestFirst { ids.reverse() }
    }

    var startIndex: Int { 0 }
    var endIndex: Int { offsets.count }
    subscript(position: Int) -> MessageRow {
        source[offsets[newestFirst ? offsets.count - 1 - position : position]]
    }
    subscript(id: String) -> MessageRow? { positions[id].map { source[offsets[$0]] } }
    // Only use direct indices when the complete old order is intact.
    // Rows inside the overlap can still have edits, grouping or receipt changes.
    func growthOffset(from old: TimelineRowOrder) -> Int? {
        guard count > old.count, !old.isEmpty else { return nil }
        if ids.starts(with: old.ids) { return 0 }
        let added = count - old.count
        return ids[added...].elementsEqual(old.ids) ? added : nil
    }

    // Return an OLD index so the caller can capture the surviving row's
    // own screen position before applying the new snapshot.
    func survivingAnchor(near index: Int, in next: TimelineRowOrder) -> Int? {
        guard ids.indices.contains(index), !next.isEmpty else { return nil }
        if next.index(for: ids[index]) != nil { return index }
        for delta in 1..<ids.count {
            let after = index + delta, before = index - delta
            if after < ids.count, next.index(for: ids[after]) != nil { return after }
            if before >= 0, next.index(for: ids[before]) != nil { return before }
            if after >= ids.count && before < 0 { break }
        }
        return nil
    }

    func index(for id: String) -> Int? {
        positions[id].map { newestFirst ? offsets.count - 1 - $0 : $0 }
    }
}

// MARK: - Row Builder

/// Namespace for timeline row construction and system event collapsing.
nonisolated enum MessageRowBuilder {
    /// The minimum number of consecutive system events required to collapse
    /// them into an expandable group.
    static let systemEventCollapseThreshold = 4

    /// Builds an array of ``MessageRow`` values, pairing each message with its
    /// precomputed grouping metadata. The result is passed to the table view
    /// representable so each cell receives its own lightweight `MessageRow`.
    ///
    /// Consecutive runs of system events that meet or exceed
    /// ``systemEventCollapseThreshold`` are merged into a single row with
    /// ``MessageRow/collapsedSystemEvents`` populated. Date boundaries split
    /// runs so that each collapsed group stays within a single date section.
    static func buildRows(
        for messages: [TimelineMessage],
        hasReachedStart: Bool,
        receiptSource: [TimelineMessage]? = nil,
        readerFilter: ReaderFilter = .init(),
        timeHeaders: TimeHeaderSpacing = .standard
    ) -> [MessageRow] {
        guard !messages.isEmpty else { return [] }
        let calendar = Calendar.current
        var result = [MessageRow]()
        result.reserveCapacity(messages.count)
        let readers = MessageReaders.previews(in: messages, receiptSource: receiptSource, filter: readerFilter)
        var systemRun = 0
        var needsCollapse = false

        for index in messages.indices {
            let message = messages[index]
            var info = MessageGroupInfo()

            info.readerPreview = readers[index]
            info.isFirst = index == 0

            // Date header
            if index == 0 {
                info.showDateHeader = true
            } else {
                info.showDateHeader = timeHeaders.separates(
                    messages[index - 1].timestamp, message.timestamp, calendar: calendar)
            }

            // Classify each boundary once, using the same local hour on
            // both sides. The last row keeps the default end-of-run flag.
            let system = message.isSystemEvent
            systemRun = system ? systemRun + 1 : 0
            if systemRun == systemEventCollapseThreshold { needsCollapse = true }
            if index > 0 {
                let previous = messages[index - 1]
                let previousSystem = previous.isSystemEvent
                let changedSender = previous.senderID != message.senderID
                let boundary = system || previousSystem || changedSender || info.showDateHeader
                result[index - 1].info.isLastInGroup = boundary
                if !boundary, previous.threadRootEventID == message.threadRootEventID,
                   !info.readerPreview.isEmpty, result[index - 1].info.readerPreview == info.readerPreview {
                    result[index - 1].info.readerPreview.removeAll()
                    result[index - 1].info.summarizesReadersInNextRow = true
                }
                info.showGroupSpacer = !system && !previousSystem && changedSender && !info.showDateHeader
                info.showSenderName = !message.isOutgoing && !system && boundary
            } else {
                info.showSenderName = !message.isOutgoing && !system
            }

            // Reply adjacency: skip the reply preview bubble when the
            // replied-to message is the one directly above.
            if let replyDetail = message.replyDetail, index > 0 {
                info.replyIsAdjacentAbove = messages[index - 1].eventID == replyDetail.eventID
            }

            result.append(MessageRow(
                message: message,
                info: info,
                isPaginationTrigger: false
            ))
        }

        return needsCollapse ? collapseSystemEventRuns(in: result) : result
    }

    /// Scans the row array for consecutive runs of system events and replaces
    /// runs that meet or exceed ``systemEventCollapseThreshold`` with a single
    /// collapsed row. Shorter runs pass through unchanged. Runs span across
    /// date boundaries so that long stretches of system events in quiet rooms
    /// collapse into a single expandable group.
    private static func collapseSystemEventRuns(in rows: [MessageRow]) -> [MessageRow] {
        var collapsed = [MessageRow]()
        collapsed.reserveCapacity(rows.count)

        var i = 0
        while i < rows.count {
            guard rows[i].message.isSystemEvent else {
                collapsed.append(rows[i])
                i += 1
                continue
            }

            // Found a system event — scan ahead for the full consecutive run,
            // ignoring date header boundaries.
            var runEnd = i + 1
            while runEnd < rows.count, rows[runEnd].message.isSystemEvent {
                runEnd += 1
            }

            let runLength = runEnd - i
            if runLength >= systemEventCollapseThreshold {
                let firstRow = rows[i]
                let events = rows[i..<runEnd].map(\.message)
                collapsed.append(MessageRow(
                    message: firstRow.message,
                    info: firstRow.info,
                    isPaginationTrigger: firstRow.isPaginationTrigger,
                    collapsedSystemEvents: events
                ))
            } else {
                collapsed.append(contentsOf: rows[i..<runEnd])
            }

            i = runEnd
        }

        return collapsed
    }
}


// Receipts move forward. Keep at most five distinct IDs per stream while
// walking backwards: three faces, one overflow indicator and a possible author.
nonisolated enum MessageReaders {
    // A receipt changes the preview for a whole range of messages. Reuse
    // the same array storage throughout that range, including author exclusions.
    private nonisolated struct Stream {
        var ids: [String] = []
        var faces: [String] = []
        var excluding: [String: [String]] = [:]

        mutating func add(_ readers: [String], filter: ReaderFilter) {
            guard ids.count < 5 else { return }
            let oldCount = ids.count
            for id in readers where !ids.contains(id) && filter.includes(id) {
                ids.append(id)
                if ids.count == 5 { break }
            }
            guard oldCount != ids.count else { return }
            faces = Array(ids.prefix(4))
            for author in faces { excluding[author] = ids.filter { $0 != author } }
        }
    }

    /// Visible messages are an ordered subsequence of the unfiltered source.
    /// Hidden events may still carry the only receipt for an earlier message.
    static func previews(in messages: [TimelineMessage], receiptSource: [TimelineMessage]? = nil,
                         filter: ReaderFilter = .init()) -> [[String]] {
        let source = receiptSource ?? messages
        var result = [[String]](repeating: [], count: messages.count)
        var main = Stream()
        var threads: [String: Stream] = [:]
        var remaining = messages.count
        let filtered = source.count != messages.count
        for message in source.reversed() {
            guard remaining > 0 else { break }
            let visible = !filtered || message.id == messages[remaining - 1].id
            if visible { remaining -= 1 }
            guard message.eventID.hasPrefix("$") else { continue }
            if let root = message.threadRootEventID {
                if !message.readByUserIds.isEmpty { threads[root, default: Stream()].add(message.readByUserIds, filter: filter) }
                if visible, !message.isSystemEvent, let stream = threads[root] {
                    result[remaining] = stream.excluding[message.senderID] ?? stream.faces
                }
            } else {
                if !message.readByUserIds.isEmpty { main.add(message.readByUserIds, filter: filter) }
                if visible, !main.faces.isEmpty, !message.isSystemEvent {
                    result[remaining] = main.excluding[message.senderID] ?? main.faces
                }
            }
        }
        return result
    }

    static func all(for target: TimelineMessage, in messages: [TimelineMessage], filter: ReaderFilter = .init()) -> [String] {
        guard target.eventID.hasPrefix("$") else { return [] }
        var seen: Set<String> = [target.senderID]
        var ids: [String] = []
        for message in messages.reversed() {
            if message.threadRootEventID == target.threadRootEventID && message.eventID.hasPrefix("$") {
                for id in message.readByUserIds where seen.insert(id).inserted && filter.includes(id) { ids.append(id) }
            }
            if message.id == target.id { return ids }
        }
        return []
    }
}

/// One cache per SwiftUI timeline identity. Constructing the parent view
/// again must not walk the history or briefly expose hidden system events.
@MainActor
final class TimelineRowCache {
    nonisolated struct Key: Equatable, Sendable {
        let version: UInt
        let reachedStart: Bool
        let membership: Bool
        let state: Bool
        var readerFilter = ReaderFilter()
        var timeHeaders = TimeHeaderSpacing.standard
    }

    nonisolated struct Snapshot: Sendable {
        let rows: [MessageRow]
        let membershipCount: Int
        /// Changes whenever the rows are built again, cheaper to watch than the rows.
        var revision: UInt = 0
        var changedIDs: Set<String>? = nil
    }

    private var entry: (Key, Snapshot)?
    private var builds: UInt = 0
    private var source: [TimelineMessage] = []
    private var positions: [String: Int] = [:]

    private struct Owned {
        weak var timeline: AnyObject?
        let cache: TimelineRowCache
    }
    /// Oldest first. A background insertion must not randomly displace a
    /// conversation that the user just visited.
    private static var recent: [Owned] = []

    static func shared(for timeline: AnyObject) -> TimelineRowCache {
        recent.removeAll { $0.timeline == nil }
        if let index = recent.firstIndex(where: { $0.timeline === timeline }) {
            let owned = recent.remove(at: index)
            recent.append(owned)
            return owned.cache
        }
        if recent.count >= 8 { recent.removeFirst() }
        let cache = TimelineRowCache()
        recent.append(Owned(timeline: timeline, cache: cache))
        return cache
    }

    /// A foreground snapshot always wins a race with speculative grouping.
    func preload(_ key: Key, messages: @autoclosure () -> [TimelineMessage],
                 isCurrent: () -> Bool) async {
        guard !Task.isCancelled, entry?.0 != key else { return }
        let incoming = messages()
        guard !incoming.isEmpty, incoming.count <= 512 else { return }
        let revision = builds
        let result = await Self.prepareRows(key, incoming: incoming)
        guard !Task.isCancelled, isCurrent(), revision == builds else { return }
        _ = install(result, for: key)
    }

    @concurrent private static func prepareRows(_ key: Key, incoming: [TimelineMessage]) async -> Grouped {
        group(key, incoming: incoming)
    }

    func snapshot(_ key: Key, changedIDs: Set<String>? = nil, messages: @autoclosure () -> [TimelineMessage]) -> Snapshot {
        if let entry, entry.0 == key { return entry.1 }
        let incoming = messages()
        if let previous = entry, let changedIDs,
           previous.0.reachedStart == key.reachedStart,
           previous.0.membership == key.membership, previous.0.state == key.state,
           previous.0.readerFilter == key.readerFilter, previous.0.timeHeaders == key.timeHeaders,
           key.membership, key.state, incoming.count == self.source.count,
           previous.1.rows.count == incoming.count {
            let source = incoming
            let indices = changedIDs.compactMap { positions[$0] }
            let safe = indices.count == changedIDs.count && indices.allSatisfy { index in
                let old = self.source[index], new = source[index]
                return old.id == new.id && !old.isSystemEvent && !new.isSystemEvent
                    && old.senderID == new.senderID && old.eventID == new.eventID && old.timestamp == new.timestamp
                    && old.threadRootEventID == new.threadRootEventID && old.readByUserIds == new.readByUserIds
            }
            if safe {
                var rows = previous.1.rows
                var affected = IndexSet()
                for index in indices {
                    affected.insert(integersIn: max(0, index - 1)..<min(source.count, index + 2))
                }
                for index in affected {
                    let start = max(0, index - 1), end = min(source.count, index + 2)
                    let local = MessageRowBuilder.buildRows(for: Array(source[start..<end]),
                        hasReachedStart: key.reachedStart, readerFilter: key.readerFilter, timeHeaders: key.timeHeaders)
                    var row = local[index - start]
                    row.info.isFirst = index == 0
                    row.info.readerPreview = rows[index].info.readerPreview
                    row.info.summarizesReadersInNextRow = rows[index].info.summarizesReadersInNextRow
                    rows[index] = row
                }
                let snapshot = Snapshot(rows: rows, membershipCount: previous.1.membershipCount,
                    revision: builds, changedIDs: Set(affected.map { source[$0].id }))
                builds &+= 1
                self.source = source
                entry = (key, snapshot)
                return snapshot
            }
        }
        return install(Self.group(key, incoming: incoming), for: key)
    }

    private nonisolated struct Grouped: Sendable {
        let source: [TimelineMessage]
        let positions: [String: Int]
        let rows: [MessageRow]
        let membershipCount: Int
    }

    private nonisolated static func group(_ key: Key, incoming: [TimelineMessage]) -> Grouped {
        let positions: [String: Int]
        let latest = Dictionary(incoming.enumerated().map { ($0.element.id, $0.offset) },
                                uniquingKeysWith: { _, last in last })
        let source: [TimelineMessage]
        if latest.count == incoming.count {
            source = incoming
            positions = latest
        } else {
            // A local echo may overlap the server copy. Keep the final value
            // at the ID's first position, as the table's row order does.
            var seen = Set<String>()
            source = incoming.compactMap { message in
                guard seen.insert(message.id).inserted, let index = latest[message.id] else { return nil }
                return incoming[index]
            }
            positions = Dictionary(uniqueKeysWithValues: source.enumerated().map { ($0.element.id, $0.offset) })
        }
        let visible: [TimelineMessage]
        if key.membership && key.state {
            visible = source
        } else {
            visible = source.filter {
                switch $0.kind {
                case .membership, .profileChange: key.membership
                case .stateEvent: key.state
                default: true
                }
            }
        }
        return Grouped(
            source: source, positions: positions,
            rows: MessageRowBuilder.buildRows(for: visible, hasReachedStart: key.reachedStart, receiptSource: source,
                                              readerFilter: key.readerFilter, timeHeaders: key.timeHeaders),
            membershipCount: source.lazy.filter { $0.kind == .membership }.count
        )
    }

    private func install(_ result: Grouped, for key: Key) -> Snapshot {
        let snapshot = Snapshot(rows: result.rows, membershipCount: result.membershipCount, revision: builds)
        builds &+= 1
        source = result.source
        positions = result.positions
        entry = (key, snapshot)
        return snapshot
    }
}

/// Presentation only. Never turn delivery, a bot notice or an implicit
/// receipt into a read receipt from a different Matrix account.
nonisolated struct ReaderFilter: Equatable, Sendable {
    static let bridgeKey = "readers.hideBridgeBots"
    static let customKey = "readers.hiddenIDs"
    static let known: Set<String> = ["imessagebot", "kakaotalkbot", "kakaobot"]
    let hideBridges: Bool
    let hidden: Set<String>

    init(hideBridges: Bool = true, custom: String = "") {
        self.hideBridges = hideBridges
        hidden = Set(custom.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    func includes(_ id: String) -> Bool {
        guard !hidden.contains(id) else { return false }
        guard hideBridges, id.first == "@", let colon = id.firstIndex(of: ":") else { return true }
        return !Self.known.contains(id[id.index(after: id.startIndex)..<colon].lowercased())
    }
}

/// How far apart messages must be for the time to show between them, as in
/// Messages: a new day always shows it.
nonisolated enum TimeHeaderSpacing: String, CaseIterable, Sendable {
    case fifteenMinutes
    case hour
    case threeHours
    case day

    static let key = "timeline.timeHeaders"
    static let standard = TimeHeaderSpacing.hour

    var label: String {
        switch self {
        case .fifteenMinutes: String(localized: "After 15 Minutes")
        case .hour: String(localized: "After an Hour")
        case .threeHours: String(localized: "After 3 Hours")
        case .day: String(localized: "Each Day Only")
        }
    }

    private var gap: TimeInterval? {
        switch self {
        case .fifteenMinutes: 15 * 60
        case .hour: 60 * 60
        case .threeHours: 3 * 60 * 60
        case .day: nil
        }
    }

    func separates(_ earlier: Date, _ later: Date, calendar: Calendar = .current) -> Bool {
        if !calendar.isDate(earlier, inSameDayAs: later) { return true }
        guard let gap else { return false }
        return later.timeIntervalSince(earlier) >= gap
    }
}
