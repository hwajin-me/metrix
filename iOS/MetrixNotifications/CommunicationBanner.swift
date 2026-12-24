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

import ImageIO
import Intents
import UniformTypeIdentifiers
import UserNotifications

extension NotificationMessage {
    /// The banner as a message from a person, the way Messages shows one:
    /// their photo beside it, the room's for a group, and let through a
    /// Focus for the people the user allows.
    ///
    /// Nil when the banner must not name the sender, or when the system
    /// will not take it, and the plain banner goes out instead.
    func communicating(_ content: UNNotificationContent, roomId: String) async -> UNNotificationContent? {
        guard call == nil, Self.preview != .nothing, NotificationIcon.chosen != .appIcon else { return nil }

        // Behind the app lock the conversation is not suggested in the share
        // sheet or by Siri, where anyone holding the phone would see it.
        let locked = UserDefaults(suiteName: AppGroup.identifier)?.bool(forKey: Self.appLockKey) == true
        return await BannerSupport.communicating(
            content, conversation: roomId, roomName: roomName, isDirect: isDirect,
            senderId: senderId, senderName: author, senderImage: senderImage, roomImage: roomImage,
            ownUserId: ownUserId, donates: !locked
        )
    }

    /// As the app writes it: `AppLock.key`.
    static let appLockKey = "security.requireDeviceAuthentication"

    /// The photo that was sent, attached to the banner. The system moves the
    /// file into its own store when it shows the banner. Each banner has its
    /// own folder, as several may be made at once; what an earlier run left,
    /// if it was cut short, is removed once it is a minute old.
    func attachingPhoto(to content: UNNotificationContent) -> UNNotificationContent {
        guard let photo, Self.allowsMedia(PushPresentation(content.userInfo)) else { return content }
        let photos = BannerSupport.photoFolder
        BannerSupport.removeLeftovers(in: photos)
        guard let copy = content.mutableCopy() as? UNMutableNotificationContent else { return content }
        let folder = photos.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        // What the bytes are, not what the sender said: the server's
        // thumbnail may be of another type than the photo.
        let found = CGImageSourceCreateWithData(photo as CFData, nil)
            .flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
        guard let type = found, [.png, .gif, .jpeg, .heic, .webP].contains(type) else { return content }
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else {
            return content
        }
        let url = folder.appending(path: UUID().uuidString).appendingPathExtension(for: type)
        // Written while the device may be locked, as pushes mostly arrive, and
        // read again by the system after: readable once the device has been
        // unlocked since it started.
        guard (try? photo.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil else {
            return content
        }
        guard let attachment = try? UNNotificationAttachment(
            identifier: "photo", url: url,
            options: [UNNotificationAttachmentOptionsTypeHintKey: type.identifier,
                      UNNotificationAttachmentOptionsThumbnailHiddenKey: NotificationIcon.chosen != .photo]
        ) else { return content }
        copy.attachments = [attachment]
        return copy
    }
}
