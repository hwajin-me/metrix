import Foundation
import Observation
import RelayInterface

/// A conversation the user chose to leave, not yet left on the server.
public nonisolated struct PendingRoomLeave: Codable, Identifiable, Equatable, Sendable {
    public let accountUserId: String
    public let roomId: String
    public let roomName: String
    /// When the undo time is over and the server is told.
    public var leaveAt: Date
    public var attempts = 0

    public var id: String { roomId }
}

/// Holds back leaving a conversation for a few seconds, so it can be undone.
///
/// The conversation is hidden at once and the choice saved on this device
/// before that, so it outlives the app being quit. Leaving a private
/// conversation cannot be taken back once the server knows of it, which is
/// why nothing is sent until the time is over.
@MainActor @Observable public final class PendingRoomLeaves {
    public static let shared = PendingRoomLeaves()
    /// Time to undo, in seconds.
    public nonisolated static let undoSeconds: TimeInterval = 10
    nonisolated static let maxAttempts = 8
    /// A choice this old, from a device long unused, is no longer acted on.
    nonisolated static let maxAge: TimeInterval = 7 * 24 * 3600

    public private(set) var items: [PendingRoomLeave] = []
    /// Being sent to the server: too late to undo.
    public private(set) var leaving: Set<String> = []

    @ObservationIgnored private let url: URL
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private weak var service: (any MatrixServiceProtocol)?
    @ObservationIgnored private var onFailure: (@MainActor (PendingRoomLeave, any Error) -> Void)?
    @ObservationIgnored private var observers: [(owner: () -> AnyObject?, changed: () -> Void)] = []

    public init(url: URL? = nil) {
        self.url = url ?? URL.applicationSupportDirectory.appending(path: "PendingRoomLeaves/leaves.json")
        load()
    }

    // MARK: - Choices

    /// Hides the conversation and leaves it once the undo time is over.
    /// Throws, changing nothing, when the choice cannot be saved.
    public func leave(roomId: String, name: String, account: String, now: Date = .now) throws {
        load()
        guard !leaving.contains(roomId), !items.contains(where: { $0.roomId == roomId && $0.accountUserId == account }) else { return }
        try update(items + [PendingRoomLeave(
            accountUserId: account, roomId: roomId, roomName: name,
            leaveAt: now.addingTimeInterval(Self.undoSeconds)
        )])
    }

    /// Keeps the conversation. False when it is already being left.
    @discardableResult
    public func undo(roomId: String, account: String?) -> Bool {
        guard !leaving.contains(roomId),
              let item = items.first(where: { $0.roomId == roomId && $0.accountUserId == account }) else { return false }
        remove(item)
        return true
    }

    /// Rooms of `account` to keep out of its list.
    public func hiddenRooms(account: String?) -> Set<String> {
        guard !items.isEmpty, let account else { return [] }
        return Set(items.lazy.filter { $0.accountUserId == account }.map(\.roomId))
    }

    /// What can still be undone, newest first.
    public func undoable(account: String?) -> [PendingRoomLeave] {
        items.filter { $0.accountUserId == account && !leaving.contains($0.roomId) }.reversed()
    }

    // MARK: - Leaving

    /// Leaves through `service` from now on, whichever windows are open.
    public func attach(
        to service: any MatrixServiceProtocol,
        onFailure: @escaping @MainActor (PendingRoomLeave, any Error) -> Void
    ) {
        self.service = service
        self.onFailure = onFailure
        load()
        schedule()
    }

    /// Calls `changed` whenever the hidden rooms change, as long as `owner` lives.
    public func observe(_ owner: AnyObject, _ changed: @escaping () -> Void) {
        observers.append(({ [weak owner] in owner }, changed))
    }

    /// Leaves the conversations whose time is over. Without a connection they
    /// stay hidden, and can still be undone, until there is one.
    public func leaveDue(now: Date = .now) async {
        load()
        guard let service, service.syncState == .running, service.hasLoadedRooms,
              let account = service.userId() else { return }
        for item in items where item.accountUserId == account && item.leaveAt <= now && !leaving.contains(item.roomId) {
            // An earlier one took its time, and this one may have been undone meanwhile.
            guard items.contains(item) else { continue }
            await send(item, through: service)
        }
    }

    /// Before a sign-out: leaves what is still waiting, without its undo time,
    /// as nothing on this device can do so later. Waits a few seconds at most.
    public func finish(limit: Duration = .seconds(5)) async {
        timer?.cancel()
        // The account is already signed out for the rest of the app, so it is
        // asked of the service, whose client is still there.
        let account = service?.userId()
        let waiting = items.filter { !leaving.contains($0.roomId) && (account == nil || $0.accountUserId == account) }
        if let service, !waiting.isEmpty || !leaving.isEmpty {
            let work = Task {
                for item in waiting where !Task.isCancelled { try? await service.leaveRoom(id: item.roomId) }
                // One already on its way needs the client as well.
                while !self.leaving.isEmpty, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            }
            let (done, end) = AsyncStream<Void>.makeStream()
            Task { await work.value; end.finish() }
            let timeout = Task { try? await Task.sleep(for: limit); end.finish() }
            for await _ in done {}
            timeout.cancel()
            work.cancel()
        }
        try? update(items.filter { account != nil && $0.accountUserId != account })
    }

    private func send(_ item: PendingRoomLeave, through service: any MatrixServiceProtocol) async {
        leaving.insert(item.roomId)
        defer { leaving.remove(item.roomId); schedule() }
        do {
            try await service.leaveRoom(id: item.roomId)
            remove(item)
        } catch {
            guard let index = items.firstIndex(where: { $0.roomId == item.roomId && $0.accountUserId == item.accountUserId }) else { return }
            if Self.isUnknownRoom(error), item.attempts + 1 >= Self.maxAttempts {
                // Not among the account's rooms after all this time: left elsewhere.
                remove(item)
            } else if Self.mayRetry(error) || Self.isUnknownRoom(error), item.attempts + 1 < Self.maxAttempts {
                var next = items
                next[index].attempts += 1
                next[index].leaveAt = .now.addingTimeInterval(Self.retryDelay(attempts: next[index].attempts))
                try? update(next)
            } else {
                // Still a member: the conversation comes back.
                remove(item)
                onFailure?(item, error)
            }
        }
    }

    /// Whether the server was not reached, or was busy, rather than refusing.
    static func mayRetry(_ error: any Error) -> Bool {
        NetworkErrorClassifier.isOfflineShaped(error) || String(describing: error).contains("M_LIMIT_EXCEEDED")
    }

    private static func isUnknownRoom(_ error: any Error) -> Bool {
        if case RelayError.roomNotFound = error { return true }
        return false
    }

    nonisolated static func retryDelay(attempts: Int) -> TimeInterval {
        min(300, 5 * pow(2, Double(max(attempts, 1) - 1)))
    }

    private func schedule() {
        timer?.cancel()
        guard let service else { return }
        let account = service.userId()
        // Unread as yet, the file is looked at again once the device is unlocked.
        let next = loaded
            ? items.filter { !leaving.contains($0.roomId) && $0.accountUserId == account }.map(\.leaveAt).min()
            : Date.now.addingTimeInterval(5)
        guard let next else { return }
        // Overdue and not sent means no connection: looked at again shortly.
        let delay = max(next.timeIntervalSinceNow, 0)
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            while !Task.isCancelled {
                guard let self else { return }
                // Its own task: rescheduling cancels this one, never a leave under way.
                Task { await self.leaveDue() }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    // MARK: - Storage

    private func remove(_ item: PendingRoomLeave) {
        let next = items.filter { $0.roomId != item.roomId || $0.accountUserId != item.accountUserId }
        do { try update(next) } catch {
            // Left in the file it would be left after a relaunch, though the
            // user kept it. Better to forget them all: those come back.
            try? FileManager.default.removeItem(at: url)
            apply(next)
        }
    }

    private func update(_ next: [PendingRoomLeave]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if next.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        } else {
            var options: Data.WritingOptions = .atomic
            #if os(iOS)
            options.insert(.completeFileProtectionUntilFirstUserAuthentication)
            #endif
            try JSONEncoder().encode(next).write(to: url, options: options)
        }
        apply(next)
    }

    private func apply(_ next: [PendingRoomLeave]) {
        items = next
        observers.removeAll { $0.owner() == nil }
        for observer in observers { observer.changed() }
        schedule()
    }

    /// Tried again later when the device was still locked at launch.
    private func load() {
        guard !loaded else { return }
        guard FileManager.default.fileExists(atPath: url.path) else { loaded = true; return }
        guard let data = try? Data(contentsOf: url) else { return }
        loaded = true
        let saved = (try? JSONDecoder().decode([PendingRoomLeave].self, from: data)) ?? []
        apply(Self.restored(saved, now: .now))
    }

    /// Drops what is too old, and never waits longer than the undo time or a
    /// retry should, whatever happened to the clock meanwhile.
    nonisolated static func restored(_ saved: [PendingRoomLeave], now: Date) -> [PendingRoomLeave] {
        saved.filter { now.timeIntervalSince($0.leaveAt) < maxAge }.map { item in
            var item = item
            let longest = item.attempts == 0 ? undoSeconds : retryDelay(attempts: item.attempts)
            item.leaveAt = min(item.leaveAt, now.addingTimeInterval(longest))
            return item
        }
    }
}
