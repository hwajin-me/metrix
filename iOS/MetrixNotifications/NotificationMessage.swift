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

import Contacts
import Foundation
import MatrixRustSDK
import OSLog
import UserNotifications

/// A message fetched and decrypted for its banner.
struct NotificationMessage: Sendable {
    private(set) var usesLocalArtwork = false
    private(set) var icon = NotificationIcon.standard
    let roomName: String
    let senderId: String
    var author: String?
    private(set) var linkedContact: LinkedContact?
    var names: NotificationNames {
        NotificationNames(roomName: roomName, author: author, isDirect: isDirect,
                          contactName: linkedContact?.name, contactID: linkedContact?.identifier)
    }

    struct LinkedContact: Sendable {
        let owner: String
        let room: String
        let sender: String
        let direct: Bool
        let identifier: String
        let name: String
        let thumbnail: Data?

        private struct Reference: Equatable, Sendable {
            let id: String?
            let query: NotificationContactIndex.BridgeQuery?
        }
        private let source: Reference

        private static func reference(owner: String, room: String, sender: String, direct: Bool) -> Reference? {
            guard let index = NotificationContactIndex.load(from: UserDefaults(suiteName: AppGroup.identifier)) else { return nil }
            let id = index.identifier(owner: owner, room: room, sender: sender, direct: direct)
            let query = index.bridgeQuery(owner: owner, room: room, sender: sender, direct: direct)
            guard id != nil || query != nil else { return nil }
            let status = CNContactStore.authorizationStatus(for: .contacts)
            guard status == .authorized || status == .limited else { return nil }
            return Reference(id: id, query: query)
        }

        var isCurrent: Bool {
            Self.reference(owner: owner, room: room, sender: sender, direct: direct) == source
        }

        static func resolve(owner: String, room: String, sender: String, direct: Bool, wantsPhoto: Bool) async -> Self? {
            guard let source = reference(owner: owner, room: room, sender: sender, direct: direct) else { return nil }
            // Only targeted lookups, never a permission prompt or an address book scan.
            return await BannerSupport.withinDeadline(.milliseconds(350)) {
                let store = CNContactStore()
                var ids = Set([source.id].compactMap { $0 })
                do {
                    if let phone = source.query?.phone {
                        let predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: phone))
                        let found = try store.unifiedContacts(matching: predicate, keysToFetch: [
                            CNContactIdentifierKey as CNKeyDescriptor, CNContactPhoneNumbersKey as CNKeyDescriptor])
                        for card in found {
                            // The system can match partial numbers. Apply the app's full-number rules too.
                            let record = ContactRecord(id: card.identifier, displayName: "",
                                                       phones: card.phoneNumbers.map { $0.value.stringValue })
                            if ContactMatcher(records: [record], fields: .phoneNumbers)
                                .match(roomName: nil, directUserId: phone, directDisplayName: nil) != nil {
                                ids.insert(card.identifier)
                            }
                        }
                    }
                    if let email = source.query?.email {
                        let predicate = CNContact.predicateForContacts(matchingEmailAddress: email)
                        let found = try store.unifiedContacts(matching: predicate, keysToFetch: [
                            CNContactIdentifierKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor])
                        for card in found where card.emailAddresses.contains(where: {
                            ($0.value as String).caseInsensitiveCompare(email) == .orderedSame
                        }) { ids.insert(card.identifier) }
                    }
                } catch { return nil }
                guard ids.count == 1, let id = ids.first, !Task.isCancelled else { return nil }
                var keys = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                            CNContactOrganizationNameKey as CNKeyDescriptor]
                if wantsPhoto { keys.append(CNContactThumbnailImageDataKey as CNKeyDescriptor) }
                guard let card = try? store.unifiedContact(withIdentifier: id, keysToFetch: keys),
                      card.identifier == id else { return nil }
                let full = CNContactFormatter.string(from: card, style: .fullName) ?? ""
                let contact = Self(owner: owner, room: room, sender: sender, direct: direct,
                                   identifier: card.identifier, name: full.isEmpty ? card.organizationName : full,
                                   thumbnail: wantsPhoto ? card.thumbnailImageData : nil, source: source)
                return contact.isCurrent ? contact : nil
            }
        }
    }
    let body: String?
    private(set) var focusText: String?
    let isDirect: Bool
    let isEncryptedRoom: Bool
    let isNoisy: Bool
    var isMention = false
    /// The room's unread count leaves threads out.
    private(set) var isInThread = false
    private(set) var threadRoot: String?
    private(set) var reactionTarget: String?
    private(set) var replyUnavailable = false
    private(set) var sentAt: Date?
    /// Set when the event is a call's notification rather than a message.
    var call: Call?
    /// The user the notification is for.
    var ownUserId = ""
    /// The sender's and the room's pictures, for a banner shown as a message
    /// from a person.
    var senderImage: Data?
    var roomImage: Data?
    /// A photo that was sent, shown with the banner when the user chose so.
    var photo: Data?
    /// The image a photo message carries: its thumbnail where it has one.
    private var photoSource: MediaSource?
    private var photoSize: UInt64?
    private var senderAvatarUrl: String?
    private var roomAvatarUrl: String?

    /// A call that rings, or that rang and has stopped ringing.
    struct Call: Sendable {
        let rings: Bool
        let isVideo: Bool
        let expiresAt: Date

        var hasExpired: Bool { expiresAt <= .now }
    }

    /// The ringtone the app bundles, under 30 seconds as iOS requires.
    static let ringtone = UNNotificationSoundName("Ringtone.caf")

    /// What the user lets banners show. The app keeps the setting in the
    /// app group, where this extension can read it.
    static var preview: NotificationPreview {
        UserDefaults(suiteName: AppGroup.identifier)?
            .string(forKey: NotificationPreview.key)
            .flatMap(NotificationPreview.init(rawValue:)) ?? .standard
    }

    /// Writes the banner the user's preview setting allows.
    func apply(to content: UNMutableNotificationContent) {
        if let call {
            applyCall(call, to: content)
            return
        }
        let banner = Self.preview.banner(names: names, message: body)
        content.title = banner.title
        content.body = banner.body
        content.subtitle = isMention && Self.preview != .nothing ? "Mentioned you" : ""
        content.relevanceScore = isMention ? 1 : 0.5
        content.interruptionLevel = isMention && UserDefaults(suiteName: AppGroup.identifier)?
            .bool(forKey: "notifications.mentionsBreakThroughFocus") == true ? .timeSensitive : .active
        content.sound = isNoisy
            ? AlertChoices.load(from: UserDefaults(suiteName: AppGroup.identifier))
                .sound(room: content.userInfo["roomId"] as? String ?? content.threadIdentifier, sender: senderId)
            : nil
        let store = UserDefaults(suiteName: AppGroup.identifier)
        let revision = store?.string(forKey: FocusAudience.revisionKey)
        let included = FocusAudience.allows(in: store, owner: ownUserId, sender: senderId,
                                            room: content.userInfo["roomId"] as? String ?? "", body: focusText)
        content.userInfo[FocusAudience.matchedKey] = included ? revision : nil
        MessageAlert(direct: isDirect, mention: isMention)
            .apply(to: content, filter: .current(in: store), included: included)
    }

    /// A ringing call as a banner that rings: time-sensitive, so it gets
    /// through a Focus, with the ringtone. A call that stopped ringing
    /// before the push arrived is a missed call, quietly.
    private func applyCall(_ call: Call, to content: UNMutableNotificationContent) {
        let caller = names.sender
        let conversation = names.group ?? caller
        let kind = call.isVideo ? "video call" : "call"
        // Reading the room does not take a call's banner away.
        content.userInfo["metrixCall"] = (call.hasExpired ? NotificationPreview.CallState.missed
            : call.rings ? .incoming : .started).rawValue
        let reveals = Self.preview != .nothing
        if call.hasExpired || !call.rings {
            content.title = reveals ? (call.hasExpired ? "Missed \(kind)" : "Call in \(conversation)") : "Metrix"
            content.body = reveals ? names.title : (call.hasExpired ? "Missed call" : "A call started")
            content.interruptionLevel = .passive
            content.sound = nil
            return
        }
        // A room of two is named after the other person: the call is theirs.
        let isOneToOne = isDirect
        content.title = reveals ? (isOneToOne ? "\(caller) is calling" : conversation) : "Metrix"
        content.body = reveals
            ? (isOneToOne ? "Tap to answer the \(kind)." : "\(caller) started a \(kind). Tap to join.")
            : "Incoming call"
        content.sound = UNNotificationSound(named: Self.ringtone)
        content.interruptionLevel = .timeSensitive
    }

    /// What fetching the event found.
    enum Fetched: Sendable {
        case message(NotificationMessage)
        /// The user's push rules, applied to the decrypted event, keep it
        /// quiet: a reaction, an edit, what the homeserver could not read.
        /// Or the event was deleted before it arrived, or nobody is signed in.
        case filteredOut
        /// Out of reach: the device locked, the network gone, the event
        /// not found.
        case unavailable
    }

    /// Opens the app's session and fetches the event.
    ///
    /// Nothing here may create or change what the app owns: the store key is
    /// only read, never minted, and a session the server refreshes is saved
    /// back where the app looks for it.
    /// `textReady` has the message as soon as its words are known, before
    /// its pictures: the banner says them even if time runs out meanwhile.
    static func fetch(
        roomId: String, eventId: String, presentation: PushPresentation, textReady: @Sendable (NotificationMessage) -> Bool
    ) async -> Fetched {
        let session = KeychainService.lookUpSession()
        // Signed out while the server could not be told: it goes on pushing.
        if session.isSignedOut { return .filteredOut }
        // Both are out of reach while the device is locked.
        guard case .found(let sessionData) = session,
              let stored = try? JSONDecoder().decode(StoredSession.self, from: sessionData),
              case .found(let key) = KeychainService.lookUpStoreKey() else {
            Logger(subsystem: "us.myong.metrix", category: "NotificationService").info("Session or store key out of reach")
            return .unavailable
        }

        do {
            let client = try await ClientBuilder()
                .homeserverUrl(url: stored.homeserverUrl)
                .sqliteStore(config: SqliteStoreBuilder(
                    dataPath: StoreLocation.data.path,
                    cachePath: StoreLocation.cache.path
                ).key(key: key))
                .slidingSyncVersionBuilder(versionBuilder: .native)
                // The app may be running too: the lock keeps the two from
                // writing the stores, or refreshing the session, at once.
                .crossProcessLockConfig(crossProcessLockConfig: .multiProcess(holderName: "nse"))
                .setSessionDelegate(sessionDelegate: ExtensionSessionDelegate())
                .userAgent(userAgent: "Metrix")
                .build()
            try await client.restoreSession(session: stored.session)

            let notifications = try await client.notificationClient(processSetup: .multipleProcesses)
            let item: NotificationItem
            switch try await notifications.getNotification(roomId: roomId, eventId: eventId) {
            case .event(let found): item = found
            case .eventFilteredOut, .eventRedacted: return .filteredOut
            case .eventNotFound: return .unavailable
            }
            var message = NotificationMessage(item, currentUserID: stored.userId)
            message.ownUserId = stored.userId
            let defaults = UserDefaults(suiteName: AppGroup.identifier)
            let choices = AlertChoices.load(from: defaults)
            let icon = choices.icon(room: roomId, defaults: defaults)
            message.icon = icon
            if preview != .nothing {
                message.linkedContact = await LinkedContact.resolve(owner: stored.userId, room: roomId,
                                                                   sender: message.senderId, direct: message.isDirect,
                                                                   wantsPhoto: presentation.showIcon && icon != .appIcon)
            }
            // Commit the verified actions before optional profile and media lookups.
            guard textReady(message) else { return .message(message) }
            if preview != .nothing {
                let custom = presentation.showIcon && icon != .appIcon
                    ? NotificationArtwork.read(AppGroup.containerURL, owner: stored.userId, room: roomId) : nil
                let gateway = choices.rooms[roomId]?.icon == nil && custom == nil ? presentation.icon : nil
                let space = icon == .space ? Self.spacePicture(of: roomId) ?? gateway : gateway
                let localSender = (message.isDirect ? custom : nil) ?? message.linkedContact?.thumbnail
                let wantsName = !message.names.usesContact && (message.author == message.senderId ||
                    message.author?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
                let wantsAvatar = presentation.showIcon && icon != .appIcon && localSender == nil && space == nil && message.senderAvatarUrl == nil
                if wantsName || wantsAvatar {
                    let sender = message.senderId
                    let identity = await BannerSupport.withinDeadline(.seconds(2)) { () -> PicturesIdentity? in
                        var found = PicturesIdentity()
                        if let room = try? client.getRoom(roomId: roomId) {
                            if wantsName { found.name = try? await room.memberDisplayName(userId: sender) }
                            if wantsAvatar && !Task.isCancelled { found.avatar = try? await room.memberAvatarUrl(userId: sender) }
                        }
                        if !Task.isCancelled, (wantsName && found.name == nil) || (wantsAvatar && found.avatar == nil),
                           let profile = try? await client.getProfile(userId: sender) {
                            found.name = found.name ?? profile.displayName
                            found.avatar = found.avatar ?? profile.avatarUrl
                        }
                        return found
                    }
                    if wantsName, let name = identity?.name { message.author = name }
                    if wantsAvatar { message.senderAvatarUrl = identity?.avatar }
                }
                // The pictures together, and not for long: the banner has its
                // words already and must not wait on them.
                if presentation.showIcon, icon != .appIcon {
                    let isGroup = !message.isDirect
                    let found = await BannerSupport.pictures(
                        space: space,
                        sender: localSender == nil ? message.senderAvatarUrl ?? (message.isDirect ? message.roomAvatarUrl : nil) : nil,
                        room: isGroup && custom == nil ? message.roomAvatarUrl : nil
                    ) { await Self.thumbnail($0, client: client) }
                    message.usesLocalArtwork = custom != nil || message.linkedContact?.thumbnail != nil
                    message.senderImage = found.sender ?? localSender ?? custom
                    message.roomImage = found.room ?? custom
                }
                if Self.allowsMedia(presentation), message.call == nil, message.photoSource != nil || presentation.image != nil {
                    let source = message.photoSource
                    let size = message.photoSize
                    message.photo = await BannerSupport.withinDeadline(.seconds(5)) {
                        if let source, let image = await Self.photo(source, size: size, client: client) {
                            return image
                        }
                        guard !Task.isCancelled, let url = presentation.image,
                              let fallback = try? MediaSource.fromUrl(url: url) else { return nil }
                        return await Self.photo(fallback, size: nil, client: client)
                    }
                }
            }
            return .message(message)
        } catch {
            Logger(subsystem: "us.myong.metrix", category: "NotificationService")
                .error("Could not fetch the event: \(error.localizedDescription, privacy: .public)")
            return .unavailable
        }
    }

    /// Whose push this is, where the event itself could not be read.
    static var signedInUser: String? {
        guard case .found(let data) = KeychainService.lookUpSession() else { return nil }
        return try? JSONDecoder().decode(StoredSession.self, from: data).userId
    }

    static func allowsMedia(_ presentation: PushPresentation) -> Bool {
        guard let store = UserDefaults(suiteName: AppGroup.identifier) else { return false }
        return preview.permitsMedia(enabled: store.object(forKey: NotificationIcon.mediaKey) as? Bool != false,
                                    locked: store.bool(forKey: appLockKey), gatewayAllows: presentation.showImage)
    }

    // Never download a full movie. Prefer the sender’s poster, otherwise
    // request a server thumbnail only for media the server can resize.
    private mutating func selectPreview(_ thumbnail: MediaSource?, size: UInt64?, original: MediaSource?) {
        if let thumbnail, !Self.isEncrypted(thumbnail) || (size ?? .max) <= Self.largestPhoto {
            photoSource = thumbnail
            photoSize = size
        } else if let original, !Self.isEncrypted(original) {
            photoSource = original
        }
    }

    /// Big enough for a clear banner, small enough for the extension's memory.
    private static let largestPhoto: UInt64 = 1_500_000

    private struct PicturesIdentity: Sendable {
        var name: String?
        var avatar: String?
    }

    /// Whether the server cannot see into it: an encrypted file has an "iv".
    private static func isEncrypted(_ source: MediaSource) -> Bool {
        BannerSupport.isEncrypted(sourceJSON: source.toJson())
    }

    /// A photo the extension can hold. One the server can make small is
    /// fetched small, whatever the sender says of its size. An encrypted one
    /// the server cannot see into: only one the sender says is small, and
    /// kept only if it is.
    private static func photo(_ source: MediaSource, size: UInt64?, client: Client) async -> Data? {
        let data: Data?
        if isEncrypted(source) {
            guard let size, size <= largestPhoto else { return nil }
            data = try? await client.getMediaContent(mediaSource: source)
        } else {
            data = try? await client.getMediaThumbnail(mediaSource: source, width: 800, height: 800)
        }
        guard let data, data.count <= Int(largestPhoto) else { return nil }
        return data
    }

    /// The picture of the Space the room is in, as the app last wrote it.
    private static func spacePicture(of roomId: String) -> String? {
        let pictures = UserDefaults(suiteName: AppGroup.identifier)?
            .dictionary(forKey: NotificationIcon.spacePicturesKey) as? [String: String]
        return pictures?[roomId]
    }

    private static func thumbnail(_ mxcURL: String?, client: Client) async -> Data? {
        guard let mxcURL, let source = try? MediaSource.fromUrl(url: mxcURL) else { return nil }
        guard let data = try? await client.getMediaThumbnail(mediaSource: source, width: 160, height: 160),
              data.count <= largestAvatar else { return nil }
        return data
    }

    /// A server that cannot make a thumbnail may send the whole picture.
    private static let largestAvatar = 1_000_000

    private init(_ item: NotificationItem, currentUserID: String) {
        roomName = item.roomInfo.displayName
        roomAvatarUrl = item.roomInfo.avatarUrl
        senderAvatarUrl = item.senderInfo.avatarUrl
        isDirect = item.roomInfo.isDirect
        isEncryptedRoom = item.roomInfo.isEncrypted == true
        isNoisy = item.isNoisy ?? true
        let highlight = item.actions?.compactMap { action -> Bool? in
            if case .setTweak(.highlight(let value)) = action { return value }
            return nil
        }.last
        let raw = item.rawEvent.data(using: .utf8).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
        let written = raw?["content"] as? [String: Any]
        let relation = written?["m.relates_to"] as? [String: Any]
        isInThread = relation?["rel_type"] as? String == "m.thread"
        threadRoot = isInThread ? relation?["event_id"] as? String : nil
        let mentions = written?["m.mentions"] as? [String: Any]
        let intentional = (mentions?["user_ids"] as? [String] ?? []).contains(currentUserID)
        isMention = highlight ?? item.hasMention ?? intentional
        switch item.event {
        case .invite(let sender):
            senderId = sender
            author = item.senderInfo.displayName ?? sender
            body = "Invited you"
        case .timeline(let event):
            senderId = event.senderId()
            sentAt = Date(timeIntervalSince1970: TimeInterval(event.timestamp()) / 1000)
            author = item.senderInfo.displayName ?? senderId
            let content = try? event.content()
            // An undecrypted placeholder cannot prove the destination of a reply.
            replyUnavailable = written == nil || content == nil
            if case .messageLike(.roomEncrypted) = content { replyUnavailable = true }
            if case .messageLike(.reactionContent(let target)) = content {
                reactionTarget = target
                body = NotificationBodyText.reaction(relation, target: target)
                replyUnavailable = true
                focusText = ""
            } else {
                body = content.flatMap(Self.body(of:))
            }
            if case .messageLike(.roomMessage(let type, _)) = content {
                switch type {
                case .text, .notice: focusText = body
                case .emote(let emote): focusText = emote.body
                case .image, .video, .audio, .file, .gallery, .location: focusText = ""
                default: break
                }
            } else if case .messageLike(.sticker) = content {
                focusText = ""
                photoSource = NotificationBodyText.stickerSource(written)
            } else if case .messageLike(.poll) = content {
                focusText = ""
            }
            if case .messageLike(.roomMessage(let media, _)) = content {
                switch media {
                case .image(let item):
                    selectPreview(item.info?.thumbnailSource, size: item.info?.thumbnailInfo?.size, original: item.source)
                case .video(let item):
                    let poster = item.info?.thumbnailSource
                    selectPreview(poster?.url() == item.source.url() ? nil : poster,
                                  size: item.info?.thumbnailInfo?.size, original: item.source)
                case .file(let item):
                    let mime = item.info?.mimetype?.lowercased() ?? ""
                    let visual = mime.hasPrefix("image/") || NotificationBodyText.isVideo(item) ||
                        ["jpg", "jpeg", "png", "gif", "heic", "webp"].contains((item.filename as NSString).pathExtension.lowercased())
                    let poster = item.info?.thumbnailSource
                    selectPreview(poster?.url() == item.source.url() ? nil : poster,
                                  size: item.info?.thumbnailInfo?.size, original: visual ? item.source : nil)
                default: break
                }
            }
            if case .messageLike(.rtcNotification(let type, let expirationTs, let intent)) = content {
                call = Call(
                    rings: type == .ring,
                    isVideo: intent == .video,
                    expiresAt: Date(timeIntervalSince1970: TimeInterval(expirationTs) / 1000)
                )
            }
        }
    }

    /// The text a banner shows for an event, worded as the room list words it.
    private static func body(of content: TimelineEventContent) -> String? {
        guard case .messageLike(let content) = content else { return nil }
        switch content {
        case .roomMessage(let messageType, _):
            return switch messageType {
            case .text(let text): NotificationBodyText.plain(text.body, formatted: text.formatted?.body)
            case .image(let item): NotificationBodyText.caption(item.caption, formatted: item.formattedCaption?.body, fallback: "Sent an image")
            case .video(let item): NotificationBodyText.caption(item.caption, formatted: item.formattedCaption?.body, fallback: "Sent a video")
            case .audio: "Sent audio"
            case .file(let item) where NotificationBodyText.isVideo(item):
                NotificationBodyText.caption(item.caption, formatted: item.formattedCaption?.body, fallback: "Sent a video")
            case .file(let item): item.caption ?? (item.filename.isEmpty ? "Sent a file" : String(item.filename.prefix(200)))
            case .emote(let emote): "* \(emote.body)"
            case .notice(let notice): NotificationBodyText.plain(notice.body, formatted: notice.formatted?.body)
            case .location: "Shared a location"
            case .gallery: "Sent a gallery"
            case .other(_, let body): body
            }
        case .sticker: return "Sent a sticker"
        case .poll: return "Started a poll"
        case .rtcNotification: return "Started a call"
        default: return nil
        }
    }
}

private extension StoredSession {
    var session: Session {
        Session(
            accessToken: accessToken,
            refreshToken: refreshToken,
            userId: userId,
            deviceId: deviceId,
            homeserverUrl: homeserverUrl,
            oauthData: oauthData,
            slidingSyncVersion: .native
        )
    }
}

/// Reads the session from, and saves a refreshed one to, the keychain the
/// app shares, so a refresh made here is the one the app goes on with.
private final class ExtensionSessionDelegate: ClientSessionDelegate {
    struct NoSession: Error {}

    func retrieveSessionFromKeychain(userId: String) throws -> Session {
        guard let data = KeychainService.load(),
              let stored = try? JSONDecoder().decode(StoredSession.self, from: data),
              stored.userId == userId else { throw NoSession() }
        return stored.session
    }

    func saveSessionInKeychain(session: Session) {
        let stored = StoredSession(
            accessToken: session.accessToken,
            refreshToken: session.refreshToken,
            userId: session.userId,
            deviceId: session.deviceId,
            homeserverUrl: session.homeserverUrl,
            oauthData: session.oauthData
        )
        // The refresh spent the old tokens: a write the Keychain refuses is
        // tried again, as the app would find only spent ones.
        guard let data = try? JSONEncoder().encode(stored) else { return }
        for attempt in 0..<3 {
            // Checked and written with the app kept out, so a sign-out or
            // another sign-in there cannot fall between the two.
            // nil: the lock, or the Keychain, could not be had; tried again.
            let outcome: Bool?? = KeychainService.exclusively { () -> Bool? in
                switch KeychainService.lookUpSession() {
                case .notFound:
                    // Signed out in the app meanwhile: never written back.
                    return true
                case .found(let current):
                    // Another account or device signed in since: theirs stays.
                    guard let held = try? JSONDecoder().decode(StoredSession.self, from: current),
                          held.userId == stored.userId, held.deviceId == stored.deviceId else { return true }
                    return KeychainService.save(data) ? true : nil
                case .failed:
                    return nil
                }
            }
            if case .some(.some) = outcome { return }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.2) }
        }
        Logger(subsystem: "us.myong.metrix", category: "NotificationService").error("Keychain refused a refreshed session")
    }
}
