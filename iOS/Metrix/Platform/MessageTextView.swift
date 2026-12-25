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

import RelayInterface
import SwiftUI
import UIKit

// MARK: - MessageTextView (UIViewRepresentable)

/// The iOS counterpart of the Mac's `MessageTextView`: the same inputs, the
/// same parsed `NSAttributedString` and colour resolution, drawn by a
/// read-only `UITextView`.
///
/// The text view only takes touches on links. Everywhere else a touch falls
/// through to the message row, so a long press opens the row's context menu
/// — Reply, Copy, React — as in Messages, instead of starting a text
/// selection inside the bubble.
struct MessageTextView: UIViewRepresentable {
    @Environment(\.timelineActions) private var actions
    let attributedString: NSAttributedString
    let isOutgoing: Bool

    @Environment(\.mentionNames) private var mentionNames

    /// Called when the user taps a `matrix.to` user mention link, with the Matrix user ID.
    var onUserTap: ((String) -> Void)?

    /// Called when the user taps a Matrix room or message link.
    var onRoomTap: ((MatrixURI) -> Void)?

    var contextMessage: TimelineMessage?
    var onMessageContextAction: ((TimelineRowContextAction) -> Void)?
    var onPresentReactionPicker: (() -> Void)?
    var permissions: RoomPermissions?
    var inThread = false

    /// When set, the mention pill matching this user ID is drawn highlighted.
    var highlightedUserId: String?

    /// Keywords to highlight in the message body.
    var highlightKeywords: [String] = []

    private var foregroundColor: UIColor {
        isOutgoing ? .white : .label
    }

    private var linkColor: UIColor {
        isOutgoing ? UIColor.white.withAlphaComponent(0.9) : .tintColor
    }

    private var pillStyle: MentionPillStyle {
        isOutgoing ? .messageWhiteText : .messageDefault
    }

    // MARK: - Size cache generation

    /// Bumped when the timeline re-lays-out at a new width, as on the Mac.
    @MainActor static var sizeCacheGeneration: Int = 0

    /// Invalidates every row's measured size.
    @MainActor static func invalidateSizeCaches() { sizeCacheGeneration &+= 1 }

    // MARK: - Coordinator

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MessageTextView
        var lastAttributedString: NSAttributedString?
        var lastIsOutgoing: Bool?
        var lastHighlightedUserId: String?
        var lastHighlightKeywords: [String] = []
        var lastMentionNamesRevision: UUID?
        var cachedResolved: NSAttributedString?

        var cachedSizeProposedWidth: CGFloat?
        var cachedSizeResult: CGSize?
        var contentRevision: UInt = 0
        var cachedSizeContentRevision: UInt?
        var cachedSizeGeneration = -1

        /// An offscreen TextKit 2 stack used only for measuring, laid out
        /// exactly as the display view is so the measured width never
        /// differs from the drawn one by the fraction that wraps a word.
        let measureContentStorage = NSTextContentStorage()
        let measureLayoutManager = NSTextLayoutManager()
        let measureContainer: NSTextContainer = {
            let container = NSTextContainer(size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            return container
        }()

        lazy var measureStackReady: Bool = {
            measureContentStorage.addTextLayoutManager(measureLayoutManager)
            measureLayoutManager.textContainer = measureContainer
            return true
        }()

        init(parent: MessageTextView) {
            self.parent = parent
        }

        /// Routes a tapped link: Matrix links stay in Metrix, others go through
        /// the same policy as on the Mac before reaching the system.
        func textView(
            _ textView: UITextView,
            primaryActionFor textItem: UITextItem,
            defaultAction: UIAction
        ) -> UIAction? {
            guard case .link(let url) = textItem.content else { return defaultAction }
            return UIAction { [weak self, weak textView] _ in
                guard let textView else { return }
                self?.activateLink(url, range: textItem.range, in: textView)
            }
        }

        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem,
                      defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            guard case .link(let url) = textItem.content, LinkPolicy.isOpenable(url) else { return nil }
            let range = textItem.range
            let title: String
            let symbol: String
            switch url.scheme?.lowercased() {
            case "tel":
                title = String(localized: "Call")
                symbol = "phone"
            case "mailto":
                title = String(localized: "Compose Email")
                symbol = "envelope"
            default:
                title = String(localized: "Open")
                symbol = "arrow.up.right"
            }
            let open = UIAction(title: title, image: UIImage(systemName: symbol)) {
                [weak self, weak textView] _ in
                guard let textView else { return }
                self?.activateLink(url, range: range, in: textView)
            }
            let copy = UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = LinkPolicy.copyValue(url)
            }
            return UITextItem.MenuConfiguration(menu: UIMenu(title: LinkPolicy.copyValue(url), children: [open, copy]))
        }

        func activateLink(_ url: URL, range: NSRange, in textView: UITextView) {
            guard range.location < textView.textStorage.length,
                  range.length <= textView.textStorage.length - range.location,
                  let value = textView.textStorage.attribute(.link, at: range.location, effectiveRange: nil),
                  LinkPolicy.url(from: value) == url else { return }
            if let uri = MatrixURI(url: url) {
                switch uri {
                case .user(let id): parent.onUserTap?(id)
                case .room, .roomId, .event: parent.onRoomTap?(uri)
                }
                return
            }
            guard LinkPolicy.opensOutside(url) else { return }
            let shown = (textView.text as NSString?)?.substring(with: range) ?? ""
            guard LinkPolicy.needsConfirmation(url, shownText: shown) else {
                if !parent.actions.openSpaceLink(url) { UIApplication.shared.open(url) }
                return
            }
            let alert = UIAlertController(title: String(localized: "Open this link?"),
                                          message: url.scheme?.lowercased() == "magnet"
                                            ? String(localized: "This torrent link opens in another app: \(url.absoluteString)")
                                            : String(localized: "The link opens \(url.absoluteString), not what its text shows."),
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
            alert.addAction(UIAlertAction(title: String(localized: "Open"), style: .default) { [weak self] _ in
                if self?.parent.actions.openSpaceLink(url) != true { UIApplication.shared.open(url) }
            })
            var presenter = textView.window?.rootViewController
            while let next = presenter?.presentedViewController { presenter = next }
            presenter?.present(alert, animated: true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> MessageTextContent {
        let view = MessageTextContent(usingTextLayoutManager: true)
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        apply(to: view, coordinator: context.coordinator, force: true)
        return view
    }

    func updateUIView(_ view: MessageTextContent, context: Context) {
        context.coordinator.parent = self
        apply(to: view, coordinator: context.coordinator, force: false)
    }

    private func apply(to view: MessageTextContent, coordinator: Coordinator, force: Bool) {
        let changed = force
            || coordinator.cachedResolved == nil
            || coordinator.lastIsOutgoing != isOutgoing
            || coordinator.lastHighlightedUserId != highlightedUserId
            || coordinator.lastHighlightKeywords != highlightKeywords
            || coordinator.lastMentionNamesRevision != mentionNames.revision
            || attributedString !== coordinator.lastAttributedString
        guard changed else { return }
        let resolved = Self.applyColorOverrides(
            attributedString, foreground: foregroundColor, linkColor: linkColor,
            pillStyle: pillStyle, highlightedUserId: highlightedUserId,
            highlightKeywords: highlightKeywords,
            mentionNames: mentionNames.byID
        )
        coordinator.lastAttributedString = attributedString
        coordinator.lastIsOutgoing = isOutgoing
        coordinator.lastHighlightedUserId = highlightedUserId
        coordinator.lastHighlightKeywords = highlightKeywords
        coordinator.lastMentionNamesRevision = mentionNames.revision
        coordinator.cachedResolved = resolved
        coordinator.contentRevision &+= 1
        coordinator.cachedSizeResult = nil
        view.linkTextAttributes = [.foregroundColor: linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue]
        view.attributedText = resolved
        view.isAccessibilityElement = false
        var elements: [UIAccessibilityElement] = []
        var mathEnd = 0
        resolved.enumerateAttributes(in: NSRange(location: 0, length: resolved.length)) { attributes, originalRange, _ in
            guard originalRange.location >= mathEnd else { return }
            var range = originalRange
            if attributes[.matrixMathAccessibility] != nil {
                _ = resolved.attribute(.matrixMathAccessibility, at: range.location, longestEffectiveRange: &range, in: NSRange(location: 0, length: resolved.length))
                mathEnd = NSMaxRange(range)
            }
            let element = MessageTextAccessibilityElement(view: view, range: range)
            element.accessibilityLabel = Self.accessibilityText(resolved.attributedSubstring(from: range))
            element.accessibilityTraits = .staticText
            if let value = attributes[.link], let url = LinkPolicy.url(from: value), LinkPolicy.isOpenable(url) {
                element.accessibilityTraits = .link
                element.activate = { [weak coordinator, weak view] in
                    guard let view, let coordinator else { return false }
                    coordinator.activateLink(url, range: range, in: view)
                    return true
                }
            }
            elements.append(element)
        }
        view.accessibilityElements = elements
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MessageTextContent, context: Context) -> CGSize? {
        guard let text = uiView.attributedText, text.length > 0 else { return .zero }
        let coordinator = context.coordinator
        let proposedWidth = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if let cached = coordinator.cachedSizeResult,
           coordinator.cachedSizeGeneration == Self.sizeCacheGeneration,
           coordinator.cachedSizeContentRevision == coordinator.contentRevision,
           coordinator.cachedSizeProposedWidth == proposedWidth {
            return cached
        }

        _ = coordinator.measureStackReady
        let storage = coordinator.measureContentStorage
        storage.textStorage?.setAttributedString(text)
        let layout = coordinator.measureLayoutManager
        let container = coordinator.measureContainer

        container.size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        layout.ensureLayout(for: layout.documentRange)
        var naturalWidth: CGFloat = 0
        let documentStart = layout.documentRange.location
        layout.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout]) { fragment in
            for line in fragment.textLineFragments {
                var lineWidth = fragment.layoutFragmentFrame.origin.x + line.typographicBounds.maxX
                if let fragmentStart = fragment.textElement?.elementRange?.location {
                    let fragmentOffset = storage.offset(from: documentStart, to: fragmentStart)
                    if let index = TextLayoutIndex.resolve(
                        fragmentOffset: fragmentOffset,
                        localIndex: line.characterRange.location,
                        textLength: text.length
                    ),
                       let paragraph = text.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle,
                       paragraph.tailIndent < 0 {
                        lineWidth -= paragraph.tailIndent
                    }
                }
                naturalWidth = max(naturalWidth, lineWidth)
            }
            return true
        }
        let tightWidth = ceil(naturalWidth)
        let limit = proposedWidth ?? 476
        let result: CGSize
        if tightWidth > limit {
            let wrapWidth = max(1, limit.rounded(.down))
            container.size = CGSize(width: wrapWidth, height: CGFloat.greatestFiniteMagnitude)
            layout.ensureLayout(for: layout.documentRange)
            result = CGSize(width: wrapWidth, height: ceil(layout.usageBoundsForTextContainer.height))
        } else {
            result = CGSize(width: tightWidth, height: ceil(layout.usageBoundsForTextContainer.height))
        }

        coordinator.cachedSizeProposedWidth = proposedWidth
        coordinator.cachedSizeResult = result
        coordinator.cachedSizeContentRevision = coordinator.contentRevision
        coordinator.cachedSizeGeneration = Self.sizeCacheGeneration
        return result
    }
}

// MARK: - MessageTextContent

/// The read-only text view behind ``MessageTextView``.
///
/// It answers touches only over links and mention pills; anywhere else the
/// touch belongs to the row around it.
final class MessageTextContent: UITextView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        return hasLink(at: point)
    }

    func hasLink(at point: CGPoint) -> Bool {
        guard let text = attributedText, text.length > 0,
              let position = closestPosition(to: point) else { return false }
        let offset = self.offset(from: beginningOfDocument, to: position)
        for index in [offset, offset - 1] where index >= 0 && index < text.length {
            guard text.attribute(.link, at: index, effectiveRange: nil) != nil,
                  let start = self.position(from: beginningOfDocument, offset: index),
                  let end = self.position(from: start, offset: 1),
                  let range = textRange(from: start, to: end) else { continue }
            if firstRect(for: range).insetBy(dx: -6, dy: -6).contains(point) {
                return true
            }
        }
        return false
    }
}

/// Resolve geometry after layout, including subsequent bubble width changes.
private final class MessageTextAccessibilityElement: UIAccessibilityElement {
    private weak var textView: UITextView?
    var activate: (() -> Bool)?
    override func accessibilityActivate() -> Bool { activate?() ?? false }
    private let range: NSRange

    init(view: UITextView, range: NSRange) {
        self.textView = view
        self.range = range
        super.init(accessibilityContainer: view)
    }

    override var accessibilityFrame: CGRect {
        get {
            guard let view = textView,
                  let start = view.position(from: view.beginningOfDocument, offset: range.location),
                  let end = view.position(from: start, offset: range.length),
                  let textRange = view.textRange(from: start, to: end) else { return .zero }
            let rect = view.selectionRects(for: textRange).reduce(CGRect.null) { $0.union($1.rect) }
            guard !rect.isNull else { return .zero }
            return UIAccessibility.convertToScreenCoordinates(rect, in: view)
        }
        set { }
    }
}
