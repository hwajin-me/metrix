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
import os
import RelayInterface
import SwiftUI

private let logger = Logger(subsystem: "Relay", category: "TimelineTableView")

/// A proxy that holds a reference to the ``TimelineTableViewController``
/// and exposes scroll actions. Used by the SwiftUI layer to trigger scrolls
/// without needing a direct reference to the view controller.
@Observable
final class TimelineTableProxy {
    weak var controller: TimelineTableViewController? {
        didSet { controller?.fadesUnderToolbar = fadesUnderToolbar }
    }
    @ObservationIgnored private var fadesUnderToolbar = false

    func scrollToBottom(animated: Bool = true) {
        controller?.scrollToBottom(animated: animated)
    }

    /// - Returns: Whether the row was there to scroll to.
    @discardableResult
    func scrollToRow(id: String, animated: Bool = true) -> Bool {
        controller?.scrollToRow(id: id, animated: animated) ?? false
    }

    /// Update the scroll view's content insets so content scrolls
    /// underneath the toolbar and compose bar.
    func setContentInsets(_ insets: NSEdgeInsets) {
        controller?.contentInsets = insets
    }

    /// Fades the messages under the toolbar, where it has no background.
    func setToolbarFade(_ fades: Bool) {
        fadesUnderToolbar = fades
        controller?.fadesUnderToolbar = fades
    }

    /// Returns the event ID of the message nearest the top of the visible
    /// area, or `nil` if no rows are visible.
    ///
    /// In the unflipped table (newest = row 0 at screen bottom), the
    /// top-visible row is the highest-indexed row in the visible range.
    func topVisibleEventId() -> String? {
        controller?.topVisibleEventId()
    }

    /// The swipe state for the current table view, used by row views
    /// to render the swipe offset and reply arrow.
    var swipeState: TimelineSwipeState? {
        controller?.swipeState
    }
}

// MARK: - Bottom-Anchored Table View

/// An `NSTableView` subclass that draws from the bottom up.
///
/// By returning `false` from `isFlipped`, row 0 sits at the **bottom** of the
/// scroll view and the table grows upward. Combined with reversing the data
/// source (newest message = row 0), this gives natural bottom-anchored chat
/// behaviour: prepending older messages adds rows above the viewport without
/// shifting the scroll position.
final class BottomAnchoredTableView: NSTableView {
    override var isFlipped: Bool { false }

    /// Called after every layout pass. The timeline controller uses this to
    /// detect effective-content-width changes (column width minus horizontal
    /// safe-area insets). A safe-area change — the overlay sidebar appearing,
    /// disappearing, or resizing — re-lays the cells without resizing the
    /// scroll view or the column, so neither `viewDidResize` nor the
    /// controller's `viewDidLayout` is guaranteed to see it.
    var onLayout: (() -> Void)?

    /// Called when a live window-resize drag ends, so the controller can run
    /// the full-timeline height pass immediately instead of waiting out a
    /// debounce.
    var onLiveResizeEnd: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onLiveResizeEnd?()
    }

    // MARK: - Swipe-to-Reply Gesture

    /// Called with `(row, offsetX)` during a horizontal swipe.
    var onSwipeDelta: ((Int, CGFloat) -> Void)?
    /// Called with the row index when a horizontal swipe gesture ends.
    var onSwipeEnd: ((Int) -> Void)?
    /// Called when the user clicks on the table while the action bar is locked open.
    var onDismissActionBar: (() -> Void)?
    /// Whether the action bar is currently locked open (checked for left-swipe dismiss).
    var isActionBarLocked: (() -> Bool)?
    /// The current swipe offset when the action bar is locked.
    var lockedOffset: (() -> CGFloat)?

    enum GestureAxis {
        case undecided, horizontal, vertical

        /// Only a confirmed reply swipe may consume a scroll event. Slow
        /// trackpad motion can stay below the threshold for the entire gesture.
        @MainActor
        mutating func consumesSwipe(dx: CGFloat, dy: CGFloat, locked: Bool) -> Bool {
            if self == .undecided, abs(dx) + abs(dy) >= TimelineSwipeController.axisLockThreshold {
                self = abs(dx) > abs(dy) && (dx > 0 || locked) ? .horizontal : .vertical
            }
            return self == .horizontal
        }
    }
    private var gestureAxis: GestureAxis = .undecided
    private var accumulatedDeltaX: CGFloat = 0
    var onSwipeBegin: ((Int) -> Void)?
    private var swipingRow: Int = -1

    override func scrollWheel(with event: NSEvent) {
        switch event.phase {
        case .began:
            gestureAxis = .undecided
            // Determine which row the cursor is over.
            let location = convert(event.locationInWindow, from: nil)
            swipingRow = row(at: location)
            onSwipeBegin?(swipingRow)
            // If the row is already locked, seed the accumulated delta from
            // the current offset so the swipe resumes rather than snapping
            // back to zero.
            if isActionBarLocked?() == true {
                accumulatedDeltaX = lockedOffset?() ?? 0
            } else {
                accumulatedDeltaX = 0
            }
            super.scrollWheel(with: event)

        case .changed:
            guard swipingRow >= 0 else {
                super.scrollWheel(with: event)
                return
            }

            let deciding = gestureAxis == .undecided
            let locked = deciding && (isActionBarLocked?() ?? false)
            guard gestureAxis.consumesSwipe(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, locked: locked) else {
                super.scrollWheel(with: event)
                return
            }
            if locked && event.scrollingDeltaX < 0 {
                onDismissActionBar?()
                gestureAxis = .undecided
            } else {
                accumulatedDeltaX = max(0, accumulatedDeltaX + event.scrollingDeltaX)
                onSwipeDelta?(swipingRow, TimelineSwipeController.clampedOffset(accumulatedDeltaX))
            }

        case .ended, .cancelled:
            if gestureAxis == .horizontal {
                onSwipeEnd?(swipingRow)
            } else {
                super.scrollWheel(with: event)
            }
            gestureAxis = .undecided
            accumulatedDeltaX = 0
            swipingRow = -1

        default:
            super.scrollWheel(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        onDismissActionBar?()
        super.mouseDown(with: event)
    }

}

// MARK: - Timeline Table View Controller

/// Manages an `NSTableView`-backed timeline that recycles `NSHostingView` cells
/// and uses `NSDiffableDataSourceSnapshot` for efficient identity-based updates.
///
/// This replaces the previous `LazyVStack`-in-`ScrollView` approach, which could
/// not recycle views and suffered from scroll position instability when content
/// was prepended.
final class TimelineTableViewController: NSViewController {

    // MARK: - Types

    enum Section { case main }

    /// The column width minus horizontal safe-area insets — the width the
    /// cell's SwiftUI content actually renders and wraps at (the overlay
    /// sidebar contributes a leading inset the live cells respect). Pure and
    /// unit-testable without a live `NSTableView`; callers apply their own
    /// clamp/guard semantics on the result (``heightOfRow`` floors it since
    /// it must return *some* height regardless;
    /// ``scheduleRemeasureIfEffectiveWidthChanged()`` skips entirely below a
    /// threshold rather than measuring at a near-zero width).
    static func effectiveContentWidth(columnWidth: CGFloat, safeAreaInsets: NSEdgeInsets) -> CGFloat {
        columnWidth - safeAreaInsets.left - safeAreaInsets.right
    }

    /// Callbacks from the table view controller back to the SwiftUI layer.
    struct Callbacks {
        var onNearBottomChanged: (Bool) -> Void = { _ in }
        var onPaginateBackward: () -> Void = {}
        var onPaginateForward: () -> Void = {}
        var onMessageAppeared: (MessageRow) -> Void = { _ in }
        var onSwipeReply: (MessageRow) -> Void = { _ in }
        /// Nil until the SwiftUI side has set it; rows asked for before then
        /// are left empty, not a crash.
        var hasUnreadDivider: ((String) -> Bool)?
        var makeRowView: ((MessageRow, _ isNewlyAppended: Bool, _ swipeOffset: CGFloat, _ swipeIsLocked: Bool) -> TimelineRowView)?
    }

    // MARK: - Properties

    private let scrollView = NSScrollView()
    private let tableView = BottomAnchoredTableView()
    private var dataSource: NSTableViewDiffableDataSource<Section, String>?

    /// The current rows, stored in **reversed** order (newest = index 0).
    private(set) var rows = TimelineRowOrder()
    private var pendingLayoutRows: ([MessageRow], Bool, Set<String>?)?
    private var hasAppliedInput = false

    /// Whether the forward pagination sentinel should be active.
    var hasReachedEnd = true

    /// Whether the typing indicator overlay is visible. When `true`, extra
    /// bottom content inset is applied so messages scroll above the overlay.
    private(set) var typingIndicatorShown = false

    /// Observable swipe state shared with `TimelineRowView` instances.
    let swipeState = TimelineSwipeState()
    private var activeSwipeMessageID: String?

    /// Additional content insets applied to the scroll view so that table
    /// content can scroll underneath overlapping SwiftUI chrome (toolbar,
    /// compose bar). Set by the representable when the safe area changes.
    var contentInsets: NSEdgeInsets = .init() {
        didSet { applyContentInsets(animated: true) }
    }

    var fadesUnderToolbar = false {
        didSet { if fadesUnderToolbar != oldValue { updateToolbarFade() } }
    }

    /// A layer mask, since masking this view in SwiftUI moves its content.
    private func updateToolbarFade() {
        // How much of this view the window's toolbar lies over.
        let covered = view.window.map { scrollView.convert(scrollView.bounds, to: nil).maxY - $0.contentLayoutRect.maxY } ?? 0
        let bar = covered + 8
        guard fadesUnderToolbar, covered > 0, scrollView.bounds.height > bar else {
            scrollView.layer?.mask = nil
            return
        }
        scrollView.wantsLayer = true
        let fade = scrollView.layer?.mask as? CAGradientLayer ?? CAGradientLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = scrollView.bounds
        let share = bar / scrollView.bounds.height
        fade.colors = [NSColor.clear.cgColor, NSColor.clear.cgColor, NSColor.black.cgColor]
        // Gone by the middle of the bar, where its title is.
        fade.locations = [0, NSNumber(value: share * 0.55), NSNumber(value: share)]
        let top = scrollView.layer?.contentsAreFlipped() == true ? 0.0 : 1.0
        fade.startPoint = CGPoint(x: 0.5, y: top)
        fade.endPoint = CGPoint(x: 0.5, y: 1 - top)
        scrollView.layer?.mask = fade
        CATransaction.commit()
    }

    /// Height reserved for the typing indicator overlay. Added to the
    /// bottom content inset so messages scroll above the overlay.
    private var typingInsetHeight: CGFloat = 0

    private var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Applies the combined base + typing insets to the scroll view.
    private func applyContentInsets(animated: Bool) {
        var combined = contentInsets
        combined.bottom += typingInsetHeight
        if animated, !reducesMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = true
                scrollView.contentInsets = combined
            }
        } else {
            scrollView.contentInsets = combined
        }
    }

    /// Updates the bottom content inset to reserve space for the typing
    /// indicator overlay when it is visible.
    private func updateTypingInset() {
        typingInsetHeight = typingIndicatorShown ? 44 : 0
        applyContentInsets(animated: !tableView.inLiveResize && !resizeNeedsMeasurement)
    }

    var callbacks = Callbacks()

    /// What rows show besides their messages.
    struct Presentation: Equatable {
        var unreadID: String?
        var previews = true
    }

    private var presentation: Presentation?

    /// Draws the rows again whose look depends on what changed. To be called
    /// after `callbacks` and the rows are up to date.
    func updatePresentation(_ new: Presentation) {
        let old = presentation
        presentation = new
        guard let old, old != new, !rows.isEmpty else { return }
        var changed = IndexSet()
        if old.unreadID != new.unreadID {
            for id in [old.unreadID, new.unreadID] {
                if let id, let index = rows.index(for: id) { changed.insert(index) }
            }
        }
        if old.previews != new.previews {
            for index in rows.indices where rows[index].message.kind == .text
                && URLPreviewExtractor.firstPreviewURL(in: rows[index].message.body) != nil {
                changed.insert(index)
            }
        }
        guard !changed.isEmpty else { return }
        for index in changed { invalidateHeight(for: rows[index].id) }
        preservingScrollAnchor {
            tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                tableView.noteHeightOfRows(withIndexesChanged: changed)
            }
        }
    }

    /// Guards against concurrent backward pagination requests.
    private var paginateTask: Task<Void, Never>?

    /// Whether the initial scroll to the bottom has been performed.
    private var hasScrolledToBottom = false

    /// Tracks the last column width so we can invalidate row heights on resize.
    private var lastColumnWidth: CGFloat = 0

    /// The table *column* width the rows were last measured at. Rows are measured
    /// at this width (the width the cell content actually renders at), which can
    /// change without the scroll view's frame changing — e.g. a vertical scroller
    /// appearing/disappearing, or the initial layout settling after launch.
    /// ``viewDidLayout`` watches it so those changes still trigger a re-measure.
    private var lastRenderWidth: CGFloat = 0

    /// Coalesces a live window-resize drag into one re-measure once it settles.
    private var resizeRemeasureTask: Task<Void, Never>?
    private var resizeSettleTask: Task<Void, Never>?
    private var resizeNeedsMeasurement = false
    /// Coalesces bursts of text-zoom changes into one re-measure pass.
    private var textScaleRemeasureTask: Task<Void, Never>?

    /// A reusable hosting controller used to measure SwiftUI row heights
    /// for rows that don't have a live cell on screen. Only used as a
    /// fallback when no cached height exists. Wrapped in `AnyView` so the
    /// measured row can be pinned to a fixed `.frame(width:)` matching the
    /// live cell's wrap width.
    private var measurementHost: NSHostingController<AnyView>? {
        didSet { if measurementHost == nil { lastPhotoHeight = nil } }
    }

    // Same-size photos inside a run have identical fixed frames. Keep one
    // measurement per table, without retaining any message or media content.
    struct PhotoLayout: Equatable {
        let width: CGFloat
        let size: CGSize
        let outgoing: Bool

        init?(_ row: MessageRow, width: CGFloat, unread: Bool) {
            let message = row.message
            guard message.kind == .image, let media = message.mediaInfo,
                  !unread, !row.info.showDateHeader, !row.info.showGroupSpacer,
                  !row.info.showSenderName, !row.info.isLastInGroup, row.info.readerPreview.isEmpty,
                  message.reactions.isEmpty, message.replyDetail == nil, message.threadSummary == nil,
                  message.sendState == nil, message.bridgeStatus == nil, !message.isEdited else { return nil }
            self.width = width
            size = media.displaySize()
            outgoing = message.isOutgoing
        }
    }
    private var lastPhotoHeight: (layout: PhotoLayout, height: CGFloat)?

    /// Caches measured row heights keyed on `(messageID, roundedWidth)`.
    /// Avoids redundant `NSHostingController.sizeThatFits` calls during
    /// resize, scroll, and content-only updates.
    private var heightCache: [HeightCacheKey: CGFloat] = [:]
    // NSTableView keeps its own delegate heights even for offscreen rows.
    // Track the width it last asked for separately from reusable measurements.
    private var tableWidths: [String: CGFloat] = [:]
    // One real SwiftUI measurement can serve wider proposals if a plain
    // bubble fits on a single line. Retain no text or attributed strings.
    private var singleLines: [String: (minimum: CGFloat, height: CGFloat)] = [:]

    private struct LineMetrics: Equatable {
        let font: NSFont
        let textHeight: CGFloat
        let padding: CGFloat
        let gap: CGFloat
    }

    // Adjacent outgoing plain lines share typography and vertical padding.
    // Keep just one sample per window, never the message or its sender.
    private var lastOutgoingLine: (metrics: LineMetrics, height: CGFloat)?

    private func singleLineLayout(_ row: MessageRow, unread: Bool) -> (minimum: CGFloat, metrics: LineMetrics?)? {
        let m = row.message
        guard m.kind == .text, m.formattedBody == nil, !m.isEdited,
              UserDefaults.standard.double(forKey: "chat.tracking") == 0,
              m.sendState == nil, m.bridgeStatus == nil, m.threadSummary == nil,
              m.replyDetail == nil, m.reactions.isEmpty, m.mediaInfo == nil,
              m.highlightKeywords.isEmpty, m.highlightedMentionUserId == nil,
              !unread, !row.info.showDateHeader, !row.info.showSenderName,
              row.info.readerPreview.isEmpty, row.collapsedSystemEvents == nil,
              m.body.utf8.count <= 256, m.body.contains(where: \.isLetter),
              !m.body.contains(where: \.isNewline),
              URLPreviewExtractor.firstPreviewURL(in: m.body) == nil else { return nil }
        let text = MessageBubbleContent.markdownCache.value(forKey: m.body) {
            NSAttributedString(matrixMarkdown: m.body)
        }
        guard text.length > 0, text.string == m.body else { return nil }
        var range = NSRange()
        let attributes = text.attributes(at: 0, effectiveRange: &range)
        guard range.length == text.length, attributes.count == 1,
              let font = attributes[.font] as? NSFont else { return nil }
        let layout = AppearanceLayout.shared
        // Match BubbleWidth and BubbleSurface. Leave rounding headroom and
        // reserve the avatar column even when a direct chat hides it.
        let size = text.size()
        let needed = ceil(size.width) + 2 * layout[.horizontal] + 8
        guard needed < 500 else { return nil }
        let minimum = ceil(needed / layout[.width]) + 2 * layout[.margin] + (m.isOutgoing ? 0 : layout.pictureInset)
        let metrics = m.isOutgoing && !row.info.showGroupSpacer
            ? LineMetrics(font: font, textHeight: size.height, padding: layout[.vertical], gap: layout[.messageGap])
            : nil
        return (minimum, metrics)
    }
    private var checkingVisibleWidths = false

    /// Reverse index from message ID to the (rounded) widths cached for it,
    /// so ``invalidateHeight(for:)`` can remove exactly the affected entries
    /// in O(1) instead of scanning the whole cache.
    private var cachedWidthsByMessageID: [String: Set<CGFloat>] = [:]

    private struct HeightCacheKey: Hashable {
        let messageID: String
        let width: CGFloat

        init(_ id: String, _ width: CGFloat) {
            self.messageID = id
            // Round to nearest point to avoid cache misses from sub-pixel
            // differences during live resize.
            self.width = width.rounded()
        }
    }

    /// Whether the timeline is in live mode (as opposed to focused on a
    /// specific event). When `true`, newly appended messages animate in.
    var isLive = true

    /// Message IDs that were appended at the bottom during the most recent
    /// structural update while in live mode. Row views read this set to
    /// decide whether to play an entry animation, then clear their ID
    /// after animating.
    private(set) var newlyAppendedMessageIDs: Set<String> = []

    /// Removes an ID from the newly-appended set after its entry animation
    /// has started, preventing the animation from replaying on cell reuse.
    func consumeNewlyAppended(_ id: String) {
        newlyAppendedMessageIDs.remove(id)
    }

    /// Tracks whether the user is scrolled near the bottom (newest messages).
    private var isNearBottom = true {
        didSet {
            guard isNearBottom != oldValue else { return }
            callbacks.onNearBottomChanged(isNearBottom)
        }
    }

    // MARK: - Lifecycle

    isolated deinit {
        NotificationCenter.default.removeObserver(self)
        // Posted on the workspace's own centre, so the line above does not
        // reach it.
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        paginateTask?.cancel()
        remeasureDebounceTask?.cancel()
        remeasureMaxWaitTask?.cancel()
        textScaleRemeasureTask?.cancel()
        resizeRemeasureTask?.cancel()
        resizeSettleTask?.cancel()
    }

    override func loadView() {
        let column = NSTableColumn(identifier: .init("timeline"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.allowsColumnSelection = false
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = NSSize(width: 0, height: TimelineMetrics.messageSpacing)
        tableView.backgroundColor = .clear
        tableView.delegate = self

        // Wire swipe-to-reply gesture from the table view.
        tableView.onSwipeBegin = { [weak self] row in
            guard let self else { return }
            self.activeSwipeMessageID = self.messageIndex(forTableRow: row).map { self.rows[$0].id }
        }
        tableView.onSwipeDelta = { [weak self] row, offset in
            self?.handleSwipeDelta(row: row, offset: offset)
        }
        tableView.onSwipeEnd = { [weak self] row in
            self?.handleSwipeEnd(row: row)
        }
        tableView.onDismissActionBar = { [weak self] in
            guard let self, self.swipeState.isLocked else { return }
            self.dismissSwipeActionBar()
        }
        tableView.isActionBarLocked = { [weak self] in
            self?.swipeState.isLocked ?? false
        }
        tableView.lockedOffset = { [weak self] in
            self?.swipeState.offset ?? 0
        }
        tableView.onLayout = { [weak self] in
            self?.scheduleRemeasureIfEffectiveWidthChanged()
        }
        tableView.onLiveResizeEnd = { [weak self] in
            self?.finishResizeMeasurement()
        }

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.drawsBackground = false
        scrollView.autoresizingMask = [.width, .height]

        view = scrollView

        configureDataSource()

        // Listen for scroll position changes.
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(viewDidScroll),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        // Listen for frame changes to re-measure rows on window resize.
        scrollView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(viewDidResize),
            name: NSView.frameDidChangeNotification,
            object: scrollView
        )

        // Link previews use a fixed-size card, so no height re-measurement
        // is needed when metadata loads.

        // Re-render and re-measure every row when the message text-zoom changes.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(messageTextScaleDidChange),
            name: MessageTextScale.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(self, selector: #selector(messageTextScaleDidChange), name: AppearanceLayout.didChange, object: nil)

        // Re-measure after the app has been away. See ``interruptionDidEnd()``.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(interruptionDidEnd),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(interruptionDidEnd),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    // MARK: - Data Source

    private func configureDataSource() {
        dataSource = .init(tableView: tableView) { [weak self] tableView, _, _, identifier in
            // By its ID: while rows are inserted, the table's numbers are not
            // those of `rows` yet.
            guard let self, let messageIndex = self.rows.index(for: identifier),
                  let makeRowView = self.callbacks.makeRowView else { return NSView() }

            let messageRow = self.rows[messageIndex]
            let appended = self.newlyAppendedMessageIDs.contains(messageRow.id)
            if appended { self.consumeNewlyAppended(messageRow.id) }
            let isNew = appended && !self.reducesMotion && !tableView.inLiveResize
                && tableView.window?.occlusionState.contains(.visible) == true
            let swipeOffset: CGFloat = self.swipeState.swipingMessageId == messageRow.id ? self.swipeState.offset : 0
            let swipeIsLocked = self.swipeState.swipingMessageId == messageRow.id && self.swipeState.isLocked
            let rowView = makeRowView(messageRow, isNew, swipeOffset, swipeIsLocked)
            let reuseID = NSUserInterfaceItemIdentifier(messageRow.message.isSystemEvent ? "system" : "message")

            let hostView: NSHostingView<TimelineRowView>
            if let recycled = tableView.makeView(withIdentifier: reuseID, owner: self)
                as? NSHostingView<TimelineRowView> {
                recycled.rootView = rowView
                hostView = recycled
            } else {
                hostView = NSHostingView(rootView: rowView)
                hostView.identifier = reuseID
                // The delegate supplies the measured height and NSTableView
                // sets the frame. Skip automatic SwiftUI size probes on reuse.
                hostView.sizingOptions = []
                hostView.autoresizingMask = [.width, .height]
            }

            // Notify that this row appeared (for fully-read marker advancement
            // and pagination triggering).
            self.callbacks.onMessageAppeared(messageRow)

            return hostView
        }
        // Use a slide animation so the typing indicator row smoothly
        // pushes timeline content rather than snapping in with a fade.
        dataSource?.defaultRowAnimation = .slideDown
    }

    // MARK: - Updating Rows

    /// Applies a new set of rows to the table view. The rows are reversed so
    /// that newest messages sit at row 0 (the bottom of the unflipped table).
    ///
    /// Uses a fast path when only content has changed (same identity list):
    /// `reloadData(forRowIndexes:)` targets just the visible rows, avoiding a
    /// full snapshot diff.
    private static let perfSignposter = OSSignposter(
        subsystem: "us.myong.metrix.performance",
        category: "TimelineTable"
    )

    func updateRows(_ newRows: [MessageRow], typingIndicatorShown: Bool = false, changedIDs incomingChangedIDs: Set<String>? = nil) {
        var changedIDs = incomingChangedIDs
        // If the scroll view hasn't been laid out yet, defer until it has.
        // Applying the snapshot now would call `heightOfRow` before the
        // column has its final width, producing wildly wrong measurements.
        guard dataSource != nil, scrollView.frame.width >= 1 else {
            // A hidden split view can stay at width zero indefinitely.
            // Coalesce updates until layout instead of polling the main queue.
            let merged: Set<String>?
            if let pending = pendingLayoutRows {
                if let prior = pending.2, let changedIDs { merged = prior.union(changedIDs) }
                else { merged = nil }
            } else { merged = changedIDs }
            pendingLayoutRows = (newRows, typingIndicatorShown, merged)
            return
        }
        changedIDs = {
            guard let pending = pendingLayoutRows else { return changedIDs }
            guard let prior = pending.2, let changedIDs else { return nil }
            return prior.union(changedIDs)
        }()
        pendingLayoutRows = nil
        // TimelineRowCache shares the immutable array on unrelated SwiftUI
        // updates. Only skip work for identical storage, never IDs alone.
        if hasAppliedInput, rows.source.count == newRows.count,
           rows.source.withUnsafeBufferPointer({ old in
               newRows.withUnsafeBufferPointer { old.baseAddress == $0.baseAddress }
           }) {
            if self.typingIndicatorShown != typingIndicatorShown {
                self.typingIndicatorShown = typingIndicatorShown
                updateTypingInset()
            }
            return
        }
        hasAppliedInput = true

        let updateState = Self.perfSignposter.beginInterval(
            "updateRows" as StaticString,
            "\(newRows.count) rows"
        )

        let oldTypingShown = self.typingIndicatorShown
        self.typingIndicatorShown = typingIndicatorShown
        let typingChanged = oldTypingShown != typingIndicatorShown

        // Update the typing inset immediately so the scroll view reserves
        // space for (or reclaims space from) the overlay regardless of
        // whether the row identity list changed.
        if typingChanged {
            updateTypingInset()
        }

        // Deduplicate rows by ID, keeping only the last occurrence of each
        // event (the most up-to-date version). The SDK may deliver duplicate
        // event IDs during room joins or when events arrive from multiple
        // sources. NSDiffableDataSourceSnapshot requires unique identifiers.
        let oldRows = rows
        let oldIDs = oldRows.ids
        rows = TimelineRowOrder(newRows, newestFirst: true)
        let newIDs = rows.ids

        let snapshotIsEmpty = tableView.numberOfRows == 0
        if oldIDs == newIDs && !snapshotIsEmpty {
            // Content-only update (reactions, read receipts, edits).
            // Only reload visible rows whose data actually changed to
            // avoid unnecessary NSHostingView re-renders that cause
            // flickering.
            let visible = tableView.rows(in: tableView.visibleRect)
            // An offscreen row may be edited, or gain or lose a reader strip or
            // reactions. Invalidate its old measurement even though only
            // visible hosts are reloaded.
            var resized = IndexSet()
            for idx in (changedIDs.map { $0.compactMap { rows.index(for: $0) } } ?? Array(rows.indices)) where !NSLocationInRange(idx, visible)
                && cachedWidthsByMessageID[rows[idx].id] != nil && rows[idx].mayDifferInHeight(from: oldRows[idx]) {
                invalidateHeight(for: rows[idx].id)
                resized.insert(idx)
            }
            if !resized.isEmpty {
                preservingScrollAnchor { tableView.noteHeightOfRows(withIndexesChanged: resized) }
            }
            if visible.length > 0 {
                var changedIndexes = IndexSet()
                for idx in visible.lowerBound ..< visible.upperBound {
                    guard idx < rows.count, idx < oldRows.count else { continue }
                    if (changedIDs?.contains(rows[idx].id) ?? true), rows[idx] != oldRows[idx] {
                        changedIndexes.insert(idx)
                    }
                }

                guard !changedIndexes.isEmpty else {
                    Self.perfSignposter.endInterval(
                        "updateRows" as StaticString,
                        updateState,
                        "content-only: no changes"
                    )
                    if typingChanged, isNearBottom {
                        scrollToBottom(animated: true)
                    }
                    return
                }

                let scrollBefore = scrollView.contentView.bounds.origin
                // Measured again only where the height may have moved: a read
                // receipt or a delivery state keeps the row as tall as it was.
                var remeasured = IndexSet()
                for idx in changedIndexes where rows[idx].mayDifferInHeight(from: oldRows[idx]) {
                    invalidateHeight(for: rows[idx].id)
                    remeasured.insert(idx)
                }
                tableView.reloadData(
                    forRowIndexes: changedIndexes,
                    columnIndexes: IndexSet(integer: 0)
                )
                if !remeasured.isEmpty {
                    tableView.noteHeightOfRows(withIndexesChanged: remeasured)
                }
                // Restore scroll position if noteHeightOfRows shifted it.
                if isNearBottom {
                    scrollToBottom(animated: false)
                } else if abs(scrollBefore.y - scrollView.contentView.bounds.origin.y) > 0.5 {
                    scrollView.contentView.scroll(to: scrollBefore)
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            }
            Self.perfSignposter.endInterval(
                "updateRows" as StaticString,
                updateState,
                "content-only update"
            )
            return
        }

        // Structural update — purge cache entries for removed message IDs.
        let growth = rows.growthOffset(from: oldRows)
        let removedIDs = growth != nil ? [] : oldIDs.filter { rows.index(for: $0) == nil }
        for id in removedIDs {
            invalidateHeight(for: id)
        }

        // Detect messages appended at the bottom (newest end) while in live
        // mode after the initial load.  These IDs are exposed to row views
        // so they can play an entry animation.
        if isLive && hasScrolledToBottom && !oldIDs.isEmpty {
            // newIDs is reversed (newest = index 0).  Walk from the front
            // and collect IDs that didn't exist in the previous snapshot.
            var appended: Set<String> = []
            for id in newIDs {
                if oldRows.index(for: id) != nil { break }
                appended.insert(id)
            }
            newlyAppendedMessageIDs = appended
        } else {
            newlyAppendedMessageIDs = []
        }

        // Structural update via diffable data source.
        //
        // When more than half of the existing items are being replaced
        // (e.g. after a timeline resume delivers substantially different
        // content), animate the transition so the user sees a smooth
        // cross-fade instead of a jarring snap. Normal incremental
        // updates (pagination, new messages) keep animation disabled to
        // avoid distracting movement during regular use.
        let overlap = oldIDs.count - removedIDs.count
        let isReplacement = !oldIDs.isEmpty && !snapshotIsEmpty
            && overlap < oldIDs.count / 2

        var snapshot = NSDiffableDataSourceSnapshot<Section, String>()
        snapshot.appendSections([.main])
        snapshot.appendItems(newIDs, toSection: .main)
        // A new message and a change to another one (an edit, a receipt, its
        // place in a group) can arrive in the same batch. The data source
        // keeps the old host for an ID that stays.
        var changed = IndexSet()
        var changedHeights = IndexSet()
        if !snapshotIsEmpty {
            let overlapRange = growth.map { $0..<($0 + oldRows.count) } ?? rows.indices
            for index in overlapRange {
                guard let oldIndex = growth.map({ index - $0 }) ?? oldRows.index(for: newIDs[index]),
                      oldRows[oldIndex] != rows[index] else { continue }
                if rows[index].mayDifferInHeight(from: oldRows[oldIndex]) {
                    invalidateHeight(for: rows[index].id)
                    changedHeights.insert(index)
                }
                changed.insert(index)
            }
        }
        let insertedCount = newIDs.count - overlap
        if !snapshotIsEmpty, !isReplacement, insertedCount + removedIDs.count <= 100 {
            // Without animation the data source reloads the whole table, and
            // makes every visible message anew. Applied as a difference that
            // takes no time, only what changed is made.
            preservingReadingPosition(in: oldRows) {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    context.allowsImplicitAnimation = false
                    dataSource?.defaultRowAnimation = []
                    dataSource?.apply(snapshot, animatingDifferences: true)
                    dataSource?.defaultRowAnimation = .slideDown
                    // Appending to an outgoing run changes the previous
                    // bubble's corner. Retain its TextKit view and selection.
                    var reload = changed
                    for index in changed.subtracting(changedHeights) {
                        let row = rows[index]
                        guard row.message.isOutgoing, let previous = oldRows.index(for: row.id),
                              row.info.isLastInGroup != oldRows[previous].info.isLastInGroup,
                              let host = tableView.view(atColumn: 0, row: index, makeIfNecessary: false)
                                as? NSHostingView<TimelineRowView>, host.rootView.row.id == row.id,
                              let build = callbacks.makeRowView else { continue }
                        let current = host.rootView
                        host.rootView = build(row, false, current.swipeOffset, current.swipeIsLocked)
                        reload.remove(index)
                    }
                    if !reload.isEmpty {
                        tableView.reloadData(forRowIndexes: reload, columnIndexes: IndexSet(integer: 0))
                    }
                    if !changedHeights.isEmpty { tableView.noteHeightOfRows(withIndexesChanged: changedHeights) }
                }
            }
        } else {
            preservingReadingPosition(in: oldRows) {
                dataSource?.apply(snapshot, animatingDifferences: isReplacement && !reducesMotion)
            }
            if isReplacement, !reducesMotion {
                tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
                if !changedHeights.isEmpty { tableView.noteHeightOfRows(withIndexesChanged: changedHeights) }
            }
        }

        Self.perfSignposter.endInterval(
            "updateRows" as StaticString,
            updateState,
            "structural: \(newIDs.count) items, \(removedIDs.count) removed, animated: \(isReplacement)"
        )

        // Insertions ask the delegate for heights. Edits were handled above.
        // Width changes use the coalesced resize path, including first layout.
        let hasNewlyAppended = !newlyAppendedMessageIDs.isEmpty
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // The first rows may arrive after the initial layout passes have
            // all run (the width check refuses to latch while the table is
            // empty) — re-check now so those rows get measured at the current
            // effective width.
            self.scheduleRemeasureIfEffectiveWidthChanged()
            if !self.hasScrolledToBottom && !self.rows.isEmpty {
                self.hasScrolledToBottom = true
                self.scrollToBottom(animated: false)
            } else if hasNewlyAppended && self.isNearBottom {
                self.scrollToBottom(animated: false)
            } else if typingChanged && self.isNearBottom {
                self.scrollToBottom(animated: true)
            }
        }
    }

    // MARK: - Scroll Control

    /// Scrolls to the bottom of the timeline (newest messages).
    /// In the unflipped table, the bottom (newest) is at origin y=0,
    /// offset by the bottom content inset so the newest row sits above
    /// the compose bar.
    func scrollToBottom(animated: Bool = true) {
        let bottomPoint = NSPoint(x: 0, y: -scrollView.contentInsets.bottom)
        if animated, !reducesMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.allowsImplicitAnimation = true
                scrollView.contentView.setBoundsOrigin(bottomPoint)
            }
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else {
            scrollView.contentView.scroll(to: bottomPoint)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    /// Scrolls to the row with the given message ID, centering it vertically
    /// in the visible area.
    ///
    /// - Returns: Whether the row was there, in a table with a size.
    @discardableResult
    func scrollToRow(id: String, animated: Bool = true) -> Bool {
        let visibleHeight = scrollView.contentView.bounds.height
        guard let tableRow = rows.index(for: id), tableRow < tableView.numberOfRows, visibleHeight > 0 else { return false }
        // The first rows' own scroll to the bottom may still be queued: it
        // must not undo this one.
        hasScrolledToBottom = true
        let rowRect = tableView.rect(ofRow: tableRow)
        // Center the row vertically within the visible area.
        // In the unflipped coordinate system, increasing Y is upward,
        // so we offset downward by half the visible height minus half
        // the row height to land the row in the center.
        let originY = rowRect.midY - visibleHeight / 2
        var proposed = scrollView.contentView.bounds
        proposed.origin = NSPoint(x: 0, y: originY)
        let scrollPoint = scrollView.contentView.constrainBoundsRect(proposed).origin
        if animated, !reducesMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                context.allowsImplicitAnimation = true
                scrollView.contentView.setBoundsOrigin(scrollPoint)
            }
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else {
            scrollView.contentView.scroll(to: scrollPoint)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        return true
    }

    /// Converts a table-view row index to a `rows` array index.
    private func messageIndex(forTableRow tableRow: Int) -> Int? {
        guard tableRow >= 0, tableRow < rows.count else { return nil }
        return tableRow
    }

    // MARK: - Scroll Anchor

    /// Returns the event ID of the message nearest the top of the visible
    /// area (oldest visible row), or `nil` if no rows are visible.
    func topVisibleEventId() -> String? {
        let visibleRange = tableView.rows(in: tableView.visibleRect)
        guard visibleRange.length > 0 else { return nil }
        // In the unflipped table (newest = row 0 at bottom), the highest
        // row index in the visible range is the one nearest the screen top.
        let topIndex = visibleRange.upperBound - 1
        guard let mi = messageIndex(forTableRow: topIndex) else { return nil }
        return rows[mi].message.eventID
    }

    // MARK: - Swipe-to-Reply

    private func handleSwipeDelta(row: Int, offset: CGFloat) {
        guard let id = activeSwipeMessageID, let mi = rows.index(for: id) else { return }
        // If a different row was being swiped, reset its hosting view first.
        let newID = rows[mi].message.id
        if let oldID = swipeState.swipingMessageId, oldID != newID,
           let oldRow = rows.index(for: oldID) {
            swipeState.swipingMessageId = nil
            swipeState.offset = 0
            swipeState.isLocked = false
            updateSwipeRowView(at: oldRow)
        }
        swipeState.swipingMessageId = newID
        swipeState.offset = offset
        updateSwipeRowView(at: mi)
    }

    private func handleSwipeEnd(row: Int) {
        // The message the swipe began on: a message arriving meanwhile moves
        // every row by one, and the row number would name its neighbour.
        let swiped = activeSwipeMessageID.flatMap { rows.index(for: $0) }
        defer { activeSwipeMessageID = nil }
        guard let mi = swiped, !rows[mi].message.isSystemEvent else {
            dismissSwipeActionBar()
            return
        }

        switch TimelineSwipeController.evaluateSwipeEnd(offset: swipeState.offset) {
        case .reply:
            dismissSwipeActionBar()
            callbacks.onSwipeReply(rows[mi])
        case .lock:
            withAnimation(.snappy(duration: 0.2)) {
                swipeState.offset = TimelineSwipeController.lockThreshold
                swipeState.isLocked = true
            }
            updateSwipeRowView(at: mi)
        case .dismiss:
            dismissSwipeActionBar()
        }
    }

    /// Dismisses the swipe action bar with animation.
    func dismissSwipeActionBar() {
        let row = rows.firstIndex(where: { $0.message.id == swipeState.swipingMessageId })
        // Update the hosting view inside the animation block so the
        // offset change is visible before the state is cleared.
        withAnimation(.snappy(duration: 0.25)) {
            swipeState.offset = 0
            swipeState.isLocked = false
            if let row { updateSwipeRowView(at: row) }
        }
        // Forgotten after the animation, unless another swipe began meanwhile.
        let dismissed = swipeState.swipingMessageId
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, swipeState.swipingMessageId == dismissed else { return }
            swipeState.swipingMessageId = nil
        }
    }

    /// Pushes the current swipe offset and lock state to the live hosting
    /// view for the given row. The data source closure only runs when a cell
    /// is created or recycled, so swipe state changes during the gesture
    /// must be pushed manually to the already-rendered `NSHostingView`.
    private func updateSwipeRowView(at row: Int) {
        guard row >= 0, row < rows.count,
              let hostView = tableView.view(atColumn: 0, row: row, makeIfNecessary: false)
                as? NSHostingView<TimelineRowView> else { return }
        let messageRow = rows[row]
        let offset: CGFloat = swipeState.swipingMessageId == messageRow.id ? swipeState.offset : 0
        let locked = swipeState.swipingMessageId == messageRow.id && swipeState.isLocked
        var rootView = hostView.rootView
        rootView.swipeOffset = offset
        rootView.swipeIsLocked = locked
        hostView.rootView = rootView
    }

    // MARK: - Height Cache

    /// Removes all cached heights for the given message ID (at any width).
    private func invalidateHeight(for messageID: String) {
        singleLines.removeValue(forKey: messageID)
        tableWidths.removeValue(forKey: messageID)
        guard let widths = cachedWidthsByMessageID.removeValue(forKey: messageID), !widths.isEmpty else { return }
        for width in widths {
            heightCache.removeValue(forKey: HeightCacheKey(messageID, width))
        }
        Self.perfSignposter.emitEvent(
            "invalidateHeight" as StaticString,
            "\(messageID.prefix(8)): removed \(widths.count) entries"
        )
    }

    /// Message IDs awaiting a debounced height re-measure.
    private var pendingRemeasureIDs: Set<String> = []
    /// Coalesces a burst of ``remeasureRow(forMessageID:)`` calls into one pass.
    private var remeasureDebounceTask: Task<Void, Never>?
    /// Guarantees a flush even under a continuous stream of requests, so the
    /// trailing debounce can't be reset indefinitely.
    private var remeasureMaxWaitTask: Task<Void, Never>?

    /// Re-measures a row whose content height changed without any change to the
    /// underlying message data — when a collapsed system-event group is expanded
    /// or collapsed, or when a link-preview card resolves to its final size.
    ///
    /// `updateRows` only re-measures when `rows` diff, which they don't in these
    /// cases. We invalidate the row's cached height and note its new height; the
    /// measurement host rebuilds the row reading the current state, so it returns
    /// the correct height. Calls are debounced (trailing, with a max-wait) so a
    /// burst — e.g. several link-preview cards resolving at once — collapses into
    /// a single pass.
    func remeasureRow(forMessageID id: String) {
        let wasEmpty = pendingRemeasureIDs.isEmpty
        pendingRemeasureIDs.insert(id)
        // Trailing debounce: defer so the live hosting cell settles its SwiftUI
        // re-render, and so several rows changing in the same window (e.g.
        // multiple link-preview cards resolving at once) collapse into a single
        // height pass instead of one per row.
        debounce(&remeasureDebounceTask, milliseconds: 16) { [weak self] in
            self?.flushPendingRemeasures()
        }
        // Max-wait, anchored to the first queued request: a continuous stream of
        // calls can't keep resetting the trailing timer past this bound.
        if wasEmpty {
            remeasureMaxWaitTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, !Task.isCancelled else { return }
                self.flushPendingRemeasures()
            }
        }
    }

    /// Re-measures every row queued since the last flush in a single
    /// `noteHeightOfRows` pass, preserving scroll position.
    private func flushPendingRemeasures() {
        remeasureDebounceTask?.cancel()
        remeasureDebounceTask = nil
        remeasureMaxWaitTask?.cancel()
        remeasureMaxWaitTask = nil

        let ids = pendingRemeasureIDs
        pendingRemeasureIDs.removeAll()

        var indices = IndexSet()
        for id in ids {
            invalidateHeight(for: id)
            if let idx = rows.index(for: id) {
                indices.insert(idx)
            }
        }
        guard !indices.isEmpty else { return }

        preservingScrollAnchor {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                tableView.noteHeightOfRows(withIndexesChanged: indices)
            }
        }
    }

    // MARK: - Debounce and Scroll-Anchor Helpers

    /// Cancels `task`, then schedules a new one that runs `action` after
    /// `milliseconds` unless superseded by a later call before it fires — the
    /// common shape behind every trailing debounce in this controller
    /// (resize, text-zoom, and this row-remeasure flush).
    private func debounce(
        _ task: inout Task<Void, Never>?,
        milliseconds: Int,
        action: @escaping @MainActor () -> Void
    ) {
        task?.cancel()
        task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(milliseconds))
            guard !Task.isCancelled else { return }
            action()
        }
    }

    /// Captures the row that fills most of the viewport (or whether the viewport
    /// was pinned to the bottom), runs `body` — expected to change one or
    /// more rows' heights — then restores the same content to the same
    /// on-screen position. Every height change that can shift the
    /// surrounding layout (a resize, a zoom, a burst of `remeasureRow` calls)
    /// routes through this so there's a single implementation of "keep
    /// what's on screen, on screen", instead of each call site re-deriving
    /// it slightly differently.
    private func preservingScrollAnchor(_ body: () -> Void) {
        let wasNearBottom = isNearBottom
        // The row that shows the most: one with only a sliver in view would,
        // on getting shorter, take the message being read out of it.
        let visibleRect = tableView.visibleRect
        let visibleRows = tableView.rows(in: visibleRect)
        var anchorRow = -1
        var mostShown: CGFloat = 0
        for row in visibleRows.lowerBound..<visibleRows.upperBound {
            let shown = tableView.rect(ofRow: row).intersection(visibleRect).height
            if shown > mostShown { (anchorRow, mostShown) = (row, shown) }
        }
        let anchorOffset = anchorRow >= 0
            ? tableView.rect(ofRow: anchorRow).minY - tableView.visibleRect.minY
            : 0

        body()

        if wasNearBottom {
            scrollToBottom(animated: false)
        } else if anchorRow >= 0, anchorRow < rows.count {
            let rect = tableView.rect(ofRow: anchorRow)
            // When that row itself changed: as much of it shows as before, or
            // all of it.
            let shown = min(mostShown, rect.height)
            let targetY = min(max(rect.minY - anchorOffset, rect.minY + shown - visibleRect.height), rect.maxY - shown)
            // Never past either end: rows below this one may have shrunk.
            var target = scrollView.contentView.bounds
            target.origin = CGPoint(x: 0, y: targetY)
            let targetPoint = scrollView.contentView.constrainBoundsRect(target).origin
            if abs(scrollView.contentView.bounds.origin.y - targetPoint.y) > 0.5 {
                scrollView.contentView.scroll(to: targetPoint)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
    }

    /// Keeps the message at the lower edge where it is while rows come and go
    /// below it, for who is reading further up.
    private func preservingReadingPosition(in oldRows: TimelineRowOrder, _ body: () -> Void) {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard !isLive || !isNearBottom, visible.length > 0, visible.location < oldRows.count else { return body() }
        guard let oldIndex = oldRows.survivingAnchor(near: visible.location, in: rows),
              oldIndex < tableView.numberOfRows else { return body() }
        let id = oldRows.ids[oldIndex]
        let offset = tableView.rect(ofRow: oldIndex).minY - scrollView.contentView.bounds.minY
        body()
        guard let index = rows.index(for: id), index < tableView.numberOfRows else { return }
        let target = tableView.rect(ofRow: index).minY - offset
        guard abs(target - scrollView.contentView.bounds.minY) > 0.5 else { return }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: target))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: - Text Zoom

    /// Timestamp of the last immediate zoom-step viewport refresh (throttle).
    private var lastZoomRefresh = Date.distantPast

    /// Responds to a text-zoom step. The chrome scales on the same frame via
    /// `@AppStorage`, so the message text lagging behind it reads as jank:
    /// drop the stale-font caches and refresh the *visible* rows immediately
    /// (throttled so holding ⌘+ doesn't re-parse the viewport at key-repeat
    /// rate). The full-timeline pass — re-parsing and re-measuring every row
    /// is main-thread work — runs once, after the burst settles. It drops the
    /// parse caches again because a throttle-skipped final step leaves
    /// intermediate-scale parses in the cache.
    @objc private func messageTextScaleDidChange() {
        if Date().timeIntervalSince(lastZoomRefresh) > 0.1 {
            lastZoomRefresh = Date()
            MessageBubbleContent.invalidateParseCaches()
            MessageTextView.invalidateSizeCaches()
            refreshVisibleRows(reloadCells: true)
        }
        debounce(&textScaleRemeasureTask, milliseconds: 250) { [weak self] in
            self?.remeasureAllRows(dropParseCaches: true)
        }
    }

    /// Drops the measured heights after the app has been away — returning to
    /// the front, or the machine waking.
    ///
    /// Rows are measured through a shared, long-lived `NSHostingController`
    /// that is deliberately reused. It is already known to hold on to a height
    /// across a change of width proposal, which is why every resize and zoom
    /// path discards it (see ``remeasureAllRows(dropParseCaches:reloadCells:)``).
    /// An interruption is the same hazard by a different route: the app comes
    /// back and the cached heights no longer match what the live cells draw, so
    /// rows overlap and clip — an avatar sliced in half, a bubble's last line
    /// cut off — while the text inside them is perfectly correct.
    ///
    /// Nothing detected that before this, because the existing safety net
    /// watches the effective content *width*, and coming back from sleep does
    /// not change it. Reopening the conversation cleared the state and put it
    /// right, which is the same work this does, unprompted.
    ///
    /// Only the visible rows are re-measured, and the cells are not re-rendered:
    /// their content was never wrong, only the space allotted to it. When
    /// nothing has actually gone stale this re-measures a dozen rows to the same
    /// values and shows nothing at all.
    @objc private func interruptionDidEnd() {
        remeasureAllRows(dropParseCaches: false, reloadCells: false)
    }

    /// Invalidates every row's cached height and re-measures the rows
    /// currently on screen, anchoring the viewport so it keeps the same
    /// content after the pass.
    ///
    /// - Parameter dropParseCaches: When `true`, also drops the parsed-text
    ///   caches — only needed when the text *content/font* changed (a
    ///   text-zoom step), not on a resize, where re-parsing every message
    ///   would needlessly churn the main thread since parsing is
    ///   width-independent.
    ///
    /// Every row's height-cache entry is cleared (a cheap dictionary reset),
    /// but only the *visible* rows are eagerly re-measured and re-noted to
    /// `NSTableView` — via ``refreshVisibleRows(reloadCells:)``, the same
    /// path the live-resize-drag and zoom-throttle passes already use. A row
    /// that's scrolled out of view is left with no cached entry, not a stale
    /// one: `heightOfRow` cache-misses and measures it fresh, at the new
    /// width, the moment it's actually about to be displayed. Eagerly
    /// forcing an `NSHostingController.sizeThatFits` pass for every loaded
    /// row — including thousands scrolled out of view in a long-paginated
    /// room — on every resize/zoom settle would block the main thread for
    /// work nothing on screen needs yet.
    ///
    /// The shared measurement host is discarded regardless: an
    /// `NSHostingController` re-measures on a content change but returns the
    /// previous height when only the width *proposal* changes, so reusing it
    /// across a resize would keep the old height. A fresh host measures at the
    /// new width.
    /// - Parameter reloadCells: Passed through to
    ///   ``refreshVisibleRows(reloadCells:)``. Callers whose cells render the
    ///   same content as before — only measured wrongly — pass `false` and skip
    ///   the re-render.
    private func remeasureAllRows(dropParseCaches: Bool, reloadCells: Bool = true) {
        guard !rows.isEmpty else { return }
        if dropParseCaches {
            MessageBubbleContent.invalidateParseCaches()
        }
        // Invalidate per-cell size caches so a cell measured narrow mid-drag
        // re-measures at the settled width instead of hugging the stale width.
        MessageTextView.invalidateSizeCaches()
        measurementHost = nil
        heightCache.removeAll()
        lastOutgoingLine = nil
        singleLines.removeAll()
        tableWidths.removeAll()
        cachedWidthsByMessageID.removeAll()
        refreshVisibleRows(reloadCells: reloadCells)
    }

    // MARK: - Resize Handling

    override func viewDidAppear() {
        super.viewDidAppear()
        // The first layout is before there is a window, and so a toolbar.
        updateToolbarFade()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if fadesUnderToolbar { updateToolbarFade() }
        if let pendingLayoutRows, scrollView.frame.width >= 1 {
            updateRows(pendingLayoutRows.0, typingIndicatorShown: pendingLayoutRows.1, changedIDs: pendingLayoutRows.2)
        }
        scheduleRemeasureIfEffectiveWidthChanged()
    }

    /// Re-measures every row when the *effective content width* changes — the
    /// column width minus the horizontal safe-area insets, i.e. the width the
    /// cell's SwiftUI content actually renders and wraps at.
    ///
    /// Rows are measured at this width. It can change without the scroll view's
    /// frame changing, so `viewDidResize` (which watches the scroll-view frame)
    /// misses it: a vertical scroller appearing or disappearing, the initial
    /// layout settling right after launch, and — because the table ignores safe
    /// areas and spans the full window under the overlay sidebar — the sidebar
    /// appearing, disappearing, or resizing. When that happens the visible
    /// cells re-wrap live but keep their old (too-short) measured heights,
    /// clipping the re-wrapped content — and it never self-corrects because
    /// the scroll-view frame never changes again.
    ///
    /// Called from `viewDidLayout` and from the table view's own `layout()`
    /// hook (a safe-area change re-lays the cells without laying out the
    /// controller's view). The width guard makes this a no-op on the frequent
    /// layout passes that don't change the width (scrolling, the re-measure's
    /// own `layoutSubtreeIfNeeded`), so there is no feedback loop.
    private func scheduleRemeasureIfEffectiveWidthChanged() {
        // Don't latch a width while the table is still empty: the initial rows
        // arrive after the first layout passes, and a latched width would
        // suppress the re-measure those rows need at this same width.
        guard !rows.isEmpty else { return }
        let columnWidth = tableView.tableColumns.first?.width ?? 0
        let renderWidth = Self.effectiveContentWidth(
            columnWidth: columnWidth, safeAreaInsets: tableView.safeAreaInsets
        )
        guard columnWidth > 1, renderWidth > 1, abs(renderWidth - lastRenderWidth) > 0.5 else { return }
        lastRenderWidth = renderWidth
        lastColumnWidth = scrollView.frame.width
        resizeNeedsMeasurement = true

        if tableView.inLiveResize {
            // Mid-drag: keep the *visible* rows' heights tracking the drag so
            // the resize feels live. A full-timeline pass here would re-measure
            // every row per throttle tick and stutter the drag; the full pass
            // runs once, immediately, from `viewDidEndLiveResize`.
            if Date().timeIntervalSince(lastLiveResizeRemeasure) > 0.1 {
                lastLiveResizeRemeasure = Date()
                // Defer one turn: this runs from inside the table's layout()
                // pass, and noteHeightOfRows must not re-enter layout.
                Task { @MainActor [weak self] in
                    guard let self, self.tableView.inLiveResize else { return }
                    self.refreshVisibleRows(reloadCells: false, preserveWidths: true)
                }
            }
            return
        }

        // Coalesce programmatic changes. Offscreen rows
        // reconcile their widths as they enter the viewport.
        scheduleResizeRemeasure()
    }

    /// Coalesces resize-driven changes into one visible-row pass,
    /// with a bounded delay even during a continuous split-view drag. Shared by
    /// ``scheduleRemeasureIfEffectiveWidthChanged()`` (the general
    /// effective-width watcher) and ``viewDidResize(_:)`` (the scroll-view
    /// frame watcher) — both can observe the same resize, and each used to
    /// schedule this identical debounce independently.
    private func scheduleResizeRemeasure() {
        resizeNeedsMeasurement = true
        // Keep the normal one-frame debounce when only wrapping changes.
        // While scrolling, don't push the deadline back on every resize.
        let moving = scrollingDuringResize && ContinuousClock.now - lastResizePass < .milliseconds(100)
        if moving && resizeRemeasureTask != nil { return }
        let delay = moving ? 50 : 16
        debounce(&resizeRemeasureTask, milliseconds: delay) { [weak self] in
            guard let self, !self.tableView.inLiveResize else { return }
            self.finishResizeMeasurement()
        }
    }

    private var scrollingDuringResize = false
    private var lastResizeRow: Int?
    private var lastResizePass = ContinuousClock.now - .seconds(1)

    private func finishResizeMeasurement() {
        // Height-only drags leave wrapping unchanged. On width changes the
        // existing hosts already track the column, so only refresh heights.
        guard resizeNeedsMeasurement else { return }
        resizeNeedsMeasurement = false
        // Rewrapping rows can change the content offset without a scroll.
        // Compare the anchored row before changing heights instead.
        let first = tableView.rows(in: tableView.visibleRect).location
        scrollingDuringResize = lastResizeRow.map { $0 != first } ?? false
        lastResizePass = .now
        resizeRemeasureTask?.cancel()
        resizeRemeasureTask = nil
        // Width is already part of each key. A resize in this window must
        // not advance the global text generation for every other window.
        refreshVisibleRows(reloadCells: false, preserveWidths: true)
        lastResizeRow = tableView.rows(in: tableView.visibleRect).location
        // Shorter rows can expose more cells after AppKit commits the
        // height change. Reconcile the final viewport once after the burst.
        // The width cache tracks delegate queries, not committed row rects.
        if scrollingDuringResize || resizeSettleTask != nil {
            debounce(&resizeSettleTask, milliseconds: 90) { [weak self] in
                guard let self else { return }
                self.resizeSettleTask = nil
                guard !self.tableView.inLiveResize, !self.resizeNeedsMeasurement else { return }
                let visible = self.tableView.rows(in: self.tableView.visibleRect)
                let end = min(visible.upperBound, self.rows.count)
                guard visible.length > 0, visible.lowerBound < end else { return }
                let stale = IndexSet((visible.lowerBound..<end).filter { row in
                    let actual = self.tableView.rect(ofRow: row).height - self.tableView.intercellSpacing.height
                    return abs(actual - self.tableView(self.tableView, heightOfRow: row)) > 0.5
                })
                guard !stale.isEmpty else { return }
                self.preservingScrollAnchor {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0
                        context.allowsImplicitAnimation = false
                        self.tableView.noteHeightOfRows(withIndexesChanged: stale)
                    }
                }
            }
        }
    }

    /// Timestamp of the last mid-drag visible-row height pass (throttle).
    private var lastLiveResizeRemeasure = Date.distantPast

    /// Lightweight refresh of just the rows currently on screen, used mid-burst
    /// (a live window-resize drag, a text-zoom step) so the viewport responds
    /// immediately while the full-timeline pass waits for the burst to end.
    ///
    /// - Parameter reloadCells: When `true`, reassigns the visible cells'
    ///   `rootView` so their content re-renders (needed when the *font* changed
    ///   on a zoom step). A resize drag passes `false`: the live cells re-wrap
    ///   on their own as the column tracks the drag, and reloading would snap
    ///   them back to a stale layout mid-drag.
    private func refreshVisibleRows(reloadCells: Bool, preserveWidths: Bool = false) {
        let visible = tableView.rows(in: tableView.visibleRect)
        let upper = min(visible.upperBound, rows.count)
        guard visible.length > 0, visible.lowerBound < upper else { return }
        let range = visible.lowerBound ..< upper
        let indexes = preserveWidths && !reloadCells
            ? IndexSet(range.filter { needsWidthUpdate(rows[$0].id) })
            : IndexSet(integersIn: range)
        guard !indexes.isEmpty else { return }

        preservingScrollAnchor {
            // The shared host caches its height when only the width proposal
            // changes, so it must be rebuilt for the new width/scale.
            measurementHost = nil
            if !preserveWidths {
                for idx in visible.lowerBound ..< upper {
                    invalidateHeight(for: rows[idx].id)
                }
            }
            if reloadCells {
                tableView.reloadData(forRowIndexes: indexes, columnIndexes: IndexSet(integer: 0))
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                tableView.noteHeightOfRows(withIndexesChanged: indexes)
            }
        }
    }

    @objc private func viewDidResize(_ notification: Notification) {
        // Use the scroll view's width: it is current the moment the frame-change
        // notification fires, whereas the column width may not have autoresized
        // yet. The deferred re-measure reads the (settled) column width.
        let newWidth = scrollView.frame.width
        guard abs(newWidth - lastColumnWidth) > 1 else { return }
        lastColumnWidth = newWidth

        // During a live drag the layout hook already tracks the width change
        // (visible rows live, full pass on drag end) — scheduling the full
        // pass here too would stutter the drag.
        guard !tableView.inLiveResize else { return }

        // NSTableView re-wraps the visible cells live as the column width
        // changes; only the row heights lag (they aren't re-queried on a width
        // change), leaving the rewrapped text clipped. Coalesce the layout
        // burst, then re-measure.
        scheduleResizeRemeasure()
    }

    /// When both layouts have room for the same line, AppKit's current
    /// height is already correct. Skip the table-wide relayout notification.
    private func needsWidthUpdate(_ id: String) -> Bool {
        guard let previous = tableWidths[id] else { return true }
        if previous == lastRenderWidth.rounded() { return false }
        if let line = singleLines[id], min(previous, lastRenderWidth) >= line.minimum {
            tableWidths[id] = lastRenderWidth.rounded()
            return false
        }
        return true
    }

    /// Coalesce newly exposed rows and let the current AppKit layout finish
    /// before correcting their heights. A fast fling may have moved on by then.
    private func checkVisibleWidths() {
        guard !checkingVisibleWidths, lastRenderWidth > 0, !rows.isEmpty else { return }
        checkingVisibleWidths = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { checkingVisibleWidths = false }
            let visible = tableView.rows(in: tableView.visibleRect)
            // A pending resize will measure the latest rows. Don't force
            // another layout for cells that just scrolled into view.
            if resizeNeedsMeasurement, let lastResizeRow, visible.location != lastResizeRow { return }
            let end = min(visible.upperBound, rows.count)
            guard visible.length > 0, visible.lowerBound < end else { return }
            let stale = IndexSet((visible.lowerBound..<end).filter { needsWidthUpdate(rows[$0].id) })
            guard !stale.isEmpty else { return }
            preservingScrollAnchor {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    context.allowsImplicitAnimation = false
                    tableView.noteHeightOfRows(withIndexesChanged: stale)
                }
            }
        }
    }

    // MARK: - Scroll Detection

    @objc private func viewDidScroll(_ notification: Notification) {
        checkVisibleWidths()
        let contentBounds = scrollView.contentView.bounds
        let documentHeight = scrollView.documentView?.frame.height ?? 0
        let viewHeight = contentBounds.height

        // In an unflipped table, origin.y = 0 is the bottom.
        // The scroll offset from the bottom is simply contentBounds.origin.y.
        let distanceFromBottom = contentBounds.origin.y

        // Near-bottom detection (within ~50px of the newest messages).
        isNearBottom = distanceFromBottom < 50

        // Near-top detection (within 200px of oldest messages) for backward pagination.
        let distanceFromTop = documentHeight - viewHeight - distanceFromBottom
        if distanceFromTop < 200, paginateTask == nil {
            paginateTask = Task { [weak self] in
                self?.callbacks.onPaginateBackward()
                self?.paginateTask = nil
            }
        }

        // Forward pagination when near the bottom on a focused timeline.
        if !hasReachedEnd && distanceFromBottom < 50 {
            callbacks.onPaginateForward()
        }
    }
}

// MARK: - NSTableViewDelegate

extension TimelineTableViewController: NSTableViewDelegate {
    func selectionShouldChange(in tableView: NSTableView) -> Bool { false }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let messageIndex = row
        guard messageIndex >= 0, messageIndex < rows.count else { return 44 }

        var targetWidth = tableView.tableColumns.first?.width ?? 0
        if targetWidth < 1 { targetWidth = scrollView.frame.width }
        if targetWidth < 1 { targetWidth = 600 }
        // Measure at the width the cell's SwiftUI content actually lays out at.
        // The table ignores safe areas and spans the full window, so the column
        // is wider than the visible pane; the overlay sidebar contributes a
        // leading safe-area inset that the live NSHostingView cells respect
        // when laying out their content, but a detached measurement host knows
        // nothing about. Measuring at the full column width proposes a wider
        // text wrap than the live cell uses, under-measuring the row height and
        // clipping the (more-wrapped, taller) live content top and bottom.
        // Floored at 1: a narrow window with the sidebar's safe-area inset open
        // can otherwise drive this to zero or negative, which would hand a
        // degenerate width to the measurement host below.
        targetWidth = max(1, Self.effectiveContentWidth(
            columnWidth: targetWidth, safeAreaInsets: tableView.safeAreaInsets
        ))

        let messageRow = rows[messageIndex]
        let cacheKey = HeightCacheKey(messageRow.id, targetWidth)
        tableWidths[messageRow.id] = cacheKey.width

        if let line = singleLines[messageRow.id], targetWidth >= line.minimum {
            return line.height
        }

        // 1. Return a cached height if available at this width.
        if let cached = heightCache[cacheKey] {
            return cached
        }

        // 2. Fall back to the measurement host for rows without a cached
        //    value (initial load, pagination, first resize at a new width).
        guard let makeRowView = callbacks.makeRowView else { return tableView.rowHeight }
        // Resolve divider state from the same snapshot as the cell builder.
        // Avoid constructing a SwiftUI row on a shared measurement hit.
        lazy var content = makeRowView(messageRow, false, 0, false)
        let unread = callbacks.hasUnreadDivider?(messageRow.id) ?? content.isUnreadDivider
        let layout = PhotoLayout(messageRow, width: targetWidth, unread: unread)
        let line = singleLineLayout(messageRow, unread: unread).flatMap { targetWidth >= $0.minimum ? $0 : nil }
        let height: CGFloat
        if let metrics = line?.metrics, let sample = lastOutgoingLine, metrics == sample.metrics {
            height = sample.height
        } else if let layout, let lastPhotoHeight, lastPhotoHeight.layout == layout {
            height = lastPhotoHeight.height
        } else {
            height = autoreleasepool { measure(content, width: targetWidth) }
            if let layout { lastPhotoHeight = (layout, height) }
            if let metrics = line?.metrics { lastOutgoingLine = (metrics, height) }
        }
        if let line { singleLines[messageRow.id] = (line.minimum, height) }
        // Bound retained measurements during long drags. Content changes
        // still invalidate every width of the affected message.
        if let widths = cachedWidthsByMessageID[messageRow.id], widths.count >= 8, let victim = widths.first {
            heightCache.removeValue(forKey: HeightCacheKey(messageRow.id, victim))
            cachedWidthsByMessageID[messageRow.id]?.remove(victim)
        }
        heightCache[cacheKey] = height
        cachedWidthsByMessageID[messageRow.id, default: []].insert(cacheKey.width)
        return height
    }

    private func measure(_ content: TimelineRowView, width targetWidth: CGFloat) -> CGFloat {
        let measureState = Self.perfSignposter.beginInterval(
            "heightOfRow" as StaticString,
            "cache miss: \(content.row.id.prefix(8))"
        )
        // Pin the row to the exact cell width so the bubble wraps identically to
        // the live cell. Without the fixed frame, the row's `maxWidth: .infinity`
        // makes `sizeThatFits` return the *ideal* size — the bubble hugging its
        // content at a width that can exceed the cell's — which wraps to fewer
        // lines and under-measures the height, clipping the live (more-wrapped)
        // text's last line and the "edited" label.
        let rowView = AnyView(content.frame(width: targetWidth))
        if let host = measurementHost {
            host.rootView = rowView
        } else {
            let host = NSHostingController(rootView: rowView)
            host.sizingOptions = [.standardBounds]
            measurementHost = host
        }

        let size = measurementHost!.sizeThatFits(in: CGSize(
            width: targetWidth,
            height: CGFloat.greatestFiniteMagnitude
        ))
        let height = max(size.height, 1)
        Self.perfSignposter.endInterval(
            "heightOfRow" as StaticString,
            measureState,
            "measured: \(height)pt"
        )
        return height
    }
}
