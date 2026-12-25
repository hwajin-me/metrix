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

/// Bounded LRU pool of detached `TimelineTableViewController` instances so
/// evicted or reopened conversations keep measured row heights and exact scroll
/// offsets without unbounded memory growth.
@MainActor
final class TimelineControllerPool {
    static let shared = TimelineControllerPool(capacity: 4)

    struct Key: Hashable {
        let account: String
        let roomId: String
    }

    private struct Entry {
        let controller: TimelineTableViewController
        var checkedOut: Bool
    }

    let capacity: Int
    private var entries: [Key: Entry] = [:]
    private var accessOrder: [Key] = []
    private nonisolated(unsafe) var memoryObserver: (any NSObjectProtocol)?

    init(capacity: Int = 4) {
        self.capacity = max(1, capacity)
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.trimInactive() }
        }
    }

    deinit {
        if let memoryObserver {
            NotificationCenter.default.removeObserver(memoryObserver)
        }
    }

    func acquire(account: String, roomId: String) -> (controller: TimelineTableViewController, reused: Bool) {
        let key = Key(account: account, roomId: roomId)
        if var existing = entries[key], !existing.checkedOut, existing.controller.parent == nil {
            existing.checkedOut = true
            entries[key] = existing
            touch(key)
            return (existing.controller, true)
        }
        let controller = TimelineTableViewController()
        if entries[key] == nil {
            entries[key] = Entry(controller: controller, checkedOut: true)
            touch(key)
            evictIfNeeded()
        }
        return (controller, false)
    }

    func release(account: String, roomId: String, controller: TimelineTableViewController) {
        controller.setActive(false)
        let key = Key(account: account, roomId: roomId)
        guard var existing = entries[key], existing.controller === controller else { return }
        existing.checkedOut = false
        entries[key] = existing
        touch(key)
        evictIfNeeded()
    }

    func evict(account: String, roomId: String) {
        let key = Key(account: account, roomId: roomId)
        if let existing = entries[key], !existing.checkedOut {
            existing.controller.setActive(false)
            entries.removeValue(forKey: key)
            accessOrder.removeAll { $0 == key }
        }
    }

    func trimInactive() {
        let inactive = accessOrder.filter { entries[$0]?.checkedOut == false }
        for key in inactive {
            entries[key]?.controller.setActive(false)
            entries.removeValue(forKey: key)
            accessOrder.removeAll { $0 == key }
        }
    }

    func clearAll() {
        for entry in entries.values {
            entry.controller.setActive(false)
        }
        entries.removeAll()
        accessOrder.removeAll()
    }

    private func touch(_ key: Key) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
    }

    private func evictIfNeeded() {
        while entries.count > capacity {
            guard let victim = accessOrder.first(where: { entries[$0]?.checkedOut == false }) else { break }
            entries[victim]?.controller.setActive(false)
            entries.removeValue(forKey: victim)
            accessOrder.removeAll { $0 == victim }
        }
    }
}

/// Lets the conversation drive the table: scroll it, set its insets, read
/// where the reader is.
final class TimelineTableProxy {
    weak var controller: TimelineTableViewController?
    var pinnedToLatest: Bool { controller?.pinnedToLatest ?? true }
    var currentIsNearBottom: Bool { controller?.currentIsNearBottom ?? true }

    func setActive(_ active: Bool) {
        controller?.setActive(active)
    }

    func jumpToLatest() {
        controller?.jumpToLatest()
    }

    func scrollToBottom(animated: Bool = true) {
        controller?.scrollToBottom(animated: animated)
    }

    @discardableResult
    func scrollToRow(id: String, animated: Bool = true) -> Bool {
        controller?.scrollToRow(id: id, animated: animated) ?? false
    }

    func restoreTopAnchor(id: String, offset: CGFloat? = nil, animated: Bool = false) -> Bool {
        controller?.restoreTopAnchor(id: id, offset: offset, animated: animated) ?? false
    }

    func setInitialRestoreAnchor(id: String, offset: CGFloat?) {
        controller?.setInitialRestoreAnchor(id: id, offset: offset)
    }

    func setInitialRestoreAnchorIfNeeded(id: String, offset: CGFloat?) {
        controller?.setInitialRestoreAnchorIfNeeded(id: id, offset: offset)
    }

    func topVisibleEventOffset(id: String) -> CGFloat? {
        controller?.topVisibleEventOffset(id: id)
    }

    func topVisibleAnchor() -> (eventId: String, offset: CGFloat?, fallbacks: [String])? {
        controller?.topVisibleAnchor()
    }

    func viewportMetrics() -> (distanceToTop: CGFloat, viewportHeight: CGFloat, topVisibleRowIndex: Int?, rowCount: Int)? {
        controller?.viewportMetrics()
    }

    /// The space the bars take over the conversation: `top` above it,
    /// `bottom` below it, the safe area aside.
    func setContentInsets(_ insets: UIEdgeInsets) {
        controller?.barInsets = insets
    }

    /// The event at the top of the screen, to come back to it.
    func topVisibleEventId() -> String? {
        controller?.topVisibleEventId()
    }
}

/// Keep UIKit's entire preview hierarchy upright, including while a menu
/// reparents the message. Track the live edge independently of row sizing.
final class TimelineTableViewController: UIViewController, UITableViewDelegate, UIContextMenuInteractionDelegate {
    struct Callbacks {
        var onNearBottomChanged: (Bool) -> Void = { _ in }
        var onNearTopChanged: (Bool) -> Void = { _ in }
        var onViewportChanged: () -> Void = {}
        var onUserScrollGesture: () -> Void = {}
        var onScrollSettled: () -> Void = {}
        var onPaginateBackward: () -> Void = {}
        var onPaginateForward: () -> Void = {}
        var onMessageAppeared: (MessageRow) -> Void = { _ in }
        var onSwipeReply: (MessageRow) -> Void = { _ in }
        /// The message's menu, given where its row is in the window.
        var makeMenu: ((MessageRow, CGRect) -> UIMenu?)?
        var makeRowView: ((MessageRow, Bool, CGFloat, Bool) -> TimelineRowView)?
    }

    struct Services {
        let matrix: any MatrixServiceProtocol
        let errors: ErrorReporter
        let playback: AudioPlaybackCoordinator
        let autoReveal: Bool
    }
    struct Presentation: Equatable {
        let unreadID: String?
        let highlightedEvent: String?
        let previews: Bool
        let autoReveal: Bool
    }
    private var presentation: Presentation?
    var services: Services?
    var callbacks = Callbacks()
    var hasReachedEnd = true
    var isLive = true
    let swipeState = TimelineSwipeState()

    /// The bars' insets, from the conversation.
    var barInsets: UIEdgeInsets = .zero {
        didSet {
            if barInsets.top != oldValue.top { viewIfLoaded?.setNeedsLayout() }
            if barInsets != oldValue { applyInsets() }
        }
    }
    private var typingIndicatorShown = false

    private final class TimelineTable: UITableView {
        var afterLayout: (() -> Void)?
        var entering = true

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard let target = super.hitTest(point, with: event) else { return nil }
            // A touch during momentum scroll should stop the scroll without
            // handing the same touch to a hosted attachment button.
            return (isDragging || isDecelerating) && event?.type == .touches ? self : target
        }

        override func layoutSubviews() {
            // UIKit can lay out newly measured cells in the surrounding
            // navigation animation, after the diffable update has returned.
            if entering {
                UIView.performWithoutAnimation { self.layoutRows() }
            } else {
                layoutRows()
            }
        }

        private func layoutRows() {
            super.layoutSubviews()
            afterLayout?()
        }
    }
    private let tableView = TimelineTable(frame: .zero, style: .plain)
    private var heldAnchor: Anchor?
    private var dataSource: UITableViewDiffableDataSource<Int, String>?
    /// Chronological order, matching the diffable snapshot.
    private var rows = TimelineRowOrder()
    private var isNearBottom = true
    private var isNearTop = false
    private let activationGate = TimelineActivationGate()
    private var isInRepresentableUpdate = false
    var isActive: Bool { activationGate.isActive }
    var currentIsNearBottom: Bool { isNearBottom }
    #if DEBUG && targetEnvironment(simulator)
    func isReviewTargetVisible(_ id: String) -> Bool {
        guard let path = dataSource?.indexPath(for: id) else { return false }
        return tableView.indexPathsForVisibleRows?.contains(path) == true
    }
    #endif
    private var menuPresented = false
    private var scrolling: Bool { tableView.isDragging || tableView.isDecelerating || menuPresented }
    // A tap or an interrupted programmatic jump may have no end callback.
    // Keep one retry outstanding until the table can accept queued changes.
    private var checkingInteraction = false
    private var deferSnapshot: Bool {
        if !isActive || jumpingToLatest { return true }
        if animatingTailInsertion { return true }
        if scrolling { return true }
        // Reapplying the reading anchor mid-jump stops the animation at an
        // intermediate offset when a receipt or a new message arrives.
        guard tableView.isTracking || tableView.isScrollAnimating else { return false }
        if !checkingInteraction {
            checkingInteraction = true
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
                self?.checkingInteraction = false
                self?.flushUpdates()
            }
        }
        return true
    }
    private var latestJumpPending = false
    private var jumpingToLatest = false
    private var jumpGeneration: UInt = 0
    private var pendingInitialRestore: (id: String, offset: CGFloat?)?
    private var animatedRestore: (id: String, offset: CGFloat?)?
    private var pendingUpdate: ([MessageRow], Bool, Presentation, Set<String>?)?
    private var pendingMeasurements = Set<String>()
    private var pendingAppearanceRefresh = false
    private var measured: [String: CGFloat] = [:]
    private var measuredWidth: CGFloat = 0
    private var restoringAnchor = false
    private var animatingTailInsertion = false
    private var followsLatest = true
    private var latestOffset: CGFloat {
        max(-tableView.contentInset.top, tableView.contentSize.height - tableView.bounds.height + tableView.contentInset.bottom)
    }

    var pinnedToLatest: Bool {
        !scrolling && !tableView.isTracking && (followsLatest || latestOffset - tableView.contentOffset.y <= 4)
    }



    @objc private func messageFontChanged() {
        measured.removeAll()
        MessageBubbleContent.invalidateParseCaches()
        pendingAppearanceRefresh = true
        flushUpdates()
    }

    override func loadView() {
        NotificationCenter.default.addObserver(self, selector: #selector(messageFontChanged),
                                               name: MessageTextScale.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(messageFontChanged), name: AppearanceLayout.didChange, object: nil)
        tableView.afterLayout = { [weak self] in self?.restoreReadingPosition() }

        tableView.separatorStyle = .none
        tableView.estimatedRowHeight = 60
        tableView.backgroundColor = .clear
        tableView.allowsSelection = false
        tableView.alwaysBounceVertical = false
        tableView.keyboardDismissMode = .interactive
        tableView.contentInsetAdjustmentBehavior = .never
        // A row whose content changes size on its own (a poll's results, a
        // picture arriving) is measured again.
        tableView.selfSizingInvalidation = .enabledIncludingConstraints
        tableView.topEdgeEffect.isHidden = true
        tableView.bottomEdgeEffect.isHidden = true
        tableView.addGestureRecognizer(ScrollStop { [weak self] in self?.finishScrolling() })
        tableView.delegate = self
        tableView.register(TimelineRowCell.self, forCellReuseIdentifier: "row")
        dataSource = UITableViewDiffableDataSource(tableView: tableView) { [weak self] tableView, indexPath, id in
            let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
            guard let self, let row = rows[id] else { return cell }
            configure(cell, with: row)
            return cell
        }
        dataSource?.defaultRowAnimation = .none
        let container = UIView()
        container.clipsToBounds = true
        // The composer and keyboard are already accounted for by applyInsets.
        // Keep UIKit from adding the host's safe areas a second time.
        tableHost.view.addSubview(tableView)
        addChild(tableHost)
        container.addSubview(tableHost.view)
        // Follows the keyboard, so the container lays out again whenever the
        // keyboard moves, and the latest messages rise with the compose bar.
        keyboardMarker.isUserInteractionEnabled = false
        keyboardMarker.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(keyboardMarker)
        NSLayoutConstraint.activate([
            keyboardMarker.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            keyboardMarker.widthAnchor.constraint(equalToConstant: 0),
            keyboardMarker.heightAnchor.constraint(equalToConstant: 0),
            keyboardMarker.bottomAnchor.constraint(equalTo: container.keyboardLayoutGuide.topAnchor),
        ])
        view = container
        tableHost.didMove(toParent: self)
    }

    private let tableHost = UIViewController()
    private let headerMask = CAGradientLayer()
    private var maskedHeader: CGFloat = -1

    /// Keep scrolling rows out of the status bar and title, even with a
    /// transparent header. Only the rows fade, never the conversation ground.
    private func maskHeader(_ height: CGFloat) {
        let bounds = view.bounds
        guard bounds.height > 0, bounds.width > 0,
              height != maskedHeader || headerMask.frame != bounds else { return }
        maskedHeader = height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard height > 0 else { tableHost.view.layer.mask = nil; return }
        let start = max(view.safeAreaInsets.top, height - 28)
        headerMask.frame = bounds
        headerMask.colors = [UIColor.clear.cgColor, UIColor.black.cgColor]
        headerMask.locations = [NSNumber(value: Double(max(0, min(start, height - 1)) / bounds.height)),
                                NSNumber(value: Double(height / bounds.height))]
        tableHost.view.layer.mask = headerMask
    }
    private let keyboardMarker = UIView()
    private var keyboardOverlap: CGFloat = 0

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Reconcile the final viewport after the navigation controller
        // finishes assigning safe areas. Never override a jump or a drag.
        if isLive, followsLatest, !scrolling, !tableView.isTracking {
            UIView.performWithoutAnimation {
                tableView.layoutIfNeeded()
                scrollToBottom(animated: false)
            }
        }
        tableView.entering = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let insets = view.safeAreaInsets
        tableHost.view.frame = view.bounds
        let cancelled = UIEdgeInsets(top: -insets.top, left: -insets.left, bottom: -insets.bottom, right: -insets.right)
        if tableHost.additionalSafeAreaInsets != cancelled { tableHost.additionalSafeAreaInsets = cancelled }
        // The table reaches under the title and status bars, where messages
        // blur away; its inset keeps the first one clear of them.
        let size = CGSize(width: max(0, view.bounds.width - insets.left - insets.right),
                          height: view.bounds.height)
        if measuredWidth != size.width {
            if measuredWidth > 0, !followsLatest, heldAnchor == nil {
                heldAnchor = readingAnchor()
            }
            measuredWidth = size.width
            measured.removeAll()
        }
        let center = CGPoint(x: insets.left + size.width / 2, y: size.height / 2)
        let overlap = max(0, view.bounds.maxY - keyboardMarker.frame.maxY)
        if tableView.bounds.size != size || tableView.center != center || overlap != keyboardOverlap {
            tableView.bounds.size = size
            tableView.center = center
            keyboardOverlap = overlap
            applyInsets()
        }
        if waitingForFirstLayout, !tableView.bounds.isEmpty {
            waitingForFirstLayout = false
            flushUpdates()
        }
    }

    private var waitingForFirstLayout = false

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
        applyInsets()
    }

    // MARK: - Rows

    func updateRows(_ newRows: [MessageRow], typingIndicatorShown: Bool, presentation nextPresentation: Presentation, changedIDs incomingChangedIDs: Set<String>? = nil) {
        var changedIDs = incomingChangedIDs
        // The first rows arrive before the table is shown: the data source is
        // made with the view.
        loadViewIfNeeded()
        if !isActive {
            let merged: Set<String>?
            if let pending = pendingUpdate {
                if let prior = pending.3, let changedIDs { merged = prior.union(changedIDs) }
                else { merged = nil }
            } else { merged = changedIDs }
            pendingUpdate = (newRows, typingIndicatorShown, nextPresentation, merged)
            return
        }
        // A live page or initial restore can arrive before the navigation
        // controller assigns a viewport. Keep only the newest batch until it
        // can be positioned.
        if (isLive || pendingInitialRestore != nil), rows.ids.isEmpty, tableView.bounds.isEmpty, !newRows.isEmpty {
            pendingUpdate = (newRows, typingIndicatorShown, nextPresentation, nil)
            waitingForFirstLayout = true
            view.setNeedsLayout()
            return
        }
        if deferSnapshot {
            // Older messages go in above at once, without moving what is
            // read: waiting for the scroll to end stopped a fling at the top.
            if prependWhileScrolling(newRows, typingIndicatorShown: typingIndicatorShown,
                                     presentation: nextPresentation) { return }
            let merged: Set<String>?
            if let pending = pendingUpdate {
                if let prior = pending.3, let changedIDs { merged = prior.union(changedIDs) }
                else { merged = nil }
            } else { merged = changedIDs }
            pendingUpdate = (newRows, typingIndicatorShown, nextPresentation, merged)
            return
        }
        changedIDs = {
            guard let pending = pendingUpdate else { return changedIDs }
            guard let prior = pending.3, let changedIDs else { return nil }
            return prior.union(changedIDs)
        }()
        pendingUpdate = nil
        if typingIndicatorShown != self.typingIndicatorShown {
            self.typingIndicatorShown = typingIndicatorShown
            applyInsets()
        }
        let previous = presentation
        presentation = nextPresentation
        let sameSource = rows.source.count == newRows.count
            && rows.source.withUnsafeBufferPointer { old in
                newRows.withUnsafeBufferPointer { old.baseAddress == $0.baseAddress }
            }
        if sameSource, previous == nextPresentation { return }
        guard sameSource || previous != nextPresentation || newRows != rows.source else { return }
        let refreshAll = previous?.previews != nextPresentation.previews
            || previous?.autoReveal != nextPresentation.autoReveal
        let next = sameSource ? rows : TimelineRowOrder(newRows)
        let ids = next.ids
        let unchangedOrder = rows.ids == ids
        let growth = next.growthOffset(from: rows)
        let changed: [String]
        if let growth, previous == nextPresentation {
            changed = rows.indices.compactMap { i in
                rows[i] == next[i + growth] ? nil : rows.ids[i]
            }
        } else {
            let candidates = previous == nextPresentation && unchangedOrder ? changedIDs.map(Array.init) ?? ids : ids
            changed = candidates.filter { id in
                guard let old = rows[id], let current = next[id] else { return false }
                if refreshAll || old != current { return true }
                guard previous != nextPresentation else { return false }
                let message = current.message
                return message.id == previous?.unreadID || message.id == nextPresentation.unreadID
                    || message.eventID == previous?.highlightedEvent || message.eventID == nextPresentation.highlightedEvent
            }
        }
        // Capture the first visible row against the OLD snapshot, even when
        // the old content fits the viewport (and is therefore "pinned").
        // A prepend must not turn an edge position into following the edge.
        let prependAnchor: Anchor? = {
            guard !isLive || !pinnedToLatest, let path = tableView.indexPathsForVisibleRows?.min(),
                  let id = dataSource?.itemIdentifier(for: path),
                  let oldIndex = rows.index(for: id), let newIndex = next.index(for: id),
                  newIndex > oldIndex,
                  next.ids[..<newIndex].contains(where: { rows.index(for: $0) == nil }) else { return nil }
            return Anchor(id: id, distance: tableView.rectForRow(at: path).minY - tableView.contentOffset.y,
                          preservesOverscroll: true)
        }()
        let anchor = prependAnchor ?? readingAnchor().flatMap { original -> Anchor? in
            guard next.index(for: original.id) == nil else { return original }
            guard let oldIndex = rows.index(for: original.id),
                  let survivor = rows.survivingAnchor(near: oldIndex, in: next),
                  let path = dataSource?.indexPath(for: rows.ids[survivor]) else { return nil }
            return Anchor(id: rows.ids[survivor],
                          distance: tableView.rectForRow(at: path).minY - tableView.contentOffset.y)
        }
        if prependAnchor != nil { followsLatest = false }
        // Heights measured before stay as estimates: a changed row is
        // measured again when shown, from about the right height, so rows
        // above the reading position do not move it by tens of points.
        if measured.count > next.count + 64 { measured = measured.filter { next.index(for: $0.key) != nil } }
        let appended = growth == 0 ? ids.count - rows.count : 0
        rows = next
        if unchangedOrder, let dataSource, dataSource.snapshot().numberOfItems == ids.count {
            guard !changed.isEmpty else { return }
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(changed)
            apply(snapshot, anchor: anchor)
            return
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(ids)
        // A small edit or receipt does not need a second copy of every ID.
        snapshot.reconfigureItems(changed.filter { dataSource?.indexPath(for: $0) != nil })
        apply(snapshot, anchor: anchor, appended: appended)
    }

    /// Puts older messages above the rows shown while the list moves, when
    /// that is all that changed apart from the rows they now join, and keeps
    /// the rows on screen where they are. Anything else waits for the scroll
    /// to end, as before.
    private func prependWhileScrolling(_ incoming: [MessageRow], typingIndicatorShown: Bool,
                                       presentation nextPresentation: Presentation) -> Bool {
        // Only a moving list: a menu or a held finger keeps its rows still.
        guard !menuPresented, !tableView.isTracking, tableView.isDragging || tableView.isDecelerating,
              nextPresentation == presentation, typingIndicatorShown == self.typingIndicatorShown,
              let dataSource, let firstOld = rows.ids.first, let lastOld = rows.ids.last,
              let paths = tableView.indexPathsForVisibleRows, let top = paths.min(),
              let anchorID = dataSource.itemIdentifier(for: top) else { return false }
        guard let end = incoming.lastIndex(where: { $0.id == lastOld }) else { return false }
        // Keep an upward fling supplied with older rows even when newer
        // messages arrived in the same update. Apply the tail after scrolling.
        let hasNewTail = end < incoming.count - 1
        let next = TimelineRowOrder(hasNewTail ? Array(incoming[...end]) : incoming)
        let added = next.ids.count - rows.ids.count
        guard added > 0, next.ids[added...].elementsEqual(rows.ids) else { return false }
        let changed = rows.indices.compactMap { i in
            rows[i] == next[i + added] ? nil : rows.ids[i]
        }
        let before = tableView.rectForRow(at: top).minY
        let offset = tableView.contentOffset.y
        heldAnchor = nil
        rows = next
        pendingUpdate = hasNewTail ? (incoming, typingIndicatorShown, nextPresentation, nil) : nil
        var snapshot = dataSource.snapshot()
        snapshot.insertItems(Array(next.ids.prefix(added)), beforeItem: firstOld)
        if !changed.isEmpty { snapshot.reconfigureItems(changed) }
        restoringAnchor = true
        defer { restoringAnchor = false }
        UIView.performWithoutAnimation {
            dataSource.apply(snapshot, animatingDifferences: false)
            // Rows on screen that changed, as the one the older page now
            // joins, take their new heights before the offset is set.
            tableView.layoutIfNeeded()
            if !tableView.isTracking, let path = dataSource.indexPath(for: anchorID) {
                let shift = tableView.rectForRow(at: path).minY - before
                // UIKit may already have moved the offset during the apply.
                if abs(tableView.contentOffset.y - (offset + shift)) > 0.5 { tableView.contentOffset.y = offset + shift }
            }
        }
        return true
    }

    /// Lays a row out again after its content changed size on its own, as a
    /// link preview does once its image arrives.
    func remeasureRow(forMessageID id: String) {
        pendingMeasurements.insert(id)
        guard !deferSnapshot, pendingMeasurements.count == 1 else { return }
        DispatchQueue.main.async { [weak self] in self?.flushUpdates() }
    }

    private func flushUpdates() {
        guard !deferSnapshot else { return }
        if let update = pendingUpdate {
            updateRows(update.0, typingIndicatorShown: update.1, presentation: update.2, changedIDs: update.3)
        }
        if latestJumpPending, !deferSnapshot {
            performFastAnimatedJumpToLatest()
            return
        }
        guard !deferSnapshot, pendingAppearanceRefresh || !pendingMeasurements.isEmpty,
              let dataSource else { return }
        var snapshot = dataSource.snapshot()
        if pendingAppearanceRefresh {
            // Offscreen rows pick up the new appearance when dequeued.
            let visibleIDs = (tableView.indexPathsForVisibleRows ?? []).compactMap { dataSource.itemIdentifier(for: $0) }
            pendingMeasurements.formUnion(visibleIDs)
            pendingAppearanceRefresh = false
        }
        let ids = pendingMeasurements.filter { snapshot.indexOfItem($0) != nil }
        pendingMeasurements.removeAll()
        guard !ids.isEmpty else { return }
        snapshot.reconfigureItems(Array(ids))
        apply(snapshot, anchor: readingAnchor())
    }

    private struct Anchor {
        let id: String
        let distance: CGFloat
        // Keep the captured bounce distance as well as an edge-aligned row.
        var preservesOverscroll = false
    }

    private func readingAnchor() -> Anchor? {
        guard !isLive || !pinnedToLatest, let dataSource,
              let paths = tableView.indexPathsForVisibleRows, !paths.isEmpty else { return nil }
        // The table extends behind the keyboard. Anchor the text
        // the reader can see, and keep that exact row across successive diffs.
        let lower = tableView.contentOffset.y + tableView.contentInset.top
        let upper = tableView.contentOffset.y + tableView.bounds.height - tableView.contentInset.bottom
        let center = (lower + upper) / 2
        if let heldAnchor, let path = dataSource.indexPath(for: heldAnchor.id),
           paths.contains(path), (lower..<max(lower, upper)).contains(tableView.rectForRow(at: path).midY) {
            return heldAnchor
        }
        guard let path = paths.min(by: {
            abs(tableView.rectForRow(at: $0).midY - center) < abs(tableView.rectForRow(at: $1).midY - center)
        }), let id = dataSource.itemIdentifier(for: path) else { return nil }
        return Anchor(id: id, distance: tableView.rectForRow(at: path).minY - tableView.contentOffset.y)
    }

    private func apply(_ snapshot: NSDiffableDataSourceSnapshot<Int, String>, anchor: Anchor?, appended: Int = 0) {
        guard let dataSource else { return }
        let pinned = pinnedToLatest && isLive
        let appendsAtLatest = pinned && (1...8).contains(appended)
        let firstPage = snapshot.numberOfItems > 0
            && (tableView.numberOfSections == 0 || tableView.numberOfRows(inSection: 0) == 0)
        if firstPage, let restore = pendingInitialRestore,
           snapshot.indexOfItem(restore.id) != nil,
           !tableView.bounds.isEmpty {
            pendingInitialRestore = nil
            followsLatest = false
            heldAnchor = nil
            var restored = false
            UIView.performWithoutAnimation {
                restoringAnchor = true
                defer { restoringAnchor = false }
                dataSource.apply(snapshot, animatingDifferences: false)
                tableView.layoutIfNeeded()
                guard let indexPath = dataSource.indexPath(for: restore.id),
                      indexPath.section < tableView.numberOfSections,
                      indexPath.row < tableView.numberOfRows(inSection: indexPath.section) else { return }
                tableView.scrollToRow(at: indexPath, at: .top, animated: false)
                tableView.layoutIfNeeded()
                if let offset = restore.offset, offset > 0, offset.isFinite {
                    let rect = tableView.rectForRow(at: indexPath)
                    let minimum = -tableView.contentInset.top
                    let maximum = max(minimum,
                                      tableView.contentSize.height - tableView.bounds.height + tableView.contentInset.bottom)
                    let desired = rect.minY - tableView.contentInset.top + min(offset, max(0, rect.height - 1))
                    tableView.contentOffset.y = min(maximum, max(minimum, desired))
                    tableView.layoutIfNeeded()
                }
                let finalRect = tableView.rectForRow(at: indexPath)
                heldAnchor = Anchor(id: restore.id, distance: finalRect.minY - tableView.contentOffset.y)
                restored = true
            }
            if restored {
                let nearBottom = latestOffset - tableView.contentOffset.y <= 4
                isNearBottom = nearBottom
                notifyNearBottomChanged(nearBottom, deferDelivery: true)
                notifyViewportChanged(deferDelivery: true)
            }
            return
        }
        heldAnchor = anchor
        if appendsAtLatest, !firstPage, !latestJumpPending,
           UIView.areAnimationsEnabled, !UIAccessibility.isReduceMotionEnabled,
           !UIAccessibility.isVoiceOverRunning, tableView.window != nil {
            followsLatest = true
            animatingTailInsertion = true
            restoringAnchor = true
            dataSource.apply(snapshot, animatingDifferences: true) { [weak self] in
                guard let self else { return }
                DispatchQueue.main.async {
                    guard self.animatingTailInsertion else { return }
                    self.restoringAnchor = false
                    self.animatingTailInsertion = false
                    // A drag or an explicit jump wins over the pending follow.
                    guard self.followsLatest, self.isLive, !self.scrolling, !self.tableView.isTracking else {
                        self.scrollViewDidScroll(self.tableView)
                        self.flushUpdates()
                        return
                    }
                    self.scrollToBottom(animated: true)
                    if !self.isNearBottom {
                        self.isNearBottom = true
                        self.callbacks.onNearBottomChanged(true)
                    }
                    self.flushUpdates()
                }
            }
            return
        }
        UIView.performWithoutAnimation {
            restoringAnchor = true
            dataSource.apply(snapshot, animatingDifferences: false)
            if anchor != nil && !latestJumpPending {
                tableView.layoutIfNeeded()
                restoringAnchor = false
                restoreReadingPosition(explicit: true)
                heldAnchor?.preservesOverscroll = false
            } else {
                if firstPage && pinned && !tableView.bounds.isEmpty && !latestJumpPending {
                    // Resolve the tail's estimated heights before presenting the
                    // first batch. Do not show the oldest rows for one frame.
                    tableView.scrollToRow(at: IndexPath(row: snapshot.numberOfItems - 1, section: 0),
                                          at: .bottom, animated: false)
                    tableView.layoutIfNeeded()
                }
                restoringAnchor = false
                if pinned && !tableView.bounds.isEmpty && !latestJumpPending {
                    scrollToBottom(animated: false)
                }
            }
        }
        if latestJumpPending, !deferSnapshot {
            performFastAnimatedJumpToLatest()
        }
    }

    // Self-sizing can replace an estimate several layouts after apply().
    // Restore against the same row until the reader chooses another position.
    private func restoreReadingPosition(explicit: Bool = false) {
        guard !animatingTailInsertion else { return }
        guard !restoringAnchor,
              explicit || (!scrolling && !tableView.isTracking && !UIAccessibility.isVoiceOverRunning) else { return }
        guard let anchor = heldAnchor else {
            guard followsLatest, isLive, !tableView.isScrollAnimating, abs(tableView.contentOffset.y - latestOffset) > 0.5 else { return }
            restoringAnchor = true
            tableView.contentOffset.y = latestOffset
            restoringAnchor = false
            return
        }
        guard let path = dataSource?.indexPath(for: anchor.id),
              path.row < tableView.numberOfRows(inSection: path.section) else {
            heldAnchor = nil
            return
        }
        restoringAnchor = true
        defer { restoringAnchor = false }
        let target = tableView.rectForRow(at: path).minY - anchor.distance
        let lower = -tableView.contentInset.top
        let upper = max(lower, tableView.contentSize.height - tableView.bounds.height + tableView.contentInset.bottom)
        let y = anchor.preservesOverscroll ? target : min(upper, max(lower, target))
        if tableView.contentOffset.y != y { tableView.contentOffset.y = y }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        jumpGeneration &+= 1
        jumpingToLatest = false
        latestJumpPending = false
        pendingInitialRestore = nil
        animatedRestore = nil
        followsLatest = false
        heldAnchor = nil
        callbacks.onUserScrollGesture()
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        followsLatest = false
        heldAnchor = nil
        callbacks.onUserScrollGesture()
        return true
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { finishScrolling() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishScrolling() }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if let restore = animatedRestore {
            animatedRestore = nil
            // The destination's estimated height is now measured.
            _ = restoreTopAnchor(id: restore.id, offset: restore.offset)
        }
        flushUpdates()
    }

    private var finishQueued = false

    private func finishScrolling() {
        // A stop gesture and the delegate can finish in the same run loop.
        guard !finishQueued else { return }
        finishQueued = true
        // The delegate may still see isDragging during the end callback.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            finishQueued = false
            guard !deferSnapshot else { return }
            let nearBottom = latestOffset - tableView.contentOffset.y <= 4
            followsLatest = nearBottom
            if nearBottom != isNearBottom {
                isNearBottom = nearBottom
                callbacks.onNearBottomChanged(nearBottom)
            }
            flushUpdates()
            if let anchor = readingAnchor() {
                heldAnchor = anchor
                // Only rows shown at a height other than their measured one are
                // sized again: resizing every visible row after each scroll moved
                // the reading position when the finger lifted.
                let stale = tableView.indexPathsForVisibleRows?.contains { path in
                    guard let id = dataSource?.itemIdentifier(for: path),
                          let cell = tableView.cellForRow(at: path) else { return false }
                    let fitting = cell.contentView.systemLayoutSizeFitting(
                        CGSize(width: tableView.bounds.width, height: UIView.layoutFittingCompressedSize.height),
                        withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
                    return abs(fitting - cell.bounds.height) > 1 || measured[id] == nil
                } ?? false
                if stale {
                    UIView.performWithoutAnimation {
                        tableView.performBatchUpdates(nil)
                        tableView.layoutIfNeeded()
                        restoreReadingPosition()
                    }
                }
            }
            callbacks.onScrollSettled()
            callbacks.onViewportChanged()
        }
    }

    func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
        guard let id = dataSource?.itemIdentifier(for: indexPath) else { return 60 }
        if let height = measured[id] { return height }
        return rows[id].map(Self.estimate) ?? 60
    }

    /// Close to what a row will measure, before it has been: pictures and
    /// videos are far taller than a line of text.
    private static func estimate(_ row: MessageRow) -> CGFloat {
        var height: CGFloat = switch row.message.kind {
        case .image, .video, .sticker: 260
        case .location: 200
        case .poll: 180
        case .file, .audio: 76
        default: 52
        }
        if row.info.showDateHeader { height += 36 }
        if row.info.showSenderName { height += 20 }
        return height
    }

    private func configure(_ cell: UITableViewCell, with row: MessageRow) {
        guard let services else { return }
        let swipeState = swipeState
        let callbacks = callbacks
        // Reuse the cell’s context menu
        // interaction and resolve the message when the gesture begins.
        if !cell.interactions.contains(where: { ($0 as? UIContextMenuInteraction)?.delegate === self }) {
            cell.addInteraction(UIContextMenuInteraction(delegate: self))
        }
        cell.backgroundColor = .clear
        (cell as? TimelineRowCell)?.rowID = row.id
        cell.contentConfiguration = UIHostingConfiguration {
            SwipeableTimelineRow(row: row, swipeState: swipeState, callbacks: callbacks)
                .id(row.id)
                .environment(\.matrixService, services.matrix)
                .environment(\.errorReporter, services.errors)
                .environment(\.audioPlayback, services.playback)
                .environment(\.mediaAutoReveal, services.autoReveal)
                .environment(\.timelineMenuIsTheTables, true)
                // Each row takes its ideal height, as in a stack: measured by
                // the table, a flexible part would grow. A row that draws
                // nothing, as a hidden event does, keeps a point, or the
                // table would give it its default height.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 1)
        }
        .margins(.all, 0)
        .minSize(height: 0)
    }

    // MARK: - Activity & Scrolling

    func attach(owner: UUID) {
        activationGate.attach(owner: owner)
    }

    func detach(owner: UUID) {
        guard activationGate.ownerToken == owner else { return }
        setActive(false)
        activationGate.detach(owner: owner)
        callbacks = Callbacks()
    }

    func performRepresentableUpdate(_ body: () -> Void) {
        let previous = isInRepresentableUpdate
        isInRepresentableUpdate = true
        defer { isInRepresentableUpdate = previous }
        body()
    }

    private func notifyNearBottomChanged(_ nearBottom: Bool, deferDelivery: Bool) {
        if deferDelivery {
            activationGate.scheduleIfActive { [weak self] in
                guard let self else { return }
                self.callbacks.onNearBottomChanged(nearBottom)
            }
        } else {
            callbacks.onNearBottomChanged(nearBottom)
        }
    }

    private func notifyNearTopChanged(_ nearTop: Bool, deferDelivery: Bool) {
        if deferDelivery {
            activationGate.scheduleIfActive { [weak self] in
                guard let self else { return }
                self.callbacks.onNearTopChanged(nearTop)
            }
        } else {
            callbacks.onNearTopChanged(nearTop)
        }
    }

    private func notifyViewportChanged(deferDelivery: Bool) {
        if deferDelivery {
            activationGate.scheduleIfActive { [weak self] in
                guard let self else { return }
                self.callbacks.onViewportChanged()
            }
        } else {
            callbacks.onViewportChanged()
        }
    }

    private func reportCurrentStateDeferred() {
        activationGate.scheduleIfActive { [weak self] in
            guard let self else { return }
            self.callbacks.onNearBottomChanged(self.isNearBottom)
            self.callbacks.onViewportChanged()
        }
    }

    func setActive(_ active: Bool) {
        guard activationGate.isActive != active else { return }
        if !active {
            jumpGeneration &+= 1
            jumpingToLatest = false
            latestJumpPending = false
            if isViewLoaded {
                tableView.setContentOffset(tableView.contentOffset, animated: false)
                if !followsLatest, heldAnchor == nil {
                    heldAnchor = readingAnchor()
                }
            }
            activationGate.setActive(false)
            return
        }
        activationGate.setActive(true)
        if !rows.isEmpty { tableView.entering = false }
        flushUpdates()
        reportCurrentStateDeferred()
    }

    func setInitialRestoreAnchor(id: String, offset: CGFloat?) {
        pendingInitialRestore = (id, offset)
        followsLatest = false
    }

    func setInitialRestoreAnchorIfNeeded(id: String, offset: CGFloat?) {
        guard rows.isEmpty, pendingInitialRestore == nil, !latestJumpPending,
              !scrolling, !tableView.isTracking else { return }
        pendingInitialRestore = (id, offset)
        followsLatest = false
    }

    func jumpToLatest() {
        jumpGeneration &+= 1
        animatedRestore = nil
        pendingInitialRestore = nil
        heldAnchor = nil
        followsLatest = true
        latestJumpPending = true
        tableView.setContentOffset(tableView.contentOffset, animated: false)
        tableView.stopScrollingAndZooming()
        if !tableView.isTracking, !animatingTailInsertion, !menuPresented,
           !rows.isEmpty, !tableView.bounds.isEmpty {
            performFastAnimatedJumpToLatest()
        }
    }

    private func performFastAnimatedJumpToLatest() {
        guard !rows.isEmpty, !tableView.bounds.isEmpty else {
            latestJumpPending = true
            return
        }
        latestJumpPending = false
        heldAnchor = nil
        animatedRestore = nil
        followsLatest = true

        let lastIndexPath = IndexPath(row: rows.count - 1, section: 0)
        guard lastIndexPath.row < tableView.numberOfRows(inSection: 0) else {
            latestJumpPending = true
            return
        }

        let shouldAnimate = UIView.areAnimationsEnabled
            && !UIAccessibility.isReduceMotionEnabled
            && tableView.window != nil

        if !shouldAnimate {
            UIView.performWithoutAnimation {
                restoringAnchor = true
                tableView.scrollToRow(at: lastIndexPath, at: .bottom, animated: false)
                tableView.layoutIfNeeded()
                tableView.contentOffset.y = latestOffset
                restoringAnchor = false
            }
            if !isNearBottom {
                isNearBottom = true
                notifyNearBottomChanged(true, deferDelivery: isInRepresentableUpdate)
            }
            flushUpdates()
            return
        }

        let distance = latestOffset - tableView.contentOffset.y
        if distance <= 12 {
            UIView.performWithoutAnimation {
                restoringAnchor = true
                tableView.contentOffset.y = latestOffset
                restoringAnchor = false
            }
            if !isNearBottom {
                isNearBottom = true
                notifyNearBottomChanged(true, deferDelivery: isInRepresentableUpdate)
            }
            flushUpdates()
            return
        }

        let generation = jumpGeneration
        jumpingToLatest = true
        if distance > tableView.bounds.height * 2.2 {
            // Avoid measuring thousands of intermediate cells during a long
            // jump by staging roughly one viewport above the measured bottom.
            UIView.performWithoutAnimation {
                restoringAnchor = true
                tableView.scrollToRow(at: lastIndexPath, at: .bottom, animated: false)
                tableView.layoutIfNeeded()
                let stageOffset = max(-tableView.contentInset.top,
                                      latestOffset - max(tableView.bounds.height * 0.9, 320))
                tableView.contentOffset.y = stageOffset
                tableView.layoutIfNeeded()
                restoringAnchor = false
            }
        }

        UIView.animate(
            withDuration: 0.25,
            delay: 0,
            options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]
        ) {
            self.tableView.contentOffset.y = self.latestOffset
        } completion: { [weak self] _ in
            guard let self, self.jumpGeneration == generation else { return }
            UIView.performWithoutAnimation {
                self.restoringAnchor = true
                self.tableView.layoutIfNeeded()
                if self.followsLatest {
                    self.tableView.contentOffset.y = self.latestOffset
                }
                self.restoringAnchor = false
            }
            self.jumpingToLatest = false
            if self.followsLatest, !self.isNearBottom {
                self.isNearBottom = true
                self.callbacks.onNearBottomChanged(true)
            }
            self.flushUpdates()
        }
    }

    func scrollToBottom(animated: Bool) {
        guard !tableView.isTracking, !scrolling, !animatingTailInsertion else { return }
        animatedRestore = nil
        heldAnchor = nil
        followsLatest = true
        let target = latestOffset
        let distance = abs(tableView.contentOffset.y - target)
        guard distance > 0.5 else { return }
        tableView.setContentOffset(CGPoint(x: 0, y: target),
                                   animated: animated && distance > 12 && !UIAccessibility.isReduceMotionEnabled)
    }

    @discardableResult
    func scrollToRow(id: String, animated: Bool) -> Bool {
        guard !scrolling, !tableView.isTracking, let indexPath = dataSource?.indexPath(for: id),
              indexPath.section < tableView.numberOfSections,
              indexPath.row < tableView.numberOfRows(inSection: indexPath.section) else { return false }
        heldAnchor = nil
        followsLatest = false
        animatedRestore = nil
        tableView.scrollToRow(at: indexPath, at: .middle, animated: animated && !UIAccessibility.isReduceMotionEnabled)
        return true
    }

    func restoreTopAnchor(id: String, offset: CGFloat? = nil, animated: Bool = false) -> Bool {
        guard !scrolling, !tableView.isTracking, let indexPath = dataSource?.indexPath(for: id),
              indexPath.section < tableView.numberOfSections,
              indexPath.row < tableView.numberOfRows(inSection: indexPath.section) else { return false }
        pendingInitialRestore = nil
        heldAnchor = nil
        followsLatest = false
        if animated && !UIAccessibility.isReduceMotionEnabled {
            tableView.layoutIfNeeded()
            let rect = tableView.rectForRow(at: indexPath)
            let top = -tableView.contentInset.top
            let withinRow = offset.flatMap { $0.isFinite ? $0 : nil } ?? 0
            let target = min(latestOffset, max(top, rect.minY + top + min(max(0, withinRow), max(0, rect.height - 1))))
            if abs(tableView.contentOffset.y - target) > 1 {
                animatedRestore = (id, offset)
                tableView.setContentOffset(CGPoint(x: tableView.contentOffset.x, y: target), animated: true)
                return true
            }
        }
        animatedRestore = nil
        UIView.performWithoutAnimation {
            restoringAnchor = true
            tableView.scrollToRow(at: indexPath, at: .top, animated: false)
            if let offset, offset > 0, offset.isFinite {
                let rect = tableView.rectForRow(at: indexPath)
                let maximum = max(-tableView.contentInset.top,
                                  tableView.contentSize.height - tableView.bounds.height + tableView.contentInset.bottom)
                let desired = rect.minY - tableView.contentInset.top + min(offset, max(0, rect.height - 1))
                tableView.contentOffset.y = min(desired, maximum)
            }
            tableView.layoutIfNeeded()
            let finalRect = tableView.rectForRow(at: indexPath)
            heldAnchor = Anchor(id: id, distance: finalRect.minY - tableView.contentOffset.y)
            restoringAnchor = false
        }
        let nearBottom = latestOffset - tableView.contentOffset.y <= 4
        isNearBottom = nearBottom
        notifyNearBottomChanged(nearBottom, deferDelivery: true)
        return true
    }

    func topVisibleAnchor() -> (eventId: String, offset: CGFloat?, fallbacks: [String])? {
        guard let first = topVisiblePath(), let dataSource else { return nil }
        let visible = (tableView.indexPathsForVisibleRows ?? []).sorted().filter { $0 >= first }
        guard !visible.isEmpty else { return nil }
        var primaryPath: IndexPath?
        var primaryEvent: String?
        for path in visible {
            guard let rowID = dataSource.itemIdentifier(for: path),
                  let event = rows[rowID]?.message.eventID else { continue }
            if event.hasPrefix("$") {
                primaryPath = path
                primaryEvent = event
                break
            }
        }
        if primaryEvent == nil,
           let rowID = dataSource.itemIdentifier(for: first),
           let event = rows[rowID]?.message.eventID {
            primaryPath = first
            primaryEvent = event
        }
        guard let primaryPath, let primaryEvent else { return nil }
        let rect = tableView.rectForRow(at: primaryPath)
        let offset = max(0, tableView.contentOffset.y + tableView.contentInset.top - rect.minY)
        var fallbacks: [String] = []
        for path in visible where path != primaryPath {
            guard let rowID = dataSource.itemIdentifier(for: path),
                  let event = rows[rowID]?.message.eventID,
                  event.hasPrefix("$"),
                  event != primaryEvent,
                  !fallbacks.contains(event) else { continue }
            fallbacks.append(event)
            if fallbacks.count == 3 { break }
        }
        return (primaryEvent, offset, fallbacks)
    }

    func viewportMetrics() -> (distanceToTop: CGFloat, viewportHeight: CGFloat, topVisibleRowIndex: Int?, rowCount: Int)? {
        guard !rows.isEmpty, tableView.bounds.height > 0 else { return nil }
        let distance = tableView.contentOffset.y + tableView.contentInset.top
        return (distance, tableView.bounds.height, topVisiblePath()?.row, rows.count)
    }

    func topVisibleEventOffset(id: String) -> CGFloat? {
        guard let first = topVisiblePath(),
              let rowID = dataSource?.itemIdentifier(for: first), rows[rowID]?.message.eventID == id else { return nil }
        let rect = tableView.rectForRow(at: first)
        return max(0, tableView.contentOffset.y + tableView.contentInset.top - rect.minY)
    }

    private func topVisiblePath() -> IndexPath? {
        let edge = tableView.contentOffset.y + tableView.contentInset.top
        return tableView.indexPathsForVisibleRows?.lazy.filter {
            self.tableView.rectForRow(at: $0).maxY > edge
        }.min()
    }

    func topVisibleEventId() -> String? {
        guard let first = topVisiblePath(),
              let id = dataSource?.itemIdentifier(for: first) else { return nil }
        return rows[id]?.message.eventID
    }

    private func applyInsets() {
        // The keyboard, when up, covers the bottom safe area too.
        // The last message stands as far above the compose bar as it
        // stands below the message before it.
        let below = max(keyboardOverlap, view.safeAreaInsets.bottom) + barInsets.bottom
            + (typingIndicatorShown ? 44 : 0) + 7
        let header = min(view.bounds.height, max(0, view.safeAreaInsets.top + barInsets.top))
        maskHeader(header)
        let next = UIEdgeInsets(top: header, left: 0, bottom: below, right: 0)
        guard tableView.contentInset != next else { return }
        let wasPinned = pinnedToLatest && isLive
        if tableView.entering {
            UIView.performWithoutAnimation { self.setInsets(next, pinned: wasPinned) }
        } else {
            setInsets(next, pinned: wasPinned)
        }
    }

    private func setInsets(_ next: UIEdgeInsets, pinned: Bool) {
        tableView.contentInset = next
        tableView.verticalScrollIndicatorInsets = next
        if pinned { scrollToBottom(animated: false) }
    }

    // MARK: - UITableViewDelegate

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        guard let id = dataSource?.itemIdentifier(for: indexPath), let row = rows[id] else { return }
        measured[id] = cell.bounds.height
        guard isActive else { return }
        callbacks.onMessageAppeared(row)
    }

    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        // Its final height, after any self-sizing while it was shown. The
        // index path may already name another row after an update: the
        // cell says which it showed.
        guard let id = (cell as? TimelineRowCell)?.rowID, rows[id] != nil, cell.bounds.height > 0 else { return }
        measured[id] = cell.bounds.height
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let cell = interaction.view as? UITableViewCell, let path = tableView.indexPath(for: cell),
              let id = dataSource?.itemIdentifier(for: path),
              let row = rows[id], !row.message.isSystemEvent else { return nil }
        var hit = cell.hitTest(location, with: nil)
        while let view = hit, view !== cell {
            if let text = view as? MessageTextContent, text.hasLink(at: cell.convert(location, to: text)) {
                return nil
            }
            hit = view.superview
        }
        let frame = cell.contentView.convert(cell.contentView.bounds, to: nil)
        guard let menu = callbacks.makeMenu?(row, frame) else { return nil }
        // UIKit scales the entire cell down to fit above its menu. For a
        // tall message keep the text readable in a bounded scrolling preview.
        let available = tableView.window?.bounds.size ?? tableView.bounds.size
        let height = min(300, available.height * 0.37)
        let width = min(400, max(1, available.width - 32))
        let message = row.message
        let preview: UIContextMenuContentPreviewProvider? = message.kind == .text && frame.height > min(160, height)
            ? {
                let controller = UIViewController()
                let text = UITextView()
                text.isEditable = false
                text.isSelectable = false
                text.adjustsFontForContentSizeCategory = true
                text.font = .preferredFont(forTextStyle: .body)
                text.textColor = .label
                text.backgroundColor = .secondarySystemBackground
                text.textContainerInset = .init(top: 12, left: 10, bottom: 12, right: 10)
                text.text = message.body
                controller.view = text
                controller.preferredContentSize = CGSize(width: width, height: height)
                return controller
            } : nil
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: preview) { _ in menu }
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        preview(for: configuration)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        preview(for: configuration)
    }

    // Keep the lifted cell alive until UIKit finishes its dismissal animation.
    // Only the latest pending snapshot is needed when messages arrive in bursts.
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
                   animator: UIContextMenuInteractionAnimating?) {
        menuPresented = true
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                   animator: UIContextMenuInteractionAnimating?) {
        let finish: () -> Void = { [weak self] in
            self?.menuPresented = false
            self?.flushUpdates()
        }
        if let animator { animator.addCompletion(finish) } else { finish() }
    }

    /// The row lifted the right way up, where it stands on screen.
    private func preview(for configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        guard let id = configuration.identifier as? String,
              let indexPath = dataSource?.indexPath(for: id),
              let cell = tableView.cellForRow(at: indexPath),
              let window = tableView.window else { return nil }
        let content = cell.contentView
        guard !content.bounds.isEmpty, content.window === window else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        return UITargetedPreview(view: content, parameters: parameters)
    }

    // Let UIKit decelerate and bounce against the actual content edge.
    // Estimated row heights can still change after the finger lifts.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard isActive, !animatingTailInsertion, !jumpingToLatest else { return }
        let fromLatest = latestOffset - scrollView.contentOffset.y
        guard !restoringAnchor, !scrollView.bounds.isEmpty else { return }
        // Estimated heights change before afterLayout restores the pinned
        // offset. That transient distance is not a scroll into history.
        let nearBottom = fromLatest <= 4 || (isLive && followsLatest && !scrollView.isScrollAnimating
            && !scrollView.isTracking && !scrolling && !UIAccessibility.isVoiceOverRunning)
        if nearBottom != isNearBottom {
            isNearBottom = nearBottom
            notifyNearBottomChanged(nearBottom, deferDelivery: isInRepresentableUpdate)
        }
        if !hasReachedEnd, fromLatest < 50 {
            if isInRepresentableUpdate {
                activationGate.scheduleIfActive { [weak self] in
                    self?.callbacks.onPaginateForward()
                }
            } else {
                callbacks.onPaginateForward()
            }
        }
        let toHistoryEnd = scrollView.contentOffset.y + scrollView.contentInset.top
        let wasNearTop = isNearTop
        let nearTop = toHistoryEnd < 180
        if nearTop != isNearTop {
            isNearTop = nearTop
            notifyNearTopChanged(nearTop, deferDelivery: isInRepresentableUpdate)
        }
        // Three screens ahead, so a fling finds the next page already there.
        let ahead = max(1_500, scrollView.bounds.height * 3)
        if !rows.isEmpty, toHistoryEnd < ahead, !followsLatest || latestOffset < ahead {
            notifyViewportChanged(deferDelivery: isInRepresentableUpdate)
        }
        if !rows.isEmpty, nearTop, !wasNearTop, scrolling || scrollView.isTracking {
            if isInRepresentableUpdate {
                activationGate.scheduleIfActive { [weak self] in
                    self?.callbacks.onPaginateBackward()
                }
            } else {
                callbacks.onPaginateBackward()
            }
        }
    }
}

/// Bridges the table into the conversation, with the same
/// interface as the Mac's table.
struct TimelineTableViewRepresentable: UIViewControllerRepresentable {
    var changedIDs: Set<String>? = nil
    var messagesVersion: UInt = 0
    var poolKey: (account: String, roomId: String)? = nil
    var isActive: Bool = true
    var initialRestoreAnchor: (id: String, offset: CGFloat?)? = nil
    final class Coordinator {
        let ownerToken = UUID()
        var version: UInt?
        var poolKey: (account: String, roomId: String)?
        var reused = false
        var didSetInitialAnchor = false
        weak var scrollProxy: TimelineTableProxy?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    let rows: [MessageRow]
    let hasReachedEnd: Bool
    let isLive: Bool
    let showUnreadMarker: Bool
    let firstUnreadMessageId: String?
    let highlightedMessageId: String?
    let showURLPreviews: Bool
    let actions: TimelineActions
    let typingIndicatorShown: Bool
    var onAppear: (MessageRow) -> Void
    var onNearBottomChanged: (Bool) -> Void
    var onNearTopChanged: (Bool) -> Void = { _ in }
    var onViewportChanged: () -> Void = {}
    var onUserScrollGesture: () -> Void = {}
    var onScrollSettled: () -> Void = {}
    var onPaginateBackward: () -> Void
    var onPaginateForward: () -> Void
    var scrollProxy: TimelineTableProxy

    func makeUIViewController(context: Context) -> TimelineTableViewController {
        let vc: TimelineTableViewController
        let reused: Bool
        if let poolKey {
            let acquired = TimelineControllerPool.shared.acquire(account: poolKey.account, roomId: poolKey.roomId)
            vc = acquired.controller
            reused = acquired.reused
            context.coordinator.poolKey = poolKey
            context.coordinator.reused = reused
        } else {
            vc = TimelineTableViewController()
            reused = false
        }
        vc.attach(owner: context.coordinator.ownerToken)
        context.coordinator.scrollProxy = scrollProxy
        vc.performRepresentableUpdate {
            if !reused, let initialRestoreAnchor {
                vc.setInitialRestoreAnchor(id: initialRestoreAnchor.id, offset: initialRestoreAnchor.offset)
                context.coordinator.didSetInitialAnchor = true
            } else if !rows.isEmpty {
                context.coordinator.didSetInitialAnchor = true
            }
            update(vc, context: context)
            vc.setActive(isActive)
        }
        return vc
    }

    func updateUIViewController(_ vc: TimelineTableViewController, context: Context) {
        context.coordinator.scrollProxy = scrollProxy
        vc.performRepresentableUpdate {
            update(vc, context: context)
            vc.setActive(isActive)
        }
    }

    static func dismantleUIViewController(_ vc: TimelineTableViewController, coordinator: Coordinator) {
        vc.detach(owner: coordinator.ownerToken)
        if coordinator.scrollProxy?.controller === vc {
            coordinator.scrollProxy?.controller = nil
        }
        if let poolKey = coordinator.poolKey {
            TimelineControllerPool.shared.release(account: poolKey.account, roomId: poolKey.roomId, controller: vc)
        }
    }

    @Environment(\.matrixService) private var service
    @Environment(\.errorReporter) private var errors
    @Environment(\.audioPlayback) private var playback
    @Environment(\.mediaAutoReveal) private var autoReveal

    private func update(_ vc: TimelineTableViewController, context: Context) {
        vc.services = .init(matrix: service, errors: errors, playback: playback, autoReveal: autoReveal)
        vc.hasReachedEnd = hasReachedEnd
        vc.isLive = isLive
        let actions = actions
        actions.expandedGroups.onToggle = { [weak vc] groupID in
            vc?.remeasureRow(forMessageID: groupID)
        }
        actions.remeasureRow = { [weak vc] messageID in
            vc?.remeasureRow(forMessageID: messageID)
        }
        vc.callbacks = .init(
            onNearBottomChanged: onNearBottomChanged,
            onNearTopChanged: onNearTopChanged,
            onViewportChanged: onViewportChanged,
            onUserScrollGesture: onUserScrollGesture,
            onScrollSettled: onScrollSettled,
            onPaginateBackward: onPaginateBackward,
            onPaginateForward: onPaginateForward,
            onMessageAppeared: onAppear,
            onSwipeReply: { row in actions.reply(row.message) },
            makeMenu: { row, frame in TimelineMessageMenu.make(for: row.message, hasReaders: row.info.hasReaders, frame: frame, actions: actions) },
            makeRowView: { [showUnreadMarker, firstUnreadMessageId, highlightedMessageId, showURLPreviews, onAppear] row, isNew, offset, locked in
                TimelineRowView(
                    row: row,
                    isNewlyAppended: isNew,
                    isHighlighted: highlightedMessageId == row.message.eventID,
                    isUnreadDivider: showUnreadMarker && row.message.id == firstUnreadMessageId,
                    showURLPreviews: showURLPreviews,
                    onAppear: onAppear,
                    swipeOffset: offset,
                    swipeIsLocked: locked,
                    injectedActions: actions
                )
            }
        )
        if !context.coordinator.reused, !context.coordinator.didSetInitialAnchor {
            if let initialRestoreAnchor {
                vc.setInitialRestoreAnchorIfNeeded(id: initialRestoreAnchor.id, offset: initialRestoreAnchor.offset)
                context.coordinator.didSetInitialAnchor = true
            } else if !rows.isEmpty {
                context.coordinator.didSetInitialAnchor = true
            }
        }
        vc.updateRows(rows, typingIndicatorShown: typingIndicatorShown,
                      presentation: .init(unreadID: showUnreadMarker ? firstUnreadMessageId : nil,
                                          highlightedEvent: highlightedMessageId,
                                          previews: showURLPreviews, autoReveal: autoReveal),
                      changedIDs: context.coordinator.version.map { $0 &+ 1 == messagesVersion } == true ? changedIDs : nil)
        context.coordinator.version = messagesVersion
        scrollProxy.controller = vc
    }
}

/// A row with the drag to the right that replies to it, as in Messages.
private struct SwipeableTimelineRow: View {
    let row: MessageRow
    let swipeState: TimelineSwipeState
    let callbacks: TimelineTableViewController.Callbacks

    @State private var isArmed = false
    @State private var timeReveal: CGFloat = 0
    @ScaledMetric(relativeTo: .caption) private var timeWidth: CGFloat = 98

    var body: some View {
        let isSwiped = swipeState.swipingMessageId == row.id
        callbacks.makeRowView?(row, false, isSwiped ? swipeState.offset : 0, isSwiped && swipeState.isLocked)
            .offset(x: -timeReveal)
            .overlay(alignment: .trailing) {
                if timeReveal > 0 {
                    Text(row.message.timestamp, format: .dateTime.hour().minute().second())
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(width: timeWidth - 12).padding(.trailing, 6)
                        .offset(x: timeWidth - timeReveal)
                        .allowsHitTesting(false)
                }
            }
            .clipped()
            .gesture(RightSwipeGesture { width in
                guard !row.message.isSystemEvent else { return }
                timeReveal = min(timeWidth, max(0, -width))
                if width <= 0 {
                    isArmed = false
                    if swipeState.swipingMessageId == row.id { TimelineSwipeController.dismissActionBar(swipeState) }
                    return
                }
                swipeState.swipingMessageId = row.id
                swipeState.offset = TimelineSwipeController.clampedOffset(width)
                isArmed = swipeState.offset >= TimelineSwipeController.lockThreshold
            } onEnded: {
                withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .snappy(duration: 0.2)) { timeReveal = 0 }
                guard swipeState.swipingMessageId == row.id else { return }
                let replies = isArmed
                isArmed = false
                TimelineSwipeController.dismissActionBar(swipeState)
                if replies { callbacks.onSwipeReply(row) }
            })
            .sensoryFeedback(.impact(weight: .light), trigger: isArmed) { _, armed in armed }
    }
}

/// The same entries as the Mac's message menu, as a UIKit menu, with the
/// most used reactions on top as Messages offers its tapbacks.
private enum TimelineMessageMenu {
    private static func glyph(_ emoji: String) -> UIImage {
        let size = CGSize(width: 30, height: 30)
        return UIGraphicsImageRenderer(size: size).image { _ in
            let text = NSAttributedString(string: emoji, attributes: [.font: UIFont.systemFont(ofSize: 24)])
            let extent = text.size()
            text.draw(at: CGPoint(x: (size.width - extent.width) / 2, y: (size.height - extent.height) / 2))
        }.withRenderingMode(.alwaysOriginal)
    }

    static func make(for message: TimelineMessage, hasReaders: Bool, frame: CGRect, actions: TimelineActions) -> UIMenu {
        let entries = TimelineMessageContextMenu.entries(
            for: message, permissions: actions.permissions, inThread: actions.inThread
        )
        var sections: [UIMenuElement] = []
        if entries.contains(.addReaction) {
            var reactions: [UIMenuElement] = RecentEmojiStore.shared.recentEmoji.prefix(MenuAppearance.reactions()).map { emoji in
                UIAction(title: emoji, image: glyph(emoji)) { _ in
                    RecentEmojiStore.shared.recordUsage(emoji)
                    actions.toggleReaction(message.eventID, emoji)
                }
            }
            reactions.append(UIAction(title: "More Reactions", image: UIImage(systemName: "face.smiling")) { _ in
                actions.presentReactionPicker(message.eventID, frame, message.isOutgoing)
            })
            // Keep at most five targets across, even with eight shortcuts.
            let columns = reactions.count > 5 ? (reactions.count + 1) / 2 : reactions.count
            for start in stride(from: 0, to: reactions.count, by: columns) {
                let row = Array(reactions.dropFirst(start).prefix(columns))
                sections.append(UIMenu(options: [.displayInline, .displayAsPalette], children: row))
            }
        }
        var current: [UIMenuElement] = []
        if actions.historyAvailable(), message.eventID.hasPrefix("$") {
            current.append(UIAction(title: String(localized: "View History"), image: UIImage(systemName: "clock.arrow.circlepath")) { _ in
                actions.showHistory(message)
            })
        }
        if hasReaders {
            current.append(UIAction(title: String(localized: "Read by"), image: UIImage(systemName: "person.2")) { _ in
                actions.showReaders(message)
            })
        }
        for entry in entries where entry != .addReaction {
            switch entry {
            case .separatorBeforeReport, .separatorBeforeDelete:
                if !current.isEmpty { sections.append(UIMenu(options: .displayInline, children: current)) }
                current = []
            default:
                if let action = action(for: entry, message: message, frame: frame, actions: actions) {
                    current.append(action)
                }
            }
        }
        if !current.isEmpty { sections.append(UIMenu(options: .displayInline, children: current)) }
        return UIMenu(children: sections)
    }

    private static func action(
        for entry: TimelineMessageContextMenuEntry,
        message: TimelineMessage,
        frame: CGRect,
        actions: TimelineActions
    ) -> UIAction? {
        func item(_ title: String, _ symbol: String, destructive: Bool = false, _ run: @escaping () -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: symbol), attributes: destructive ? .destructive : []) { _ in run() }
        }
        switch entry {
        case .reply: return item("Reply", "arrowshape.turn.up.left") { actions.contextAction(.reply(message)) }
        case .replyInThread:
            return item("Reply in Thread", "bubble.left.and.text.bubble.right") { actions.contextAction(.replyInThread(message)) }
        case .forward: return item("Forward\u{2026}", "arrowshape.turn.up.right") { actions.contextAction(.forward(message)) }
        case .selectText: return item(String(localized: "Select"), "text.cursor") { actions.contextAction(.selectText(message.body)) }
        case .copyMessage: return item("Copy Message", "doc.on.doc") { actions.contextAction(.copy(message.body)) }
        case .saveMedia: return item("Save as\u{2026}", "square.and.arrow.down") { actions.contextAction(.saveMedia(message)) }
        case .addReaction:
            return item("Add Reaction\u{2026}", "face.smiling") {
                actions.presentReactionPicker(message.eventID, frame, message.isOutgoing)
            }
        case .togglePin:
            let pinned = actions.isMessagePinned(message.eventID)
            return item(pinned ? "Unpin Message" : "Pin Message", pinned ? "pin.slash" : "pin") {
                actions.contextAction(.togglePin(message.eventID))
            }
        case .edit: return item("Edit Message", "pencil") { actions.contextAction(.edit(message)) }
        case .report:
            return item("Report Content\u{2026}", "exclamationmark.bubble", destructive: true) { actions.contextAction(.report(message)) }
        case .delete:
            return item("Delete Message", "trash", destructive: true) { actions.contextAction(.delete(message)) }
        case .separatorBeforeReport, .separatorBeforeDelete:
            return nil
        }
    }
}

/// A timeline row's cell, knowing which row it last showed.
final class TimelineRowCell: UITableViewCell {
    var rowID: String?

    /// None, wherever the row is: SwiftUI adds it to the row's height, and a
    /// row measured under the title bar would keep a gap that tall.
    override var safeAreaInsets: UIEdgeInsets { .zero }
}
