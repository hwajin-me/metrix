// PushServer.swift
//
// The push gateway a homeserver hands this device's notifications to, as
// chosen in Notifications or provided by the signed-in homeserver.

import Foundation

public enum PushServer {
    public static let enabledKey = "overlay.pushEnabled"

    /// An alert can arrive via the app delegate, the foreground notification
    /// delegate, or both. Only a Matrix event can hint that sync is behind.
    public static func isMessageAlert(_ payload: [AnyHashable: Any]) -> Bool {
        guard let aps = payload["aps"] as? [String: Any],
              aps["alert"] is String || aps["alert"] is [String: Any],
              let room = payload["room_id"] as? String, room.hasPrefix("!"), room.count > 1,
              let event = payload["event_id"] as? String, event.hasPrefix("$"), event.count > 1
        else { return false }
        return true
    }

    /// The gateway's wake-only message. Visible notifications have a separate delivery path.
    public static func acceptsSyncWake(_ payload: [AnyHashable: Any], pushEnabled: Bool,
                                       backgroundEnabled: Bool) -> Bool {
        guard pushEnabled, backgroundEnabled, payload["com.tuwunel.sync"] as? Int == 1,
              let aps = payload["aps"] as? [String: Any],
              aps["content-available"] as? Int == 1 else { return false }
        return aps["alert"] == nil && aps["sound"] == nil && aps["badge"] == nil
    }

    /// Two missing reports avoid reacting to registration propagation delays.
    /// A gateway that keeps returning an empty list must not cause a retry loop.
    public struct RegistrationRepair {
        private var owner: String?
        private var identifier: String?
        private var missingSince: ContinuousClock.Instant?
        private var retryAfter: ContinuousClock.Instant?

        public init() {}

        public mutating func shouldRetry(owner: String, identifier: String, registered: [String]?,
                                         now: ContinuousClock.Instant = .now) -> Bool {
            if self.owner != owner || self.identifier != identifier {
                self = Self()
                self.owner = owner
                self.identifier = identifier
            }
            guard let registered, !registered.contains(identifier) else {
                missingSince = nil
                return false
            }
            guard let since = missingSince else {
                missingSince = now
                return false
            }
            guard now - since >= .seconds(60), retryAfter.map({ now >= $0 }) ?? true else { return false }
            missingSince = nil
            retryAfter = now + .seconds(900)
            return true
        }
    }

    /// A missing override follows the current homeserver, including its port.
    /// Never turn an invalid configuration into an instruction to unregister.
    public static func gateway(chosen: String, homeserver: String?) -> String? {
        if !chosen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return normalized(chosen) }
        guard let homeserver, var parts = URLComponents(string: homeserver),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
        parts.path = notifyPath
        return parts.string.flatMap(normalized)
    }

    /// The gateways the homeserver may hold for this device: the one it took
    /// last, and any tried since.
    public static var notedGateways: [String] {
        get { UserDefaults.standard.stringArray(forKey: "push.notedGateways") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "push.notedGateways") }
    }

    /// Where the chosen gateway is kept; empty for automatic.
    public static let storageKey = "overlay.pushGatewayURL"

    /// The path every Matrix push gateway answers on.
    public static let notifyPath = "/_matrix/push/v1/notify"

    /// The gateway to register: the chosen one when it is valid, else the
    /// built-in one if there is one. Nil: no pusher.
    public static func url(chosen: String, builtIn: String = "") -> String? {
        normalized(chosen) ?? normalized(builtIn)
    }

    /// A gateway's notify URL from what someone typed: a host, or an https URL
    /// with or without the notify path. Nil when it is not one.
    public static func normalized(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil
        else { return nil }
        components.scheme = "https"
        let path = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        switch path {
        case "": components.path = notifyPath
        case notifyPath: components.path = notifyPath
        default: return nil
        }
        return components.string
    }
}


/// Decisions shared by scheduled work and notification-driven refreshes.
public enum BackgroundFetchPolicy {
    public static func historyComplete(rooms: Int, completed: Int) -> Bool {
        rooms > 0 && completed >= rooms
    }

    public static func receivedEvents(before: [String: [String]], after: [String: [String]]) -> Bool {
        // Per-room lists are bounded. Eviction alone is not a delivery.
        for (room, ids) in after {
            guard let newest = ids.last else { continue }
            if before[room]?.contains(newest) != true { return true }
        }
        return false
    }

    /// A structured task group would wait for a shared restore even after cancellation.
    /// Cancel only this fetch's waiter. The app may still need the restore.
    @MainActor public static func syncBefore(_ deadline: ContinuousClock.Instant,
                                            operation: @escaping @MainActor () async -> Bool) async -> Bool {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
        let (stream, result) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let worker = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let success = await operation()
            if !Task.isCancelled { result.yield(success) }
            result.finish()
        }
        let timer = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            result.finish()
        }
        defer {
            worker.cancel()
            timer.cancel()
            result.finish()
        }
        var iterator = stream.makeAsyncIterator()
        let success = await iterator.next()
        return success == true && !Task.isCancelled && ContinuousClock.now < deadline
    }
}
