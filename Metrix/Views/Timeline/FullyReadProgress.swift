// Copyright 2026 Denis Florent Media Group SRL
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

/// How far a conversation was read, and what of it the server still has to be
/// told: messages may come into view offline, behind a locked screen or in a
/// window that is not in front.
struct FullyReadProgress: Equatable {
    private(set) var sent: String?
    /// The furthest that came into view, sent once it may be.
    var pending: String?

    /// Whether `event`, which came into view, is to be sent now.
    /// - Parameters:
    ///   - rows: The events loaded, oldest first. After a jump they may be a
    ///     piece of the conversation without what was read before.
    ///   - isLive: Whether the rows reach to the end of the conversation.
    mutating func sees(_ event: String, in rows: some BidirectionalCollection<String>, isLive: Bool,
                       isWatched: Bool, canSend: Bool) -> Bool {
        guard event.hasPrefix("$"), event != sent, event == pending || isFurther(event, in: rows, isLive: isLive)
        else { return false }
        pending = event
        return isWatched && canSend
    }

    /// - Parameter rows: The rows as drawn: hidden and folded events have none
    ///   of their own, and can neither come into view nor be the end.
    mutating func sees(_ event: String, drawn rows: [MessageRow], isLive: Bool, isWatched: Bool, canSend: Bool) -> Bool {
        sees(event, in: rows.lazy.map(\.message.eventID), isLive: isLive, isWatched: isWatched, canSend: canSend)
    }

    /// Only ever forward: where the order cannot be told, only the newest
    /// message of all is surely further.
    private func isFurther(_ event: String, in rows: some BidirectionalCollection<String>, isLive: Bool) -> Bool {
        let known = [sent, pending].compactMap(\.self)
        guard !known.isEmpty else { return isLive }
        if isLive, rows.last(where: { $0.hasPrefix("$") }) == event { return true }
        // Searched from the end, where the marker nearly always is: this runs
        // for every row that scrolls into view.
        guard let place = rows.lastIndex(where: { $0 == event || known.contains($0) }), rows[place] == event else { return false }
        return known.allSatisfy(rows[..<place].reversed().contains)
    }

    mutating func wasSent(_ event: String) {
        sent = event
        if pending == event { pending = nil }
    }
}
