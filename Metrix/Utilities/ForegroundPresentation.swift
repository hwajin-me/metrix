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

/// How the system shows a notification that comes while Metrix is in front.
enum ForegroundPresentation {
    nonisolated private static func isHandedOver(_ content: UNNotificationContent) -> Bool {
        content.userInfo[NotificationPreview.handedOverKey] as? Bool == true
    }

    /// Whether a message or call shows on the Mac: it is this account's, and
    /// the settings did not change since.
    static func mayShowOnMac(owner: String?, account: String?, isCall: Bool, limit: String?, isAppActive: Bool) -> Bool {
        let original = limit.flatMap(NotificationPreview.init(rawValue:)) ?? .nameAndMessage
        guard let owner, owner == account else { return false }
        if isCall { return NotificationPreview.current != .nothing || original == .nothing }
        // Behind a locked screen the app is in front, but not in sight.
        return (InAppNotificationStyle.current != .off || !isAppActive)
            && !NotificationPreview.current.tightens(original)
    }

    /// `.passive` is also set for the conversation in view: it only sounds.
    /// While nobody can see the screen everything stays in the list as well: a
    /// banner behind the lock is gone before anyone is back.
    nonisolated static func onMac(_ content: UNNotificationContent, isAttended: Bool) -> UNNotificationPresentationOptions {
        let isPassive = content.interruptionLevel == .passive
        if isHandedOver(content) { return isPassive ? [.list] : [.banner, .list, .sound] }
        let options: UNNotificationPresentationOptions = isPassive ? [.sound] : [.banner, .sound]
        return isAttended ? options : options.union(.list)
    }

    /// - Parameters:
    ///   - isRedacted: A copy that Metrix made with less of the message in it.
    ///   - isSilenced: By the notification rules on this device.
    nonisolated static func onPhone(_ content: UNNotificationContent, isRedacted: Bool = false,
                                    isSilenced: Bool = false) -> UNNotificationPresentationOptions {
        if content.interruptionLevel == .passive {
            if isRedacted || isHandedOver(content) { return [.list] }
            return isSilenced ? [] : [.sound]
        }
        return isSilenced || (isRedacted && content.sound == nil) ? [.banner, .list] : [.banner, .list, .sound]
    }
}
