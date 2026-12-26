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
import Intents
import UserNotifications

/// What a message banner is made of, on the Mac, where the app makes its own,
/// and in the iOS notification service extension, which makes them for pushes.
nonisolated enum BannerSupport {
    /// A verified system contact helps Focus match allowed people. Keep the
    /// Matrix sender as the account handle, including in a group conversation.
    static func senderPerson(names: NotificationNames, senderId: String, image: Data?) -> INPerson {
        INPerson(
            personHandle: INPersonHandle(value: senderId, type: .unknown),
            nameComponents: nil,
            displayName: names.sender,
            image: image.map { INImage(imageData: $0) },
            contactIdentifier: names.contactID,
            customIdentifier: senderId
        )
    }

    /// A banner from a person, the way Messages shows one: their picture in
    /// place of the app's, and the room's for a group where the system allows
    /// it. Nil when the system will not take it.
    ///
    /// - Parameter donates: Whether the conversation may be suggested in the
    ///   share sheet and by Siri: not while the app is locked.
    static func communicating(
        _ content: UNNotificationContent,
        conversation: String, names: NotificationNames,
        senderId: String, senderImage: Data?, roomImage: Data?,
        ownUserId: String, donates: Bool
    ) async -> UNNotificationContent? {
        let sender = senderPerson(names: names, senderId: senderId, image: senderImage)
        // The user, who only needs to be told apart from the sender.
        let me = INPerson(
            personHandle: INPersonHandle(value: ownUserId, type: .unknown),
            nameComponents: nil, displayName: nil, image: nil,
            contactIdentifier: nil, customIdentifier: ownUserId, isMe: true
        )
        // The system takes a conversation for a group when it has a name and
        // more than one recipient: the user and the sender.
        let isGroup = names.group != nil
        let intent = INSendMessageIntent(
            recipients: isGroup ? [me, sender] : nil,
            outgoingMessageType: .outgoingMessageText,
            content: content.body,
            speakableGroupName: names.group.map { INSpeakableString(spokenPhrase: $0) },
            conversationIdentifier: conversation,
            serviceName: nil,
            sender: sender,
            attachments: nil
        )
        #if os(iOS)
        // The Mac shows the sender's picture alone, also for a group.
        if isGroup, let roomImage {
            intent.setImage(INImage(imageData: roomImage), forParameterNamed: \.speakableGroupName)
        }
        #endif
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        if donates && !names.usesContact { try? await interaction.donate() }
        return try? content.updating(from: intent)
    }

    /// Whether the server cannot see into a media source: an encrypted file
    /// has an "iv"; a plain one is a bare `mxc://` address.
    static func isEncrypted(sourceJSON: String) -> Bool {
        sourceJSON.contains("\"iv\"")
    }

    /// Where banners' photos wait for the system to take them.
    static var photoFolder: URL {
        FileManager.default.temporaryDirectory.appending(path: "BannerPhotos", directoryHint: .isDirectory)
    }

    /// Removes what banners that never went out left behind, once a minute
    /// old: newer ones may still be on their way.
    static func removeLeftovers(in folder: URL = photoFolder) {
        let manager = FileManager.default
        let old = Date.now.addingTimeInterval(-60)
        for item in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            let made = (try? item.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if made < old { try? manager.removeItem(at: item) }
        }
    }

    /// Keep a completed sender picture even if the group thumbnail times out.
    @concurrent
    static func pictures(
        space: String?, sender: String?, room: String?, limit: Duration = .seconds(4),
        thumbnail: @escaping @Sendable (String) async -> Data?
    ) async -> (sender: Data?, room: Data?) {
        let end = ContinuousClock.now + limit
        if let space, let image = await withinDeadline(limit / 2, { await thumbnail(space) }) {
            return (image, image)
        }
        @Sendable func load(_ url: String?) async -> Data? {
            let remaining = ContinuousClock.now.duration(to: end)
            guard let url, remaining > .zero, !Task.isCancelled else { return nil }
            return await withinDeadline(remaining) { await thumbnail(url) }
        }
        async let person = load(sender)
        async let group = load(room)
        return await (person, group)
    }

    /// What `work` gives within `limit`, or nil after it. The work is
    /// cancelled then and not waited for: a download that does not heed
    /// cancelling must not hold the banner.
    static func withinDeadline<Value: Sendable>(
        _ limit: Duration, _ work: @escaping @Sendable () async -> Value?
    ) async -> Value? {
        let answer = FirstAnswer<Value>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.wait(continuation)
                answer.hold(Task { answer.give(await work()) })
                answer.hold(Task {
                    try? await Task.sleep(for: limit)
                    answer.give(nil)
                })
            }
        } onCancel: {
            answer.give(nil)
        }
    }
}

/// The first answer of racing tasks, given once; the others are cancelled
/// then and not waited for.
nonisolated private final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value?, Never>?
    private var answered = false
    private var tasks: [Task<Void, Never>] = []

    func wait(_ continuation: CheckedContinuation<Value?, Never>) {
        let late = lock.withLock { () -> Bool in
            if answered { return true }
            self.continuation = continuation
            return false
        }
        // Cancelled before it began.
        if late { continuation.resume(returning: nil) }
    }

    func hold(_ task: Task<Void, Never>) {
        let late = lock.withLock { () -> Bool in
            if answered { return true }
            tasks.append(task)
            return false
        }
        if late { task.cancel() }
    }

    func give(_ value: Value?) {
        let (waiting, racing) = lock.withLock { () -> (CheckedContinuation<Value?, Never>?, [Task<Void, Never>]) in
            guard !answered else { return (nil, []) }
            answered = true
            defer { continuation = nil; tasks = [] }
            return (continuation, tasks)
        }
        racing.forEach { $0.cancel() }
        waiting?.resume(returning: value)
    }
}
