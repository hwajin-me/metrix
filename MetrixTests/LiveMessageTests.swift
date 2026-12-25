import CryptoKit
import Foundation
import RelayInterface
import Testing
@testable import RelayKit

struct LiveMessageTests {
    private let room = "!r:example.com"
    private let picture = LiveMessage.Picture(name: "a.png", mimetype: "image/png", width: 1, height: 1)

    private func pair() -> (LiveSealer, LiveOpener) {
        let sealer = LiveSealer()
        var opener = LiveOpener()
        opener.install(sealer.key, epoch: sealer.epoch, after: 0)
        return (sealer, opener)
    }

    @Test func sealedRoundTrip() throws {
        var (sealer, opener) = pair()
        let bytes = Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0) })
        let message = LiveMessage(body: "안녕 \"hi\"", replyTo: "$e", picture: picture)
        let wire = try sealer.seal(LiveFrame.pack(message, picture: bytes), room: room, sender: "@a:x", member: "m").encoded()
        #expect(wire.range(of: Data("안녕".utf8)) == nil)
        let frame = try #require(LiveFrame(wire))
        let opened = opener.open(frame, room: room)
        let payload = try #require(opened)
        let (got, data) = try #require(LiveFrame.unpack(payload))
        #expect(got == message)
        #expect(data == bytes)
    }

    @Test func rejectsReplayTamperingAndWrongContext() throws {
        var (sealer, opener) = pair()
        let first = try sealer.seal(LiveFrame.pack(.init(body: "1"), picture: nil), room: room, sender: "@a:x", member: "m")
        let second = try sealer.seal(LiveFrame.pack(.init(body: "2"), picture: nil), room: room, sender: "@a:x", member: "m")
        let r1 = opener.open(second, room: room)
        #expect(r1 != nil)
        let r2 = opener.open(first, room: "!other:x")
        #expect(r2 == nil)
        var header = first.header
        header = .init(kind: .message, sender: "@b:x", member: "m", epoch: header.epoch, counter: header.counter)
        let r3 = opener.open(LiveFrame(header: header, payload: first.payload), room: room)
        #expect(r3 == nil)
        var altered = first.payload
        altered[altered.count - 1] ^= 1
        let r4 = opener.open(LiveFrame(header: first.header, payload: altered), room: room)
        #expect(r4 == nil)
        // A picture can finish after a later text, so order is not enforced.
        let r5 = opener.open(first, room: room)
        #expect(r5 != nil)
        let r6 = opener.open(first, room: room)
        #expect(r6 == nil)
        // Unsealed frames never pass in an encrypted room.
        let clear = LiveFrame(header: .init(kind: .message, sender: "@a:x", member: "m"),
                              payload: try LiveFrame.pack(.init(body: "x"), picture: nil))
        let r7 = opener.open(clear, room: room)
        #expect(r7 == nil)
    }

    @Test func rotationRetiresOldKeys() throws {
        var (sealer, opener) = pair()
        let old = sealer.key
        sealer.rotate()
        let frame = try sealer.seal(LiveFrame.pack(.init(body: "new"), picture: nil), room: room, sender: "@a:x", member: "m")
        let r8 = opener.open(frame, room: room)
        #expect(r8 == nil)
        opener.install(sealer.key, epoch: sealer.epoch, after: 0)
        opener.install(old, epoch: 0, after: 0)
        let r9 = opener.open(frame, room: room)
        #expect(r9 != nil)
    }

    @Test func newcomerCannotOpenEarlierFrames() throws {
        var sealer = LiveSealer()
        let before = try sealer.seal(LiveFrame.pack(.init(body: "old"), picture: nil), room: room, sender: "@a:x", member: "m")
        var opener = LiveOpener()
        opener.install(sealer.key, epoch: sealer.epoch, after: sealer.counter)
        let after = try sealer.seal(LiveFrame.pack(.init(body: "new"), picture: nil), room: room, sender: "@a:x", member: "m")
        #expect(opener.open(before, room: room) == nil)
        let opened = opener.open(after, room: room)
        #expect(opened != nil)
    }

    @Test func malformedFrames() throws {
        #expect(LiveFrame(Data()) == nil)
        #expect(LiveFrame(Data([255, 255, 255, 255, 1])) == nil)
        #expect(LiveFrame(Data([0, 0, 0, 9, 1])) == nil)
        // A picture without bytes, and bytes without a picture.
        #expect(LiveFrame.unpack(try LiveFrame.pack(.init(body: "", picture: picture), picture: nil)) == nil)
        #expect(LiveFrame.unpack(try LiveFrame.pack(.init(body: "x"), picture: Data([1]))) == nil)
        #expect(LiveFrame.unpack(try LiveFrame.pack(.init(body: ""), picture: nil)) == nil)
    }

    // MARK: Device trust

    private func signed(_ object: [String: Any], user: String, by key: Curve25519.Signing.PrivateKey) throws -> [String: Any] {
        let text = try #require(DeviceTrust.canonical(object))
        var out = object
        out["signatures"] = [user: ["ed25519:" + name(key): unpadded(try key.signature(for: Data(text.utf8)))]]
        out["unsigned"] = ["device_display_name": "x"]
        return out
    }
    private func unpadded(_ data: Data) -> String { data.base64EncodedString().replacingOccurrences(of: "=", with: "") }
    private func name(_ key: Curve25519.Signing.PrivateKey) -> String { unpadded(key.publicKey.rawRepresentation) }

    @Test func onlyCrossSignedDevices() throws {
        let user = "@a:x", master = Curve25519.Signing.PrivateKey(), own = Curve25519.Signing.PrivateKey()
        let stranger = Curve25519.Signing.PrivateKey()
        func response(selfSignedBy: Curve25519.Signing.PrivateKey, deviceSignedBy: Curve25519.Signing.PrivateKey) throws -> Data {
            let signing = try signed(["user_id": user, "usage": ["self_signing"], "keys": ["ed25519:" + name(own): name(own)]],
                                     user: user, by: selfSignedBy)
            let device = try signed(["user_id": user, "device_id": "D", "algorithms": ["m.olm.v1"],
                                     "keys": ["ed25519:D": "k", "curve25519:D": "c"]], user: user, by: deviceSignedBy)
            return try JSONSerialization.data(withJSONObject: ["self_signing_keys": [user: signing],
                                                               "device_keys": [user: ["D": device]]])
        }
        func check(_ data: Data, device: String = "D", key: Curve25519.Signing.PrivateKey? = nil) -> Bool {
            DeviceTrust.isSigned(user: user, device: device, masterKey: name(key ?? master), response: data)
        }
        let good = try response(selfSignedBy: master, deviceSignedBy: own)
        #expect(check(good))
        #expect(!check(good, device: "E"))
        #expect(!check(good, key: stranger))
        #expect(!check(try response(selfSignedBy: stranger, deviceSignedBy: own)))
        #expect(!check(try response(selfSignedBy: master, deviceSignedBy: stranger)))
        #expect(!check(Data("{}".utf8)))
    }

    @Test func canonicalOrderIsByCodePoint() {
        #expect(DeviceTrust.canonical(["b": "1", "B": "2", "a10": "3", "a9": "4", "é": "\n/"])
            == #"{"B":"2","a10":"3","a9":"4","b":"1","é":"\n/"}"#)
        #expect(DeviceTrust.canonical(["a": 1.5]) == nil)
    }

    // MARK: Rows

    private func event(_ id: String, _ body: String, at date: Date = .now, sender: String = "@a:x") -> TimelineMessage {
        TimelineMessage(id: id, eventID: id, senderID: sender, body: body, timestamp: date, isOutgoing: false)
    }

    @Test func eachEventReplacesOneRow() {
        var rows = LiveRows()
        let old = event("$old", "ok", at: .now.addingTimeInterval(-60))
        let one = LiveMessage(body: "ok"), two = LiveMessage(body: "ok")
        let r10 = rows.add(one, picture: Data(), from: "@a:x", after: [old])
        #expect(r10)
        let r11 = rows.add(one, picture: Data(), from: "@a:x", after: [old])
        #expect(!r11)
        let r12 = rows.add(two, picture: Data(), from: "@a:x", after: [old])
        #expect(r12)
        let r13 = rows.merge(into: [old])
        #expect(r13.count == 3)
        let first = event("$1", "ok")
        let r14 = rows.merge(into: [old, first, event("$x", "ok", sender: "@b:x")]).filter(LiveRows.isLive)
        #expect(r14.count == 1)
        let r15 = rows.merge(into: [old, first]).filter(LiveRows.isLive)
        #expect(r15.count == 1)
        let r16 = rows.merge(into: [old, first, event("$2", "ok")]).filter(LiveRows.isLive)
        #expect(r16.isEmpty)
        #expect(rows.isEmpty)
    }

    @Test func sendersCannotShareAnID() {
        var rows = LiveRows()
        let one = LiveMessage(body: "", picture: picture)
        _ = rows.add(one, picture: Data([1]), from: "@a:x", after: [])
        _ = rows.add(one, picture: Data([2]), from: "@b:x", after: [])
        let shown = rows.merge(into: [])
        #expect(Set(shown.map(\.id)).count == 2)
        #expect(shown.map { rows.pictures[$0.mediaInfo?.mxcURL ?? ""] } == [Data([1]), Data([2])])
        #expect(shown.allSatisfy { $0.isLive })
    }

    @Test func clockSkewStillMatchesANewEvent() {
        var rows = LiveRows()
        _ = rows.add(LiveMessage(body: "ok"), picture: Data(), from: "@a:x", after: [])
        let late = rows.merge(into: [event("$1", "ok", at: .now.addingTimeInterval(-300))])
        #expect(late.count == 1)
    }

    /// A copy held up behind a picture finds the event shown before it.
    @Test func lateCopyMatchesItsEvent() {
        var message = LiveMessage(body: "ok")
        message.sent = Date.now.addingTimeInterval(-41).timeIntervalSince1970
        let shown = [event("$1", "ok", at: .now.addingTimeInterval(-40))]
        var rows = LiveRows()
        _ = rows.add(message, picture: Data(), from: "@a:x", after: shown)
        #expect(rows.merge(into: shown).count == 1)
        // The same words sent again are another message.
        var again = LiveRows()
        _ = again.add(LiveMessage(body: "ok"), picture: Data(), from: "@a:x", after: shown)
        #expect(again.merge(into: shown).count == 2)
    }

    @Test func picturesAndExpiry() throws {
        var rows = LiveRows()
        let message = LiveMessage(body: "", picture: picture)
        let r17 = rows.add(message, picture: Data([1, 2]), from: "@a:x", after: [])
        #expect(r17)
        let shown = rows.merge(into: [])
        let row = try #require(shown.first)
        #expect(row.kind == .image)
        let url = try #require(row.mediaInfo?.mxcURL)
        #expect(rows.pictures[url] == Data([1, 2]))
        let later = ContinuousClock.now.advanced(by: .seconds(60))
        let early = rows.expire(clock: later)
        #expect(!early)
        let expired = rows.expire(clock: later.advanced(by: .seconds(60)))
        #expect(expired)
        #expect(rows.pictures.isEmpty)
    }
}
