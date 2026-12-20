// Widgets.swift
//
// The web pages people add to a room. The SDK's widget driver speaks the
// widget API; this lists, adds and removes them, and decides what one may do.

import Foundation
import MatrixRustSDK
import RelayInterface

public struct RoomWidget: Identifiable, Sendable, Hashable {
    /// The state key it is kept under.
    public let id: String
    public let name: String
    public let type: String
    public let url: String
    public let addedBy: String
    let eventType: String

    /// The server the page comes from, shown before anything is loaded.
    public var host: String { URL(string: url.components(separatedBy: "$").first ?? "")?.host() ?? "?" }
}

/// A widget that is open: its page's address and the line to the SDK.
public final class WidgetConnection {
    public let url: URL
    private let driver: WidgetDriver
    private let handle: WidgetDriverHandle
    private let room: Room
    private let allowsRoomAccess: Bool
    private let widgetId: String
    private var tasks: [Task<Void, Never>] = []
    private var isStopped = false

    init(url: URL, widgetId: String, pair: WidgetDriverAndHandle, room: Room, allowsRoomAccess: Bool) {
        self.url = url
        self.widgetId = widgetId
        driver = pair.driver
        handle = pair.handle
        self.room = room
        self.allowsRoomAccess = allowsRoomAccess
    }

    /// Starts the exchange. The page has to be listening by now: the SDK asks
    /// it for what it needs at once, and does not ask again.
    /// - Parameter onMessage: Called with each message for the page, as JSON.
    public func start(onMessage: @escaping @MainActor (String) -> Void) {
        guard tasks.isEmpty, !isStopped else { return }
        let (driver, handle, room) = (driver, handle, room)
        let policy = WidgetPolicy(allowsRoomAccess: allowsRoomAccess)
        tasks = [
            Task { await driver.run(room: room, capabilitiesProvider: policy) },
            Task {
                while !Task.isCancelled, let message = await handle.recv() { onMessage(message) }
            }
        ]
    }

    public func send(_ message: String) {
        let handle = handle
        Task { _ = await handle.send(msg: message) }
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        guard !tasks.isEmpty else { return }
        tasks.forEach { $0.cancel() }
        tasks = []
        // Cancelling does not reach the SDK: it would wait for the next message
        // for ever, holding on to the room. A question it always answers ends
        // that wait, and with it the last use of the handle.
        send(#"{"api":"fromWidget","action":"supported_api_versions","requestId":"metrix-close","widgetId":\#(Self.quoted(widgetId)),"data":{}}"#)
    }

    private static func quoted(_ text: String) -> String {
        (try? JSONEncoder().encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    deinit { for task in tasks { task.cancel() } }
}

/// What a page gets of what it asks for: nothing, or the room's messages. It
/// never gets to change the room's state, to write to devices or to fetch
/// the room's files, whatever it asks and whatever the person agreed to.
nonisolated final class WidgetPolicy: WidgetCapabilitiesProvider {
    private let allowsRoomAccess: Bool

    init(allowsRoomAccess: Bool) { self.allowsRoomAccess = allowsRoomAccess }

    func acquireCapabilities(capabilities: WidgetCapabilities) -> WidgetCapabilities {
        func messages(_ filters: [WidgetEventFilter]) -> [WidgetEventFilter] {
            guard allowsRoomAccess else { return [] }
            return filters.filter {
                switch $0 {
                // Taking messages away is not reading or sending them.
                case .messageLikeWithType(let type): type != "m.room.redaction"
                case .roomMessageWithMsgtype: true
                default: false
                }
            }
        }
        return WidgetCapabilities(
            read: messages(capabilities.read), send: messages(capabilities.send), requiresClient: false,
            updateDelayedEvent: false, sendDelayedEvent: false, downloadFiles: false
        )
    }
}

extension MatrixService {
    private static var widgetTypes: [String] { ["m.widget", "im.vector.modular.widgets"] }

    public func widgets(roomId: String) async throws -> [RoomWidget] {
        let state = try await http { try await $0.list(["v3", "rooms", roomId, "state"]) }
        return Self.widgets(in: state)
    }

    static func widgets(in state: [[String: Any]]) -> [RoomWidget] {
        state.compactMap { event in
            guard let type = event["type"] as? String, widgetTypes.contains(type),
                  let key = event["state_key"] as? String, let sender = event["sender"] as? String,
                  let content = event["content"] as? [String: Any], let kind = content["type"] as? String,
                  var url = content["url"] as? String, url.lowercased().hasPrefix("https://") else { return nil }
            // A widget's data stands in its address under its own names.
            for (name, value) in content["data"] as? [String: Any] ?? [:] {
                guard name.wholeMatch(of: /[A-Za-z0-9_]+/) != nil, value is String || value is NSNumber else { continue }
                let text = "\(value)".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                guard let pattern = try? Regex("\\$\(name)(?![A-Za-z0-9_])") else { continue }
                url = url.replacing(pattern, with: { _ in text })
            }
            return RoomWidget(
                id: key, name: content["name"] as? String ?? kind, type: kind, url: url, addedBy: sender, eventType: type
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func canEditWidgets(roomId: String) async -> Bool {
        guard let levels = try? await room(id: roomId)?.getPowerLevels() else { return false }
        return levels.canOwnUserSendState(stateEvent: .custom(value: "im.vector.modular.widgets"))
    }

    public func addWidget(roomId: String, name: String, url: URL) async throws {
        guard let room = room(id: roomId), let userId = userId() else { throw RoomToolError.unavailable }
        guard url.scheme == "https", url.host() != nil else {
            throw MatrixHTTPError(status: 0, code: "", message: "A widget's address has to start with https://.")
        }
        let id = "metrix_\(UUID().uuidString)"
        let content = try JSONSerialization.data(withJSONObject: [
            "id": id, "type": "m.custom", "name": name, "url": url.absoluteString,
            "creatorUserId": userId, "data": [String: String]()
        ])
        _ = try await room.sendStateEventRaw(
            eventType: "im.vector.modular.widgets", stateKey: id, content: String(decoding: content, as: UTF8.self)
        )
    }

    public func removeWidget(_ widget: RoomWidget, roomId: String) async throws {
        guard let room = room(id: roomId) else { throw RoomToolError.unavailable }
        // State cannot be deleted; an empty one is how a widget is taken away.
        _ = try await room.sendStateEventRaw(eventType: widget.eventType, stateKey: widget.id, content: "{}")
    }

    /// - Parameter allowsRoomAccess: Whether the person agreed that the page
    ///   reads and sends messages here.
    public func open(_ widget: RoomWidget, roomId: String, allowsRoomAccess: Bool) async throws -> WidgetConnection {
        guard let room = room(id: roomId) else { throw RoomToolError.unavailable }
        let settings = WidgetSettings(widgetId: widget.id, initAfterContentLoad: false, rawUrl: widget.url)
        let address = try await generateWebviewUrl(
            widgetSettings: settings, room: room,
            props: ClientProperties(clientId: OAuthClientIdentity.redirectScheme, languageTag: nil, theme: nil)
        )
        // A placeholder inside the address could turn it into another server's
        // than the one the person was shown.
        guard let url = URL(string: address), url.scheme == "https", url.host() != nil, url.host() == widget.host else {
            throw RoomToolError.unavailable
        }
        return WidgetConnection(
            url: url, widgetId: widget.id, pair: try makeWidgetDriver(settings: settings), room: room, allowsRoomAccess: allowsRoomAccess
        )
    }
}
