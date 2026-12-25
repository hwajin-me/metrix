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

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import OSLog
import RelayInterface
import class RelayKit.MatrixService
import UniformTypeIdentifiers

private nonisolated let logger = Logger(subsystem: "Relay", category: "ComposeViewModel")

/// Owns all state and logic for the message compose bar.
///
/// ``ComposeViewModel`` consolidates draft text, reply/edit context,
/// staged attachments, and mention tracking into a single `@Observable`
/// object. Views bind to it via `@State` (owner) or `@Bindable` (children).
@Observable
final class ComposeViewModel {

    // MARK: - Draft State

    /// The current draft message text (plain text with user IDs for pills).
    @ObservationIgnored private var draftRevision: UInt = 0
    var text = "" {
        didSet {
            draftRevision &+= 1
            if text.isEmpty { restoredPrefix = "" }
            if isUserTyping && !text.contains(where: { !$0.isWhitespace }) {
                stopTyping()
            }
        }
    }

    // Draft restoration and edit previews assign text without announcing activity.
    private(set) var isUserTyping = false

    @ObservationIgnored private var typingSink: ((Bool) -> Void)?
    @ObservationIgnored private var lastKeystroke = ContinuousClock.now
    @ObservationIgnored private var lastNotice = ContinuousClock.now
    @ObservationIgnored private var typingTimer: Task<Void, Never>?

    func setTypingSink(_ sink: ((Bool) -> Void)?) {
        stopTyping()
        typingSink = sink
    }

    func userEditedText(_ value: String) {
        guard text != value else { return }
        text = value
        guard value.contains(where: { !$0.isWhitespace }) else { return }
        let now = ContinuousClock.now
        lastKeystroke = now
        if !isUserTyping {
            isUserTyping = true
            lastNotice = now
            typingSink?(true)
            // One sleeper per burst, not a new task for each keystroke.
            typingTimer = Task { [weak self] in
                while let deadline = self?.lastKeystroke.advanced(by: .seconds(3)) {
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    if self.lastKeystroke.advanced(by: .seconds(3)) <= .now {
                        self.stopTyping()
                        return
                    }
                }
            }
        } else if lastNotice.duration(to: now) >= .seconds(1) {
            // The Rust SDK decides when the server's typing lease needs renewal.
            lastNotice = now
            typingSink?(true)
        }
    }

    func stopTyping() {
        guard isUserTyping else { return }
        typingTimer?.cancel()
        typingTimer = nil
        isUserTyping = false
        typingSink?(false)
    }

    /// The message being replied to, if any.
    var replyingTo: TimelineMessage?

    /// The message being edited, if any.
    var editingMessage: TimelineMessage? {
        didSet {
            // Editing replaces the draft, even if the two bodies are identical.
            if editingMessage != nil { mentions = [] }
        }
    }

    /// Files staged for sending (shown as capsules in the compose bar).
    var attachments: [StagedAttachment] = []

    /// Resolved user mentions tracked alongside the draft.
    var mentions: [Mention] = []

    // MARK: - Mention Autocomplete

    /// The active `@`-query string, or `nil` when autocomplete is inactive.
    var mentionQuery: String?

    /// The highlighted row index in the mention suggestion list.
    var mentionSelectedIndex = 0

    /// Room members available for `@` mention autocomplete.
    var members: [RoomMemberDetails] = []

    // MARK: - UI State

    /// Whether the file picker sheet is presented.
    var isShowingFilePicker = false

    /// Whether the photo library picker is shown (iOS).
    var isShowingPhotoPicker = false
    var isShowingCamera = false

    /// Whether the poll composer sheet is up.
    var isShowingPollComposer = false

    /// Whether the sheet that sends the device's location is up.
    var isShowingLocationComposer = false

    /// Whether the stickers are up.
    var isShowingStickers = false

    /// Whether the emoji picker popover is presented.
    var isShowingEmojiPicker = false

    /// Whether a drag operation is currently hovering over the compose bar.
    var isDropTargeted = false

    /// The ID of the attachment whose caption field is being edited inline.
    var editingCaptionId: UUID?

    // MARK: - Text View Bridge

    /// Closure set by ``ComposeTextView`` to insert a mention pill into the text view.
    /// Called by ``selectMention(_:)`` to bridge from the view model to the
    /// `ComposeTextView.Coordinator`.
    ///
    /// Excluded from observation because this is a callback bridge, not
    /// display state. Writing it must not invalidate the view graph.
    @ObservationIgnored
    var insertMentionHandler: ((_ userId: String, _ displayName: String) -> Void)?

    /// Closure set by ``ComposeTextView`` to insert plain text at the caret,
    /// used by the emoji picker.
    ///
    /// Excluded from observation for the same reason as
    /// ``insertMentionHandler``: it is a callback bridge, and the text view
    /// reassigns it on every `updateNSView`.
    @ObservationIgnored
    var insertTextHandler: ((String) -> Void)?

    /// Closure set by ``ComposeTextView`` to give the field keyboard focus,
    /// used when a reply or an edit starts from the timeline.
    @ObservationIgnored
    var focusHandler: (() -> Void)?

    /// Set by the timeline: edits the user's last message, or says there is none.
    @ObservationIgnored
    var editLastHandler: (() -> Bool)?

    #if os(macOS)
    /// The compose field itself, so that a paste meant for another field is
    /// left alone.
    @ObservationIgnored
    weak var inputView: NSTextView?
    #endif

    // MARK: - Supported Types

    /// UTTypes accepted by the file picker and drop target.
    static let supportedTypes: [UTType] = [.image, .movie, .audio, .item]

    // MARK: - Computed Properties

    /// Whether the compose bar has any sendable content.
    var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    /// The filtered member list matching the current mention query.
    var filteredMentionMembers: [RoomMemberDetails] {
        let query = mentionQuery ?? ""
        if query.isEmpty {
            return Array(members.prefix(12))
        }
        return Self.mentionMatches(members, query: query)
    }

    /// Members matching what follows an `@`: those whose name or ID starts
    /// with it first, each group in the room's order, no more than `limit`.
    static func mentionMatches(_ members: [RoomMemberDetails], query: String, limit: Int = 50) -> [RoomMemberDetails] {
        let options: String.CompareOptions = [.anchored, .caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        var leading: [RoomMemberDetails] = []
        var others: [RoomMemberDetails] = []
        for member in members {
            let name = member.displayName ?? member.userId
            let localpart = member.userId.drop { $0 == "@" }
            if name.range(of: query, options: options, locale: .current) != nil
                || localpart.range(of: query, options: options, locale: .current) != nil {
                leading.append(member)
                if leading.count == limit { break }
            } else if others.count < limit,
                      name.localizedStandardContains(query) || member.userId.localizedStandardContains(query) {
                others.append(member)
            }
        }
        return Array((leading + others).prefix(limit))
    }

    // MARK: - Mention Actions

    /// Confirms the currently highlighted mention suggestion.
    ///
    /// Returns `true` if a suggestion was selected, or `false` when the
    /// suggestion list was empty (no match to confirm).  The popup is closed even when empty; callers must consume Return.
    @discardableResult
    func confirmSelectedMention() -> Bool {
        let matches = filteredMentionMembers
        guard !matches.isEmpty else {
            mentionQuery = nil
            return false
        }
        let index = max(0, min(mentionSelectedIndex, matches.count - 1))
        selectMention(matches[index])
        return true
    }

    /// Inserts a mention pill for the given member via the text view coordinator.
    ///
    /// Calls the ``insertMentionHandler`` closure (set by ``ComposeBar``)
    /// which bridges into the `ComposeTextView.Coordinator.insertMention()` method.
    /// The editor reports the actual pill positions after insertion.
    func selectMention(_ member: RoomMemberDetails) {
        let displayName = member.displayName ?? member.userId
        insertMentionHandler?(member.userId, displayName)
        mentionQuery = nil
        mentionSelectedIndex = 0
    }

    // MARK: - Reply / Edit

    /// Cancels the current reply.
    func cancelReply() {
        pendingReplyEventId = nil
        replyingTo = nil
        restoreHeld()
    }

    /// Starts editing a message, setting aside what was being written. One
    /// edit replacing another keeps the draft from before the first.
    func beginEdit(_ message: TimelineMessage) {
        // Asked for again: what was changed so far stays.
        guard editingMessage?.eventID != message.eventID else {
            focusHandler?()
            return
        }
        closeMentionList()
        if editingMessage == nil {
            draftBeforeEdit = UnsentText(text: text, mentions: mentions, replyingTo: replyingTo)
        }
        replyingTo = nil
        editingMessage = message
        text = message.body
    }

    /// Ends the current edit, bringing back the draft set aside for it.
    func cancelEdit() {
        closeMentionList()
        editingMessage = nil
        let draft = draftBeforeEdit
        draftBeforeEdit = nil
        text = draft?.text ?? ""
        mentions = draft?.mentions ?? []
        if let reply = draft?.replyingTo { replyingTo = reply }
        restoreHeld()
    }

    @ObservationIgnored private var draftBeforeEdit: UnsentText?

    /// The text the list was opened for is being replaced: left up, it would
    /// take the next Return.
    private func closeMentionList() {
        mentionQuery = nil
        mentionSelectedIndex = 0
    }

    /// Empties the field once its message was handed over.
    func clearDraft() {
        closeMentionList()
        pendingReplyEventId = nil
        text = ""
        mentions = []
        replyingTo = nil
    }

    // MARK: - Failed sends

    /// What was typed for a message or an edit that could not be sent.
    struct UnsentText {
        var text: String
        var mentions: [Mention]
        var replyingTo: TimelineMessage?
    }

    /// A failed message that came back while another was being edited. It
    /// waits here: put in the field, it would become part of the edit.
    @ObservationIgnored private var heldDraft: UnsentText?

    /// Edits that failed while the compose bar was in use. Each comes back
    /// once the bar is empty after a send or a cancel, but not while the user
    /// is deleting text, where it would appear under their fingers.
    @ObservationIgnored private var heldEdits: [(message: TimelineMessage, unsent: UnsentText)] = []

    /// Whether the drafts were discarded, as on sign-out: nothing that fails
    /// after that may come back.
    @ObservationIgnored private var isDiscarded = false

    // Serialize submissions per draft (room or thread), never across rooms.
    // Draft storage has its own ordering so a slow upload cannot erase newer text.
    @ObservationIgnored private var lastSend: Task<Void, Never>?
    @ObservationIgnored private var lastSave: Task<Void, Never>?

    private func enqueueSend(roomId: String, service: any MatrixServiceProtocol,
                             _ operation: @escaping @MainActor () async -> Void) {
        let matrix = service as? MatrixService
        let token = UUID()
        matrix?.trackTimeline(token, roomId: roomId)
        let previous = lastSend
        lastSend = Task {
            defer { matrix?.trackTimeline(token, roomId: nil) }
            await previous?.value
            await operation()
        }
    }

    private func save(_ value: String, mentions: [Mention]? = nil, replyTo: String? = nil,
                      roomId: String, service: any MatrixServiceProtocol) {
        let mentions = mentions ?? self.mentions
        let html = Mention.draftHTML(text: value, mentions: mentions)
        let previous = lastSave
        lastSave = Task {
            await previous?.value
            guard !isDiscarded else { return }
            if let live = service as? MatrixService {
                await live.saveDraft(roomId: roomId, text: value, html: html, replyTo: replyTo)
            } else {
                await service.saveDraft(roomId: roomId, text: value)
            }
        }
    }

    @ObservationIgnored private var restoredPrefix = ""
    @ObservationIgnored private var restoredFileIDs = Set<UUID>()

    /// Puts a failed message back in the field, before anything typed since.
    func restore(_ unsent: UnsentText) {
        guard !isDiscarded else { return }
        guard editingMessage == nil else {
            if var held = heldDraft {
                let shift = held.text.utf16.count + 1
                held.text += "\n" + unsent.text
                held.mentions += unsent.mentions.map { $0.shifted(by: shift) }
                heldDraft = held
            } else {
                heldDraft = unsent
            }
            return
        }
        if !unsent.text.isEmpty {
            // Several submissions can fail while the next draft is being
            // typed. Preserve their FIFO order without dropping edits.
            let prior = restoredPrefix
            if !prior.isEmpty, text == prior || text.hasPrefix(prior + "\n") {
                let suffix = String(text.dropFirst(prior.count))
                let boundary = prior.utf16.count
                let head = mentions.filter { $0.offset < boundary }
                let tail = mentions.filter { $0.offset >= boundary }
                mentions = head + unsent.mentions.map { $0.shifted(by: boundary + 1) }
                    + tail.map { $0.shifted(by: unsent.text.utf16.count + 1) }
                restoredPrefix = prior + "\n" + unsent.text
                text = restoredPrefix + suffix
            } else {
                mentions = unsent.mentions + mentions.map { $0.shifted(by: unsent.text.utf16.count + 1) }
                restoredPrefix = unsent.text
                text = text.isEmpty ? unsent.text : unsent.text + "\n" + text
            }
        }
        if replyingTo == nil { replyingTo = unsent.replyingTo }
    }

    /// Puts files that were not sent back in the compose bar, ahead of any
    /// staged since.
    func restore(_ unsent: [StagedAttachment]) {
        guard !isDiscarded else {
            for attachment in unsent { try? FileManager.default.removeItem(at: attachment.url) }
            return
        }
        // One the system has cleaned up meanwhile cannot be sent again.
        let files = unsent.filter { FileManager.default.fileExists(atPath: $0.url.path) }
        let insertion = attachments.prefix { restoredFileIDs.contains($0.id) }.count
        attachments.insert(contentsOf: files, at: insertion)
        restoredFileIDs.formUnion(files.map(\.id))
    }

    /// Brings back what waited for the compose bar: the draft first, then the
    /// failed edits one at a time.
    private func restoreHeld() {
        guard !isDiscarded, editingMessage == nil else { return }
        if let held = heldDraft {
            heldDraft = nil
            restore(held)
        }
        guard replyingTo == nil, !hasContent, !heldEdits.isEmpty else { return }
        let edit = heldEdits.removeFirst()
        editingMessage = edit.message
        text = edit.unsent.text
        mentions = edit.unsent.mentions
    }

    // MARK: - Send

    /// Sends the current draft (text + attachments), handling edit vs. new message.
    ///
    /// - Parameters:
    ///   - viewModel: The timeline view model to send through.
    ///   - matrixService: The Matrix service for typing notices.
    ///   - roomId: The room to send in.
    ///   - keepsRoomDraft: Whether this is the room's own compose bar, whose
    ///     text the SDK keeps as the room's draft. A thread's is not.
    ///   - onScrollToBottom: Called when a new message is sent (not an edit).
    func send(
        using viewModel: any TimelineViewModelProtocol,
        matrixService: any MatrixServiceProtocol,
        roomId: String,
        keepsRoomDraft: Bool = true,
        threadRootEventId: String? = nil,
        onScrollToBottom: (() -> Void)? = nil
    ) {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = attachments
        guard !isDiscarded, !trimmedText.isEmpty || !pendingAttachments.isEmpty else { return }
        // Files staged beside an edit are not part of it, and an edit to
        // nothing would blank the message.
        guard editingMessage == nil || !trimmedText.isEmpty else { return }

        let (messageText, mentionedUserIds) = outgoingMessage()

        let unsent = UnsentText(text: text, mentions: mentions, replyingTo: replyingTo)

        if let editing = editingMessage {
            let editId = editing.eventID
            cancelEdit()
            enqueueSend(roomId: roomId, service: matrixService) { [self] in
                guard !isDiscarded else { return }
                if let threadRootEventId { await viewModel.loadThreadTimeline(rootEventId: threadRootEventId) }
                guard !isDiscarded else { return }
                let isSent = await viewModel.edit(
                    messageId: editId, newText: messageText, mentionedUserIds: mentionedUserIds
                )
                if !isSent, !isDiscarded {
                    heldEdits.append((editing, unsent))
                    restoreHeld()
                }
            }
            return
        }

        let replyEventId = replyingTo?.eventID
        clearDraft()
        attachments = []
        restoredFileIDs.removeAll()
        onScrollToBottom?()
        if keepsRoomDraft { save("", roomId: roomId, service: matrixService) }
        // A typing notice is never a prerequisite for submitting a message.
        enqueueSend(roomId: roomId, service: matrixService) { [self] in
            guard !isDiscarded else { restore(pendingAttachments); return }
            if let threadRootEventId { await viewModel.loadThreadTimeline(rootEventId: threadRootEventId) }
            guard !isDiscarded else { restore(pendingAttachments); return }
            if !messageText.isEmpty {
                let isSent = await viewModel.send(
                    text: messageText, inReplyTo: replyEventId, mentionedUserIds: mentionedUserIds
                )
                // The files were to follow the message, so they wait with it.
                guard isSent else {
                    restore(unsent)
                    restore(pendingAttachments)
                    if keepsRoomDraft, !isDiscarded {
                        persistDraft(roomId: roomId, matrixService: matrixService)
                    }
                    return
                }
            }
            var failed: [StagedAttachment] = []
            for attachment in pendingAttachments {
                guard !isDiscarded else { failed.append(attachment); continue }
                let caption = attachment.caption.trimmingCharacters(in: .whitespacesAndNewlines)
                let isSent = await viewModel.sendAttachment(
                    url: attachment.url, caption: caption.isEmpty ? nil : caption,
                    inReplyTo: replyEventId
                )
                if !isSent { failed.append(attachment) }
            }
            if !failed.isEmpty {
                restore(UnsentText(text: "", mentions: [], replyingTo: unsent.replyingTo))
                restore(failed)
            }
            guard !isDiscarded else { return }
            if !messageText.isEmpty || failed.count < pendingAttachments.count {
                matrixService.donateOutgoingInteraction(roomId: roomId)
            }
            restoreHeld()
        }
    }

    // MARK: - Attachments

    /// Adds shared words or a link to what is being written, on a line of
    /// their own when something is there already. Each share once: one kept
    /// for a file still to come is offered again.
    func appendShared(_ shared: String, shareId: UUID) {
        let trimmed = shared.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, appliedShares.insert(shareId).inserted else { return }
        text = text.isEmpty ? trimmed : text + "\n" + trimmed
        if !didRestoreDraft || isRestoringDraft { sharedBeforeRestore = text }
    }

    /// Shares already put in the text.
    @ObservationIgnored private var appliedShares: Set<UUID> = []
    /// The text, when all of it came from shares before the saved draft was
    /// read: the draft goes in front of it rather than being lost.
    @ObservationIgnored private var sharedBeforeRestore = ""

    /// Stages selected files as ``StagedAttachment`` capsules in the compose bar.
    ///
    /// Files are copied to a temp directory so security-scoped bookmarks can be
    /// released immediately. Already-temp files (e.g. from paste) are used directly.
    /// - Returns: The given URLs that could be staged.
    @discardableResult
    func stageAttachments(_ urls: [URL], errorReporter: ErrorReporter) -> [URL] {
        var copied: [URL] = []
        let tempDir = FileManager.default.temporaryDirectory
        for url in urls {
            let didAccessScope = url.startAccessingSecurityScopedResource()
            defer { if didAccessScope { url.stopAccessingSecurityScopedResource() } }

            if url.path().hasPrefix(tempDir.path()),
               !attachments.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
                let thumbnail = generateThumbnail(for: url)
                let staged = StagedAttachment(
                    url: url, filename: url.stagedFileOriginalName, thumbnail: thumbnail
                )
                attachments.append(staged)
                copied.append(url)
                continue
            }

            let dest = tempDir.appending(
                path: UUID().uuidString + "-" + url.stagedFileOriginalName
            )
            do {
                try FileManager.default.copyItem(at: url, to: dest)
            } catch {
                logger.error("Failed to copy file \(url.lastPathComponent): \(error)")
                errorReporter.report(
                    .fileCopyFailed(
                        filename: url.lastPathComponent, reason: error.readableDescription
                    )
                )
                continue
            }

            let thumbnail = generateThumbnail(for: dest)
            let staged = StagedAttachment(
                url: dest, filename: url.stagedFileOriginalName, thumbnail: thumbnail
            )
            attachments.append(staged)
            copied.append(url)
        }
        return copied
    }

    // MARK: - Drop Handling

    /// UTTypes accepted for drag-and-drop into the compose bar or timeline.
    ///
    /// Covers file URLs, file promises, and raw image data so that screenshots
    /// dragged from the macOS floating preview are accepted alongside Finder files.
    static let dropTypes: [UTType] = [.fileURL, .image]

    /// Processes drop providers, handling both file URLs and raw image data.
    ///
    /// File URLs are staged directly. For raw image data (e.g. a screenshot
    /// dragged from the macOS floating preview), the data is written to a temp
    /// file before staging. This mirrors the behaviour of ``PasteHandler``.
    func handleDropProviders(
        _ providers: [NSItemProvider],
        errorReporter: ErrorReporter
    ) {
        for provider in providers {
            // Prefer file URL — covers Finder drags and saved files.
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(
                    forTypeIdentifier: UTType.fileURL.identifier
                ) { data, error in
                    guard let data = data as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil, isAbsolute: true)
                    else {
                        if let error {
                            logger.error("Error loading URL: \(error.localizedDescription)")
                        }
                        return
                    }
                    Task { @MainActor in
                        self.stageAttachments([url], errorReporter: errorReporter)
                    }
                }
                continue
            }

            // Fall back to raw image data (screenshots, "Copy Image" drags).
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                loadDroppedImage(from: provider, errorReporter: errorReporter)
                continue
            }
        }
    }

    /// Loads raw image data from an `NSItemProvider` and stages it as an attachment.
    ///
    /// Tries concrete image formats in preference order before falling back to
    /// TIFF (macOS's generic image pasteboard type), which is converted to PNG.
    private func loadDroppedImage(
        from provider: NSItemProvider,
        errorReporter: ErrorReporter
    ) {
        // Concrete types in preference order; TIFF last because it needs conversion.
        let imageTypes: [(type: UTType, ext: String)] = [
            (.png, ".png"),
            (.jpeg, ".jpg"),
            (.gif, ".gif"),
            (.webP, ".webp"),
            (.svg, ".svg"),
            (.heic, ".heic"),
            (.tiff, ".png"),
        ]

        // Find the first concrete type the provider can supply.
        guard let match = imageTypes.first(where: {
            provider.hasItemConformingToTypeIdentifier($0.type.identifier)
        }) else { return }

        provider.loadDataRepresentation(
            forTypeIdentifier: match.type.identifier
        ) { data, error in
            guard let rawData = data else {
                if let error {
                    logger.error("Error loading dropped image: \(error.localizedDescription)")
                }
                return
            }

            let fileData: Data
            if match.type == .tiff {
                #if os(macOS)
                guard let rep = NSBitmapImageRep(data: rawData),
                      let png = rep.representation(using: .png, properties: [:])
                else { return }
                fileData = png
                #else
                guard let png = UIImage(data: rawData)?.pngData() else { return }
                fileData = png
                #endif
            } else {
                fileData = rawData
            }

            let tempURL = FileManager.default.temporaryDirectory
                .appending(path: UUID().uuidString + "-Dropped Image" + match.ext)
            do {
                try fileData.write(to: tempURL)
            } catch {
                logger.error("Failed to write dropped image to temp file: \(error)")
                let reason = error.readableDescription
                Task { @MainActor in
                    errorReporter.report(.fileCopyFailed(filename: "Dropped Image", reason: reason))
                }
                return
            }

            Task { @MainActor in
                guard !self.isDiscarded else {
                    try? FileManager.default.removeItem(at: tempURL)
                    return
                }
                let thumbnail = self.generateThumbnail(for: tempURL)
                let staged = StagedAttachment(
                    url: tempURL,
                    filename: tempURL.stagedFileOriginalName,
                    thumbnail: thumbnail
                )
                self.attachments.append(staged)
            }
        }
    }

    // MARK: - Private Helpers

    /// Generates a small thumbnail for image files, or `nil` for other types.
    private func generateThumbnail(for url: URL) -> NSImage? {
        let utType = UTType(filenameExtension: url.pathExtension) ?? .data
        guard utType.conforms(to: .image) else { return nil }
        // ImageIO builds the thumbnail from the file without decoding the
        // whole photo: a 48-megapixel shot cost 192 MB on the main thread.
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return ImageDecoding.thumbnail(from: data, maxPixelSize: 160)
    }

    /// Immediate, edited and scheduled sends use the same validated pill ranges.
    func outgoingMessage() -> (text: String, recipients: [String]) {
        Self.outgoingMessage(text: text, mentions: mentions)
    }

    static func outgoingMessage(text: String, mentions: [Mention]) -> (text: String, recipients: [String]) {
        let valid = Mention.valid(mentions, in: text)
        let result = NSMutableString(string: text)
        for item in valid.reversed() {
            let link = "[\(markdownEscaped(item.displayName))](https://matrix.to/#/\(item.userId))"
            result.replaceCharacters(in: NSRange(location: item.offset, length: item.userId.utf16.count), with: link)
        }
        return ((result as String).trimmingCharacters(in: .whitespacesAndNewlines), Set(valid.map(\.userId)).sorted())
    }

    func markdownWithMentions() -> String { outgoingMessage().text }

    /// A display name as literal Markdown link text.
    ///
    /// Names come from the room, so one could end the link early and open
    /// another — `x](https://evil) [y` — or carry HTML, and the user would
    /// send it under their own name. Every ASCII punctuation mark is escaped,
    /// which CommonMark allows, and line breaks become spaces.
    static func markdownEscaped(_ name: String) -> String {
        let punctuation = Set("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")
        var escaped = ""
        for character in name {
            if character.isNewline {
                escaped.append(" ")
            } else if punctuation.contains(character) {
                escaped.append("\\")
                escaped.append(character)
            } else {
                escaped.append(character)
            }
        }
        return escaped
    }

    // MARK: - Persisted drafts

    /// Whether the persisted draft has been consulted for this room.
    private var didRestoreDraft = false
    /// While the persisted draft is being read.
    @ObservationIgnored private var isRestoringDraft = false

    /// Fills an empty compose field from the draft the SDK keeps for the room.
    ///
    /// Text and the message it answers: staged files live for the session.
    /// The SDK's store is encrypted like the messages, so an unsent sentence
    /// is kept no less carefully than a sent one.
    func restoreDraftIfNeeded(roomId: String, matrixService: any MatrixServiceProtocol) async {
        guard !didRestoreDraft else { return }
        didRestoreDraft = true
        isRestoringDraft = true
        defer { isRestoringDraft = false }
        let revision = draftRevision
        // Only shared text so far counts as empty: the draft goes before it.
        // Shared files are no reason to leave the words out.
        func onlyShared() -> Bool { text.isEmpty || (!sharedBeforeRestore.isEmpty && text == sharedBeforeRestore) }
        guard onlyShared() else {
            draftSettled = true
            return
        }
        let draft: String?
        var html: String?
        var replyTo: String?
        if let live = matrixService as? MatrixService {
            let saved = await live.loadFormattedDraft(roomId: roomId)
            draft = saved?.text
            html = saved?.html
            replyTo = saved?.replyTo
        } else {
            draft = await matrixService.loadDraft(roomId: roomId)
        }
        // Left before it was read: read again at the next visit, and nothing
        // written over it meanwhile.
        guard !Task.isCancelled else {
            didRestoreDraft = false
            return
        }
        draftSettled = true
        guard let draft, !draft.isEmpty || replyTo != nil else { return }
        // An edit begun meanwhile: the draft is what it goes back to, or
        // leaving the room would save an empty one over it.
        if editingMessage != nil, !isDiscarded, let before = draftBeforeEdit, before.text.isEmpty, before.replyingTo == nil {
            draftBeforeEdit?.text = draft
            draftBeforeEdit?.mentions = Mention.restored(text: draft, html: html)
            pendingReplyEventId = replyTo
            return
        }
        // Typed meanwhile: that is the newer draft.
        guard revision == draftRevision || (!sharedBeforeRestore.isEmpty && text == sharedBeforeRestore), !isDiscarded,
              onlyShared(), editingMessage == nil else { return }
        if replyingTo == nil { pendingReplyEventId = replyTo }
        guard !draft.isEmpty else { return }
        mentions = Mention.restored(text: draft, html: html)
        text = text.isEmpty ? draft : draft + "\n" + text
        sharedBeforeRestore = ""
    }

    /// The reply a restored draft was answering, until its message is loaded.
    private(set) var pendingReplyEventId: String?

    /// Puts the restored reply back once the conversation has its message.
    func resolvePendingReply(in messages: [TimelineMessage]) {
        guard let id = pendingReplyEventId, editingMessage == nil else { return }
        if replyingTo != nil {
            pendingReplyEventId = nil
        } else if let message = messages.last(where: { $0.eventID == id }) {
            pendingReplyEventId = nil
            replyingTo = message
        }
    }

    /// Whether the saved draft has been read, or given way to what was typed:
    /// until then, saving would write over a draft never shown.
    @ObservationIgnored private var draftSettled = false

    /// Writes the current text to the SDK's draft for the room, or clears it.
    func persistDraft(roomId: String, matrixService: any MatrixServiceProtocol) {
        // An edit's text is the message's, not a draft: the one set aside
        // for it is saved instead.
        let draft: (text: String, mentions: [Mention], reply: String?)
        if editingMessage == nil {
            draft = (text, mentions, replyingTo?.eventID ?? pendingReplyEventId)
        } else if let before = draftBeforeEdit {
            draft = (before.text, before.mentions, before.replyingTo?.eventID ?? pendingReplyEventId)
        } else {
            return
        }
        // Not over a draft not yet read, unless something was typed.
        guard draftSettled || !(draft.text.isEmpty || draft.text == sharedBeforeRestore) else { return }
        save(draft.text, mentions: draft.mentions, replyTo: draft.reply, roomId: roomId, service: matrixService)
    }

    /// Drops a staged attachment, and the temporary copy made for it.
    func removeAttachment(id: UUID) {
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        let removed = attachments.remove(at: index)
        restoredFileIDs.remove(id)
        try? FileManager.default.removeItem(at: removed.url)
        restoreHeld()
    }

    /// Drops every staged attachment and its temporary copy, for good: a send
    /// still under way brings nothing back.
    func discardAttachments() {
        setTypingSink(nil)
        isDiscarded = true
        for attachment in attachments {
            try? FileManager.default.removeItem(at: attachment.url)
        }
        attachments = []
    }

    /// Returns the SF Symbol name for a file's UTType.
    static func iconName(for url: URL) -> String {
        let utType = UTType(filenameExtension: url.pathExtension) ?? .data
        if utType.conforms(to: .image) { return "photo" }
        if utType.conforms(to: .movie) || utType.conforms(to: .video) { return "film" }
        if utType.conforms(to: .audio) { return "waveform" }
        return "doc"
    }
}

#if DEBUG && os(iOS)
extension ComposeViewModel {
    func stagePhotoFixturesIfRequested(_ reporter: ErrorReporter) {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-metrix-ui-fixture"), args.contains("-metrix-edit-photos"), attachments.isEmpty {
            stageAttachments(StagedPhotoEditor.testPhotos(), errorReporter: reporter)
        }
    }
}
#endif
