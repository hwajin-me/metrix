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

    func presentation(focusSilencesApp: Bool) -> Self {
        self == .banner && focusSilencesApp ? .system : self
    }

    static var presentation: Self {
        current.presentation(focusSilencesApp: AppleFocusStatus.silencesApp)
    }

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

extension UNNotificationContent {
    nonisolated var notificationDestinationID: String? {
        userInfo["metrixReactionTarget"] as? String ?? userInfo["event_id"] as? String
    }

    nonisolated var quickReplyTarget: MatrixService.QuickReplyTarget {
        guard userInfo["metrixNoReply"] == nil, userInfo["metrixReactionTarget"] == nil else { return .unavailable }
        return .init(isInThread: userInfo["metrixThread"] as? Bool == true,
                     threadRoot: userInfo["metrixThreadRoot"] as? String)
    }
}

/// One banner's content, as the notification preview setting allows.
struct InAppMessage: Identifiable, Equatable {
    let id = UUID()
    let roomId: String
    var title: String
    var body: String
    /// For the picture: whose, and where it is.
    var pictureName: String
    var pictureURL: String?
    var pictureID: String?
    var pictureSymbol = "person.fill"
    var receivedPhoto: NotificationPhoto?
    /// A system-managed thumbnail produced by the notification extension.
    var receivedAttachment: URL?
    var hasPreviewImage: Bool { receivedPhoto != nil || receivedAttachment != nil }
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
    var threadRoot: String?
    var reactionTarget: String?
    // A folded thread is outside the room's unread count even when the
    // displayed message (and hence the reply destination) is in the room.
    var includesThread = false
    var replyUnavailable = false
    var replyTarget: MatrixService.QuickReplyTarget {
        guard placeholderID == nil, reactionTarget == nil, !replyUnavailable else { return .unavailable }
        return .init(isInThread: isInThread, threadRoot: threadRoot)
    }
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
    func limited(to preview: NotificationPreview, mediaEnabled: Bool = true, locked: Bool = false) -> Self {
        var copy = self
        if !preview.permitsMedia(enabled: mediaEnabled, locked: locked, gatewayAllows: !isContentRedacted) {
            copy.receivedPhoto = nil
            copy.receivedAttachment = nil
        }
        guard preview != .nameAndMessage, !isDigest || preview == .nothing else { return copy }
        copy.body = "New message"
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
        // Keep the selected event's UUID. Photo tasks and delayed actions
        // belong to that event, even when a sync event has no Matrix ID.
        result.count = count + incoming.count
        result.includesThread = includesThread || isInThread || incoming.includesThread || incoming.isInThread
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
    func present(_ event: RoomNotificationEvent, names: NotificationNames, preview: NotificationPreview, isAppActive: Bool, owner: String? = nil) -> Bool {
        // Somewhere to show it, in front and not locked; else the system's.
        guard event.notificationMode != .mute,
              event.notificationMode != .mentionsAndKeywordsOnly || event.isMention else { return true }
        guard isAppActive, !isCovered, hasVisibleHost else { return false }
        switch InAppNotificationStyle.presentation {
        case .system: return false
        case .off: return true
        case .banner: break
        }
        let banner = preview.banner(names: names, message: event.messageBody)
        let showsWho = preview != .nothing
        let icon = AlertStore.shared.choices.icon(room: event.roomId, defaults: NotificationIcon.defaults)
        let spaceURL = icon == .space ? NotificationIcon.defaults?.dictionary(forKey: NotificationIcon.spacePicturesKey)?[event.roomId] as? String : nil
        let picture = icon.bannerPicture(
            roomID: event.roomId, senderName: names.sender,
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
            eventId: event.messageEventId ?? event.bridgeEventID,
            receivedAt: .now,
            isContentRedacted: preview != .nameAndMessage,
            isInThread: event.isInThread, threadRoot: event.threadRoot,
            reactionTarget: event.reactionTarget, placeholderID: event.replacementID))
        return true
    }

    /// The extension already applied privacy, sounds, grouping and Focus.
    func presentRemote(_ content: UNNotificationContent, owner: String, room: String, summary: RoomSummary?,
                       kind: MessageAlert, playsSound: Bool, identifier: String) -> Bool {
        guard canShowInApp else { return false }
        switch InAppNotificationStyle.presentation {
        case .off: return true
        case .system: return false
        case .banner: break
        }
        let icon = AlertStore.shared.choices.icon(room: room, defaults: NotificationIcon.defaults)
        let limitRaw = content.userInfo[NotificationPreview.limitKey] as? String
        let hidden = limitRaw == NotificationPreview.nothing.rawValue
        let isRedacted = limitRaw != nil && limitRaw != NotificationPreview.nameAndMessage.rawValue
        let spaceURL = icon == .space && !hidden ? NotificationIcon.defaults?.dictionary(forKey: NotificationIcon.spacePicturesKey)?[room] as? String : nil
        // Mentions can arrive in either kind of room. Their Focus category is
        // independent of which conversation picture should be shown.
        let direct = summary?.isDirect ?? (kind == .direct)
        let picture = icon.bannerPicture(roomID: room, senderName: content.title, roomName: summary?.name ?? content.title,
                                         senderURL: nil, roomURL: summary?.avatarURL, photoURL: nil,
                                         isDirect: direct, spaceURL: spaceURL)
        enqueue(InAppMessage(roomId: room, title: content.title, body: content.body,
                             pictureName: hidden ? "Metrix" : picture.name, pictureURL: hidden ? nil : picture.url,
                             pictureID: hidden ? nil : picture.id, pictureSymbol: hidden ? "app-icon" : picture.symbol,
                             receivedAttachment: icon == .photo && !isRedacted
                                 ? content.attachments.first { $0.identifier == "photo" && $0.url.isFileURL }?.url : nil,
                             isMention: kind == .mention, playsSound: playsSound,
                             isDirect: direct, owner: owner,
                             senderId: content.userInfo["metrixSender"] as? String,
                             focusRevision: content.userInfo[FocusAudience.matchedKey] as? String,
                             eventId: content.userInfo["event_id"] as? String,
                             receivedAt: .now,
                             isContentRedacted: isRedacted,
                             isInThread: content.userInfo["metrixThread"] as? Bool == true,
                             threadRoot: content.userInfo["metrixThreadRoot"] as? String,
                             reactionTarget: content.userInfo["metrixReactionTarget"] as? String,
                             includesThread: content.userInfo["metrixIncludesThread"] as? Bool == true,
                             replyUnavailable: content.userInfo["metrixNoReply"] != nil,
                             placeholderID: DeliveredNotifications.placeholder(identifier)))
        return true
    }

    /// A catch-up count belongs to no single conversation. Do not show
    /// a random sender or replace an interactive message already on screen.
    func presentDigest(body: String) -> Bool {
        guard canShowInApp else { return false }
        switch InAppNotificationStyle.presentation {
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
        #if os(iOS)
        var safe = message.limited(to: preview,
            mediaEnabled: NotificationIcon.defaults?.object(forKey: NotificationIcon.mediaKey) as? Bool != false,
            locked: UserDefaults.standard.bool(forKey: AppLock.key))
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
        return safe
        #else
        return message.limited(to: preview)
        #endif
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
        // A late push may replace a local encrypted placeholder. Neither
        // a retry nor the decrypted copy should increase the message count.
        if let event = message.eventId, !event.isEmpty {
            func sameEvent(_ old: InAppMessage) -> Bool {
                old.belongsToSameConversation(as: message) && old.eventId == event
            }
            if let current, sameEvent(current) {
                if current.placeholderID != nil && message.placeholderID == nil {
                    var replacement = message
                    replacement.count = current.count
                    self.current = replacement
                    isHeld = false
                    isSeen = false
                    restartTimer()
                }
                return
            }
            if let index = queue.firstIndex(where: sameEvent) {
                if queue[index].placeholderID != nil && message.placeholderID == nil {
                    var replacement = message
                    replacement.count = queue[index].count
                    replacement.playsSound = queue[index].playsSound && message.playsSound
                    queue[index] = replacement
                }
                return
            }
        }
        // A conversation already showing, or waiting: its newest message, counted.
        if !isHeld, let current, current.belongsToSameConversation(as: message) {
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
        // Focus can start while a reply keeps the queue waiting. Never
        // replay the dismissed banner when handing the rest to the system.
        if AppleFocusStatus.silencesApp, queue.first?.isSample != true {
            current = nil
            handToSystem()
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

    func isCurrent(_ message: InAppMessage, in host: UUID) -> Bool {
        activeHost == host && current?.id == message.id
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
            if let eventOpen, let uri = InAppMessage.destination(room: message.roomId, event: message.reactionTarget ?? message.eventId) {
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
                && ($0.isInThread || $0.includesThread || $0.reactionTarget != nil || $0.placeholderID != nil || !isRead($0)) }
        queue.removeAll()
        timer?.cancel()
        current = nil
        for pending in waiting {
            guard let message = permitted(pending, preview: .current) else { continue }
            let content = UNMutableNotificationContent()
            content.title = message.title
            content.body = message.body
            content.sound = message.playsSound && pending.id != shown?.id
                ? AlertStore.shared.choices.sound(room: message.roomId, sender: message.senderId,
                                                  soundEnabled: InAppNotificationStyle.playsSound,
                                                  hapticsEnabled: InAppNotificationStyle.vibrates) : nil
            content.threadIdentifier = message.roomId
            content.userInfo = ["roomId": message.roomId, "userId": message.owner ?? "",
                                NotificationPreview.limitKey: NotificationPreview.current.rawValue]
            content.userInfo["event_id"] = message.eventId
            if message.placeholderID != nil, let owner = message.owner, let event = message.eventId {
                content.userInfo[MessageDelivery.provisionalKey] = MessageDelivery.token(
                    owner: owner, room: message.roomId, event: event)
            }
            content.userInfo["metrixReactionTarget"] = message.reactionTarget
            content.userInfo["metrixSender"] = message.senderId
            content.userInfo[NotificationPreview.handedOverKey] = true
            content.setReplyRoute(inThread: message.isInThread, root: message.threadRoot,
                                  unavailable: message.replyTarget == .unavailable)
            if message.includesThread { content.userInfo["metrixIncludesThread"] = true }
            // Checked against the text, which nobody after this sees whole.
            content.userInfo[FocusAudience.matchedKey] = message.focusRevision
            if pending.id == shown?.id { content.interruptionLevel = .passive }
            else if message.isMention, NotificationIcon.defaults?.bool(forKey: MentionNotificationPolicy.focusKey) == true {
                content.interruptionLevel = .timeSensitive
            }
            MessageAlert(direct: message.isDirect, mention: message.isMention)
                .apply(to: content, filter: .current(in: NotificationIcon.defaults))
            content.categoryIdentifier = "ROOM_MESSAGE"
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
        guard message.playsSound, !AppleFocusStatus.silencesApp else { return }
        let choice = AlertStore.shared.choices.feedback(room: message.roomId, sender: message.senderId,
                                                       soundEnabled: InAppNotificationStyle.playsSound,
                                                       hapticsEnabled: InAppNotificationStyle.vibrates)
        AlertPlayer.play(choice.tone)
        AlertPlayer.vibrate(choice.haptic)
    }

    private func announce(_ message: InAppMessage) {
        guard !AppleFocusStatus.silencesApp, Date.now.timeIntervalSince(lastAnnouncement) >= 2 else { return }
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
    var isCurrent: () -> Bool = { true }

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

    #if os(iOS)
    @AppStorage(AppLock.key) private var isAppLockEnabled = false
    #else
    private let isAppLockEnabled = false
    #endif

    private var canCopy: Bool {
        !message.isContentRedacted && !message.isDigest && !message.body.isEmpty
    }

    private var canReply: Bool {
        !message.isSample && !message.isDigest && !isAppLockEnabled && !message.roomId.isEmpty
            && message.replyTarget != .unavailable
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
            guard isCurrent(), let owner, service.userId() == owner else { return }
            let ok = await service.markAsReadSuccessfully(roomId: roomId, sendPublicReceipt: sendPublic)
            guard isCurrent(), service.userId() == owner else { return }
            guard ok else {
                replyError = String(localized: "Not Marked as Read")
                return
            }
            DeliveredNotifications.remove(forRoom: roomId)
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
            guard isCurrent(), let expectedOwner, service.userId() == expectedOwner, canReply else {
                isSendingReply = false
                return
            }
            defer { isSendingReply = false }
            guard let matrixService = service as? MatrixService else {
                replyError = String(localized: "Quick reply unavailable.")
                return
            }
            let result = await matrixService.sendTextNow(roomId: roomId, text: trimmed, expectedOwner: expectedOwner,
                                                         target: message.replyTarget)
            guard isCurrent(), service.userId() == expectedOwner else { return }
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

    private func loadPreviewImage() async {
        photoImage = nil
        guard isCurrent(), let owner = message.owner, owner == service.userId() else { return }
        let image: PlatformImage?
        if let url = message.receivedAttachment, url.isFileURL {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            image = await ImageDecoding.decodedThumbnail(file: url, maxPixelSize: 160)
        } else if let photo = message.receivedPhoto {
            let info = TimelineMessage.MediaInfo(mxcURL: photo.url, mediaSourceJSON: photo.sourceJSON,
                                                 filename: "photo", size: photo.size)
            image = await info.previewImage(using: service, pixels: 160, allowOriginal: !photo.thumbnailOnly,
                                            isVideo: photo.thumbnailOnly)
        } else { return }
        guard let image, !Task.isCancelled, isCurrent(), service.userId() == owner else { return }
        photoImage = (message.id, image)
    }

    private var conversationForAvatar: RoomSummary? {
        guard !message.isSample, let id = message.pictureID, let owner = message.owner,
              owner == service.userId(), let room = service.rooms.first(where: { $0.id == id }) else { return nil }
        if message.pictureSymbol == "person.2.fill", message.pictureURL != nil { return nil }
        let custom = UserDefaults.standard.string(forKey: ConversationIcon.key(owner: owner, room: id))
        if custom?.isEmpty == false { return room }
        if room.isDirect, let peer = room.directUserId, peer == message.senderId,
           message.pictureURL == nil || ContactLinks.person(for: room, ownServer: service.ownServer)?.hasImage == true { return room }
        return message.pictureURL == nil && !room.isDirect ? room : nil
    }

    @ViewBuilder
    private var avatarContent: some View {
        if message.pictureSymbol == "app-icon" {
            AppIconPreview(choice: .current, size: size.picture)
        } else if let image = photoImage, image.id == message.id, message.hasPreviewImage {
            AvatarPhoto(image: image.value, size: size.picture).clipShape(Circle())
        } else if let summary = conversationForAvatar {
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
            }
            if let replyError {
                Text(replyError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
                        .task(id: message.hasPreviewImage ? message.id : nil) { await loadPreviewImage() }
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
                if let image = photoImage, image.id == message.id, message.hasPreviewImage {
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
    #if os(iOS)
    @AppStorage(NotificationIcon.mediaKey, store: NotificationIcon.defaults) private var mediaEnabled = true
    @AppStorage(AppLock.key) private var lockEnabled = false
    #else
    private let mediaEnabled = true
    private let lockEnabled = false
    #endif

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

    private func overlay(on content: Content) -> some View {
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
                        message: message.limited(to: preview, mediaEnabled: mediaEnabled, locked: lockEnabled),
                        onTap: {
                            guard banners.isCurrent(message, in: id) else { return }
                            detailOpen = false
                            banners.tap()
                        },
                        onDismiss: {
                            // Marking read or replying ends later: the next
                            // banner, showing by then, is not theirs to close.
                            guard banners.isCurrent(message, in: id) else { return }
                            detailOpen = false
                            banners.dismiss()
                        },
                        onHold: { if banners.isCurrent(message, in: id) { banners.hold($0) } },
                        onDetailChanged: { if banners.isCurrent(message, in: id) { detailOpen = $0 } },
                        isCurrent: { banners.isCurrent(message, in: id) }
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
    }

    private func refreshPresentation() {
        banners.updatePresentation(style: style, preview: preview)
        if banners.current == nil { banners.dismiss() }
    }

    private func presentation(of content: Content) -> some View {
        overlay(on: content)
            #if os(iOS)
            .onChange(of: mediaEnabled, refreshPresentation)
            .onChange(of: lockEnabled, refreshPresentation)
            .onChange(of: PushRegistration.shared.policyRevision, refreshPresentation)
            #endif
            .onChange(of: style, refreshPresentation)
            .onChange(of: preview, refreshPresentation)
            .onChange(of: duration) { banners.durationChanged() }
    }

    func body(content: Content) -> some View {
        presentation(of: content)
            .onChange(of: banners.current?.id) { detailOpen = false }
            .onAppear {
                updateEligibility()
                banners.setActive(id, scenePhase == .active)
            }
            .onChange(of: openRoom) { updateEligibility() }
            .onChange(of: ObjectIdentifier(service)) { updateEligibility() }
            .onDisappear { banners.unregister(id) }
            .onChange(of: scenePhase, initial: true) { _, phase in
                banners.setActive(id, phase == .active)
            }
    }
}
