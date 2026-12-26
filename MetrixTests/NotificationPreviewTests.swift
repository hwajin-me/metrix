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
import Testing
import MatrixRustSDK
@testable import RelayKit
import UserNotifications

@testable import Metrix

/// Pins what each notification setting lets out of Metrix.
@MainActor
struct NotificationPreviewTests {
    private let service = "imessage_12345678=40botplatform.maapservice.com 💕"

    @Test func bridgeNamesAcrossPreviewLevels() {
        let text = "First line\nSecond line"
        let full = NotificationPreview.nameAndMessage.banner(roomName: service, author: nil, message: text, isDirect: true)
        #expect(full == ("12345678", text))
        let names = NotificationPreview.nameOnly.banner(roomName: "Club", author: service, message: text, isDirect: false)
        #expect(names == ("12345678 in Club", "New message"))
        let hidden = NotificationPreview.nothing.banner(roomName: service, author: service, message: text, isDirect: true)
        #expect(hidden == ("Metrix", "New message"))
    }

    @Test func bridgeLabelsDoNotOverrideFriendlyNames() {
        let mxid = "@imessage_12345678=40botplatform.maapservice.com:example.org"
        #expect(NotificationNames(roomName: service, author: "Alice 💕", isDirect: true).sender == "Alice 💕")
        #expect(NotificationNames(roomName: "Family 💕", author: mxid, isDirect: true).sender == "Family 💕")
        #expect(NotificationNames(roomName: service, author: mxid, isDirect: false).title == "12345678")
        #expect(NotificationNames(roomName: "", author: mxid, isDirect: true).title == "12345678")
        #expect(NotificationNames(roomName: "  ", author: " \n ", isDirect: true).title == "Unknown sender")
        #expect(NotificationNames(roomName: "Room\nName", author: "  Alice ", isDirect: false).title == "Alice in Room Name")
        #expect(NotificationPreview.nameAndMessage.banner(roomName: "", author: "Alice", message: "  ", isDirect: true)
            == ("Alice", "New message"))
    }

    @Test func bridgeRecognitionIsBounded() {
        #expect(BridgeAddress("imessage_12345678=40botplatform.-maapservice.com 💕")?.display == "12345678")
        #expect(BridgeAddress("imessage_12345678=40botplatform.maapservice.com.example")?.display
            == "12345678@botplatform.maapservice.com.example")
        #expect(BridgeAddress("imessage_A_B=40example.org💕")?.display == "A_B@example.org")
        #expect(BridgeAddress("@sms_+821012345678:example.org")?.display == "+821012345678")
        for value in ["Alice 💕", "Project_12345678", "imessage_12345678 meeting", "sms_123", "sms_12345678=40bad"] {
            #expect(BridgeAddress(value) == nil)
        }
    }

    @Test func callAndArtworkLabels() {
        #expect(NotificationPreview.nameOnly.callName(roomName: service, author: "Alice") == "Alice")
        #expect(NotificationPreview.nameOnly.callTitle(roomName: service, isDirect: true) == "12345678 is calling")
        #expect(NotificationPreview.nameOnly.callTitle(roomName: service, isDirect: true, missed: true)
            == "Missed call from 12345678")
        #expect(NotificationPreview.nothing.callTitle(roomName: service, isDirect: true, missed: true) == "Missed Call")
        #expect(NotificationPreview.nothing.callName(roomName: service, author: "Alice") == "Metrix Call")
        let picture = NotificationIcon.profile.bannerPicture(roomID: "id", senderName: service, roomName: "Club",
                                                            senderURL: nil, roomURL: nil, photoURL: nil)
        #expect(picture.name == "12345678")
    }

    @Test func slowGroupPictureKeepsSender() async {
        let result = await BannerSupport.pictures(space: nil, sender: "person", room: "group", limit: .milliseconds(200)) { url in
            if url == "group" { try? await Task.sleep(for: .seconds(5)) }
            return Data(url.utf8)
        }
        #expect(result.sender == Data("person".utf8))
        #expect(result.room == nil)
    }

    @Test func slowSpaceFallsBackToSender() async {
        let result = await BannerSupport.pictures(space: "space", sender: "person", room: nil, limit: .milliseconds(300)) { url in
            if url == "space" { try? await Task.sleep(for: .seconds(5)) }
            return Data(url.utf8)
        }
        #expect(result.sender == Data("person".utf8))
        #expect(result.room == nil)
    }

    @Test func mediaRequiresAllPermissions() {
        for mode in NotificationPreview.allCases {
            for mask in 0..<8 {
                let allowed = mode.permitsMedia(enabled: mask & 1 != 0, locked: mask & 2 != 0, gatewayAllows: mask & 4 != 0)
                #expect(allowed == (mode == .nameAndMessage && mask == 5))
            }
        }
    }

    @Test func finalDeliveryDropsPreviouslyPreparedContent() {
        let original = UNMutableNotificationContent()
        original.title = "Alice"
        original.subtitle = "Mentioned you"
        original.body = "Private message"
        original.userInfo = ["userId": "owner", "roomId": "room", "unexpected": "Private message"]
        original.interruptionLevel = .passive
        original.categoryIdentifier = "ROOM_MESSAGE"
        let names = NotificationPreview.nameOnly.limitedContent(original)
        #expect(names.title == "Alice")
        #expect(names.body == "New message")
        let hidden = NotificationPreview.nothing.limitedContent(original)
        #expect(hidden.title == "Metrix")
        #expect(hidden.body == "New message")
        #expect(hidden.subtitle.isEmpty && hidden.attachments.isEmpty)
        #expect(hidden.userInfo["unexpected"] == nil)
        #expect(hidden.userInfo["roomId"] as? String == "room")
        #expect(hidden.interruptionLevel == .passive)
        #expect(hidden.categoryIdentifier == "ROOM_MESSAGE")
        #expect(NotificationPreview.nothing.limitedContent(original, call: .missed).body == "Missed call")
        #expect(NotificationPreview.nothing.limitedContent(original, call: .started).body == "A call started")
        #expect(NotificationPreview.nothing.limitedContent(original, call: .incoming).body == "Incoming call")
        #expect(NotificationPreview.nothing.tightens(.nameOnly))
        #expect(NotificationPreview.nameOnly.tightens(.nameAndMessage))
        #expect(!NotificationPreview.nameOnly.tightens(.nothing))
        #expect(!NotificationPreview.nothing.tightens(.nothing))
    }

    @Test func visualMediaUsesPostersAndNeverDownloadsAVideoAsAnImage() throws {
        let movie = try MediaSource.fromUrl(url: "mxc://example.org/movie")
        let poster = try MediaSource.fromUrl(url: "mxc://example.org/poster")
        func preview(_ thumbnail: MediaSource?) throws -> NotificationPhoto {
            let info = VideoInfo(duration: nil, height: nil, width: nil, mimetype: "video/mp4", size: 42,
                                 thumbnailInfo: nil, thumbnailSource: thumbnail, blurhash: nil)
            let video = VideoMessageContent(filename: "a.mp4", caption: "clip", formattedCaption: nil,
                                            source: movie, info: info)
            return try #require(NotificationPhoto(video))
        }
        func file(_ name: String, mime: String?) -> FileMessageContent {
            FileMessageContent(filename: name, caption: nil, formattedCaption: nil, source: movie,
                               info: FileInfo(mimetype: mime, size: 42, thumbnailInfo: nil, thumbnailSource: nil))
        }
        #expect(NotificationBodyText.isVideo(file("clip.MOV", mime: "application/octet-stream")))
        #expect(NotificationBodyText.isVideo(file("attachment", mime: "VIDEO/MP4")))
        #expect(!NotificationBodyText.isVideo(file("wrong.mp4", mime: "application/pdf")))
        #expect(!NotificationBodyText.isVideo(file("not.mp4.zip", mime: nil)))
        let explicit = try preview(poster)
        #expect(explicit.url == poster.url() && !explicit.thumbnailOnly)
        for source in [nil, movie] {
            let fallback = try preview(source)
            #expect(fallback.url == movie.url() && fallback.thumbnailOnly && fallback.size == nil)
        }
        let sticker: [String: Any] = ["info": ["thumbnail_url": poster.url()], "url": "mxc://example.org/sticker"]
        #expect(NotificationBodyText.stickerSource(sticker)?.url() == poster.url())
        #expect(NotificationBodyText.stickerSource(["url": "https://example.org/image"]) == nil)
        #expect(NotificationBodyText.stickerSource(["body": "mxc://example.org/one"]) == nil)
    }

    @Test func reactionOpensTheOriginalWithoutChangingDeliveryIdentity() {
        let content = UNMutableNotificationContent()
        content.body = "Reacted ❤️"
        content.userInfo = ["event_id": "$reaction", "metrixReactionTarget": "$message"]
        let hidden = NotificationPreview.nothing.limitedContent(content)
        #expect(hidden.body == "New message" && hidden.notificationDestinationID == "$message")
        #expect(hidden.userInfo["event_id"] as? String == "$reaction")
        #expect(hidden.quickReplyTarget == .unavailable)
        PushPresentation(content.userInfo).prepare(content)
        #expect(content.notificationDestinationID == "$reaction")
        let banner = InAppMessage(roomId: "!room:x", title: "A", body: "Reacted ❤️", pictureName: "",
                                  pictureURL: nil, pictureID: nil, isMention: false,
                                  eventId: "$reaction", reactionTarget: "$message")
        #expect(banner.replyTarget == .unavailable)
        #expect(banner.limited(to: .nameOnly).body == "New message")
    }

    @Test func receivedPhotosFollowPolicyAndTheDisplayedEvent() throws {
        func banner(_ name: String) throws -> InAppMessage {
            let photo = NotificationPhoto(ImageMessageContent(
                filename: name, caption: nil, formattedCaption: nil,
                source: try MediaSource.fromUrl(url: "mxc://example.org/" + name), info: nil))
            return InAppMessage(roomId: "!room:x", title: "A", body: "Photo", pictureName: "A",
                                pictureURL: nil, pictureID: nil, receivedPhoto: photo, isMention: false)
        }
        let first = try banner("one"), next = try banner("two")
        let merged = first.merging(next)
        var remote = merged
        remote.receivedPhoto = nil
        remote.receivedAttachment = URL(fileURLWithPath: "/mock/banner-thumbnail.png")
        #expect(remote.hasPreviewImage)
        #expect(merged.id != first.id && merged.id == next.id)
        #expect(merged.receivedPhoto == next.receivedPhoto && merged.receivedPhoto != first.receivedPhoto)
        for preview in NotificationPreview.allCases {
            for enabled in [false, true] {
                for locked in [false, true] {
                    let limited = merged.limited(to: preview, mediaEnabled: enabled, locked: locked)
                    let allowed = preview == .nameAndMessage && enabled && !locked
                    #expect((limited.receivedPhoto != nil) == allowed)
                    let attachment = remote.limited(to: preview, mediaEnabled: enabled, locked: locked)
                    #expect(attachment.hasPreviewImage == allowed)
                    #expect(attachment.limited(to: .nameAndMessage).hasPreviewImage == allowed)
                    #expect(limited.limited(to: .nameAndMessage).receivedPhoto == limited.receivedPhoto)
                }
            }
        }
    }

    @Test func threadRoutingSurvivesRedactionAndFailedReply() throws {
        let content = UNMutableNotificationContent()
        content.userInfo = ["metrixThread": true, "metrixThreadRoot": "$stale", "metrixNoReply": true]
        PushPresentation(content.userInfo).prepare(content)
        #expect(content.userInfo["metrixThreadRoot"] == nil && content.quickReplyTarget == .room)
        content.setReplyRoute(inThread: true, root: "$root")
        let hidden = NotificationPreview.nothing.limitedContent(content)
        #expect(hidden.quickReplyTarget == .thread("$root"))
        let failure = try #require(DeliveredNotifications.notDone(reply: "test", marksRead: false, banner: hidden))
        #expect(failure.quickReplyTarget == .thread("$root"))
        content.setReplyRoute(inThread: true, root: nil)
        #expect(content.quickReplyTarget == .unavailable)
        content.setReplyRoute(inThread: false, root: nil, unavailable: true)
        #expect(NotificationPreview.nameOnly.limitedContent(content).quickReplyTarget == .unavailable)
    }

    @Test func bannerPrivacyOnlyGetsStricterWhileWaiting() {
        let incoming = InAppMessage(roomId: "room", title: "Alice", body: "Private message",
                                    pictureName: "Alice", pictureURL: "photo", pictureID: "id", isMention: false)
        let hidden = incoming.limited(to: .nothing)
        #expect(hidden.title == "Metrix" && hidden.body == "New message")
        #expect(hidden.pictureURL == nil && hidden.pictureID == nil && hidden.pictureName == "Metrix")
        #expect(hidden.limited(to: .nameAndMessage) == hidden)
        #expect(incoming.limited(to: .nameOnly).body == "New message")
        #expect(incoming.limited(to: .nameOnly).title == "Alice")
    }

    private func banner(_ preview: NotificationPreview, isDirect: Bool = false) -> (title: String, body: String) {
        preview.banner(roomName: "Book Club", author: "Alice", message: "the secret", isDirect: isDirect)
    }

    @Test("Name and message: everything, as before the setting existed")
    func nameAndMessage() {
        #expect(banner(.nameAndMessage) == ("Alice in Book Club", "the secret"))
        #expect(banner(.nameAndMessage, isDirect: true) == ("Book Club", "the secret"))
        #expect(NotificationPreview.standard == .nameAndMessage)
    }

    @Test("Name only: who wrote, never what")
    func nameOnly() {
        let shown = banner(.nameOnly)
        #expect(shown.title == "Alice in Book Club")
        #expect(!shown.body.contains("secret"))
    }

    @Test("Nothing: neither who nor what")
    func nothing() {
        let shown = banner(.nothing)
        #expect(!"\(shown.title) \(shown.body)".contains("Alice"))
        #expect(!"\(shown.title) \(shown.body)".contains("Book Club"))
        #expect(!"\(shown.title) \(shown.body)".contains("secret"))
    }

    @Test func notificationIconSelectsBannerSource() {
        let profile = NotificationIcon.profile.bannerPicture(
            roomID: "room", senderName: "Alice", roomName: "Club",
            senderURL: "mxc://sender", roomURL: "mxc://room", photoURL: "mxc://photo", isDirect: true)
        #expect(profile.name == "Alice" && profile.url == "mxc://sender")

        let photo = NotificationIcon.photo.bannerPicture(
            roomID: "room", senderName: "Alice", roomName: "Club",
            senderURL: "mxc://sender", roomURL: "mxc://room", photoURL: "mxc://photo", isDirect: true)
        #expect(photo.url == "mxc://photo")
        let fallback = NotificationIcon.photo.bannerPicture(
            roomID: "room", senderName: "Alice", roomName: "Club",
            senderURL: "mxc://sender", roomURL: "mxc://room", photoURL: nil, isDirect: true)
        #expect(fallback.url == "mxc://sender")

        let app = NotificationIcon.appIcon.bannerPicture(
            roomID: "room", senderName: "Alice", roomName: "Club",
            senderURL: "mxc://sender", roomURL: "mxc://room", photoURL: "mxc://photo")
        #expect(app.name == "Metrix" && app.url == nil)
    }
}
