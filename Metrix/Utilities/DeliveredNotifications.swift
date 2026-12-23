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

import UserNotifications

/// Removes delivered notifications once their room has been read.
enum DeliveredNotifications {
    /// APNs may omit the grouping ID or use an opaque one. The extension
    /// sets roomId, while unexpanded gateway alerts retain room_id.
    nonisolated static func belongs(_ content: UNNotificationContent, to roomId: String) -> Bool {
        guard !roomId.isEmpty else { return false }
        let room = content.userInfo["roomId"] as? String
            ?? content.userInfo["room_id"] as? String
            ?? content.threadIdentifier
        return room == roomId
    }

    static func remove(forRoom roomId: String) {
        MessageBursts.shared.remove(room: roomId)
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let identifiers = delivered
                .filter { belongs($0.request.content, to: roomId) }
                .map(\.request.identifier)
            guard !identifiers.isEmpty else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }
}
