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

    /// Whether what `row`, which came into view, reaches to is to be sent now.
    /// - Parameters:
    ///   - rows: The rows as drawn: hidden and folded events have none of their
    ///     own, so they only say which row is the last.
    ///   - messages: All that is loaded, oldest first: it alone tells the order.
    ///     After a jump it may be a piece without what was read before.
    ///   - isLive: Whether they reach to the end of the conversation.
    mutating func sees(_ row: MessageRow, drawn rows: [MessageRow], of messages: [TimelineMessage], isLive: Bool,
                       isWatched: Bool, canSend: Bool) -> Bool {
        sees(row.newestEventID, in: messages.lazy.map(\.eventID),
             end: isLive ? rows.last { $0.newestEventID.hasPrefix("$") }?.newestEventID : nil,
             isWatched: isWatched, canSend: canSend)
    }

    /// - Parameter end: The last event of the conversation, nil when it is not loaded.
    mutating func sees(_ event: String, in order: some BidirectionalCollection<String>, end: String?,
                       isWatched: Bool, canSend: Bool) -> Bool {
        guard event.hasPrefix("$"), event != sent, event == pending || isFurther(event, in: order, end: end)
        else { return false }
        pending = event
        return isWatched && canSend
    }

    /// Only ever forward: where the order cannot be told, only the last event
    /// is surely further.
    private func isFurther(_ event: String, in order: some BidirectionalCollection<String>, end: String?) -> Bool {
        let known = [sent, pending].compactMap(\.self)
        guard !known.isEmpty else { return end != nil }
        // Searched from the end, where the marker nearly always is: this runs
        // for every row that scrolls into view.
        guard let place = order.lastIndex(where: { $0 == event || known.contains($0) }), order[place] == event else { return false }
        return event == end || known.allSatisfy(order[..<place].reversed().contains)
    }

    mutating func wasSent(_ event: String) {
        sent = event
        if pending == event { pending = nil }
    }
}
