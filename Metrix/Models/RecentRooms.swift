// RecentRooms.swift
// Metrix
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The conversations opened last, newest first, for the switcher (⌘E).
/// Kept for each account by itself.
@MainActor
enum RecentRooms {
    static let key = "recentRooms"
    nonisolated static let limit = 30

    private static func key(for account: String) -> String { key + "." + account }

    static func ids(account: String?, defaults: UserDefaults = .standard) -> [String] {
        guard let account else { return [] }
        return defaults.stringArray(forKey: key(for: account)) ?? []
    }

    /// Puts `roomId` first.
    static func note(_ roomId: String, account: String?, defaults: UserDefaults = .standard) {
        guard let account else { return }
        let existing = ids(account: account, defaults: defaults)
        guard existing.first != roomId else { return }
        defaults.set(moved(roomId, toFrontOf: existing), forKey: key(for: account))
    }

    nonisolated static func moved(_ roomId: String, toFrontOf ids: [String]) -> [String] {
        Array(([roomId] + ids.filter { $0 != roomId }).prefix(limit))
    }

    static func forget(account: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(for: account))
    }
}
