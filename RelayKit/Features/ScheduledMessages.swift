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
                let loaded = try JSONDecoder().decode([ScheduledMessage].self, from: Data(contentsOf: self.url))
                guard loaded.count <= 200, loaded.allSatisfy({ $0.text.utf8.count <= 65536 }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                items = loaded
            }
        } catch { problem = error.localizedDescription }
    }
    /// Retry protected storage after the device has been unlocked.
    private func reloadIfNeeded() {
        guard problem != nil else { return }
        do {
            let loaded = try JSONDecoder().decode([ScheduledMessage].self, from: Data(contentsOf: url))
            guard loaded.count <= 200, loaded.allSatisfy({ $0.text.utf8.count <= 65536 }) else { return }
            items = loaded
            problem = nil
        } catch { problem = error.localizedDescription }
    }
    private func save(_ next: [ScheduledMessage]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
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
        guard problem == nil else { throw CocoaError(.fileReadUnknown) }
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
        guard problem == nil else { throw CocoaError(.fileReadUnknown) }
        try save(items.filter { $0.id != id })
    }
    public func removeAccount(_ account: String) {
        // Independent tombstone survives unreadable/protected queue storage.
        blockedAccounts.insert(account)
        reloadIfNeeded()
        guard problem == nil else { return }
        do { try save(items.filter { $0.accountUserId != account }) }
        catch { problem = error.localizedDescription }
    }
    public func due(account: String, now: Date = .now) -> [ScheduledMessage] {
        items.filter { $0.accountUserId == account && !blockedAccounts.contains(account) && $0.deliveryUncertain != true && ($0.attempts ?? 0) < 5 && $0.sendAt <= now && ($0.retryAt ?? .distantPast) <= now }.sorted { $0.sendAt < $1.sendAt }
    }
    public func sendDue(service: MatrixService, now: Date = .now, only id: UUID? = nil) async {
        reloadIfNeeded()
        guard problem == nil, case let .loggedIn(userId: account) = service.authState else { return }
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
                do { try save(next) } catch { problem = error.localizedDescription }
                continue
            }
            var next = items
            next[index].deliveryUncertain = true
            next[index].attempts = (next[index].attempts ?? 0) + 1
            do { try save(next) } catch { problem = error.localizedDescription; break }
            if await timeline.send(text: item.text, inReplyTo: item.inReplyTo, mentionedUserIds: item.mentionedUserIds ?? []) {
                do { try cancel(item.id) } catch { problem = error.localizedDescription; break }
            } else if let current = items.firstIndex(where: { $0.id == item.id }) {
                var failed = items
                failed[current].deliveryUncertain = false
                failed[current].retryAt = now.addingTimeInterval(60 * pow(2, Double(failed[current].attempts ?? 1)))
                do { try save(failed) } catch { problem = error.localizedDescription; break }
            }
        }
    }
}
