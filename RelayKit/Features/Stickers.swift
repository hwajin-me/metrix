// Stickers.swift
//
// Sending stickers from image packs (MSC2545): the account's own, and the
// packs of the room. The account's own can be added to here, and other
// clients that know the proposal show the same ones.

import Foundation
import MatrixRustSDK
import RelayInterface

public struct Sticker: Identifiable, Sendable, Hashable {
    public let id: String
    public let body: String
    public let url: String
    public let width: Int?
    public let height: Int?
    public let mimeType: String?
    public let size: Int?
}

public struct StickerPack: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let isOwn: Bool
    public let stickers: [Sticker]
}

public protocol StickerSending {
    func send(_ sticker: Sticker) async throws
}

extension TimelineViewModel: StickerSending {
    public func send(_ sticker: Sticker) async throws {
        var info: [String: Any] = [:]
        info["w"] = sticker.width
        info["h"] = sticker.height
        info["mimetype"] = sticker.mimeType
        info["size"] = sticker.size
        var content: [String: Any] = ["body": sticker.body, "url": sticker.url, "info": info]
        if let threadRootEventId {
            content["m.relates_to"] = ["rel_type": "m.thread", "event_id": threadRootEventId]
        }
        let json = try JSONSerialization.data(withJSONObject: content)
        // Encrypted by the SDK in an encrypted room.
        try await room.sendRaw(eventType: "m.sticker", content: String(decoding: json, as: UTF8.self))
        publishLive?(LiveMessage(kind: .sticker, thread: threadRootEventId, media: .init(
            name: sticker.body, mimetype: sticker.mimeType, width: sticker.width.map { UInt64($0) },
            height: sticker.height.map { UInt64($0) }, size: sticker.size.map { UInt64($0) }, url: sticker.url)), nil)
    }
}

extension MatrixService {
    private static var ownPack: String { "im.ponies.user_emotes" }
    private static var roomPack: String { "im.ponies.room_emotes" }

    public func stickerPacks(roomId: String) async throws -> [StickerPack] {
        guard let client = currentClient else { throw RoomToolError.unavailable }
        var packs = [Self.pack(try await ownPackContent(client), id: "own", fallbackName: "My Stickers", isOwn: true)]
        let state = try await http { try await $0.list(["v3", "rooms", roomId, "state"]) }
        // Another account by now: these would be one's stickers with the
        // other's room.
        guard self.client === client else { throw RoomToolError.unavailable }
        for event in state where event["type"] as? String == Self.roomPack {
            guard let key = event["state_key"] as? String, let content = event["content"] as? [String: Any] else { continue }
            let pack = Self.pack(content, id: "room/\(key)", fallbackName: key.isEmpty ? "This Room" : key, isOwn: false)
            if !pack.stickers.isEmpty { packs.append(pack) }
        }
        return packs
    }

    static func pack(_ content: [String: Any], id: String, fallbackName: String, isOwn: Bool) -> StickerPack {
        let about = content["pack"] as? [String: Any] ?? [:]
        let images = content["images"] as? [String: [String: Any]] ?? [:]
        let stickers = images.compactMap { code, image -> Sticker? in
            // Without a usage, the image takes the pack's; without that, it is for both.
            let usage = image["usage"] as? [String] ?? about["usage"] as? [String] ?? []
            guard usage.isEmpty || usage.contains("sticker"),
                  let url = image["url"] as? String, url.hasPrefix("mxc://") else { return nil }
            let info = image["info"] as? [String: Any] ?? [:]
            return Sticker(
                id: code, body: image["body"] as? String ?? code, url: url,
                width: info["w"] as? Int, height: info["h"] as? Int,
                mimeType: info["mimetype"] as? String, size: info["size"] as? Int
            )
        }
        return StickerPack(
            id: id, name: about["display_name"] as? String ?? fallbackName, isOwn: isOwn,
            stickers: stickers.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
        )
    }

    /// Uploads an image and adds it to the account's own pack. It is not
    /// encrypted there: whoever has a sticker's address can see it.
    public func addSticker(name: String, data: Data, mimeType: String, width: Int, height: Int) async throws {
        guard let client = currentClient else { throw RoomToolError.unavailable }
        let url = try await client.uploadMedia(mimeType: mimeType, data: data, progressWatcher: nil)
        // The same client throughout: the upload may outlast the session.
        try await editOwnPack(client) { images in
            let base = name.isEmpty ? "sticker" : name
            var code = base
            var number = 2
            while images[code] != nil {
                code = "\(base)-\(number)"
                number += 1
            }
            images[code] = [
                "url": url, "body": base, "usage": ["sticker"],
                "info": ["w": width, "h": height, "mimetype": mimeType, "size": data.count] as [String: Any]
            ] as [String: Any]
        }
    }

    public func removeSticker(_ sticker: Sticker) async throws {
        guard let client = currentClient else { throw RoomToolError.unavailable }
        try await editOwnPack(client) { $0[sticker.id] = nil }
    }

    private func ownPackContent(_ client: ClientProxy) async throws -> [String: Any] {
        guard let json = try await client.client.accountData(eventType: Self.ownPack) else { return [:] }
        // Content that cannot be read must not be taken for an empty pack: the
        // next change would replace it.
        guard let content = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw RoomToolError.unavailable
        }
        return content
    }

    /// Changes the images and leaves the rest of the pack, and fields Metrix
    /// does not know, as they are.
    private func editOwnPack(
        _ client: ClientProxy, _ change: (inout [String: Any]) -> Void
    ) async throws {
        var content = try await ownPackContent(client)
        var images = content["images"] as? [String: Any] ?? [:]
        change(&images)
        content["images"] = images
        let json = try JSONSerialization.data(withJSONObject: content)
        try await client.client.setAccountData(eventType: Self.ownPack, content: String(decoding: json, as: UTF8.self))
    }
}
