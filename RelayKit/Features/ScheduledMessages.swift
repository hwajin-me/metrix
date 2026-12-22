import Foundation
import RelayInterface
import Observation

public nonisolated struct ScheduledMessage: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public let accountUserId: String
    public let roomId: String
    public let text: String
    public let inReplyTo: String?
    public var sendAt: Date

    public init(accountUserId: String, roomId: String, text: String, inReplyTo: String?, sendAt: Date) {
        self.accountUserId = accountUserId; self.roomId = roomId; self.text = text
        self.inReplyTo = inReplyTo; self.sendAt = sendAt
    }
}

@MainActor @Observable public final class ScheduledMessages {
    public static let shared = ScheduledMessages()
    public private(set) var items: [ScheduledMessage] = []
    public private(set) var problem: String?
    private let url: URL
    private var sending = false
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
    }
    public func add(_ item: ScheduledMessage) throws {
        reloadIfNeeded()
        guard problem == nil, items.count < 200, item.text.utf8.count <= 65536, !item.text.isEmpty else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try save(items + [item])
    }
    public func cancel(_ id: UUID) throws {
        reloadIfNeeded()
        guard problem == nil else { throw CocoaError(.fileReadUnknown) }
        try save(items.filter { $0.id != id })
    }
    public func removeAccount(_ account: String) {
        reloadIfNeeded()
        guard problem == nil else { return }
        do { try save(items.filter { $0.accountUserId != account }) }
        catch { problem = error.localizedDescription }
    }
    public func due(account: String, now: Date = .now) -> [ScheduledMessage] {
        items.filter { $0.accountUserId == account && $0.sendAt <= now }.sorted { $0.sendAt < $1.sendAt }
    }
    public func sendDue(service: MatrixService, now: Date = .now, only id: UUID? = nil) async {
        reloadIfNeeded()
        guard problem == nil, !sending, case let .loggedIn(userId: account) = service.authState else { return }
        sending = true
        defer { sending = false }
        let selected = id.map { id in items.filter { $0.id == id && $0.accountUserId == account } } ?? due(account: account, now: now)
        for item in selected {
            guard !Task.isCancelled, service.authState == .loggedIn(userId: account) else { break }
            guard items.contains(where: { $0.id == item.id }), let timeline = service.makeTimelineViewModel(roomId: item.roomId) else { continue }
            if await timeline.send(text: item.text, inReplyTo: item.inReplyTo, mentionedUserIds: []) {
                do { try cancel(item.id) } catch { problem = error.localizedDescription; break }
            }
        }
    }
}
