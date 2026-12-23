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
    var isMention: Bool
    var playsSound = true
    var isDirect = false
    var owner: String?
    /// Whose sound it plays.
    var senderId: String?
    var focusRevision: String?
    /// Messages from the same conversation folded into this banner.
    var count = 1
    /// Not a real message: the settings' preview opens nothing.
    var isSample = false

    /// Never recover information a stricter setting already removed.
    func limited(to preview: NotificationPreview) -> Self {
        guard preview != .nameAndMessage else { return self }
        var copy = self
        copy.body = "New message"
        if preview == .nothing {
            copy.title = "Metrix"
            copy.pictureName = "Metrix"
            copy.pictureURL = nil
            copy.pictureID = nil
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
    /// Behind the app lock: nothing shows or is read aloud.
    var isCovered = false {
        didSet { if isCovered, !oldValue { handToSystem() } }
    }
    private struct Host {
        let open: (String) -> Void
        let spaces: (String) -> [String]
        var eligible: (InAppMessage) -> Bool
        var isActive: Bool
    }
    @ObservationIgnored private var hosts: [UUID: Host] = [:]
    @ObservationIgnored private var queue: [InAppMessage] = []
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var isHeld = false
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
        enqueue(InAppMessage(
            roomId: event.roomId,
            title: banner.title,
            body: banner.body,
            pictureName: showsWho ? (event.messageAuthor ?? event.roomName) : "Metrix",
            pictureURL: showsWho ? (event.isDirect ? event.senderAvatarURL ?? event.roomAvatarURL
                                    : event.roomAvatarURL ?? event.senderAvatarURL) : nil,
            pictureID: showsWho ? (event.senderId ?? event.roomId) : nil,
            isMention: event.isMention, playsSound: event.playsSound, isDirect: event.isDirect, owner: owner,
            senderId: event.senderId, focusRevision: NotificationIcon.defaults?.string(forKey: FocusAudience.revisionKey)))
        return true
    }

    /// The extension already applied privacy, sounds, grouping and Focus.
    func presentRemote(_ content: UNNotificationContent, owner: String, room: String,
                       kind: MessageAlert, playsSound: Bool) -> Bool {
        guard canShowInApp else { return false }
        switch InAppNotificationStyle.current {
        case .off: return true
        case .system: return false
        case .banner: break
        }
        enqueue(InAppMessage(roomId: room, title: content.title, body: content.body,
                             pictureName: content.title, pictureURL: nil, pictureID: nil,
                             isMention: kind == .mention, playsSound: playsSound,
                             isDirect: kind == .direct, owner: owner,
                             senderId: content.userInfo["metrixSender"] as? String,
                             focusRevision: content.userInfo[FocusAudience.matchedKey] as? String))
        return true
    }

    /// What a banner looks like, from the settings.
    func showSample(preview: NotificationPreview) {
        let banner = preview.banner(
            roomName: String(localized: "Alex"), author: String(localized: "Alex"),
            message: String(localized: "Are we still on for lunch tomorrow?"), isDirect: true)
        var message = InAppMessage(
            roomId: "", title: banner.title, body: banner.body,
            pictureName: preview == .nothing ? "Metrix" : String(localized: "Alex"),
            pictureURL: nil, pictureID: nil, isMention: false)
        message.isSample = true
        enqueue(message, force: true)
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

    private func enqueue(_ incoming: InAppMessage, force: Bool = false) {
        guard let message = permitted(incoming, preview: .current) else { return }
        guard message.isSample || allowsFocus(message) else { return }
        // A conversation already showing, or waiting: its newest message, counted.
        if let current, current.belongsToSameConversation(as: message) {
            let next = current.merging(message)
            self.current = next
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
        if current == nil || force { showNext() } else if InAppBannerDuration.current.length == nil, !isHeld { restartTimer() }
    }

    private func showNext() {
        updatePresentation(style: .current, preview: .current)
        isHeld = false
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
        if !current.isSample, eligible(current), allowsFocus(current), let activeHost, let host = hosts[activeHost] { host.open(current.roomId) }
        showNext()
    }

    // MARK: - Hosts

    func register(_ id: UUID, open: @escaping (String) -> Void, spaces: @escaping (String) -> [String] = { _ in [] },
                  eligible: @escaping (InAppMessage) -> Bool) {
        hosts[id] = Host(open: open, spaces: spaces, eligible: eligible, isActive: hosts[id]?.isActive ?? false)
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

    /// Nowhere left to show them: the ones not shown yet become the
    /// system's notifications, so none is lost.
    private func handToSystem() {
        let waiting = InAppNotificationStyle.current == .off ? [] :
            queue.filter { !$0.isSample && eligible($0) && allowsFocus($0) }
        queue.removeAll()
        timer?.cancel()
        current = nil
        for pending in waiting {
            guard let message = permitted(pending, preview: .current) else { continue }
            let content = UNMutableNotificationContent()
            content.title = message.title
            content.body = message.body
            content.sound = message.playsSound && InAppNotificationStyle.playsSound
                ? AlertStore.shared.choices.sound(room: message.roomId, sender: message.senderId) : nil
            content.threadIdentifier = message.roomId
            content.userInfo = ["roomId": message.roomId, "userId": message.owner ?? "",
                                NotificationPreview.limitKey: NotificationPreview.current.rawValue]
            content.userInfo["metrixSender"] = message.senderId
            MessageAlert(direct: message.isDirect, mention: message.isMention)
                .apply(to: content, filter: .current(in: NotificationIcon.defaults))
            content.categoryIdentifier = "ROOM_MESSAGE"
            UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "room-\(message.roomId)-\(Date.now.timeIntervalSince1970)", content: content, trigger: nil))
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
    let message: InAppMessage
    let onTap: () -> Void
    let onDismiss: () -> Void
    let onHold: (Bool) -> Void

    @AppStorage(BannerPlacement.pictureKey) private var showPicture = true
    @AppStorage(BannerPlacement.timeKey) private var showTime = true
    @AppStorage(BannerPlacement.countKey) private var showCount = true
    @State private var drag: CGFloat = 0
    @AppStorage(InAppBannerSize.key) private var size = InAppBannerSize.standard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: UIArea.banners.gap(12)) {
            if showPicture {
                AvatarView(name: message.pictureName, mxcURL: message.pictureURL, size: size.picture, colorID: message.pictureID)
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
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: UIArea.banners.gap(6)) {
                    Text(message.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if showCount && message.count > 1 {
                        Text("+\(message.count - 1)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, UIArea.banners.gap(6))
                            .padding(.vertical, 1)
                            .background(.tint.opacity(0.2), in: .capsule)
                    }
                    if showTime {
                        Text("now")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if message.isMention {
                    Label("Mentioned you", systemImage: "at")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }
                Text(message.body)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(size.lines)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.horizontal, UIArea.banners.gap(14))
        .padding(.vertical, UIArea.banners.gap(10))
        .frame(maxWidth: 420, alignment: .leading)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Radius.scaled(22)))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .contentShape(.rect(cornerRadius: Radius.scaled(22)))
        .offset(y: min(drag, 8))
        .opacity(drag < 0 ? max(0.3, 1 + drag / 120) : 1)
        .onTapGesture(perform: onTap)
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    onHold(true)
                    drag = value.translation.height
                }
                .onEnded { value in
                    if value.translation.height < -30 || value.predictedEndTranslation.height < -60 {
                        onDismiss()
                    } else {
                        onHold(false)
                    }
                    withAnimation(.smooth) { drag = 0 }
                }
        )
        #if os(macOS)
        .onHover { onHold($0) }
        #endif
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(message.isSample ? "" : String(localized: "Opens the conversation"))
        .accessibilityAction(named: "Dismiss", onDismiss)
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
        }) { message in
            guard message.owner == nil || message.owner == service.userId(), message.roomId != openRoom,
                  let room = service.rooms.first(where: { $0.id == message.roomId }) else { return false }
            return !room.isMuted && (room.notificationMode != .mentionsAndKeywordsOnly || message.isMention)
        }
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: placement.alignment) {
                if style == .banner, banners.activeHost == id, let message = banners.current {
                    InAppBannerView(
                        message: message.limited(to: preview),
                        onTap: { banners.tap() },
                        onDismiss: { banners.dismiss() },
                        onHold: { banners.hold($0) })
                        .id(message.id)
                        .padding(.horizontal, UIArea.banners.gap(12))
                        .padding(.top, UIArea.banners.gap(6))
                }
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
