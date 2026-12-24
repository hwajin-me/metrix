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
import UserNotifications

@testable import Metrix

/// Pins what each notification setting lets out of Metrix.
@MainActor
struct NotificationPreviewTests {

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
