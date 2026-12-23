// PushServer.swift
//
// The push gateway a homeserver hands this device's notifications to, as
// chosen in Notifications or provided by the signed-in homeserver.

import Foundation

public enum PushServer {
    public static let enabledKey = "overlay.pushEnabled"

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
