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

/// How far a conversation was read, and what of it the server still has to be
/// told: messages may come into view offline, behind a locked screen or in a
/// window that is not in front.
struct FullyReadProgress {
    private(set) var sent: String?
    /// The furthest that came into view, sent once it may be.
    var pending: String?

    /// Whether `event`, which came into view, is to be sent now.
    /// - Parameter later: The later of two events in the conversation, nil when
    ///   neither is loaded.
    mutating func sees(_ event: String, isWatched: Bool, canSend: Bool, later: (String, String) -> String?) -> Bool {
        guard event.hasPrefix("$"), event != sent else { return false }
        // Only ever forward.
        for known in [sent, pending].compactMap(\.self) where known != event {
            if later(known, event) == known { return false }
        }
        pending = event
        return isWatched && canSend
    }

    mutating func wasSent(_ event: String) {
        sent = event
        if pending == event { pending = nil }
    }
}
