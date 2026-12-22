// PushServer.swift
//
// The push gateway a homeserver hands this device's notifications to, as
// chosen in the Notifications settings. None is built in

import Foundation

public enum PushServer {
    /// Whether this build uses a push gateway at all. Off until there is one:
    /// a choice made before is kept, and the homeserver has no pusher.
    public static let isInUse = false

    /// Where the chosen gateway is kept; empty for none.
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
        case notifyPath: break
        default: return nil
        }
        return components.string
    }
}
