import Foundation
import Testing
@testable import Metrix

struct NotificationRoutingTests {
    typealias Rule = NotificationRouting
    private let now = 100000.0

    private func result(_ mode: Rule.Mode, idle: Int = 60, grace: Int = 60,
                        macAge: Double, phoneAge: Double, registered: Bool = true,
                        macDelay: Double = 0, phoneDelay: Double = 0) -> Bool? {
        let rule = Rule(mode: mode, idle: idle, grace: grace)
        let mac = Rule.Pulse(policy: rule, mobile: false, sent: now - macDelay,
                             lastActive: now - macAge, acceptsPush: false)
        let phone = Rule.Pulse(policy: rule, mobile: true, sent: now - phoneDelay,
                               lastActive: now - phoneAge, acceptsPush: registered)
        return rule.prefersMobile(mac: mac, phone: phone, now: now)
    }

    @Test func thresholds() {
        for seconds in Rule.intervals + [600] {
            #expect(result(.mac, idle: seconds, macAge: Double(seconds) - 0.1, phoneAge: 0) == false)
            #expect(result(.mac, idle: seconds, macAge: Double(seconds), phoneAge: 0) == true)
        }
        for seconds in Rule.intervals {
            #expect(result(.mobile, grace: seconds, macAge: 0, phoneAge: Double(seconds) - 0.1) == true)
            #expect(result(.mobile, grace: seconds, macAge: 600, phoneAge: Double(seconds)) == false)
        }
    }

    @Test func combined() {
        #expect(result(.automatic, macAge: 0, phoneAge: 0) == true)
        #expect(result(.automatic, macAge: 60, phoneAge: 60) == true)
        #expect(result(.automatic, macAge: 0, phoneAge: 60) == false)
    }

    @Test func uncertainDeliveryAlertsBoth() {
        #expect(result(.both, macAge: 0, phoneAge: 0) == nil)
        #expect(result(.mobile, macAge: 0, phoneAge: 0, registered: false) == nil)
        #expect(result(.automatic, macAge: 80, phoneAge: 0, macDelay: Rule.macLifetime) == nil)
        // A late record tells of less activity than there was, never more.
        #expect(result(.mac, macAge: 60, phoneAge: 0, macDelay: 60) == true)
        #expect(result(.automatic, macAge: 0, phoneAge: 86400, phoneDelay: 86400) == nil)
        #expect(result(.mac, macAge: 0, phoneAge: 0, macDelay: -4) == nil)
        #expect(result(.mac, macAge: -1, phoneAge: 0) == nil)
        #expect(result(.mobile, grace: 600, macAge: 0, phoneAge: 0) == nil)
    }

    @Test func alertOnExactlyOnePlatformWhenAgreed() throws {
        for mode in [Rule.Mode.mac, .automatic, .mobile, .both] {
            let rule = Rule(mode: mode, idle: 30, grace: 60)
            for macAge in [0.0, 30.0] {
                for phoneAge in [0.0, 60.0] {
                    let mac = session(rule, mobile: false, age: macAge)
                    let phone = session(rule, mobile: true, age: phoneAge)
                    let quietMac = mac.quiet(records: [try JSONEncoder().encode(phone.pulse)], now: now)
                    let quietPhone = phone.quiet(records: [try JSONEncoder().encode(mac.pulse)], now: now)
                    #expect((quietMac != quietPhone) == (mode != .both))
                    if mode == .mac {
                        #expect(quietPhone == (macAge < 30))
                    }
                }
            }
        }
    }

    private func session(_ policy: Rule, mobile: Bool, age: Double, delay: Double = 0) -> Rule.Session {
        let pulse = Rule.Pulse(policy: policy, mobile: mobile, sent: now - delay,
                               lastActive: now - age, acceptsPush: mobile)
        return Rule.Session(account: "test", channel: "test", pulse: pulse, nearby: true)
    }

    @Test func newestValidPeerWins() throws {
        let rule = Rule(mode: .mac, idle: 60, grace: 30)
        let phone = session(rule, mobile: true, age: 0)
        let active = try JSONEncoder().encode(session(rule, mobile: false, age: 5, delay: 5).pulse)
        let idle = try JSONEncoder().encode(session(rule, mobile: false, age: 90).pulse)
        let off = try JSONEncoder().encode(session(.init(mode: .both, idle: 60, grace: 30), mobile: false, age: 0).pulse)
        #expect(phone.quiet(records: [active], now: now))
        #expect(!phone.quiet(records: [active, idle], now: now))
        #expect(!phone.quiet(records: [off, active], now: now))
        #expect(!phone.quiet(records: [Data()], now: now))
        #expect(!phone.quiet(records: [], now: now))
        var secondMac = session(rule, mobile: false, age: 90).pulse
        secondMac.source = 2
        let second = try JSONEncoder().encode(secondMac)
        #expect(phone.quiet(records: [active, second], now: now))
        #expect(rule == Rule(mode: .mac, idle: 60, grace: 300))
    }

    @Test func stalePhoneAndConflictingPeersFailOpen() throws {
        #expect(result(.mac, macAge: 90, phoneAge: 90, phoneDelay: 90) == nil)
        let policy = Rule(mode: .mac, idle: 60, grace: 30)
        let phone = session(policy, mobile: true, age: 0)
        let active = session(policy, mobile: false, age: 0).pulse
        var different = session(.init(mode: .automatic, idle: 60, grace: 30), mobile: false, age: 0).pulse
        different.source = 7
        let encoder = JSONEncoder()
        let records = try [active, different].map { try encoder.encode($0) }
        #expect(!phone.quiet(records: records, now: now))
        let tied = try encoder.encode(session(policy, mobile: false, age: 80).pulse)
        #expect(!phone.quiet(records: [records[0], tied], now: now))
        #expect(!phone.quiet(records: [tied, records[0]], now: now))
    }

    @Test func accountAndDeviceIsolation() throws {
        let suite = "routing-tests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let rule = Rule(mode: .automatic, idle: 300, grace: 60)
        // Past the iOS grace period, an active Mac wins even with two seconds of skew.
        let phone = session(rule, mobile: true, age: 61)
        defaults.set(try JSONEncoder().encode(phone), forKey: Rule.Session.key)
        #expect(Rule.Session.load(from: defaults, account: "") == nil)
        #expect(Rule.Session.load(from: defaults, account: "other") == nil)
        #expect(Rule.Session.load(from: defaults, account: "test")?.pulse == phone.pulse)
        var peer = session(rule, mobile: false, age: 0, delay: -2).pulse
        peer.source = .max
        let encoded = try JSONEncoder().encode(peer)
        #expect(phone.quiet(records: [encoded], now: now))
        let mac = Rule.Session(account: "test", channel: String(repeating: "a", count: 39), pulse: peer, nearby: true)
        #expect(mac.localKey.utf8.count <= 64)
        #expect(!mac.quiet(records: [encoded], now: now))
    }

    /// The Mac has the message at once, the phone's push takes some seconds
    /// more: they must not leave it to each other.
    @Test func laterPushIsNotSilentOnBoth() throws {
        let encoder = JSONEncoder()
        for mode in [Rule.Mode.mac, .mobile, .automatic] {
            for grace in [30, 60, 300] {
                let rule = Rule(mode: mode, idle: 60, grace: grace)
                for age in stride(from: 0.0, through: 320, by: 1) {
                    for delay in [0.0, 5, 10, 14] {
                        func session(_ mobile: Bool) -> Rule.Session {
                            let active = mobile ? now - age : now - 20
                            let pulse = Rule.Pulse(policy: rule, mobile: mobile, sent: max(active, now - 5), lastActive: active,
                                                   acceptsPush: true, source: mobile ? 1 : 2)
                            return .init(account: "a", channel: "c", pulse: pulse, nearby: true)
                        }
                        let mac = session(false), phone = session(true)
                        let macQuiet = mac.quiet(records: [try encoder.encode(phone.pulse)], now: now)
                        let phoneQuiet = phone.receivingAlert(at: now + delay)
                            .quiet(records: [try encoder.encode(mac.pulse)], now: now + delay)
                        #expect(!(macQuiet && phoneQuiet), "\(mode) \(grace) \(age) \(delay)")
                    }
                }
            }
        }
    }
}
