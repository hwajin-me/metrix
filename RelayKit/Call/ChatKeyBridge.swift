import Foundation
import MatrixRustSDK

/// Posts and receives chat key events in one encrypted room, through the SDK's
/// widget driver: nothing else in the SDK's API hands over custom room events.
/// Unlike ``CallWidgetBridge`` this is no Element Call widget. It may send and
/// receive one event type and nothing else. Events go out as any message does,
/// under the client's own rules for who may read them. The SDK leaves this type
/// out of timelines. A device that may not read them sees an event it cannot
/// decrypt.
@MainActor
final class ChatKeyBridge {
    nonisolated static let eventType = "us.myong.metrix.chat.key.v1"

    private let room: MatrixRustSDK.Room
    private let id = UUID().uuidString
    private let driver: WidgetDriver
    /// Gone once stopped: the driver runs for as long as anything holds this.
    private var handle: WidgetDriverHandle?
    private var tasks: [Task<Void, Never>] = []
    private var isReady = false
    private var queued: [String] = []
    private var waiting: [String: CheckedContinuation<Bool, Never>] = [:]

    private(set) var keyring: ChatKeyring!

    /// Larger rooms use Matrix alone: every member is checked at every use.
    private static let maximumMembers = 200

    /// `identities` gives the accepted identity keys of the users, or nil if
    /// any has changed or cannot be read.
    init(room: MatrixRustSDK.Room, trust: @escaping () -> UUID?,
         identities: @escaping (Set<String>) async -> [String: String]?) throws {
        self.room = room
        let pair = try makeWidgetDriver(settings: WidgetSettings(
            widgetId: id, initAfterContentLoad: false, rawUrl: "https://metrix.invalid/chat"))
        driver = pair.driver
        handle = pair.handle
        keyring = ChatKeyring(room: room.id(), post: { [weak self] content in await self?.post(content) ?? false },
                              members: {
                                  guard var members = await Self.members(of: room), members.present.count <= Self.maximumMembers,
                                        let keys = await identities(members.present) else { return nil }
                                  members.identities = keys
                                  return members
                              }, trust: trust)
    }

    private static func members(of room: MatrixRustSDK.Room) async -> ChatKeyring.Members? {
        guard let list = try? await room.members() else { return nil }
        var members = ChatKeyring.Members(present: [])
        while let chunk = list.nextChunk(chunkSize: 500) {
            for member in chunk {
                switch member.membership {
                case .join, .invite: members.present.insert(member.userId)
                case .leave, .ban: members.left.insert(member.userId)
                default: break
                }
            }
        }
        return members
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
    /// the next chat key event in this room.
    @discardableResult
    func stop() -> [Task<Void, Never>] {
        let ending = tasks
        tasks = []
        queued = []
        for id in Array(waiting.keys) { finish(id, false) }
        guard !ending.isEmpty else { return [] }
        for task in ending { task.cancel() }
        if let json = Self.encode(["api": "fromWidget", "widgetId": id, "requestId": UUID().uuidString,
                                   "action": "supported_api_versions", "data": [String: Any]()]) {
            Task { [handle] in _ = await handle?.send(msg: json) }
        }
        handle = nil
        return ending
    }

    /// `content` holds a secret: it must never be logged.
    private func post(_ content: [String: String]) async -> Bool {
        // The secret must never go out in clear.
        guard !tasks.isEmpty, room.encryptionState() == .encrypted else { return false }
        let request = UUID().uuidString
        guard let json = Self.encode([
            "api": "fromWidget", "widgetId": id, "requestId": request, "action": "send_event",
            "data": ["type": Self.eventType, "content": content] as [String: Any],
        ]) else { return false }
        let timeout = Task { [weak self] in
            try await Task.sleep(for: .seconds(20))
            self?.finish(request, false)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            waiting[request] = continuation
            if isReady { Task { [handle] in _ = await handle?.send(msg: json) } }
            else { queued.append(json) }
        }
    }

    private func finish(_ request: String, _ sent: Bool) { waiting.removeValue(forKey: request)?.resume(returning: sent) }

    private func handleMessage(_ raw: String) async {
        guard var message = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else { return }
        if message["api"] as? String == "fromWidget" {
            guard let request = message["requestId"] as? String, let answer = message["response"] as? [String: Any] else { return }
            return finish(request, answer["event_id"] is String)
        }
        guard message["api"] as? String == "toWidget", message["response"] == nil,
              let action = message["action"] as? String else { return }
        let data = message["data"] as? [String: Any] ?? [:]
        var response: [String: Any] = [:]
        switch action {
        case "capabilities":
            response = ["capabilities": ["send", "receive"].map { "org.matrix.msc2762.\($0).event:\(Self.eventType)" }]
        case "supported_api_versions":
            response = ["supported_versions": ["0.0.1", "0.0.2", "org.matrix.msc2762"]]
        default: break
        }
        message["response"] = response
        if let json = Self.encode(message) { _ = await handle?.send(msg: json) }

        if action == "notify_capabilities" {
            isReady = true
            let waiting = queued
            queued = []
            for json in waiting { _ = await handle?.send(msg: json) }
        } else if action == "send_event", !tasks.isEmpty, data["type"] as? String == Self.eventType,
                  let sender = data["sender"] as? String, let content = data["content"] as? [String: Any] {
            keyring.receive(from: sender, content: content)
        }
    }

    /// Sorted keys put `action` before `data`, which the SDK's parser needs.
    private static func encode(_ value: [String: Any]) -> String? {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
    }
}

nonisolated private final class ChatKeyCapabilities: WidgetCapabilitiesProvider {
    func acquireCapabilities(capabilities: WidgetCapabilities) -> WidgetCapabilities {
        let key = WidgetEventFilter.messageLikeWithType(eventType: ChatKeyBridge.eventType)
        return WidgetCapabilities(read: capabilities.read.filter { $0 == key }, send: capabilities.send.filter { $0 == key },
                                  requiresClient: false, updateDelayedEvent: false, sendDelayedEvent: false,
                                  downloadFiles: false)
    }
}
