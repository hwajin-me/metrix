// PendingShares.swift
//
// Everything the share extension handed over, not only the last of it

import Foundation
import RelayInterface

extension PendingShareStore {
    /// Oldest first. The caller stages each and then calls ``remove(id:)``.
    public static func takeAll() -> [PendingShare] {
        _ = takeLatestShare() // only the signal that there is something
        let recent = Date.now.addingTimeInterval(-7 * 86_400)
        var shares: [PendingShare] = []
        for share in loadAll().sorted(by: { $0.timestamp < $1.timestamp }) {
            // Left over from before all were taken: nobody expects these now.
            if share.timestamp < recent { remove(id: share.id) } else { shares.append(share) }
        }
        return shares
    }
}
