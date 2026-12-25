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
import RelayInterface

// MARK: - MessageTextContent (NSTextView subclass)

/// A read-only `NSTextView` subclass for rendering rich message text.
///
/// Provides native link hover behaviour (pointing-hand cursor and underline on
/// hover) and text selection. Designed to be extended for Matrix-specific
/// features such as mention pills and `matrix.to` links.
final class MessageTextContent: NSTextView {

    /// Called when the user clicks a `matrix.to` user mention link, with the Matrix user ID.
    var onUserTap: ((String) -> Void)?

    /// Called when the user clicks a Matrix room or message link.
    var openSpaceLink: ((URL) -> Bool)?
    var historyAvailable: (() -> Bool)?
    var showHistory: (() -> Void)?
    var onRoomTap: ((MatrixURI) -> Void)?

    /// Timeline message for contextual actions (reply, pin, …). Set by ``MessageTextView``.
    var contextMessage: TimelineMessage?

    /// Delivers the same actions as the SwiftUI row context menu.
    var onMessageContextAction: ((TimelineRowContextAction) -> Void)?

    /// Opens the emoji reaction picker (popover host lives in ``MessageView``/``MessageBubbleContent``).
    var onPresentReactionPicker: (() -> Void)?

    /// The current user's room-level permissions for gating context menu actions.
    var permissions: RoomPermissions?
    /// Whether the message sits in a thread panel.
    var inThread = false
    var hasReaders = false
    var showReaders: (() -> Void)?

    // MARK: - Reuse

    /// Text views no message uses at the moment.
    ///
    /// On macOS 27 the text, the layout and the gesture recognizers of a text
    /// view that SwiftUI has shown outlive it, some 40 kB each, and a row is
    /// made for every height that is measured. Using the views again keeps
    /// that from adding up, and spares making them.
    private static var spare: [MessageTextContent] = []
    private static let spareLimit = 64

    // TextKit measures in an unbounded container. AppKit still requires a
    // valid view frame until SwiftUI assigns the measured size.
    static let initialFrame = NSRect(x: 0, y: 0, width: 200, height: 24)

    /// A view that is out of the window, with nothing left of its message.
    static func reused() -> MessageTextContent? {
        guard let index = spare.lastIndex(where: { $0.superview == nil }) else { return nil }
        let view = spare.remove(at: index)
        view.frame = initialFrame
        return view
    }

    /// Forgets the message and waits for the next. Beyond what a window full
    /// of messages needs, the view is taken apart instead.
    func keepForReuse() {
        onUserTap = nil
        onRoomTap = nil
        contextMessage = nil
        onMessageContextAction = nil
        onPresentReactionPicker = nil
        permissions = nil
        hasReaders = false
        showReaders = nil
        resetHoverState()
        setSelectedRange(NSRange(location: 0, length: 0))
        textStorage?.setAttributedString(NSAttributedString())
        if Self.spare.count < Self.spareLimit {
            Self.spare.append(self)
        } else if let textLayoutManager {
            textLayoutManager.textContentManager?.removeTextLayoutManager(textLayoutManager)
        }
    }

    // MARK: - Link Click Interception

    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL, let uri = MatrixURI(url: url) {
            switch uri {
            case .user(let id):
                onUserTap?(id)
            case .room, .roomId, .event:
                onRoomTap?(uri)
            }
            return
        }
        // Rendering already strips disallowed links; this catches any path that
        // adds one afterwards. Anything refused here would otherwise reach
        // NSWorkspace, which opens whatever macOS has a handler for.
        // A Matrix link Metrix could not read goes nowhere: the system would hand it back.
        guard let url = LinkPolicy.url(from: link), LinkPolicy.opensOutside(url) else { return }
        if LinkPolicy.needsConfirmation(url, shownText: linkText(at: charIndex)) {
            let alert = NSAlert()
            alert.messageText = String(localized: "Open this link?")
            alert.informativeText = String(localized: "The link opens \(url.absoluteString), not what its text shows.")
            if url.scheme?.lowercased() == "magnet" {
                alert.informativeText = String(localized: "This torrent link opens in another app: \(url.absoluteString)")
            }
            alert.addButton(withTitle: String(localized: "Open"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        if openSpaceLink?(url) != true { super.clicked(onLink: link, at: charIndex) }
    }

    /// The words a link is written on.
    private func linkText(at index: Int) -> String {
        guard let storage = textStorage, index < storage.length else { return "" }
        var range = NSRange(location: 0, length: 0)
        guard storage.attribute(.link, at: index, effectiveRange: &range) != nil else { return "" }
        return (storage.string as NSString).substring(with: range)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // swiftlint:disable:next identifier_name
        if let textContainer, newSize.width > 0, textContainer.size.width != newSize.width {
            textContainer.size = NSSize(width: newSize.width, height: CGFloat.greatestFiniteMagnitude)
            attachMentionPills()
        }
    }

    /// Replaces the text and makes sure its mention pills get their views.
    func setText(_ text: NSAttributedString) {
        textStorage?.setAttributedString(text)
        attachMentionPills()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachMentionPills()
    }

    private var pillAttachmentPending = false

    /// Lays the viewport out again, which is where TextKit 2 creates the
    /// views that draw mention pills. Outside a scroll view nothing asks for
    /// it once the text or the width changes, so a message would keep an
    /// empty gap where its pill goes until a hover or a resize relaid it.
    ///
    /// Done once the current layout pass is over: a view attached during the
    /// pass is thrown away when the pass regenerates the fragments. Laying
    /// out alone is not enough either, since a fragment already laid out
    /// keeps its provider's view detached; the layout is invalidated first.
    private func attachMentionPills() {
        guard window != nil, !pillAttachmentPending, let textStorage,
              textStorage.containsAttachments(in: NSRange(location: 0, length: textStorage.length))
        else { return }
        pillAttachmentPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pillAttachmentPending = false
            guard self.window != nil, let textLayoutManager = self.textLayoutManager else { return }
            textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
            textLayoutManager.textViewportLayoutController.layoutViewport()
        }
    }

    // MARK: - Hover State

    private var isHoveringLink = false

    private var linkTracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // AppKit maintains the visible rect during scroll and resize. Leave
        // NSTextView's own tracking areas and the existing link area intact.
        if let linkTracking, trackingAreas.contains(where: { $0 === linkTracking }) { return }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .activeInActiveApp],
                                  owner: self)
        linkTracking = area
        addTrackingArea(area)
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if linkRange(at: point) != nil {
            isHoveringLink = true
            NSCursor.pointingHand.set()
        } else {
            if isHoveringLink { isHoveringLink = false }
            super.mouseMoved(with: event)
        }
    }

    override func mouseExited(with event: NSEvent) {
        isHoveringLink = false
        super.mouseExited(with: event)
    }

    func resetHoverState() {
        isHoveringLink = false
    }

    private func linkRange(at point: NSPoint) -> NSRange? {
        guard let textLayoutManager,
              let textContentStorage = textLayoutManager.textContentManager as? NSTextContentStorage,
              let textStorage else { return nil }
        let origin = textContainerOrigin
        let local = NSPoint(x: point.x - origin.x, y: point.y - origin.y)

        guard let fragment = textLayoutManager.textLayoutFragment(for: local) else { return nil }
        let fragmentLocal = NSPoint(
            x: local.x - fragment.layoutFragmentFrame.origin.x,
            y: local.y - fragment.layoutFragmentFrame.origin.y
        )

        guard let lineFragment = fragment.textLineFragment(
            forVerticalOffset: fragmentLocal.y, requiresExactMatch: false
        ) else { return nil }

        let lineLocal = NSPoint(
            x: fragmentLocal.x - lineFragment.typographicBounds.origin.x,
            y: fragmentLocal.y - lineFragment.typographicBounds.origin.y
        )
        let localCharIndex = lineFragment.characterIndex(for: lineLocal)

        guard let fragStart = fragment.textElement?.elementRange?.location else { return nil }
        let fragOffset = textContentStorage.offset(
            from: textLayoutManager.documentRange.location, to: fragStart
        )
        guard let charIndex = TextLayoutIndex.resolve(
            fragmentOffset: fragOffset,
            localIndex: localCharIndex,
            textLength: textStorage.length
        ) else { return nil }

        var effectiveRange = NSRange()
        guard textStorage.attribute(.link, at: charIndex, effectiveRange: &effectiveRange) != nil
        else { return nil }
        return effectiveRange
    }

    // MARK: - Context Menu (merge Relay actions + system text menu)

    @objc private func openContextLink(_ item: NSMenuItem) {
        guard let range = item.representedObject as? NSRange, let textStorage,
              NSMaxRange(range) <= textStorage.length,
              let link = textStorage.attribute(.link, at: range.location, effectiveRange: nil) else { return }
        clicked(onLink: link, at: range.location)
    }

    @objc private func copyContextLink(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(LinkPolicy.copyValue(url), forType: .string)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if let range = linkRange(at: convert(event.locationInWindow, from: nil)),
           let link = textStorage?.attribute(.link, at: range.location, effectiveRange: nil),
           let url = LinkPolicy.url(from: link), LinkPolicy.isOpenable(url) {
            let menu = NSMenu()
            let open = menuItem(title: String(localized: "Open"), symbol: "arrow.up.right", action: #selector(openContextLink(_:)))
            open.representedObject = range
            menu.addItem(open)
            let copy = menuItem(title: String(localized: "Copy"), symbol: "doc.on.doc", action: #selector(copyContextLink(_:)))
            copy.representedObject = url
            menu.addItem(copy)
            return menu
        }
        guard let baseMenu = super.menu(for: event)?.copy() as? NSMenu else {
            return super.menu(for: event)
        }
        Self.removeEditingItems(from: baseMenu)

        guard let message = contextMessage, onMessageContextAction != nil else {
            return baseMenu
        }

        let entries = TimelineMessageContextMenu.entries(for: message, permissions: permissions, inThread: inThread)
        var insertIndex = 0
        if historyAvailable?() == true, message.eventID.hasPrefix("$") {
            baseMenu.insertItem(menuItem(title: "View History", symbol: "clock.arrow.circlepath", action: #selector(contextHistory)), at: insertIndex)
            insertIndex += 1
        }
        if hasReaders {
            baseMenu.insertItem(menuItem(title: "Read by", symbol: "person.2", action: #selector(contextShowReaders)), at: insertIndex)
            insertIndex += 1
        }
        for entry in entries {
            switch entry {
            case .reply:
                baseMenu.insertItem(
                    menuItem(title: "Reply", symbol: "arrowshape.turn.up.left", action: #selector(contextReply)),
                    at: insertIndex
                )
                insertIndex += 1
            case .replyInThread:
                baseMenu.insertItem(
                    menuItem(title: "Reply in Thread", symbol: "bubble.left.and.text.bubble.right",
                             action: #selector(contextReplyInThread)),
                    at: insertIndex
                )
                insertIndex += 1
            case .forward:
                baseMenu.insertItem(
                    menuItem(title: "Forward…", symbol: "arrowshape.turn.up.right", action: #selector(contextForward)),
                    at: insertIndex
                )
                insertIndex += 1
            case .selectText:
                baseMenu.insertItem(
                    menuItem(title: String(localized: "Select"), symbol: "text.cursor", action: #selector(contextSelectText)),
                    at: insertIndex
                )
                insertIndex += 1
            case .copyMessage:
                baseMenu.insertItem(
                    menuItem(title: "Copy Message", symbol: "doc.on.doc", action: #selector(contextCopyMessage)),
                    at: insertIndex
                )
                insertIndex += 1
            case .copyLink:
                baseMenu.insertItem(
                    menuItem(title: "Copy Message Link", symbol: "link", action: #selector(contextCopyLink)),
                    at: insertIndex
                )
                insertIndex += 1
            case .saveMedia:
                baseMenu.insertItem(
                    menuItem(title: "Save as…", symbol: "square.and.arrow.down", action: #selector(contextSaveMedia)),
                    at: insertIndex
                )
                insertIndex += 1
            case .addReaction:
                guard onPresentReactionPicker != nil else { continue }
                baseMenu.insertItem(
                    menuItem(title: "Add Reaction…", symbol: "face.smiling", action: #selector(contextAddReaction)),
                    at: insertIndex
                )
                insertIndex += 1
            case .viewSource:
                baseMenu.insertItem(
                    menuItem(title: "View Source", symbol: "curlybraces", action: #selector(contextViewSource)),
                    at: insertIndex
                )
                insertIndex += 1
            case .togglePin:
                baseMenu.insertItem(
                    menuItem(title: "Pin/Unpin", symbol: "pin", action: #selector(contextTogglePin)),
                    at: insertIndex
                )
                insertIndex += 1
            case .edit:
                baseMenu.insertItem(
                    menuItem(title: "Edit Message", symbol: "pencil", action: #selector(contextEdit)),
                    at: insertIndex
                )
                insertIndex += 1
            case .separatorBeforeReport:
                baseMenu.insertItem(.separator(), at: insertIndex)
                insertIndex += 1
            case .report:
                let item = menuItem(
                    title: "Report Content…",
                    symbol: "exclamationmark.bubble",
                    action: #selector(contextReport)
                )
                item.attributedTitle = NSAttributedString(
                    string: "Report Content…",
                    attributes: [.foregroundColor: NSColor.systemRed]
                )
                baseMenu.insertItem(item, at: insertIndex)
                insertIndex += 1
            case .separatorBeforeDelete:
                baseMenu.insertItem(.separator(), at: insertIndex)
                insertIndex += 1
            case .delete:
                let item = menuItem(title: "Delete Message", symbol: "trash", action: #selector(contextDelete))
                item.attributedTitle = NSAttributedString(
                    string: "Delete Message",
                    attributes: [.foregroundColor: NSColor.systemRed]
                )
                baseMenu.insertItem(item, at: insertIndex)
                insertIndex += 1
            }
        }

        if insertIndex > 0 {
            baseMenu.insertItem(.separator(), at: insertIndex)
        }

        return baseMenu
    }

    /// What a text view's menu offers for writing, which a message that
    /// can only be read has no use for.
    private static let editingActions: Set<String> = [
        "cut:", "paste:", "pasteAsPlainText:", "pasteAsRichText:", "delete:",
        "orderFrontFontPanel:", "showGuessPanel:", "checkSpelling:", "toggleContinuousSpellChecking:",
        "orderFrontSubstitutionsPanel:", "toggleSmartInsertDelete:", "toggleAutomaticQuoteSubstitution:",
        "startSpeaking:", "stopSpeaking:", "uppercaseWord:", "makeBaseWritingDirectionNatural:",
        "changeLayoutOrientation:", "showWritingTools:",
    ]

    /// Takes the items for writing out of a text view's own menu (Cut and
    /// Paste, Font, Spelling and Grammar, Substitutions, Transformations,
    /// Speech, Writing Tools and the like) and keeps other apps' services
    /// out of it. Look Up, Translate, Search, Copy and Share stay.
    static func removeEditingItems(from menu: NSMenu) {
        menu.allowsContextMenuPlugIns = false
        for item in menu.items where isForEditing(item) {
            menu.removeItem(item)
        }
        // What is left may begin, end or double up on separators.
        var lastWasSeparator = true
        for item in menu.items {
            if item.isSeparatorItem, lastWasSeparator { menu.removeItem(item) }
            lastWasSeparator = item.isSeparatorItem
        }
        if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
    }

    private static func isForEditing(_ item: NSMenuItem) -> Bool {
        if let action = item.action {
            let name = NSStringFromSelector(action)
            if editingActions.contains(name) { return true }
            let lowered = name.lowercased()
            if lowered.contains("writingtools") || lowered.contains("summar") { return true }
        }
        // A submenu goes when all it holds is for writing.
        if let submenu = item.submenu, !submenu.items.isEmpty {
            return submenu.items.allSatisfy { $0.isSeparatorItem || isForEditing($0) }
        }
        return false
    }

    private func menuItem(title: String, symbol: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            item.image = img
        }
        return item
    }

    @objc private func contextReply() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.reply(message))
    }

    @objc private func contextReplyInThread() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.replyInThread(message))
    }

    @objc private func contextForward() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.forward(message))
    }

    @objc private func contextSelectText() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.selectText(message.body))
    }

    @objc private func contextHistory() { showHistory?() }
    @objc private func contextShowReaders() { showReaders?() }

    @objc private func contextCopyMessage() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.copy(message.body))
    }

    @objc private func contextCopyLink() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.copyLink(message.eventID))
    }

    @objc private func contextViewSource() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.viewSource(message.eventID))
    }

    @objc private func contextSaveMedia() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.saveMedia(message))
    }

    @objc private func contextAddReaction() {
        onPresentReactionPicker?()
    }

    @objc private func contextReport() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.report(message))
    }

    @objc private func contextTogglePin() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.togglePin(message.eventID))
    }

    @objc private func contextEdit() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.edit(message))
    }

    @objc private func contextDelete() {
        guard let message = contextMessage else { return }
        onMessageContextAction?(.delete(message))
    }
}
