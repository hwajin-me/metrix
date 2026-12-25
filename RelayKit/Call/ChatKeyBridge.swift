import Foundation
import MatrixRustSDK

/// Olm-encrypted to-device messages for chat keys, through the SDK's widget
/// driver: it is the only part of the SDK's API that sends them.
/// Unlike ``CallWidgetBridge`` this is no Element Call widget. It may send and
/// receive one event type and nothing else.
///
/// In an encrypted room the driver drops to-device messages that arrive in
/// clear, so `sender` here is the user Olm authenticated.
@MainActor
final class ChatKeyBridge {
    nonisolated static let eventType = "us.myong.metrix.chat.key.v1"

    private let room: MatrixRustSDK.Room
    private let id = UUID().uuidString
    private let driver: WidgetDriver
    /// Gone once stopped: the driver runs for as long as anything holds this.
    private var handle: WidgetDriverHandle?
    private let receive: (_ sender: String, _ content: [String: Any]) -> Void
    private var tasks: [Task<Void, Never>] = []
    private var isReady = false
    private var queued: [String] = []

    init(room: MatrixRustSDK.Room, receive: @escaping (String, [String: Any]) -> Void) throws {
        self.room = room
        self.receive = receive
        let pair = try makeWidgetDriver(settings: WidgetSettings(
            widgetId: id, initAfterContentLoad: false, rawUrl: "https://metrix.invalid/chat"))
        driver = pair.driver
        handle = pair.handle
    }

    func start() {
        guard tasks.isEmpty, let handle else { return }
        tasks = [
            Task { [driver, room] in await driver.run(room: room, capabilitiesProvider: ChatKeyCapabilities()) },
            Task { [weak self, handle] in
                while !Task.isCancelled, let raw = await handle.recv() { await self?.handleMessage(raw) }
            },
        ]
    }

    /// Returns the driver's task and the reader's.
    ///
    /// Cancelling does not wake the SDK's `recv`, so this asks the driver
    /// something it always answers. The reader then ends and lets go of the
    /// handle. The driver itself only notices at its next delivery, which is
    /// the next chat key message to this device from any room.
    @discardableResult
    func stop() -> [Task<Void, Never>] {
        let ending = tasks
        tasks = []
        queued = []
        guard !ending.isEmpty else { return [] }
        for task in ending { task.cancel() }
        if let json = Self.encode(["api": "fromWidget", "widgetId": id, "requestId": UUID().uuidString,
                                   "action": "supported_api_versions", "data": [String: Any]()]) {
            Task { [handle] in _ = await handle?.send(msg: json) }
        }
        handle = nil
        return ending
    }

    /// `content` holds a key: it must never be logged.
    func send(_ content: [String: Any], user: String, device: String) async {
        var content = content
        content["room_id"] = room.id()
        guard let json = Self.encode([
            "api": "fromWidget", "widgetId": id, "requestId": UUID().uuidString, "action": "send_to_device",
            "data": ["type": Self.eventType, "encrypted": true, "messages": [user: [device: content]]] as [String: Any],
        ]) else { return }
        if isReady { _ = await handle?.send(msg: json) }
        else if queued.count < 64 { queued.append(json) }
    }

    private func handleMessage(_ raw: String) async {
        guard var message = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
              message["api"] as? String == "toWidget", message["response"] == nil,
              let action = message["action"] as? String else { return }
        let data = message["data"] as? [String: Any] ?? [:]
        var response: [String: Any] = [:]
        switch action {
        case "capabilities":
            response = ["capabilities": ["send", "receive"].map { "org.matrix.msc3819.\($0).to_device:\(Self.eventType)" }]
        case "supported_api_versions":
            response = ["supported_versions": ["0.0.1", "0.0.2", "org.matrix.msc3819"]]
        default: break
        }
        message["response"] = response
        if let json = Self.encode(message) { _ = await handle?.send(msg: json) }

        if action == "notify_capabilities" {
            isReady = true
            let waiting = queued
            queued = []
            for json in waiting { _ = await handle?.send(msg: json) }
        } else if action == "send_to_device", !tasks.isEmpty, data["type"] as? String == Self.eventType,
                  let sender = data["sender"] as? String, let content = data["content"] as? [String: Any],
                  content["room_id"] as? String == room.id() {
            receive(sender, content)
        }
    }

    /// Sorted keys put `action` before `data`, which the SDK's parser needs.
    private static func encode(_ value: [String: Any]) -> String? {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
    }
}

nonisolated private final class ChatKeyCapabilities: WidgetCapabilitiesProvider {
    func acquireCapabilities(capabilities: WidgetCapabilities) -> WidgetCapabilities {
        let key = WidgetEventFilter.toDevice(eventType: ChatKeyBridge.eventType)
        return WidgetCapabilities(read: capabilities.read.filter { $0 == key }, send: capabilities.send.filter { $0 == key },
                                  requiresClient: false, updateDelayedEvent: false, sendDelayedEvent: false,
                                  downloadFiles: false)
    }
}
