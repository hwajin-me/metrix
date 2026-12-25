// swiftlint:disable file_length
// Copyright 2026 Link Dupont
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
import os
import RelayInterface

/// Converts raw Matrix SDK timeline items into ``TimelineMessage`` models for the UI.
///
/// ``TimelineMessageMapper`` is a pure transformation layer with no side effects. It takes
/// an array of SDK ``TimelineItem`` values and produces an array of ``TimelineMessage``
/// models plus a set of event IDs whose reply details still need to be fetched from the
/// server.
///
/// Separating this mapping from the view model makes the conversion logic independently
/// testable and keeps the view model focused on state management and coordination.
struct TimelineMessageMapper: Sendable { // swiftlint:disable:this type_body_length
    /// The Matrix user ID of the signed-in user, used for highlight and reaction detection.
    let currentUserId: String?

    /// User-defined notification keywords. Messages whose body contains any of
    /// these keywords (case-insensitive) will be highlighted with the "@" badge.
    let notificationKeywords: [String]

    /// The result of mapping timeline items to messages.
    struct MappingResult {
        /// The ordered list of timeline messages, from oldest to newest.
        let messages: [TimelineMessage]
        /// Event IDs of messages with unresolved reply details that need fetching.
        let unresolvedReplyEventIds: Set<String>
        /// The messages by ID, for the next incremental pass. Built where the
        /// mapping ran, so the main thread need not walk the timeline for it.
        var cache: [String: TimelineMessage] = [:]
        /// Whether `messages` differs from what the timeline showed before.
        var changed = true
        /// Nil means row structure may have changed.
        var changedIDs: Set<String>? = nil
        /// Only the final values touched in this batch, even for structural updates.
        var archiveRows: [TimelineMessage] = []
    }

    enum ItemPatch: Sendable {
        case append([TimelineItem])
        case insert(Int, TimelineItem)
        case remove(Int)
        case set(Int, TimelineItem)
        case reset([TimelineItem])
    }

    /// Map only new SDK items, then replay the ordered batch against retained storage.
    nonisolated func mapPatches(_ patches: [ItemPatch], state: inout PatchState) -> MappingResult {
        let mapped: [PatchState.Patch] = patches.map { patch in
            switch patch {
            case .append(let items): .append(items.map { mapItem($0) })
            case .insert(let index, let item): .insert(index, mapItem(item))
            case .remove(let index): .remove(index)
            case .set(let index, let item): .set(index, mapItem(item))
            case .reset(let items): .reset(items.map { mapItem($0) })
            }
        }
        var result = state.apply(mapped)
        guard result.changed else { return result }
        var touched = Set<String>()
        for patch in mapped {
            switch patch {
            case .reset:
                result.archiveRows = result.messages
                return result
            case .append(let rows):
                for case let row? in rows { touched.insert(row.message.id) }
            case .insert(_, let row), .set(_, let row):
                if let row { touched.insert(row.message.id) }
            case .remove: break
            }
        }
        result.archiveRows = touched.compactMap { result.cache[$0] }
        return result
    }

    /// Retain one state per timeline. Patches use SDK item indices, including hidden items.
    nonisolated struct PatchState: Sendable {
        enum Patch: Sendable {
            case append([SingleItemResult?])
            case insert(Int, SingleItemResult?)
            case remove(Int)
            case set(Int, SingleItemResult?)
            case reset([SingleItemResult?])
        }

        private var slots: [SingleItemResult?] = []
        private var positions: [Int: Int] = [:]
        private var messages: [TimelineMessage] = []
        private var cache: [String: TimelineMessage] = [:]
        private var unresolved: Set<String> = []

        /// Set-only batches compare just the replaced messages. Structural batches rebuild the projection.
        mutating func apply(_ patches: [Patch]) -> MappingResult {
            let previous = messages
            var originals: [String: TimelineMessage] = [:]
            var structural = false
            var changed: Set<String> = []
            for patch in patches {
                switch patch {
                case .append(let values): slots.append(contentsOf: values); structural = true
                case .insert(let index, let value): slots.insert(value, at: index); structural = true
                case .remove(let index): slots.remove(at: index); structural = true
                case .reset(let values): slots = values; structural = true
                case .set(let index, let value):
                    let old = slots[index]
                    slots[index] = value
                    guard !structural else { continue }
                    guard let old, let value, old.message.id == value.message.id,
                          old.message.kind != .callEvent, value.message.kind != .callEvent,
                          let position = positions[index] else { structural = true; continue }
                    if originals[value.message.id] == nil { originals[value.message.id] = old.message }
                    if old.message != value.message {
                        changed.insert(value.message.id)
                        messages[position] = value.message
                        cache[value.message.id] = value.message
                    }
                    unresolved.remove(old.message.eventID)
                    if value.hasUnresolvedReply { unresolved.insert(value.message.eventID) }
                }
            }
            if structural {
                messages = []
                positions = [:]
                cache = [:]
                unresolved = []
                for (index, slot) in slots.enumerated() {
                    guard let slot else { continue }
                    if slot.hasUnresolvedReply { unresolved.insert(slot.message.eventID) }
                    if slot.message.kind == .callEvent, let last = messages.last,
                       last.kind == .callEvent, last.senderID == slot.message.senderID { continue }
                    positions[index] = messages.count
                    messages.append(slot.message)
                    cache[slot.message.id] = slot.message
                }
            }
            if !structural {
                changed = changed.filter { cache[$0] != originals[$0] }
            }
            return MappingResult(messages: messages, unresolvedReplyEventIds: unresolved,
                                 cache: cache, changed: structural ? messages != previous : !changed.isEmpty,
                                 changedIDs: structural ? nil : changed)
        }
    }

    /// The result of mapping a single timeline item to a message.
    struct SingleItemResult: Sendable {
        /// The mapped message.
        let message: TimelineMessage
        /// Whether the message has an unresolved reply that needs fetching.
        let hasUnresolvedReply: Bool
    }

    // MARK: - Extracted Content

    /// The result of extracting content from an `EventTimelineItem`.
    private struct ExtractedContent {
        var body: String
        var attributedBody: AttributedString?
        var kind: TimelineMessage.Kind
        var mediaInfo: TimelineMessage.MediaInfo?
        var formattedBody: String?
        var isEdited: Bool
        var location: TimelineMessage.Location?
        var poll: TimelineMessage.Poll?
    }

    // swiftlint:disable function_body_length cyclomatic_complexity
    /// Extracts the body, kind, media info, and formatted body from an event's content.
    ///
    /// Returns `nil` for unsupported content types (e.g. call invites, encryption keys).
    nonisolated private static func extractContent(from event: EventTimelineItem) -> ExtractedContent? {
    // swiftlint:enable function_body_length cyclomatic_complexity
        let body: String
        let kind: TimelineMessage.Kind
        var attributedBody: AttributedString?
        var mediaInfo: TimelineMessage.MediaInfo?
        var formattedBody: String?
        var isEdited = false
        var location: TimelineMessage.Location?
        var poll: TimelineMessage.Poll?

        switch event.content {
        case .msgLike(let msgLikeContent):
            switch msgLikeContent.kind {
            case .message(let messageContent):
                isEdited = messageContent.isEdited
                switch messageContent.msgType {
                case .text(let textContent):
                    body = textContent.body
                    kind = .text
                    if case .html = textContent.formatted?.format {
                        formattedBody = textContent.formatted?.body
                    }
                case .emote(let emoteContent):
                    body = emoteContent.body
                    kind = .emote
                    if case .html = emoteContent.formatted?.format {
                        formattedBody = emoteContent.formatted?.body
                    }
                case .notice(let noticeContent):
                    body = noticeContent.body
                    kind = .notice
                    if case .html = noticeContent.formatted?.format {
                        formattedBody = noticeContent.formatted?.body
                    }
                case .image(let imageContent):
                    body = imageContent.caption ?? "Image"
                    kind = .image
                    mediaInfo = .init(
                        mxcURL: imageContent.source.url(),
                        mediaSourceJSON: imageContent.source.toJson(),
                        filename: imageContent.filename,
                        mimetype: imageContent.info?.mimetype,
                        width: imageContent.info?.width,
                        height: imageContent.info?.height,
                        size: imageContent.info?.size,
                        caption: imageContent.caption
                    )
                    if let thumbnail = imageContent.info?.thumbnailSource {
                        mediaInfo?.thumbnailURL = thumbnail.url()
                        mediaInfo?.thumbnailSourceJSON = thumbnail.toJson()
                    }
                case .video(let videoContent):
                    body = videoContent.caption ?? videoContent.filename
                    kind = .video
                    mediaInfo = .init(
                        mxcURL: videoContent.source.url(),
                        mediaSourceJSON: videoContent.source.toJson(),
                        filename: videoContent.filename,
                        mimetype: videoContent.info?.mimetype,
                        width: videoContent.info?.width,
                        height: videoContent.info?.height,
                        size: videoContent.info?.size,
                        caption: videoContent.caption,
                        duration: videoContent.info?.duration
                    )
                    if let thumbnail = videoContent.info?.thumbnailSource {
                        mediaInfo?.thumbnailURL = thumbnail.url()
                        mediaInfo?.thumbnailSourceJSON = thumbnail.toJson()
                    }
                case .audio(let audioContent):
                    body = audioContent.caption ?? audioContent.filename
                    kind = .audio
                    mediaInfo = .init(
                        mxcURL: audioContent.source.url(),
                        mediaSourceJSON: audioContent.source.toJson(),
                        filename: audioContent.filename,
                        mimetype: audioContent.info?.mimetype,
                        size: audioContent.info?.size,
                        caption: audioContent.caption,
                        // Prefer the unstable audio details: senders that record
                        // a voice message put the authoritative duration there,
                        // alongside the waveform.
                        duration: audioContent.audio?.duration ?? audioContent.info?.duration,
                        isVoiceMessage: audioContent.voice != nil,
                        waveform: audioContent.audio?.waveform
                    )
                case .file(let fileContent):
                    body = fileContent.caption ?? fileContent.filename
                    kind = .file
                    mediaInfo = .init(
                        mxcURL: fileContent.source.url(),
                        mediaSourceJSON: fileContent.source.toJson(),
                        filename: fileContent.filename,
                        mimetype: fileContent.info?.mimetype,
                        size: fileContent.info?.size,
                        caption: fileContent.caption
                    )
                case .location(let content):
                    body = content.description ?? content.body
                    kind = .location
                    location = .init(geoURI: content.geoUri, description: content.description)
                case .gallery(let gallery):
                    // The first image stands for the set; the body says how many.
                    let count = gallery.itemtypes.count
                    body = gallery.body.isEmpty ? (count == 1 ? "1 item" : "\(count) items") : gallery.body
                    let firstImage = gallery.itemtypes.lazy.compactMap { item -> ImageMessageContent? in
                        if case .image(let content) = item { content } else { nil }
                    }.first
                    if let first = firstImage {
                        kind = .image
                        mediaInfo = .init(
                            mxcURL: first.source.url(),
                            mediaSourceJSON: first.source.toJson(),
                            filename: first.filename,
                            mimetype: first.info?.mimetype,
                            width: first.info?.width,
                            height: first.info?.height,
                            size: first.info?.size,
                            caption: count > 1 ? "\(count) items" : first.caption
                        )
                    } else {
                        // No image to show: its text, rather than a file row
                        // with nothing to open.
                        kind = .text
                    }
                case .other:
                    body = "Message"
                    kind = .other
                }
            case .sticker(let stickerBody, let info, let source):
                // Drawn like an image; the body is the sticker's description.
                body = stickerBody
                kind = .sticker
                mediaInfo = .init(
                    mxcURL: source.url(),
                    mediaSourceJSON: source.toJson(),
                    filename: stickerBody,
                    mimetype: info.mimetype,
                    width: info.width,
                    height: info.height,
                    size: info.size
                )
            case .poll(let question, let pollKind, let maxSelections, let answers, let votes, let endTime, _):
                body = question
                kind = .poll
                poll = .init(
                    question: question,
                    answers: answers.map { .init(id: $0.id, text: $0.text, voterIDs: votes[$0.id] ?? []) },
                    maxSelections: Int(max(1, maxSelections)),
                    isDisclosed: pollKind == .disclosed,
                    endedAt: endTime.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
                )
            case .redacted:
                body = "This message was deleted"
                kind = .redacted
            case .unableToDecrypt:
                body = "Waiting for encryption key"
                kind = .encrypted
            case .other:
                return nil
            case .liveLocation:
                body = "Live location"
                kind = .liveLocation
            }
        case .roomMembership(let userId, let userDisplayName, let change, let reason):
            let name = userDisplayName ?? userId
            var attributed = membershipDescription(name: name, userId: userId, change: change)
            attributed += removalDetail(
                change: change, target: userId, sender: event.sender,
                senderName: extractSenderInfo(event).displayName, reason: reason
            )
            body = String(attributed.characters)
            attributedBody = attributed
            kind = .membership
        case .profileChange(let displayName, let prevDisplayName, let avatarUrl, let prevAvatarUrl):
            let senderInfo = extractSenderInfo(event)
            let attributed = profileChangeDescription(
                displayName: displayName,
                prevDisplayName: prevDisplayName,
                avatarUrl: avatarUrl,
                prevAvatarUrl: prevAvatarUrl,
                senderName: senderInfo.displayName ?? event.sender,
                userId: event.sender
            )
            body = String(attributed.characters)
            attributedBody = attributed
            kind = .profileChange
        case .state(let stateKey, let content):
            let (stateBody, stateKind) = describeStateEvent(
                content,
                stateKey: stateKey,
                senderDisplayName: {
                    if case .ready(let name, _, _) = event.senderProfile { return name }
                    return nil
                }(),
                senderId: event.sender
            )
            guard let stateBody else { return nil }
            body = stateBody
            kind = stateKind
        default:
            return nil
        }

        return ExtractedContent(
            body: body, attributedBody: attributedBody, kind: kind, mediaInfo: mediaInfo,
            formattedBody: formattedBody, isEdited: isEdited, location: location, poll: poll
        )
    }

    /// Extracts the sender display name and avatar URL from an event's sender profile.
    nonisolated private static func extractSenderInfo(
        _ event: EventTimelineItem
    ) -> (displayName: String?, avatarURL: String?) {
        switch event.senderProfile {
        case .ready(let name, _, let url): (name, url)
        default: (nil, nil)
        }
    }

    /// Extracts the event ID or transaction ID as a stable string identifier.
    nonisolated private static func extractEventId(_ event: EventTimelineItem) -> String {
        switch event.eventOrTransactionId {
        case .eventId(let id): id
        case .transactionId(let id): id
        }
    }

    /// Extracts reactions, highlight status, reply detail, and thread root from
    /// a message-like event's content.
    nonisolated private func extractReactionsAndContext(
        from event: EventTimelineItem,
        body: String
    ) -> (
        reactions: [TimelineMessage.ReactionGroup],
        isHighlighted: Bool,
        replyDetail: TimelineMessage.ReplyDetail?,
        hasUnresolvedReply: Bool,
        threadRootEventID: String?,
        threadSummary: TimelineMessage.ThreadSummary?
    ) {
        guard case .msgLike(let ml) = event.content else {
            return ([], false, nil, false, nil, nil)
        }

        var threadSummary: TimelineMessage.ThreadSummary?
        if let summary = ml.threadSummary, summary.numReplies() > 0 {
            var latestSenderName: String?
            if case .ready(_, let sender, let profile, _, _) = summary.latestEvent() {
                if case .ready(let name, _, _) = profile, let name, !name.isEmpty {
                    latestSenderName = name
                } else {
                    latestSenderName = sender
                }
            }
            threadSummary = .init(replyCount: Int(summary.numReplies()), latestSenderName: latestSenderName)
        }

        let reactions = ml.reactions.map { reaction in
            TimelineMessage.ReactionGroup(
                key: reaction.key,
                count: reaction.senders.count,
                senderIDs: reaction.senders.map(\.senderId),
                highlightedByCurrentUser: reaction.senders.contains { $0.senderId == currentUserId }
            )
        }

        var isHighlighted = false
        if !event.isOwn {
            if let userId = currentUserId,
               case .message(let mc) = ml.kind,
               let mentions = mc.mentions {
                isHighlighted = mentions.userIds.contains(userId) || mentions.room
            }
            if !isHighlighted {
                isHighlighted = HighlightMatcher.bodyMatchesHighlightRules(
                    body, currentUserId: currentUserId, keywords: notificationKeywords
                )
            }
        }

        var replyDetail: TimelineMessage.ReplyDetail?
        var hasUnresolvedReply = false
        if let replyTo = ml.inReplyTo {
            let replyEventId = replyTo.eventId()
            switch replyTo.event() {
            case .ready(let content, let sender, let senderProfile, _, _):
                let replyDisplayName: String? =
                    if case .ready(let name, _, _) = senderProfile { name } else { nil }
                let replyBody: String
                var replyFormattedBody: String?
                var replyImageURL: String?
                var replyMediaSourceJSON: String?
                if case .msgLike(let replyMl) = content,
                   case .message(let replyMsg) = replyMl.kind {
                    replyBody = replyMsg.body
                    switch replyMsg.msgType {
                    case .text(let tc) where tc.formatted?.format == .html:
                        replyFormattedBody = tc.formatted?.body
                    case .emote(let ec) where ec.formatted?.format == .html:
                        replyFormattedBody = ec.formatted?.body
                    case .notice(let nc) where nc.formatted?.format == .html:
                        replyFormattedBody = nc.formatted?.body
                    case .image(let ic):
                        replyImageURL = ic.source.url()
                        replyMediaSourceJSON = ic.source.toJson()
                    default:
                        break
                    }
                } else {
                    replyBody = "Message"
                }
                replyDetail = .init(
                    eventID: replyEventId, senderID: sender,
                    senderDisplayName: replyDisplayName, body: replyBody,
                    formattedBody: replyFormattedBody,
                    imageURL: replyImageURL, mediaSourceJSON: replyMediaSourceJSON
                )
            case .pending:
                replyDetail = .init(eventID: replyEventId, senderID: "", senderDisplayName: nil, body: "")
                hasUnresolvedReply = true
            case .unavailable:
                replyDetail = .init(eventID: replyEventId, senderID: "", senderDisplayName: nil, body: "")
                hasUnresolvedReply = true
            case .error:
                replyDetail = .init(eventID: replyEventId, senderID: "", senderDisplayName: nil, body: "")
            }
        }

        return (reactions, isHighlighted, replyDetail, hasUnresolvedReply, ml.threadRoot, threadSummary)
    }

    /// Who has read up to this event, the user excepted, in a stable order.
    nonisolated private func readers(of event: EventTimelineItem) -> [String] {
        event.readReceipts.keys.filter { $0 != currentUserId }.sorted()
    }

    nonisolated private static func editTime(_ event: EventTimelineItem) -> UInt64? {
        guard let json = event.lazyProvider.debugInfo().latestEditJson,
              let fields = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
        return fields["origin_server_ts"] as? UInt64
    }

    // MARK: - Mapping Methods

    /// Maps an array of raw SDK timeline items into ``TimelineMessage`` models.
    ///
    /// Handles message-like events, membership changes, profile changes, and room
    /// state events. Unsupported content types (e.g. call invites) are skipped.
    /// For each supported event, the mapper extracts the body, kind, media info,
    /// reactions, highlight status, and reply context.
    ///
    /// - Parameter items: The raw timeline items from the SDK.
    /// - Returns: A ``MappingResult`` containing the mapped messages and any unresolved reply IDs.
    func mapItems(_ items: [TimelineItem]) -> MappingResult {
        var result: [TimelineMessage] = []
        var pendingReplyFetchIds: Set<String> = []

        for item in items {
            guard let event = item.asEvent() else { continue }
            guard let content = Self.extractContent(from: event) else { continue }

            let context = extractReactionsAndContext(from: event, body: content.body)
            let (displayName, avatarURL) = Self.extractSenderInfo(event)
            let ts = Date(timeIntervalSince1970: TimeInterval(event.timestamp) / 1000)
            let stableId = item.uniqueId().id
            let eventId = Self.extractEventId(event)

            if context.hasUnresolvedReply {
                pendingReplyFetchIds.insert(eventId)
            }

            result.append(TimelineMessage(
                id: stableId,
                eventID: eventId,
                senderID: event.sender,
                senderDisplayName: displayName,
                senderAvatarURL: avatarURL,
                body: content.body,
                attributedBody: content.attributedBody,
                formattedBody: content.formattedBody,
                timestamp: ts,
                isOutgoing: event.isOwn,
                kind: content.kind,
                mediaInfo: content.mediaInfo,
                reactions: context.reactions,
                isHighlighted: context.isHighlighted,
                highlightedMentionUserId: context.isHighlighted ? currentUserId : nil,
                highlightKeywords: context.isHighlighted ? notificationKeywords : [],
                replyDetail: context.replyDetail,
                isEdited: content.isEdited,
                sendState: Self.mapSendState(event.localSendState),
                threadRootEventID: context.threadRootEventID,
                threadSummary: context.threadSummary,
                location: content.location,
                poll: content.poll,
                readByUserIds: readers(of: event),
                sendFailureKind: Self.failureKind(event.localSendState),
                isSendFailureRecoverable: Self.failureRecoverable(event.localSendState)
            ))
            if content.isEdited { result[result.count - 1].editTimestampMS = Self.editTime(event) }
        }

        result = Self.deduplicateCallEvents(result)
        return MappingResult(messages: result, unresolvedReplyEventIds: pendingReplyFetchIds)
    }

    /// Maps a single SDK ``TimelineItem`` into a ``SingleItemResult``.
    ///
    /// Returns `nil` if the item is not an event or has an unsupported content type.
    /// This is the preferred entry point for surgical (per-item) mapping.
    nonisolated func mapItem(_ item: TimelineItem) -> SingleItemResult? {
        guard let event = item.asEvent() else { return nil }
        return mapItem(item, event: event)
    }

    /// History scans already materialize the event to inspect its relations.
    /// Reuse it so the SDK does not copy the full event across the FFI twice.
    nonisolated func mapItem(_ item: TimelineItem, event: EventTimelineItem) -> SingleItemResult? {
        guard event.eventTypeRaw != BridgeDeliveryStatus.eventType else { return nil }
        guard let content = Self.extractContent(from: event) else { return nil }

        let context = extractReactionsAndContext(from: event, body: content.body)
        let (displayName, avatarURL) = Self.extractSenderInfo(event)
        let ts = Date(timeIntervalSince1970: TimeInterval(event.timestamp) / 1000)
        let stableId = item.uniqueId().id
        let eventId = Self.extractEventId(event)

        var message = TimelineMessage(
            id: stableId,
            eventID: eventId,
            senderID: event.sender,
            senderDisplayName: displayName,
            senderAvatarURL: avatarURL,
            body: content.body,
            attributedBody: content.attributedBody,
            formattedBody: content.formattedBody,
            timestamp: ts,
            isOutgoing: event.isOwn,
            kind: content.kind,
            mediaInfo: content.mediaInfo,
            reactions: context.reactions,
            isHighlighted: context.isHighlighted,
            highlightedMentionUserId: context.isHighlighted ? currentUserId : nil,
            highlightKeywords: context.isHighlighted ? notificationKeywords : [],
            replyDetail: context.replyDetail,
            isEdited: content.isEdited,
            sendState: Self.mapSendState(event.localSendState),
            threadRootEventID: context.threadRootEventID,
            threadSummary: context.threadSummary,
            location: content.location,
            poll: content.poll,
            readByUserIds: readers(of: event),
                sendFailureKind: Self.failureKind(event.localSendState),
                isSendFailureRecoverable: Self.failureRecoverable(event.localSendState)
        )
        if content.isEdited { message.editTimestampMS = Self.editTime(event) }
        message.hasUnresolvedReply = context.hasUnresolvedReply
        return SingleItemResult(message: message, hasUnresolvedReply: context.hasUnresolvedReply)
    }

    /// Maps an array of SDK timeline items into messages, reusing cached messages
    /// for items at unchanged indices.
    ///
    /// - Parameters:
    ///   - items: The full timeline items array.
    ///   - itemIDs: Pre-extracted event/transaction IDs parallel to `items`,
    ///     maintained by `TimelineViewModel.applyDiffs` to avoid FFI calls
    ///     during cache lookups. `nil` entries represent non-event items.
    ///   - changedIndices: Indices that were modified by the latest diff batch.
    ///     Pass `nil` to remap all items (equivalent to a reset).
    ///   - existingMessages: Previously mapped messages keyed by event/transaction ID,
    ///     used to avoid remapping unchanged items.
    /// - Returns: A ``MappingResult`` with the ordered messages and unresolved reply IDs.
    @concurrent
    func mapItemsIncrementally(
        _ items: [TimelineItem],
        itemIDs: [String?],
        changedIndices: IndexSet?,
        existingMessages: [String: TimelineMessage],
        current: [TimelineMessage] = []
    ) async -> MappingResult {
        let mapState = PerformanceSignposts.messageMapper.beginInterval(
            PerformanceSignposts.MessageMapperName.mapIncrementally,
            "\(items.count) items, \(changedIndices?.count ?? -1) changed"
        )

        // What can be reused is reused: an unchanged item is found by its
        // pre-extracted ID, without a call into the SDK.
        var slots = [SingleItemResult?](repeating: nil, count: items.count)
        var toMap: [Int] = []
        var cacheMisses = 0
        for index in items.indices {
            if let changedIndices, !changedIndices.contains(index) {
                if let itemID = itemIDs[index], let cached = existingMessages[itemID] {
                    slots[index] = SingleItemResult(message: cached, hasUnresolvedReply: cached.hasUnresolvedReply)
                    continue
                }
                cacheMisses += 1
            }
            toMap.append(index)
        }

        // The rest is mapped from scratch, each item several calls into the
        // SDK. A long history arrives as thousands of them at once, so those
        // are shared out over the cores.
        for (index, mapped) in await mapInParallel(toMap, of: items) {
            slots[index] = mapped
        }

        var result: [TimelineMessage] = []
        result.reserveCapacity(items.count)
        var pendingReplyFetchIds: Set<String> = []
        for case let slot? in slots {
            if slot.hasUnresolvedReply { pendingReplyFetchIds.insert(slot.message.eventID) }
            result.append(slot.message)
        }

        PerformanceSignposts.messageMapper.endInterval(
            PerformanceSignposts.MessageMapperName.mapIncrementally,
            mapState,
            "\(result.count) mapped, \(items.count - toMap.count) hits, \(cacheMisses) misses, \(toMap.count) FFI lookups"
        )
        // As in the full mapping: a call's leave event would otherwise show
        // as a second "started a call" once the timeline updates live.
        result = Self.deduplicateCallEvents(result)

        var cache: [String: TimelineMessage] = [:]
        cache.reserveCapacity(result.count)
        for message in result { cache[message.id] = message }
        return MappingResult(
            messages: result, unresolvedReplyEventIds: pendingReplyFetchIds,
            cache: cache, changed: result != current
        )
    }

    /// Below this many items one core is quicker than sharing the work out.
    nonisolated static let parallelThreshold = 256

    /// Maps the items at `indices`, on several cores when there are many.
    private nonisolated func mapInParallel(
        _ indices: [Int], of items: [TimelineItem]
    ) async -> [(Int, SingleItemResult?)] {
        guard indices.count >= Self.parallelThreshold else {
            return indices.map { ($0, mapItem(items[$0])) }
        }
        let cores = max(2, ProcessInfo.processInfo.activeProcessorCount - 1)
        let size = max(64, (indices.count + cores - 1) / cores)
        return await withTaskGroup(of: [(Int, SingleItemResult?)].self) { group in
            for start in stride(from: 0, to: indices.count, by: size) {
                let chunk = indices[start..<min(start + size, indices.count)]
                group.addTask(priority: .userInitiated) {
                    chunk.map { ($0, mapItem(items[$0])) }
                }
            }
            var all: [(Int, SingleItemResult?)] = []
            all.reserveCapacity(indices.count)
            for await part in group { all.append(contentsOf: part) }
            return all
        }
    }

    /// Maps a single `EventTimelineItem` into a ``TimelineMessage``, if it is a supported event.
    ///
    /// Returns `nil` for unsupported content types (e.g. call invites).
    ///
    /// - Parameters:
    ///   - event: The SDK event timeline item.
    ///   - uniqueId: The stable unique identifier from the parent ``TimelineItem``.
    ///     When mapping from an `EventTimelineItem` directly (e.g. pinned messages),
    ///     pass the event ID as a fallback since pinned messages are always server-confirmed.
    func mapEventItem(_ event: EventTimelineItem, uniqueId: String) -> TimelineMessage? {
        guard let content = Self.extractContent(from: event) else { return nil }

        let (displayName, avatarURL) = Self.extractSenderInfo(event)
        let ts = Date(timeIntervalSince1970: TimeInterval(event.timestamp) / 1000)
        let eventId = Self.extractEventId(event)

        return TimelineMessage(
            id: uniqueId,
            eventID: eventId,
            senderID: event.sender,
            senderDisplayName: displayName,
            senderAvatarURL: avatarURL,
            body: content.body,
            attributedBody: content.attributedBody,
            formattedBody: content.formattedBody,
            timestamp: ts,
            isOutgoing: event.isOwn,
            kind: content.kind,
            mediaInfo: content.mediaInfo,
            isEdited: content.isEdited,
            sendState: Self.mapSendState(event.localSendState),
            location: content.location,
            poll: content.poll,
            readByUserIds: readers(of: event),
                sendFailureKind: Self.failureKind(event.localSendState),
                isSendFailureRecoverable: Self.failureRecoverable(event.localSendState)
        )
    }

    // MARK: - Send State Mapping

    /// Converts the SDK's ``EventSendState`` into the app's ``TimelineMessage.SendState``.
    ///
    /// Returns `nil` for events that have no local send state (i.e. remote events
    /// or confirmed local echoes whose state has been cleared by the SDK).
    nonisolated private static func mapSendState(_ sdkState: EventSendState?) -> TimelineMessage.SendState? {
        guard let sdkState else { return nil }
        switch sdkState {
        case .notSentYet:
            return .notSentYet
        case .sendingFailed(let error, _):
            return .sendingFailed(sendFailureDescription(error))
        case .sent:
            return .sent
        }
    }

    nonisolated private static func failureRecoverable(_ state: EventSendState?) -> Bool? {
        guard case .sendingFailed(_, let recoverable) = state else { return nil }
        return recoverable
    }

    nonisolated private static func failureKind(_ state: EventSendState?) -> TimelineMessage.SendFailureKind? {
        guard case .sendingFailed(let error, let recoverable) = state else { return nil }
        if case .genericApiError(let message) = error {
            if ErrorReporter.rejectedToken(message) { return .auth }
            if message.contains("M_FORBIDDEN") { return .forbidden }
            if message.contains("M_TOO_LARGE") || message.range(of: #"(?i)(?:HTTP(?:/\d(?:\.\d)?)?\s+|status(?:\s+code)?[\s:=]+)413\b"#, options: .regularExpression) != nil { return .tooLarge }
        }
        return recoverable ? .transient : .unknown
    }

    /// Returns a human-readable description for a send queue wedge error.
    nonisolated private static func sendFailureDescription(_ error: QueueWedgeError) -> String {
        switch error {
        case .insecureDevices:
            "Unverified devices in this room"
        case .identityViolations:
            "A user's verification status changed"
        case .crossVerificationRequired:
            "Session verification required"
        case .missingMediaContent:
            "Media content is no longer available"
        case .invalidMimeType(let mimeType):
            "Invalid file type: \(mimeType)"
        case .genericApiError(let msg):
            // Mostly an expired token the SDK renews: the session is checked
            // apart, and a sign-in asked for there if it is really gone.
            ErrorReporter.rejectedToken(msg) ? "Session needs checking before sending." : ErrorText.readable(msg)
        }
    }

    // MARK: - Call Event Deduplication

    /// Suppresses consecutive call membership events from the same sender.
    /// Leave events otherwise appear as another call start.
    nonisolated static func deduplicateCallEvents(_ messages: [TimelineMessage]) -> [TimelineMessage] {
        var result: [TimelineMessage] = []
        for message in messages {
            if message.kind == .callEvent,
               let last = result.last,
               last.kind == .callEvent,
               last.senderID == message.senderID {
                continue
            }
            result.append(message)
        }
        return result
    }

    // MARK: - System Event Descriptions

    /// Who removed the member, and why, to follow the description of it.
    nonisolated static func removalDetail(
        change: MembershipChange?, target: String, sender: String, senderName: String?, reason: String?
    ) -> AttributedString {
        switch change {
        case .kicked, .banned, .kickedAndBanned: break
        default: return AttributedString()
        }
        var detail = AttributedString()
        if sender != target {
            detail += plain(" by ") + linkedName(senderName ?? sender, userId: sender)
        }
        // Written by another user: one line, and not without end.
        let reason = (reason ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !reason.isEmpty { detail += plain(": " + reason.prefix(200)) }
        return detail
    }

    // swiftlint:disable cyclomatic_complexity
    /// Returns a human-readable description for a membership change event.
    ///
    /// - Parameters:
    ///   - name: The display name (or user ID) of the member.
    ///   - userId: The member's Matrix user ID, used to build `matrix.to` links.
    ///   - change: The type of membership change.
    nonisolated static func membershipDescription(
        name: String,
        userId: String? = nil,
        change: MembershipChange?
    ) -> AttributedString {
    // swiftlint:enable cyclomatic_complexity
        let linked = linkedName(name, userId: userId)
        guard let change else { return linked + plain(" membership changed") }
        switch change {
        case .joined:
            return linked + plain(" joined the room")
        case .left:
            return linked + plain(" left the room")
        case .banned:
            return linked + plain(" was banned")
        case .unbanned:
            return linked + plain(" was unbanned")
        case .kicked:
            return linked + plain(" was removed from the room")
        case .invited:
            return linked + plain(" was invited")
        case .kickedAndBanned:
            return linked + plain(" was removed and banned")
        case .invitationAccepted:
            return linked + plain(" accepted the invitation")
        case .invitationRejected:
            return linked + plain(" rejected the invitation")
        case .invitationRevoked:
            return linked + plain("'s invitation was revoked")
        case .knocked:
            return linked + plain(" requested to join")
        case .knockAccepted:
            return linked + plain("'s join request was accepted")
        case .knockRetracted:
            return linked + plain(" retracted their join request")
        case .knockDenied:
            return linked + plain("'s join request was denied")
        case .none, .error, .notImplemented:
            return linked + plain(" membership changed")
        }
    }

    /// Returns a human-readable description for a profile change event.
    ///
    /// - Parameters:
    ///   - displayName: The new display name from the event content.
    ///   - prevDisplayName: The previous display name from the event content.
    ///   - avatarUrl: The new avatar URL from the event content.
    ///   - prevAvatarUrl: The previous avatar URL from the event content.
    ///   - senderName: Fallback name from the sender profile or user ID.
    ///   - userId: The sender's Matrix user ID, used to build `matrix.to` links.
    nonisolated static func profileChangeDescription(
        displayName: String?,
        prevDisplayName: String?,
        avatarUrl: String?,
        prevAvatarUrl: String?,
        senderName: String? = nil,
        userId: String? = nil
    ) -> AttributedString {
        let nameChanged = displayName != prevDisplayName
        let avatarChanged = avatarUrl != prevAvatarUrl

        if nameChanged, let prev = prevDisplayName, let new = displayName {
            if avatarChanged {
                return linkedName(prev, userId: userId) + plain(" changed their name to ")
                    + linkedName(new, userId: userId) + plain(" and updated their avatar")
            }
            return linkedName(prev, userId: userId) + plain(" changed their name to ")
                + linkedName(new, userId: userId)
        } else if nameChanged, let new = displayName {
            if avatarChanged {
                return linkedName(new, userId: userId) + plain(" set their name and updated their avatar")
            }
            return linkedName(new, userId: userId) + plain(" set their display name")
        } else if nameChanged, let prev = prevDisplayName {
            return linkedName(prev, userId: userId) + plain(" removed their display name")
        } else if avatarChanged {
            let name = displayName ?? prevDisplayName ?? senderName ?? "A user"
            if avatarUrl != nil {
                return linkedName(name, userId: userId) + plain(" updated their avatar")
            }
            return linkedName(name, userId: userId) + plain(" removed their avatar")
        }

        let name = displayName ?? prevDisplayName ?? senderName ?? "A user"
        return linkedName(name, userId: userId) + plain(" updated their profile")
    }

    // MARK: - Attributed String Helpers

    /// Creates an `AttributedString` for a user name, optionally linking it to a
    /// `matrix.to` URL when a user ID is available.
    private nonisolated static func linkedName(_ name: String, userId: String?) -> AttributedString {
        var result = AttributedString(name)
        if let userId,
           let encoded = userId.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
           let url = URL(string: "https://matrix.to/#/\(encoded)") {
            result.link = url
        }
        return result
    }

    /// Creates a plain (unlinked) `AttributedString` from a literal string.
    private nonisolated static func plain(_ text: String) -> AttributedString {
        AttributedString(text)
    }

    /// Routes a state event to the appropriate description and message kind.
    ///
    /// Returns `nil` body for events that should be hidden (e.g. encryption key exchange).
    nonisolated static func describeStateEvent(
        _ state: OtherState,
        stateKey: String,
        senderDisplayName: String?,
        senderId: String
    ) -> (body: String?, kind: TimelineMessage.Kind) {
        if case .custom(let type) = state {
            switch type {
            case "org.matrix.msc3401.call.member":
                let name = senderDisplayName ?? senderId
                // Empty state key or one starting with "_" indicates join/leave.
                // A non-empty content means joining; removal sends empty content
                // which the SDK may or may not surface — treat presence of the event as a join.
                return ("\(name) started a call", .callEvent)
            case "io.element.call.encryption_keys":
                // Internal key exchange — don't show in timeline.
                return (nil, .stateEvent)
            default:
                return (stateEventDescription(state), .stateEvent)
            }
        }
        return (stateEventDescription(state), .stateEvent)
    }

    // swiftlint:disable cyclomatic_complexity
    /// Returns a human-readable description for a room state change event.
    nonisolated static func stateEventDescription(_ state: OtherState) -> String {
    // swiftlint:enable cyclomatic_complexity
        switch state {
        case .roomName(let name):
            if let name, !name.isEmpty {
                return "Room name changed to \(name)"
            }
            return "Room name was removed"
        case .roomTopic(let topic):
            if let topic, !topic.isEmpty {
                return "Room topic was changed"
            }
            return "Room topic was removed"
        case .roomAvatar:
            return "Room avatar was changed"
        case .roomCreate:
            return "Room was created"
        case .roomEncryption:
            return "Encryption was enabled"
        case .roomHistoryVisibility:
            return "History visibility was changed"
        case .roomJoinRules:
            return "Join rules were changed"
        case .roomPinnedEvents:
            return "Pinned messages were updated"
        case .roomGuestAccess:
            return "Guest access was changed"
        case .roomServerAcl:
            return "Server access control was updated"
        case .roomTombstone:
            return "This room has been replaced"
        case .roomCanonicalAlias:
            return "Room address was changed"
        case .roomThirdPartyInvite(let displayName):
            if let displayName {
                return "\(displayName) was invited via a third-party service"
            }
            return "A third-party invitation was sent"
        case .roomPowerLevels:
            return "Permissions were changed"
        case .spaceChild:
            return "Space children were updated"
        case .spaceParent:
            return "Space parent was changed"
        case .policyRuleRoom, .policyRuleServer, .policyRuleUser:
            return "A moderation policy was updated"
        case .custom:
            return "Room settings were updated"
        }
    }
}
