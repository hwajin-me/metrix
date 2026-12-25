// InAppBanner.swift
//
// A message arriving while Metrix is in front: shown in the app's own banner
// at the top of the window, in place of the system's, with the sender's
// picture, and opening the conversation when tapped or clicked.

import Observation
import RelayInterface
import UserNotifications
import RelayKit
import SwiftUI
#if os(iOS)
import Intents
import UIKit
#else
import AppKit
#endif

/// How a message arriving while Metrix is open is shown.
enum InAppNotificationStyle: String, CaseIterable, Identifiable {
    /// Metrix's own banner, inside the window.
    case banner
    /// The system's banner, as when Metrix is in the background.
    case system
    /// Nothing but the unread count.
    case off

    static let key = "notifications.inApp.style"
    static let soundKey = "notifications.inApp.sound"
    static let hapticKey = "notifications.inApp.haptic"
    static let standard = InAppNotificationStyle.banner

    var id: String { rawValue }

    var title: String {
        switch self {
        case .banner: String(localized: "Metrix Banner")
        case .system: String(localized: "System Banner")
        case .off: String(localized: "None")
        }
    }

    static var current: InAppNotificationStyle {
        UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? standard
    }

    static var vibrates: Bool {
        UserDefaults.standard.object(forKey: hapticKey) as? Bool ?? true
    }

    static var playsSound: Bool {
        UserDefaults.standard.object(forKey: soundKey) as? Bool ?? true
    }
}

/// How long Metrix's own banner stays.
enum InAppBannerDuration: String, CaseIterable, Identifiable {
    case brief, standard, long, untilDismissed

    static let key = "notifications.inApp.duration"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .brief: String(localized: "2 Seconds")
        case .standard: String(localized: "4 Seconds")
        case .long: String(localized: "10 Seconds")
        case .untilDismissed: String(localized: "Until Dismissed")
        }
    }

    /// Nil when it stays.
    var length: Duration? {
        switch self {
        case .brief: .seconds(2)
        case .standard: .seconds(4)
        case .long: .seconds(10)
        case .untilDismissed: nil
        }
    }

    static var current: InAppBannerDuration {
        UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .standard
    }
}

/// How much of a message Metrix's own banner shows.
enum InAppBannerSize: String, CaseIterable, Identifiable {
    case compact, standard, expanded

    static let key = "notifications.inApp.size"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .compact: String(localized: "Compact")
        case .standard: String(localized: "Standard")
        case .expanded: String(localized: "Expanded")
        }
    }
    var lines: Int { switch self { case .compact: 1; case .standard: 2; case .expanded: 5 } }
    var picture: CGFloat { self == .compact ? 30 : 40 }
}

enum BannerPlacement: String, CaseIterable {
    case automatic = "Automatic", leading = "Leading", center = "Center", trailing = "Trailing"

    static let key = "appearance.banner.placement"
    static let pictureKey = "appearance.banner.picture"
    static let timeKey = "appearance.banner.time"
    static let countKey = "appearance.banner.count"

    var alignment: Alignment {
        switch self {
        case .leading: .topLeading
        case .center: .top
        case .trailing: .topTrailing
        case .automatic:
            #if os(macOS)
            .topTrailing
            #else
            .top
            #endif
        }
    }
}

/// One banner's content, as the notification preview setting allows.
struct InAppMessage: Identifiable, Equatable {
    var id = UUID()
    let roomId: String
    var title: String
    var body: String
    /// For the picture: whose, and where it is.
    var pictureName: String
    var pictureURL: String?
    var pictureID: String?
    var pictureSymbol = "person.fill"
    var receivedPhoto: NotificationPhoto?
    var isMention: Bool
    var playsSound = true
    var isDirect = false
    var owner: String?
    /// Whose sound it plays.
    var senderId: String?
    var focusRevision: String?
    var eventId: String?
    var receivedAt: Date = .now
    var isContentRedacted = false
    /// The room's count leaves a thread's messages out.
    var isInThread = false
    /// Not decrypted yet, it is in no count either: what the system's
    /// notification is called, so that the message can take its place.
    var placeholderID: String?

    static func destination(room: String, event: String?) -> MatrixURI? {
        guard room.hasPrefix("!"), let event, event.hasPrefix("$"), event.count > 1,
              !event.contains(where: { $0.isWhitespace }) else { return nil }
        return .event(roomId: room, eventId: event, via: [])
    }
    /// Messages from the same conversation folded into this banner.
    var count = 1
    /// Not a real message: the settings' preview opens nothing.
    var isSample = false
    var isDigest = false

    /// Never recover information a stricter setting already removed.
    func limited(to preview: NotificationPreview) -> Self {
        guard preview != .nameAndMessage, !isDigest || preview == .nothing else { return self }
        var copy = self
        copy.body = "New message"
        copy.receivedPhoto = nil
        copy.isContentRedacted = true
        if preview == .nothing {
            copy.title = "Metrix"
            copy.pictureName = "Metrix"
            copy.pictureURL = nil
            copy.pictureID = nil
            copy.pictureSymbol = "app-icon"
        }
        return copy
    }

    func belongsToSameConversation(as other: Self) -> Bool {
        !isSample && !other.isSample && owner == other.owner && roomId == other.roomId
    }

    /// Never promote an ordinary message to a mention by copying just the flag.
    func merging(_ incoming: Self) -> Self {
        var result = isMention && !incoming.isMention ? self : incoming
        result.id = id
        result.count = count + incoming.count
        result.isInThread = isInThread || incoming.isInThread
        return result
    }
}

/// The banners waiting to be shown, one at a time.
@MainActor
@Observable
final class InAppBanners {
    static let shared = InAppBanners()

    private(set) var current: InAppMessage?
    /// The window whose host shows the banners: the last one in front.
    private(set) var activeHost: UUID?
    /// Behind the app lock, or a Mac's locked screen: nothing shows or is read aloud.
    var isCovered = false {
        didSet { if isCovered, !oldValue { handToSystem() } }
    }
    private struct Host {
        let open: (InAppMessage) -> Void
        let spaces: (String) -> [String]
        var eligible: (InAppMessage) -> Bool
        /// Read meanwhile, here or on another device.
        let isRead: (InAppMessage) -> Bool
        var isActive: Bool
    }
    @ObservationIgnored private let post: (UNNotificationRequest) -> Void

    #if os(macOS)
    init(attendance: ScreenAttendance = .shared,
         post: @escaping (UNNotificationRequest) -> Void = { UNUserNotificationCenter.current().add($0) }) {
        self.post = post
        isCovered = !attendance.isAttended
        NotificationCenter.default.addObserver(
            forName: ScreenAttendance.didChange, object: attendance, queue: nil
        ) { [weak self, weak attendance] _ in
            MainActor.assumeIsolated { self?.isCovered = attendance?.isAttended == false }
        }
    }
    #else
    init(post: @escaping (UNNotificationRequest) -> Void = { UNUserNotificationCenter.current().add($0) }) {
        self.post = post
    }
    #endif

    @ObservationIgnored private var hosts: [UUID: Host] = [:]
    @ObservationIgnored private var queue: [InAppMessage] = []
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var isHeld = false
    /// The pointer or a finger was on the one that shows: somebody saw it.
    @ObservationIgnored private var isSeen = false
    @ObservationIgnored private var lastAnnouncement = Date.distantPast
    func eligible(_ message: InAppMessage) -> Bool {
        guard let activeHost, let host = hosts[activeHost] else { return false }
        return host.eligible(message)
    }

    private func allowsFocus(_ message: InAppMessage) -> Bool {
        FocusAudience.allows(in: NotificationIcon.defaults, owner: message.owner,
                             sender: message.senderId, room: message.roomId, checkedRevision: message.focusRevision)
            && MessageAlert.Filter.current(in: NotificationIcon.defaults)
                .allows(.init(direct: message.isDirect, mention: message.isMention))
    }

    func purgeIneligible() {
        queue.removeAll { !$0.isSample && (!eligible($0) || !allowsFocus($0)) }
        if let current, !current.isSample, !eligible(current) || !allowsFocus(current) { dismiss() }
    }

    /// Shows the message in the app's banner if that is the chosen style and
    /// Metrix is in front.
    /// - Returns: Whether it was shown here, so the system's is not posted.
    func present(_ event: RoomNotificationEvent, preview: NotificationPreview, isAppActive: Bool, owner: String? = nil) -> Bool {
        // Somewhere to show it, in front and not locked; else the system's.
        guard event.notificationMode != .mute,
              event.notificationMode != .mentionsAndKeywordsOnly || event.isMention else { return true }
        guard isAppActive, !isCovered, hasVisibleHost else { return false }
        switch InAppNotificationStyle.current {
        case .system: return false
        case .off: return true
        case .banner: break
        }
        let banner = preview.banner(
            roomName: event.roomName, author: event.messageAuthor,
            message: event.messageBody, isDirect: event.isDirect)
        let showsWho = preview != .nothing
        let icon = NotificationIcon.stored(in: NotificationIcon.defaults)
        let spaceURL = icon == .space ? NotificationIcon.defaults?.dictionary(forKey: NotificationIcon.spacePicturesKey)?[event.roomId] as? String : nil
        let picture = icon.bannerPicture(
            roomID: event.roomId, senderName: event.messageAuthor ?? event.roomName,
            roomName: event.roomName, senderURL: event.senderAvatarURL, roomURL: event.roomAvatarURL,
            photoURL: nil, isDirect: event.isDirect, spaceURL: spaceURL)
        enqueue(InAppMessage(
            roomId: event.roomId,
            title: banner.title,
            body: banner.body,
            pictureName: showsWho ? picture.name : "Metrix",
            pictureURL: showsWho ? picture.url : nil,
            pictureID: showsWho ? picture.id : nil,
            pictureSymbol: showsWho ? picture.symbol : "app-icon",
            receivedPhoto: preview == .nameAndMessage && icon == .photo ? event.photo : nil,
            isMention: event.isMention, playsSound: event.playsSound, isDirect: event.isDirect, owner: owner,
            senderId: event.senderId, focusRevision: NotificationIcon.defaults?.string(forKey: FocusAudience.revisionKey),
            eventId: event.messageEventId,
            receivedAt: .now,
            isContentRedacted: preview != .nameAndMessage,
            isInThread: event.isInThread, placeholderID: event.replacementID))
        return true
    }

    /// The extension already applied privacy, sounds, grouping and Focus.
    func presentRemote(_ content: UNNotificationContent, owner: String, room: String,
                       kind: MessageAlert, playsSound: Bool, identifier: String) -> Bool {
        guard canShowInApp else { return false }
        switch InAppNotificationStyle.current {
        case .off: return true
        case .system: return false
        case .banner: break
        }
        let icon = NotificationIcon.stored(in: NotificationIcon.defaults)
        let limitRaw = content.userInfo[NotificationPreview.limitKey] as? String
        let hidden = limitRaw == NotificationPreview.nothing.rawValue
        let isRedacted = limitRaw != nil && limitRaw != NotificationPreview.nameAndMessage.rawValue
        let spaceURL = icon == .space && !hidden ? NotificationIcon.defaults?.dictionary(forKey: NotificationIcon.spacePicturesKey)?[room] as? String : nil
        enqueue(InAppMessage(roomId: room, title: content.title, body: content.body,
                             pictureName: content.title, pictureURL: spaceURL, pictureID: hidden ? nil : room,
                             pictureSymbol: hidden || icon == .appIcon ? "app-icon" : "person.fill",
                             isMention: kind == .mention, playsSound: playsSound,
                             isDirect: kind == .direct, owner: owner,
                             senderId: content.userInfo["metrixSender"] as? String,
                             focusRevision: content.userInfo[FocusAudience.matchedKey] as? String,
                             eventId: content.userInfo["event_id"] as? String,
                             receivedAt: .now,
                             isContentRedacted: isRedacted,
                             isInThread: content.userInfo["metrixThread"] as? Bool == true,
                             placeholderID: DeliveredNotifications.placeholder(identifier)))
        return true
    }

    /// A catch-up count belongs to no single conversation. Do not show
    /// a random sender or replace an interactive message already on screen.
    func presentDigest(body: String) -> Bool {
        guard canShowInApp else { return false }
        switch InAppNotificationStyle.current {
        case .off: return true
        case .system: return false
        case .banner: break
        }
        guard current == nil || current?.isDigest == true else { return false }
        let digest = InAppMessage(roomId: "", title: "Metrix", body: body, pictureName: "Metrix",
                                  pictureSymbol: "app-icon", isMention: false, playsSound: false, isDigest: true)
        current = digest
        announce(digest)
        restartTimer()
        return true
    }

    /// What a banner looks like, from the settings.
    static func sample(preview: NotificationPreview) -> InAppMessage {
        let banner = preview.banner(
            roomName: String(localized: "Alex"), author: String(localized: "Alex"),
            message: String(localized: "Are we still on for lunch tomorrow?"), isDirect: true)
        var message = InAppMessage(
            roomId: "", title: banner.title, body: banner.body,
            pictureName: preview == .nothing ? "Metrix" : String(localized: "Alex"),
            pictureURL: nil, pictureID: nil, isMention: false)
        message.isSample = true
        let choice = NotificationIcon.stored(in: NotificationIcon.defaults)
        message.pictureSymbol = preview == .nothing || choice == .appIcon ? "app-icon" :
            (choice == .space ? "person.2.fill" : choice == .photo && preview == .nameAndMessage ? "photo.fill" : "person.fill")
        return message
    }

    private func permitted(_ message: InAppMessage, preview: NotificationPreview) -> InAppMessage? {
        var safe = message.limited(to: preview)
        #if os(iOS)
        if !message.isSample, let owner = message.owner, let activeHost, let host = hosts[activeHost] {
            let push = PushRegistration.shared
            let sender = message.senderId ?? ""
            let rule = push.presentation(owner: owner, room: message.roomId, sender: sender,
                                         bridges: push.cachedBridges(owner: owner, sender: sender),
                                         spaces: host.spaces(message.roomId))
            guard rule.alert != .blocked else { return nil }
            if rule.alert == .silent { safe.playsSound = false }
            if rule.generic { safe = safe.limited(to: .nothing) }
        }
        #endif
        return safe
    }

    func updatePresentation(style: InAppNotificationStyle, preview: NotificationPreview) {
        guard style == .banner else {
            timer?.cancel()
            current = nil
            queue.removeAll()
            isHeld = false
            return
        }
        current = current.flatMap { permitted($0, preview: preview) }
        queue = queue.compactMap { permitted($0, preview: preview) }
    }

    func durationChanged() {
        if current != nil && !isHeld { restartTimer() }
    }

    func enqueue(_ incoming: InAppMessage) {
        guard let message = permitted(incoming, preview: .current) else { return }
        guard message.isSample || allowsFocus(message) else { return }
        // A conversation already showing, or waiting: its newest message, counted.
        if let current, current.belongsToSameConversation(as: message) {
            let next = current.merging(message)
            self.current = next
            isSeen = false
            if message.isMention || MessageBursts.window == 0 { playSound(message) }
            announce(next)
            // A stream in one room must not starve another waiting room.
            if queue.isEmpty || message.isMention { restartTimer() }
            return
        }
        if let index = queue.firstIndex(where: { $0.belongsToSameConversation(as: message) }) {
            let next = queue[index].merging(message)
            queue.remove(at: index)
            if next.isMention { queue.insert(next, at: 0) } else { queue.insert(next, at: index) }
            return
        }
        // A busy account: the oldest waiting give way.
        if queue.count >= 3 {
            if let index = queue.firstIndex(where: { !$0.isMention }) { queue.remove(at: index) }
            else if !message.isMention { return }
            else { queue.removeFirst() }
        }
        if message.isMention { queue.insert(message, at: 0) } else { queue.append(message) }
        if current == nil { showNext() } else if InAppBannerDuration.current.length == nil, !isHeld { restartTimer() }
    }

    private func showNext() {
        updatePresentation(style: .current, preview: .current)
        isHeld = false
        isSeen = false
        queue.removeAll { !$0.isSample && (!eligible($0) || !allowsFocus($0)) }
        guard !queue.isEmpty else {
            withAnimation(.smooth) { current = nil }
            return
        }
        let next = queue.removeFirst()
        withAnimation(.spring(duration: 0.35, bounce: 0.2)) { current = next }
        playSound(next)
        announce(next)
        restartTimer()
    }

    private func restartTimer() {
        timer?.cancel()
        guard var duration = InAppBannerDuration.current.length else {
            // It stays; one that waits behind it still gets its turn.
            guard !queue.isEmpty else { return }
            return timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self, !self.isHeld else { return }
                self.showNext()
            }
        }
        if current?.isMention == true { duration = max(duration, .seconds(10)) }
        timer = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, !self.isHeld else { return }
            self.showNext()
        }
    }

    /// Kept while the pointer rests on it, or a finger holds it.
    func hold(_ held: Bool) {
        isHeld = held
        if held { isSeen = true }
        if !held { restartTimer() }
    }

    func dismiss() {
        timer?.cancel()
        showNext()
    }

    func tap() {
        guard let current else { return }
        timer?.cancel()
        queue.removeAll { $0.belongsToSameConversation(as: current) }
        if !current.isSample, !current.isDigest, eligible(current), allowsFocus(current), let activeHost, let host = hosts[activeHost] { host.open(current) }
        showNext()
    }

    // MARK: - Hosts

    func register(_ id: UUID, open: @escaping (String) -> Void, spaces: @escaping (String) -> [String] = { _ in [] },
                  eventOpen: ((MatrixURI) -> Void)? = nil,
                  isRead: @escaping (InAppMessage) -> Bool = { _ in false },
                  eligible: @escaping (InAppMessage) -> Bool) {
        hosts[id] = Host(open: { message in
            if let eventOpen, let uri = InAppMessage.destination(room: message.roomId, event: message.eventId) {
                eventOpen(uri)
            } else {
                open(message.roomId)
            }
        }, spaces: spaces, eligible: eligible, isRead: isRead, isActive: hosts[id]?.isActive ?? false)
        if activeHost == id { purgeIneligible() }
    }

    func unregister(_ id: UUID) {
        setActive(id, false)
        hosts[id] = nil
    }

    /// A window came to the front, or left it: the banners show in the one
    /// last brought forward that still is.
    func setActive(_ id: UUID, _ isActive: Bool) {
        guard hosts[id] != nil else { return }
        hosts[id]?.isActive = isActive
        if isActive {
            if activeHost != id { activeHost = id; purgeIneligible() }
        } else if activeHost == id {
            pickHost()
        }
    }

    private func pickHost() {
        let next = hosts.first { $0.value.isActive }?.key
        // Validate the handoff with the outgoing host before releasing it.
        if next == nil { handToSystem() }
        activeHost = next
        if next != nil { purgeIneligible() }
    }

    /// Whether a banner can be seen now: in front, not locked, and a
    /// conversation window there to show it.
    var canShowInApp: Bool { !isCovered && hasVisibleHost }

    private var hasVisibleHost: Bool {
        guard let activeHost, hosts[activeHost]?.isActive == true else { return false }
        #if os(macOS)
        // Settings or a menu in front: no conversation window to show it in.
        // When unsure, the system's banner shows it: never neither.
        guard let key = NSApp.keyWindow,
              key === MainWindow.window || key.identifier?.rawValue.hasPrefix("main") == true else { return false }
        #endif
        return true
    }

    /// Nowhere left to show them: they become the system's notifications, so
    /// none is lost. The one that shows too, unless somebody was on it: it may
    /// have shown to an empty room. Heard once, it only waits in the list.
    private func handToSystem() {
        let shown = isSeen ? nil : current
        let isRead = activeHost.flatMap { hosts[$0]?.isRead } ?? { _ in false }
        let waiting = InAppNotificationStyle.current == .off ? [] :
            ([shown].compactMap(\.self) + queue).filter { !$0.isSample && eligible($0) && allowsFocus($0)
                && ($0.isInThread || $0.placeholderID != nil || !isRead($0)) }
        queue.removeAll()
        timer?.cancel()
        current = nil
        for pending in waiting {
            guard let message = permitted(pending, preview: .current) else { continue }
            let content = UNMutableNotificationContent()
            content.title = message.title
            content.body = message.body
            content.sound = message.playsSound && InAppNotificationStyle.playsSound && pending.id != shown?.id
                ? AlertStore.shared.choices.sound(room: message.roomId, sender: message.senderId) : nil
            content.threadIdentifier = message.roomId
            content.userInfo = ["roomId": message.roomId, "userId": message.owner ?? "",
                                NotificationPreview.limitKey: NotificationPreview.current.rawValue]
            content.userInfo["event_id"] = message.eventId
            content.userInfo["metrixSender"] = message.senderId
            content.userInfo[NotificationPreview.handedOverKey] = true
            if message.isInThread { content.userInfo["metrixThread"] = true }
            // Checked against the text, which nobody after this sees whole.
            content.userInfo[FocusAudience.matchedKey] = message.focusRevision
            MessageAlert(direct: message.isDirect, mention: message.isMention)
                .apply(to: content, filter: .current(in: NotificationIcon.defaults))
            content.categoryIdentifier = "ROOM_MESSAGE"
            if pending.id == shown?.id { content.interruptionLevel = .passive }
            post(UNNotificationRequest(
                identifier: message.placeholderID ?? "room-\(message.roomId)-\(Date.now.timeIntervalSince1970)",
                content: content, trigger: nil))
        }
    }

    /// Signed out, or the account changed: nothing of the last one shows.
    func clear() {
        MessageBursts.shared.clear()
        timer?.cancel()
        isHeld = false
        queue.removeAll()
        current = nil
    }

    private func playSound(_ message: InAppMessage) {
        guard message.playsSound else { return }
        #if os(iOS)
        let center = INFocusStatusCenter.default
        if center.authorizationStatus == .authorized, center.focusStatus.isFocused == true {
            guard message.isMention,
                  UserDefaults(suiteName: AppGroup.identifier)?.bool(forKey: MentionNotificationPolicy.focusKey) == true else { return }
        }
        #endif
        let choice = AlertStore.shared.choices.resolved(room: message.roomId, sender: message.senderId)
        if InAppNotificationStyle.playsSound { AlertPlayer.play(choice.tone) }
        if InAppNotificationStyle.vibrates { AlertPlayer.vibrate(choice.haptic) }
    }

    private func announce(_ message: InAppMessage) {
        guard Date.now.timeIntervalSince(lastAnnouncement) >= 2 else { return }
        lastAnnouncement = .now
        let text = "\(message.title): \(message.body)"
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: text)
        #else
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        #endif
    }
}

/// The banner itself: a glass card at the top of the window.
struct InAppBannerView: View {
    @Environment(\.matrixService) private var service
    @State private var photoImage: (id: UUID, value: PlatformImage)?
    let message: InAppMessage
    let onTap: () -> Void
    let onDismiss: () -> Void
    let onHold: (Bool) -> Void
    var onDetailChanged: ((Bool) -> Void)? = nil

    @AppStorage(BannerPlacement.pictureKey) private var showPicture = true
    @AppStorage(BannerPlacement.timeKey) private var showTime = true
    @AppStorage(BannerPlacement.countKey) private var showCount = true
    @State private var showingDetail = false
    @State private var showReplyField = false
    @State private var replyText = ""
    @State private var isSendingReply = false
    @State private var copiedFeedback = false
    @State private var replyError: String?
    @FocusState private var replyFocused: Bool
    @AppStorage("notifications.inApp.expand") private var canExpand = true
    @AppStorage("notifications.inApp.space") private var showSpace = true
    @State private var drag: CGFloat = 0

    private var isAppLockEnabled: Bool {
        #if os(iOS)
        UserDefaults.standard.bool(forKey: AppLock.key)
        #else
        false
        #endif
    }

    private var canCopy: Bool {
        !message.isContentRedacted && !message.isDigest && !message.body.isEmpty
    }

    private var canReply: Bool {
        !message.isSample && !message.isDigest && !isAppLockEnabled && !message.roomId.isEmpty
    }

    private var canMarkRead: Bool {
        !message.isSample && !message.isDigest && !message.roomId.isEmpty
    }

    private var previewText: some View {
        Text(message.body)
            .font(.subheadline)
            .foregroundStyle(showingDetail ? .primary : .secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var bannerSpace: RoomSummary? {
        guard showSpace, message.pictureID != nil, message.pictureSymbol != "app-icon",
              message.owner == service.userId(), !message.isSample,
              let ids = service.rooms.first(where: { $0.id == message.roomId })?.parentSpaceIds else { return nil }
        return service.spaces.first { ids.contains($0.id) }
    }
    @AppStorage(InAppBannerSize.key) private var size = InAppBannerSize.standard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func setShowingDetail(_ shown: Bool) {
        guard showingDetail != shown else { return }
        withAnimation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.12)) {
            showingDetail = shown
            if !shown {
                showReplyField = false
                replyError = nil
            }
        }
        onHold(shown)
        onDetailChanged?(shown)
    }

    private func copyMessage() {
        PlatformActions.copy(message.body)
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
            copiedFeedback = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                copiedFeedback = false
            }
        }
    }

    private func markRoomRead() {
        let roomId = message.roomId
        let owner = message.owner
        let sendPublic = ConversationPreferences.publicReceipts(account: owner, room: roomId)
        Task { @MainActor in
            let ok = await service.markAsReadSuccessfully(roomId: roomId, sendPublicReceipt: sendPublic)
            if ok {
                DeliveredNotifications.remove(forRoom: roomId)
            }
            setShowingDetail(false)
            onDismiss()
        }
    }

    private func sendQuickReply() {
        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSendingReply, canReply else { return }
        isSendingReply = true
        replyError = nil
        let roomId = message.roomId
        let expectedOwner = message.owner
        Task { @MainActor in
            defer { isSendingReply = false }
            guard let matrixService = service as? MatrixService else {
                replyError = String(localized: "Quick reply unavailable.")
                return
            }
            let result = await matrixService.sendTextNow(roomId: roomId, text: trimmed, expectedOwner: expectedOwner)
            switch result {
            case .sent, .queued:
                replyText = ""
                showReplyField = false
                #if os(iOS)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                #endif
                setShowingDetail(false)
                onDismiss()
            case .failed(let reason):
                replyError = reason
            }
        }
    }

    @ViewBuilder
    private var avatarContent: some View {
        if message.pictureSymbol == "app-icon" {
            AppIconPreview(choice: .current, size: size.picture)
        } else if let image = photoImage, image.id == message.id, message.receivedPhoto != nil {
            AvatarPhoto(image: image.value, size: size.picture).clipShape(Circle())
        } else if message.pictureURL == nil, !message.isSample, let room = message.pictureID,
                  let summary = service.rooms.first(where: { $0.id == room }) {
            ContactAvatarView(room: summary, size: size.picture)
        } else {
            AvatarView(name: message.pictureName, mxcURL: message.pictureURL, size: size.picture,
                       colorID: message.pictureID, symbol: message.pictureSymbol)
        }
    }

    @ViewBuilder
    private var detailActions: some View {
        VStack(spacing: 10) {
            if showReplyField && canReply {
                HStack(spacing: 8) {
                    TextField("Reply…", text: $replyText)
                        .textFieldStyle(.roundedBorder)
                        .focused($replyFocused)
                        .submitLabel(.send)
                        .onSubmit(sendQuickReply)
                        .disabled(isSendingReply)
                    Button {
                        sendQuickReply()
                    } label: {
                        if isSendingReply {
                            ProgressView().controlSize(.small)
                                .frame(width: 30, height: 30)
                        } else {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title2)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.secondary : Color.accentColor)
                    .disabled(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSendingReply)
                    .accessibilityLabel("Send Reply")
                }
                if let replyError {
                    Text(replyError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if canCopy {
                        Button(copiedFeedback ? "Copied" : "Copy",
                               systemImage: copiedFeedback ? "checkmark" : "doc.on.doc",
                               action: copyMessage)
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                    }
                    if canReply {
                        Button("Reply", systemImage: "arrowshape.turn.up.left") {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                                showReplyField.toggle()
                            }
                            if showReplyField { replyFocused = true }
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }
                    if canMarkRead {
                        Button("Mark Read", systemImage: "checkmark.message", action: markRoomRead)
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                    }
                    if !message.isSample && !message.isDigest {
                        Button("Open", systemImage: "bubble.left.and.bubble.right") {
                            setShowingDetail(false)
                            onTap()
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }
                    Button("Close", systemImage: "xmark") {
                        setShowingDetail(false)
                        onDismiss()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.small)
                    .accessibilityLabel("Dismiss")
                }
            }
        }
        .padding(.top, 4)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: showingDetail ? 10 : 0) {
            HStack(alignment: showingDetail ? .top : .center, spacing: UIArea.banners.gap(12)) {
                if showPicture {
                    avatarContent
                        .task(id: message.receivedPhoto == nil ? nil : message.id) {
                            photoImage = nil
                            guard let photo = message.receivedPhoto, let owner = message.owner, owner == service.userId() else { return }
                            let info = TimelineMessage.MediaInfo(mxcURL: photo.url, mediaSourceJSON: photo.sourceJSON, filename: "photo", size: photo.size)
                            guard let image = await info.previewImage(using: service, pixels: 160, allowOriginal: true),
                                  !Task.isCancelled, service.userId() == owner else { return }
                            photoImage = (message.id, image)
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if message.isMention {
                                Image(systemName: "at.circle.fill")
                                    .font(.system(size: UIArea.banners.size(15)))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .tint)
                                    .offset(x: 3, y: 3)
                            }
                        }
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: UIArea.banners.gap(6)) {
                        Text(message.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(showingDetail ? nil : 1)
                        Spacer(minLength: 4)
                        if showCount && message.count > 1 {
                            Text("+\(message.count - 1)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .padding(.horizontal, UIArea.banners.gap(6))
                                .padding(.vertical, 1)
                                .background(.tint.opacity(0.2), in: .capsule)
                        }
                        if showTime {
                            if showingDetail {
                                Text(message.receivedAt, format: .dateTime.hour().minute())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            } else {
                                Text("now")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let space = bannerSpace {
                        HStack(spacing: 4) {
                            SpaceAvatar(space: space, size: 14)
                            Text(space.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    if message.isMention {
                        Label("Mentioned you", systemImage: "at")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    if showingDetail && canExpand {
                        ScrollView {
                            previewText
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 240)
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        previewText.lineLimit(size.lines)
                    }
                }
            }
            if showingDetail && canExpand {
                if let image = photoImage, image.id == message.id, message.receivedPhoto != nil {
                    AvatarPhoto(image: image.value, size: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                detailActions
            }
        }
        .padding(.horizontal, UIArea.banners.gap(14))
        .padding(.vertical, UIArea.banners.gap(showingDetail ? 12 : 10))
        #if os(iOS)
        .frame(minHeight: 54)
        #endif
        .frame(maxWidth: 520, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: Radius.scaled(22)))
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Radius.scaled(22)))
        .shadow(color: .black.opacity(showingDetail ? 0.22 : 0.12), radius: showingDetail ? 20 : 12, y: showingDetail ? 8 : 4)
        .contentShape(.rect(cornerRadius: Radius.scaled(22)))
        .offset(y: min(drag, 8))
        .opacity(drag < 0 ? max(0.3, 1 + drag / 120) : 1)
        .onChange(of: message.id) {
            showingDetail = false
            showReplyField = false
            replyText = ""
            copiedFeedback = false
            replyError = nil
            onDetailChanged?(false)
        }
        .onTapGesture {
            if !showingDetail { onTap() }
        }
        .onLongPressGesture(minimumDuration: 0.35, pressing: { pressing in
            if canExpand && !showingDetail { onHold(pressing) }
        }) {
            guard canExpand else { return }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            #endif
            setShowingDetail(!showingDetail)
        }
        .accessibilityAction(named: "Show Details") { if canExpand { setShowingDetail(true) } }
        .accessibilityAction(named: "Copy Message") { if canCopy { copyMessage() } }
        .simultaneousGesture(
            DragGesture(minimumDistance: 16)
                .onChanged { value in
                    guard !showReplyField else { return }
                    onHold(true)
                    drag = value.translation.height
                }
                .onEnded { value in
                    guard !showReplyField else { return }
                    if value.translation.height < -30 || value.predictedEndTranslation.height < -60 {
                        setShowingDetail(false)
                        onDismiss()
                    } else if !showingDetail {
                        onHold(false)
                    }
                    withAnimation(.smooth) { drag = 0 }
                }
        )
        #if os(macOS)
        .onHover { if !showingDetail { onHold($0) } }
        #endif
        .accessibilityElement(children: showingDetail ? .contain : .combine)
        .accessibilityAddTraits(showingDetail ? [] : .isButton)
        .accessibilityHint(message.isSample || message.isDigest ? "" : (canExpand ? String(localized: "Opens the conversation. Press and hold for details and actions.") : String(localized: "Opens the conversation")))
        .accessibilityAction(named: "Dismiss") {
            setShowingDetail(false)
            onDismiss()
        }
        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
    }
}

extension View {
    /// Shows in-app message banners over this window's content.
    func inAppBanners(open: @escaping (String) -> Void) -> some View {
        modifier(InAppBannerHost(open: open))
    }
}

private struct InAppBannerHost: ViewModifier {
    let open: (String) -> Void
    private var banners = InAppBanners.shared
    @State private var id = UUID()
    @State private var detailOpen = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.matrixService) private var service
    #if os(iOS)
    @Environment(ConversationFocus.self) private var focus
    private var openRoom: String? { focus.roomId }
    #else
    @AppStorage("selectedRoomId") private var openRoom: String?
    #endif
    @AppStorage(BannerPlacement.key) private var placement = BannerPlacement.automatic
    @AppStorage(InAppNotificationStyle.key) private var style = InAppNotificationStyle.standard
    @AppStorage(NotificationPreview.key) private var preview = NotificationPreview.standard
    @AppStorage(InAppBannerDuration.key) private var duration = InAppBannerDuration.standard

    init(open: @escaping (String) -> Void) { self.open = open }

    private func updateEligibility() {
        let service = service
        let openRoom = openRoom
        banners.register(id, open: open, spaces: { room in
            Array(service.rooms.first { $0.id == room }?.parentSpaceIds ?? [])
        }, eventOpen: { service.pendingDeepLink = $0 }, isRead: { message in
            service.rooms.first { $0.id == message.roomId }
                .map { DeliveredNotifications.isRead($0, sent: message.receivedAt) } ?? false
        }) { message in
            guard message.owner == nil || message.owner == service.userId(), message.roomId != openRoom,
                  let room = service.rooms.first(where: { $0.id == message.roomId }) else { return false }
            return !room.isMuted && (room.notificationMode != .mentionsAndKeywordsOnly || message.isMention)
        }
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if style == .banner, banners.activeHost == id, banners.current != nil, detailOpen {
                    Color.black.opacity(0.22)
                        .ignoresSafeArea()
                        .onTapGesture {
                            detailOpen = false
                            banners.hold(false)
                            banners.dismiss()
                        }
                        .transition(.opacity)
                }
            }
            .overlay(alignment: placement.alignment) {
                if style == .banner, banners.activeHost == id, let message = banners.current {
                    InAppBannerView(
                        message: message.limited(to: preview),
                        onTap: {
                            detailOpen = false
                            banners.tap()
                        },
                        onDismiss: {
                            // Marking read or replying ends later: the next
                            // banner, showing by then, is not theirs to close.
                            guard banners.current?.id == message.id else { return }
                            detailOpen = false
                            banners.dismiss()
                        },
                        onHold: { banners.hold($0) },
                        onDetailChanged: { detailOpen = $0 }
                    )
                    .id(message.id)
                    #if os(iOS)
                    // Match the navigation bar footprint and cover the
                    // title and controls while the banner is visible.
                    .frame(minHeight: 54)
                    .padding(.horizontal, 12)
                    .padding(.top, 2)
                    #else
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    #endif
                }
            }
            .onChange(of: banners.current?.id) { _, newValue in
                if newValue == nil { detailOpen = false }
            }
            .onAppear {
                updateEligibility()
                banners.setActive(id, scenePhase == .active)
            }
            #if os(iOS)
            .onChange(of: PushRegistration.shared.policyRevision) {
                banners.updatePresentation(style: style, preview: preview)
                if banners.current == nil { banners.dismiss() }
            }
            #endif
            .onChange(of: style) { banners.updatePresentation(style: style, preview: preview) }
            .onChange(of: preview) { banners.updatePresentation(style: style, preview: preview) }
            .onChange(of: duration) { banners.durationChanged() }
            .onChange(of: openRoom) { updateEligibility() }
            .onChange(of: ObjectIdentifier(service)) { updateEligibility() }
            .onDisappear { banners.unregister(id) }
            .onChange(of: scenePhase, initial: true) { _, phase in
                banners.setActive(id, phase == .active)
            }
    }
}
