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

#if os(macOS)
import AppKit
import ImageIO
import Intents
import RelayInterface
import RelayKit
import UniformTypeIdentifiers
import UserNotifications

/// The Mac's banner for a message, with the picture the user chose in
/// Notifications settings: the sender's, the Space's, or the photo sent.
///
/// The Mac shows a person's picture in place of the app's only for a banner
/// that comes from a message intent; a photo shows as the banner's thumbnail.
@MainActor
enum MacNotificationBanner {
    /// The most of a photo fetched for a banner.
    static let largestPhoto: UInt64 = 10_000_000
    /// The longest a banner waits for its pictures.
    static let pictureDeadline: Duration = .seconds(3)
    static let photoDeadline: Duration = .seconds(5)

    /// The banner posted last: each waits for it, so banners keep the order
    /// their messages came in while their pictures load.
    private static var lastPost: Task<Void, Never>?
    /// Banners still being made. In a burst, as when the Mac comes back
    /// online, photos are left out rather than all fetched at once.
    private static var making = 0
    private static let photosAtOnce = 3

    /// Posts the banner with the picture the user chose, after the ones
    /// before it.
    static func post(
        _ content: UNMutableNotificationContent, identifier: String, for event: RoomNotificationEvent,
        names: NotificationNames, preview: NotificationPreview, service: MatrixService
    ) {
        let owner = service.userId()
        let previous = lastPost
        making += 1
        let photoAllowed = making <= photosAtOnce
        lastPost = Task {
            // Its pictures load while the ones before it still wait for theirs.
            let banner = content.interruptionLevel == .passive || !photoAllowed ? content : await styled(content, for: event, names: names, preview: preview, service: service, photoAllowed: photoAllowed)
            making -= 1
            await previous?.value
            let kind = MessageAlert(direct: event.isDirect, mention: event.isMention)
            guard let owner, service.userId() == owner, MacAccountKeeper.mayNotify(service.authState),
                  kind.allowsDelivery(in: NotificationIcon.defaults, owner: owner,
                                      sender: event.senderId, room: event.roomId, body: event.focusText) else {
                for attachment in banner.attachments { try? FileManager.default.removeItem(at: attachment.url) }
                return
            }
            let staleContact = names.usesContact &&
                NotificationContacts.names(for: event, service: service, preview: preview) != names
            let current: NotificationPreview = staleContact ? .nothing : NotificationPreview.current
            let final = current == preview ? banner : current.limitedContent(content)
            if final !== banner {
                for attachment in banner.attachments { try? FileManager.default.removeItem(at: attachment.url) }
            }
            do {
                try await UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: identifier, content: final, trigger: nil)
                )
            } catch {
                // Not shown: its photo is not wanted either.
                for attachment in banner.attachments {
                    try? FileManager.default.removeItem(at: attachment.url)
                }
            }
        }
    }

    /// The banner as the user chose it, or the plain one when it may not name
    /// the sender or the system will not take it.
    static func styled(
        _ content: UNMutableNotificationContent, for event: RoomNotificationEvent,
        names: NotificationNames, preview: NotificationPreview, service: MatrixService, photoAllowed: Bool = true
    ) async -> UNNotificationContent {
        let icon = AlertStore.shared.choices.icon(room: event.roomId, defaults: NotificationIcon.defaults)
        guard preview != .nothing, icon != .appIcon, let senderId = event.senderId,
              let ownUserId = service.userId() else { return content }

        // The Mac shows the sender's picture alone, also for a group: the
        // Space's goes in its place where the user chose it.
        let space = icon == .space ? spacePicture(for: event.roomId, in: service) : nil
        let wantsPhoto = photoAllowed && icon == .photo && preview == .nameAndMessage
        async let spaceImage = picture(space, service: service)
        let custom = ConversationIcon.notificationImage(owner: ownUserId, room: event.roomId)
        let contactPhoto: Data?
        if let id = names.contactID, custom == nil {
            contactPhoto = await ContactsDirectory.shared.thumbnail(for: id)
        } else {
            contactPhoto = nil
        }
        let localImage = custom ?? contactPhoto
        let fallback = event.isDirect ? event.senderAvatarURL ?? event.roomAvatarURL : event.roomAvatarURL ?? event.senderAvatarURL
        async let personImage = picture(localImage == nil ? fallback : nil, service: service, event: localImage == nil ? event : nil)
        async let photoData = wantsPhoto ? photoWithinDeadline(event.photo, service: service) : nil
        var senderImage = await spaceImage
        if senderImage == nil { senderImage = localImage }
        if senderImage == nil { senderImage = await personImage }

        var styled: UNNotificationContent = content
        // The Mac has no app lock to keep the suggestion behind.
        if let updated = await BannerSupport.communicating(
            content, conversation: event.roomId, names: names,
            senderId: senderId, senderImage: senderImage, roomImage: nil,
            ownUserId: ownUserId, donates: localImage == nil
        ) {
            styled = updated
        }
        if let data = await photoData, let attachment = attachment(from: data) {
            let copy = (styled.mutableCopy() as? UNMutableNotificationContent) ?? content
            copy.attachments = [attachment]
            styled = copy
        }
        return styled
    }

    private static func photoWithinDeadline(_ photo: NotificationPhoto?, service: MatrixService) async -> Data? {
        guard let photo else { return nil }
        return await BannerSupport.withinDeadline(photoDeadline) { await Self.photo(photo, service: service) }
    }

    /// One the server can make small is fetched small, whatever the sender
    /// says of its size; an encrypted one only when the sender says it is small.
    /// In Low Data Mode only one that is here already.
    static func photo(_ photo: NotificationPhoto, service: any MatrixServiceProtocol,
                      conditions: SystemConditions = .shared) async -> Data? {
        await conditions.load {
            if BannerSupport.isEncrypted(sourceJSON: photo.sourceJSON) {
                guard let size = photo.size, size <= largestPhoto else { return nil }
                return await service.mediaContent(mxcURL: photo.url, mediaSourceJSON: photo.sourceJSON)
            }
            return await service.mediaThumbnail(mxcURL: photo.url, mediaSourceJSON: photo.sourceJSON, width: 1024, height: 1024)
        }
    }

    /// The first of a room's Spaces that has a picture, in the Spaces' order.
    static func spacePicture(for roomId: String, in service: MatrixService) -> String? {
        guard let room = service.publishedRoom(roomId), !room.parentSpaceIds.isEmpty else { return nil }
        return service.spaces.lazy
            .filter { room.parentSpaceIds.contains($0.id) }
            .compactMap(\.avatarURL)
            .first
    }

    private static func picture(
        _ url: String?, service: MatrixService, event: RoomNotificationEvent? = nil
    ) async -> Data? {
        guard url != nil || event != nil else { return nil }
        let roomId = event?.roomId
        let senderId = event?.senderId
        let image = await BannerSupport.withinDeadline(pictureDeadline) {
            var resolved = url
            if resolved?.isEmpty != false, let roomId, let senderId {
                resolved = await service.notificationAvatarURL(roomId: roomId, senderId: senderId)
            }
            guard let url = resolved, !Task.isCancelled else { return nil as SendableImage? }
            return await service.avatarThumbnail(mxcURL: url, size: 96).map(SendableImage.init)
        }
        guard let cgImage = image?.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }

    /// The photo, made small, in a file the system takes for the banner.
    private static func attachment(from data: Data) -> UNNotificationAttachment? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1024,
              ] as CFDictionary),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8])
        else { return nil }
        let folder = BannerSupport.photoFolder
        BannerSupport.removeLeftovers(in: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: UUID().uuidString + ".jpg")
        guard (try? jpeg.write(to: file, options: .atomic)) != nil else { return nil }
        let attachment = try? UNNotificationAttachment(
            identifier: "photo", url: file,
            options: [UNNotificationAttachmentOptionsTypeHintKey: UTType.jpeg.identifier]
        )
        if attachment == nil { try? FileManager.default.removeItem(at: file) }
        return attachment
    }
}

/// An image handed across the deadline's tasks; it is not changed after.
private struct SendableImage: @unchecked Sendable {
    let image: NSImage
}
#endif
