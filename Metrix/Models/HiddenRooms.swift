// HiddenRooms.swift
// Metrix
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation

/// Conversations the user put out of sight. They stay joined and keep
/// receiving messages; they only leave the list and Home until shown
/// again from the list's filter menu. Kept for each account by itself.
@MainActor
@Observable
final class HiddenRooms {
    static let shared = HiddenRooms()
    static let key = "hiddenRooms"

    @ObservationIgnored private let defaults: UserDefaults
    /// Read by whoever lists rooms, so they list again after a change.
    private var revision = 0

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private static func key(for account: String) -> String { key + "." + account }

    func ids(account: String?) -> Set<String> {
        _ = revision
        guard let account else { return [] }
        return Set(defaults.stringArray(forKey: Self.key(for: account)) ?? [])
    }

    func isHidden(_ roomId: String, account: String?) -> Bool { ids(account: account).contains(roomId) }

    func set(_ roomId: String, hidden: Bool, account: String?) {
        guard let account else { return }
        var current = ids(account: account)
        if hidden { current.insert(roomId) } else { current.remove(roomId) }
        defaults.set(current.sorted(), forKey: Self.key(for: account))
        revision &+= 1
    }

    static func forget(account: String) {
        shared.defaults.removeObject(forKey: key(for: account))
        shared.revision &+= 1
    }
}
