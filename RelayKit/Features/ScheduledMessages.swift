import Foundation
import RelayInterface
import Observation

public nonisolated struct ScheduledMessage: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public let accountUserId: String
    public let roomId: String
    public let text: String
    public let inReplyTo: String?
    public var mentionedUserIds: [String]?
    public var attempts: Int?
    public var retryAt: Date?
    /// Persisted before SDK submission. Recovery holds uncertain sends for manual review.
    public var deliveryUncertain: Bool?
    public var sendAt: Date

    public init(accountUserId: String, roomId: String, text: String, inReplyTo: String?, sendAt: Date, mentionedUserIds: [String] = []) {
        self.accountUserId = accountUserId; self.roomId = roomId; self.text = text
        self.inReplyTo = inReplyTo; self.sendAt = sendAt
        self.mentionedUserIds = mentionedUserIds
    }
}

@MainActor @Observable public final class ScheduledMessages {
    public static let shared = ScheduledMessages()
    public private(set) var items: [ScheduledMessage] = []
    public private(set) var problem: String?
    private var quarantined = false
    public var canDismissProblem: Bool { quarantined && problem != nil }
    private struct QuarantinedQueue: LocalizedError {
        let url: URL
        var errorDescription: String? { "Rejected scheduled messages preserved in " + url.lastPathComponent }
    }
    public func dismissProblem() {
        guard quarantined else { return }
        problem = nil
    }
    private let url: URL
    private var inFlight: Set<UUID> = []
    public var onQueueChange: (() -> Void)?
    private var blockedAccounts: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "ScheduledMessages.blocked." + url.path) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "ScheduledMessages.blocked." + url.path) }
    }
    public var nextDue: Date? {
        items.filter { !blockedAccounts.contains($0.accountUserId) && $0.deliveryUncertain != true && ($0.attempts ?? 0) < 5 }
            .map { max($0.sendAt, $0.retryAt ?? .distantPast) }.min()
    }
    public init(url: URL? = nil) {
        self.url = url ?? URL.applicationSupportDirectory.appending(path: "ScheduledMessages/messages.json")
        do {
            if FileManager.default.fileExists(atPath: self.url.path) {
                let loaded = try Self.load(from: self.url)
                items = loaded
            }
        } catch {
            quarantined = error is QuarantinedQueue
            if quarantined { items = [] }
            problem = error.localizedDescription
        }
    }
    /// Retry protected storage after the device has been unlocked.
    private func reloadIfNeeded() {
        guard problem != nil, !quarantined else { return }
        do {
            let loaded = try Self.load(from: url)
            items = loaded
            problem = nil
        } catch {
            quarantined = error is QuarantinedQueue
            if quarantined { items = [] }
            problem = error.localizedDescription
        }
    }
    private static func valid(_ item: ScheduledMessage) -> Bool {
        func identifier(_ value: String, prefix: Character) -> Bool {
            value.first == prefix && value.utf8.count <= 255 && value.contains(":") &&
                !value.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) }
        }
        return identifier(item.accountUserId, prefix: "@") && identifier(item.roomId, prefix: "!") &&
            !item.text.isEmpty && item.text.utf8.count <= 65536 &&
            (item.inReplyTo.map { $0.hasPrefix("$") && $0.utf8.count <= 255 } ?? true) &&
            (item.mentionedUserIds ?? []).count <= 200 &&
            (item.mentionedUserIds ?? []).allSatisfy { identifier($0, prefix: "@") }
    }
    private static func load(from url: URL) throws -> [ScheduledMessage] {
        do {
            return try readValidated(from: url)
        } catch {
            if error is DecodingError || (error as NSError).domain == NSCocoaErrorDomain &&
                (error as NSError).code == CocoaError.fileReadCorruptFile.rawValue {
                // Preserve rejected data for recovery, without loading or overwriting it.
                var directory = url.deletingLastPathComponent()
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? directory.setResourceValues(values)
                let quarantine = directory.appendingPathComponent("rejected-" + UUID().uuidString + ".json")
                try FileManager.default.moveItem(at: url, to: quarantine)
                throw QuarantinedQueue(url: quarantine)
            }
            throw error
        }
    }
    private static func readValidated(from url: URL) throws -> [ScheduledMessage] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 16 * 1024 * 1024
        guard try handle.seekToEnd() <= UInt64(limit) else { throw CocoaError(.fileReadCorruptFile) }
        try handle.seek(toOffset: 0)
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CocoaError(.fileReadCorruptFile) }
        let loaded = try JSONDecoder().decode([ScheduledMessage].self, from: data)
        guard loaded.count <= 200, loaded.allSatisfy(valid) else { throw CocoaError(.fileReadCorruptFile) }
        return loaded
    }
    private func save(_ next: [ScheduledMessage]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var directory = url.deletingLastPathComponent()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        guard next.count <= 200, next.allSatisfy(Self.valid) else { throw CocoaError(.fileWriteInvalidFileName) }
        let data = try JSONEncoder().encode(next)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        items = next
        onQueueChange?()
    }
    public func add(_ item: ScheduledMessage) throws {
        reloadIfNeeded()
        guard (problem == nil || quarantined) else { throw CocoaError(.fileReadUnknown) }
        guard items.count < 200, items.filter({ $0.accountUserId == item.accountUserId }).count < 100 else {
            throw NSError(domain: "ScheduledMessages", code: 1, userInfo: [NSLocalizedDescriptionKey: "Scheduled message limit reached (100 per account, 200 per device). Cancel an item first."])
        }
        guard item.text.utf8.count <= 65536, !item.text.isEmpty else {
            throw NSError(domain: "ScheduledMessages", code: 2, userInfo: [NSLocalizedDescriptionKey: "Enter a message of at most 64 KB."])
        }
        // A newly scheduled item explicitly authorizes this signed-in account again.
        guard !blockedAccounts.contains(item.accountUserId) || !items.contains(where: { $0.accountUserId == item.accountUserId }) else {
            throw CocoaError(.fileReadUnknown)
        }
        try save(items + [item])
        blockedAccounts.remove(item.accountUserId)
    }
    public func cancel(_ id: UUID) throws {
        reloadIfNeeded()
        guard (problem == nil || quarantined) else { throw CocoaError(.fileReadUnknown) }
        try save(items.filter { $0.id != id })
    }
    public func removeAccount(_ account: String) {
        // Independent tombstone survives unreadable/protected queue storage.
        blockedAccounts.insert(account)
        reloadIfNeeded()
        guard (problem == nil || quarantined) else { return }
        do { try save(items.filter { $0.accountUserId != account }) }
        catch { quarantined = false; problem = error.localizedDescription }
    }
    public func due(account: String, now: Date = .now) -> [ScheduledMessage] {
        items.filter { $0.accountUserId == account && !blockedAccounts.contains(account) && $0.deliveryUncertain != true && ($0.attempts ?? 0) < 5 && $0.sendAt <= now && ($0.retryAt ?? .distantPast) <= now }.sorted { $0.sendAt < $1.sendAt }
    }
    public func sendDue(service: MatrixService, now: Date = .now, only id: UUID? = nil) async {
        reloadIfNeeded()
        guard service.hasLoadedRooms else { return }
        guard (problem == nil || quarantined), case let .loggedIn(userId: account) = service.authState else { return }
        let selected = id.map { id in items.filter { $0.id == id && $0.accountUserId == account } } ?? due(account: account, now: now)
        for item in selected {
            guard !Task.isCancelled, service.authState == .loggedIn(userId: account) else { break }
            guard !blockedAccounts.contains(account), !inFlight.contains(item.id),
                  let index = items.firstIndex(where: { $0.id == item.id }),
                  items[index].deliveryUncertain != true else { continue }
            inFlight.insert(item.id)
            defer { inFlight.remove(item.id) }
            guard let timeline = service.makeTimelineViewModel(roomId: item.roomId) else {
                var next = items
                next[index].attempts = 5
                do { try save(next) } catch { quarantined = false; problem = error.localizedDescription }
                continue
            }
            var next = items
            next[index].deliveryUncertain = true
            next[index].attempts = (next[index].attempts ?? 0) + 1
            do { try save(next) } catch { quarantined = false; problem = error.localizedDescription; break }
            if await timeline.send(text: item.text, inReplyTo: item.inReplyTo, mentionedUserIds: item.mentionedUserIds ?? []) {
                do { try cancel(item.id) } catch { quarantined = false; problem = error.localizedDescription; break }
            } else if let current = items.firstIndex(where: { $0.id == item.id }) {
                var failed = items
                failed[current].deliveryUncertain = false
                failed[current].retryAt = now.addingTimeInterval(60 * pow(2, Double(failed[current].attempts ?? 1)))
                do { try save(failed) } catch { quarantined = false; problem = error.localizedDescription; break }
            }
        }
    }
}
