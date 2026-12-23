import Foundation
import RelayInterface
import RelayKit
import SwiftUI

/// A bridge default is implemented with Matrix room rules so it also works
/// for encrypted pushes, closed apps and the account's other clients.
@MainActor @Observable
final class BridgeNotificationDefaults {
    static let shared = BridgeNotificationDefaults()

    enum Level: String, Codable, CaseIterable {
        case inherit, all, mentions, mute

        var mode: RelayInterface.RoomNotificationMode? {
            switch self {
            case .inherit: nil
            case .all: .allMessages
            case .mentions: .mentionsAndKeywordsOnly
            case .mute: .mute
            }
        }

        var label: String { mode?.label ?? String(localized: "Use Account Defaults") }
    }

    struct Rule: Codable {
        let bot: String
        var level: Level
        // Only undo overrides we installed and that still match the server.
        var applied: [String: Level] = [:]
        // Restored by the person or by another device: not set again.
        var released: Set<String>?
        // Not this bridge's, as their state said: not asked for it again.
        var others: Set<String>?

        func canUpdate(room: String, actual: RelayInterface.RoomNotificationMode?) -> Bool {
            if let previous = applied[room] { return actual == previous.mode }
            return actual == nil && level != .inherit
                && released?.contains(room) != true && others?.contains(room) != true
        }
    }

    private var account: String?
    private var rules: [String: Rule] = [:]
    private(set) var busy: Set<String> = []
    private(set) var failed: Set<String> = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var checked: [String: Set<String>] = [:]

    private static let keyPrefix = "notifications.bridges."
    private func key(_ owner: String) -> String { Self.keyPrefix + owner }

    func select(_ owner: String?) {
        guard owner != account else { return }
        worker?.cancel()
        generation = UUID()
        account = owner
        checked = [:]
        busy = []
        failed = []
        rules = owner.flatMap { UserDefaults.standard.data(forKey: key($0)) }
            .flatMap { try? JSONDecoder().decode([String: Rule].self, from: $0) } ?? [:]
    }

    private func save(_ owner: String) {
        guard account == owner, let data = try? JSONEncoder().encode(rules) else { return }
        UserDefaults.standard.set(data, forKey: key(owner))
    }

    func level(_ bridge: BridgeInfo, owner: String?) -> Level {
        guard account == owner, let rule = rules[bridge.id], rule.bot == bridge.botID else { return .inherit }
        return rule.level
    }

    func set(_ level: Level, bridge: BridgeInfo, service: MatrixService) {
        guard let owner = service.userId(), let bot = bridge.botID else { return }
        select(owner)
        if rules[bridge.id]?.bot != bot { rules[bridge.id] = Rule(bot: bot, level: level) }
        rules[bridge.id]?.level = level
        rules[bridge.id]?.released = nil
        rules[bridge.id]?.others = nil
        checked[bridge.id] = []
        save(owner)
        refresh(service: service, owner: owner, online: service.syncState == .running)
    }

    /// Signed out: the rules name the account and its rooms.
    func forget() {
        select(nil)
        let stored = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix(Self.keyPrefix) }
        for key in stored { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// - Parameter delay: Lets a list still coming in settle first.
    func refresh(service: MatrixService, owner: String?, online: Bool, after delay: Duration = .zero) {
        select(owner)
        worker?.cancel()
        let previous = worker
        guard online, let owner, !rules.isEmpty else { busy = []; return }
        // Serialize writes even if sync replaces the room list during a save.
        worker = Task {
            await previous?.value
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, service.userId() == owner else { return }
            let candidates = service.bridgeCandidates(owner: owner)
            for id in rules.keys.sorted() {
                guard !Task.isCancelled, account == owner else { return }
                await apply(id, candidates: candidates[id] ?? [], service: service, owner: owner)
            }
        }
    }

    private func apply(_ id: String, candidates: [String], service: MatrixService, owner: String) async {
        guard let rule = rules[id] else { return }
        let run = generation
        let joined = Set(service.rooms.lazy.filter { $0.membership == .joined }.map(\.id))
        let applied = Set(rule.applied.keys).intersection(joined)
        let new = rule.level == .inherit ? [] : Set(candidates).intersection(joined)
            .subtracting(applied).subtracting(checked[id] ?? [])
        // Rooms already set come first, and again before new ones are: turned
        // off on another device, the rule must not reach any further.
        let known = new.isEmpty ? applied.subtracting(checked[id] ?? []) : applied
        guard !known.isEmpty || !new.isEmpty || rule.level == .inherit else { return }
        var isUnsure = !service.hasLoadedRooms
        /// Whether none of the rooms still joined has the rule any more.
        func isGone() -> Bool {
            rules[id]?.released?.isEmpty == false && service.hasLoadedRooms
                && joined.isDisjoint(with: (rules[id]?.applied ?? [:]).keys)
        }
        busy.insert(id)
        failed.remove(id)
        defer { if run == generation { busy.remove(id) } }
        for room in known.sorted() + new.sorted() {
            // One that could not be asked may be back to the default too.
            if new.contains(room), isGone() || isUnsure { break }
            guard !Task.isCancelled, run == generation, service.userId() == owner else { return }
            do {
                var actual = try await service.getRoomNotificationMode(roomId: room)
                guard !Task.isCancelled, run == generation, service.userId() == owner else { return }
                if rule.applied[room] == nil {
                    // The device knows its rules: only a room this one may
                    // change is worth asking the server for all its state.
                    guard rule.canUpdate(room: room, actual: actual) else {
                        checked[id, default: []].insert(room)
                        continue
                    }
                    let bot = try await service.verifiedBridgeBot(roomID: room, owner: owner)
                    guard !Task.isCancelled, run == generation, service.userId() == owner else { return }
                    guard bot == rule.bot else {
                        checked[id, default: []].insert(room)
                        // Unnamed, it may still get its description.
                        if bot != nil {
                            rules[id]?.others = (rules[id]?.others ?? []).union([room])
                            save(owner)
                        }
                        continue
                    }
                    actual = try await service.getRoomNotificationMode(roomId: room)
                }
                guard !Task.isCancelled, service.userId() == owner else { return }
                let before = rules[id]?.applied[room]
                if rule.canUpdate(room: room, actual: actual) {
                    if let mode = rule.level.mode {
                        if actual != mode { try await service.setRoomNotificationMode(roomId: room, mode: mode) }
                    } else {
                        try await service.restoreDefaultRoomNotificationMode(roomId: room)
                    }
                    guard generation == run, rules[id]?.bot == rule.bot else { return }
                    rules[id]?.applied[room] = rule.level == .inherit ? nil : rule.level
                } else {
                    rules[id]?.applied[room] = nil
                    if actual == nil {
                        rules[id]?.released = (rules[id]?.released ?? []).union([room])
                    }
                }
                if rules[id]?.applied[room] != before { save(owner) }
                if rules[id]?.level == rule.level { checked[id, default: []].insert(room) }
            } catch {
                guard !Task.isCancelled, generation == run else { return }
                failed.insert(id)
                if known.contains(room) { isUnsure = true }
                if service.syncState != .running { return }
            }
        }
        guard !Task.isCancelled, run == generation, let now = rules[id] else { return }
        // Turned off on another device: every room it was set in is back to the
        // account's default.
        if (now.level == .inherit && now.applied.isEmpty) || (now.level == rule.level && isGone()) {
            rules[id] = nil
            save(owner)
        }
    }
}

/// Has the bridges' rules follow the room list. A modifier of its own: it reads
/// the list, which changes with every message, and the root view must not.
struct BridgeRulesUpdater: ViewModifier {
    @Environment(\.matrixService) private var matrixService
    let account: String?

    private struct Run: Equatable {
        let account: String?
        let online: Bool
        let count: Int
        let isLoaded: Bool
    }

    func body(content: Content) -> some View {
        content.onChange(of: Run(account: account, online: matrixService.syncState == .running,
                                 count: matrixService.rooms.count, isLoaded: matrixService.hasLoadedRooms), initial: true) { _, run in
            guard let service = matrixService as? MatrixService else { return }
            BridgeNotificationDefaults.shared.refresh(
                service: service, owner: run.account, online: run.online, after: .seconds(2))
        }
    }
}
