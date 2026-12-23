import Foundation

/// One agreement per account. Missing or conflicting evidence leaves alerts enabled.
nonisolated struct NotificationRouting: Codable, Equatable, Sendable {
    enum Mode: String, Codable, Sendable { case both, mac, mobile, automatic }
    static let modeKey = "routing.mode"
    static let idleKey = "routing.macIdle"
    static let graceKey = "routing.mobileGrace"
    /// How often a device in use writes its activity to iCloud. The store is
    /// shared with the settings and limits how often it is written.
    /// Often enough for the shortest time chosen, less the handover.
    var cloudInterval: Double {
        let shortest = switch mode {
        case .both: 60
        case .mac: idle
        case .mobile: grace
        case .automatic: min(idle, grace)
        }
        return max(12, min(24, Double(shortest) - Self.handover - 3))
    }
    /// Three of the longest of those. Whether the Mac is in use is told by
    /// its last activity, not by this.
    static let macLifetime: Double = 75
    /// A push reaches the phone seconds after the Mac has the message: near a
    /// change of device both alert, rather than neither.
    static let handover: Double = 15
    static let intervals = [30, 60, 120, 180, 240, 300]
    var mode: Mode
    var idle: Int
    var grace: Int

    init(mode: Mode, idle: Int, grace: Int) {
        self.mode = mode
        // Hidden choices from an earlier mode must not prevent agreement.
        self.idle = mode == .mobile ? 60 : idle
        self.grace = mode == .mac ? 60 : grace
    }

    var valid: Bool {
        mode != .both && (Self.intervals + [600]).contains(idle) && Self.intervals.contains(grace)
    }

    struct Pulse: Codable, Equatable, Sendable {
        let policy: NotificationRouting
        let mobile: Bool
        let sent: Double
        let lastActive: Double
        let acceptsPush: Bool
        // A random installation tag. No Apple or Matrix device ID leaves the app.
        var source: UInt64 = 0

        func fresh(at now: Double) -> Bool {
            // A sleeping or offline phone must not silence the Mac for a day.
            // This bounds priority evidence, never the APNs registration itself.
            sent <= now + 3 && now - sent < (mobile ? 90 : NotificationRouting.macLifetime) && lastActive <= sent && lastActive >= 0
        }
    }

    func prefersMobile(mac: Pulse, phone: Pulse, now: Double) -> Bool? {
        guard valid, mac.policy == self, phone.policy == self, !mac.mobile, phone.mobile,
              mac.fresh(at: now), phone.fresh(at: now), phone.acceptsPush else { return nil }
        let idleMac = now - mac.lastActive >= Double(idle)
        let recentPhone = now - phone.lastActive < Double(grace)
        switch mode {
        case .both: return nil
        case .mac: return idleMac
        case .mobile: return recentPhone
        case .automatic: return idleMac || recentPhone
        }
    }

    struct Session: Codable, Sendable {
        let account: String
        let channel: String
        let pulse: Pulse
        let nearby: Bool
        static let key = "routing.session"
        var peerKey: String { channel + (pulse.mobile ? ".mac" : ".ios") }
        var localKey: String { channel + (pulse.mobile ? ".ios." : ".mac.") + String(pulse.source, radix: 16) }

        static func load(from store: UserDefaults?, account: String) -> Self? {
            guard !account.isEmpty, let data = store?.data(forKey: key),
                  let session = try? JSONDecoder().decode(Self.self, from: data),
                  session.account == account else { return nil }
            return session
        }

        // A verified incoming alert proves local receipt. Never extend a remote
        // phone's lifetime, nor turn a receipt into evidence of user activity.
        func receivingAlert(at now: Double) -> Self {
            guard pulse.mobile, pulse.acceptsPush, pulse.sent <= now,
                  pulse.lastActive <= pulse.sent, pulse.lastActive >= 0 else { return self }
            let local = Pulse(policy: pulse.policy, mobile: true, sent: now,
                              lastActive: pulse.lastActive, acceptsPush: true, source: pulse.source)
            return Self(account: account, channel: channel, pulse: local, nearby: nearby)
        }

        func quiet(store: UserDefaults?, now: Double = Date.now.timeIntervalSince1970) -> Bool {
            guard pulse.policy.valid, pulse.fresh(at: now) else { return false }
            let prefix = peerKey + "."
            let cloud = NSUbiquitousKeyValueStore.default.dictionaryRepresentation.compactMap { key, value in
                key.hasPrefix(prefix) ? value as? Data : nil
            }
            let lan = nearby ? store?.dictionary(forKey: peerKey) as? [String: Data] : nil
            return quiet(records: cloud + (lan.map { Array($0.values) } ?? []), now: now)
        }

        func quiet(records: [Data], now: Double) -> Bool {
            // First reconcile Bonjour and iCloud for each installation, including
            // withdrawals. An idle second Mac cannot replace the active one's evidence.
            guard pulse.policy.valid, pulse.fresh(at: now) else { return false }
            let decoder = JSONDecoder()
            var latest: [UInt64: Pulse] = [:]
            for data in records where data.count <= 1024 {
                guard let candidate = try? decoder.decode(Pulse.self, from: data),
                      candidate.mobile != pulse.mobile, candidate.fresh(at: now) else { continue }
                if let prior = latest[candidate.source] {
                    if candidate.sent < prior.sent { continue }
                    if candidate.sent == prior.sent && candidate != prior { return false }
                }
                latest[candidate.source] = candidate
            }
            // A withdrawal supersedes this installation only. Active peers must agree.
            let peers = latest.values.filter { $0.policy.mode != .both }
            guard peers.allSatisfy({ $0.policy == pulse.policy }),
                  let other = peers.filter({ !$0.mobile || $0.acceptsPush })
                    .max(by: { $0.lastActive < $1.lastActive }) else { return false }
            let mac = pulse.mobile ? other : pulse
            let phone = pulse.mobile ? pulse : other
            let rule = pulse.policy
            guard let mobile = rule.prefersMobile(mac: mac, phone: phone, now: now),
                  mobile != pulse.mobile else { return false }
            // Each side evaluates independently. Don't suppress this alert when
            // the preferred device may yield it when its own copy arrives later.
            let idleSoon = now + NotificationRouting.handover - mac.lastActive >= Double(rule.idle)
            let recentLater = now + NotificationRouting.handover - phone.lastActive < Double(rule.grace)
            switch rule.mode {
            case .both: return false
            case .mac: return mobile || !idleSoon
            case .mobile: return !mobile || recentLater
            case .automatic:
                return mobile ? (now - mac.lastActive >= Double(rule.idle) || recentLater) : !idleSoon
            }
        }
    }
}
