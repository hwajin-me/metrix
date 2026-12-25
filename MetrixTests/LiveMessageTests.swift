import CryptoKit
import Foundation
import RelayInterface
import Testing
@testable import RelayKit

struct LiveMessageTests {
    private let room = "!r:example.com"
    private let picture = LiveMessage.Media(name: "a.png", mimetype: "image/png", width: 1, height: 1)

    private func pair() -> (LiveSealer, LiveOpener) {
        let sealer = LiveSealer()
        var opener = LiveOpener()
        opener.install(sealer.key, epoch: sealer.epoch, after: 0)
        return (sealer, opener)
    }

    @Test func sealedRoundTrip() throws {
        var (sealer, opener) = pair()
        let bytes = Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0) })
        let message = LiveMessage(kind: .image, body: "안녕 \"hi\"", replyTo: "$e", media: picture)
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
        #expect(LiveFrame.unpack(try LiveFrame.pack(.init(kind: .image, body: "", media: picture), picture: nil)) == nil)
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

    // MARK: Pairing

    private final class Room {
        var given: [(content: [String: String], user: String, device: String)] = []
        var members: [String: ChatKeyring.Member] = ["@a:x": .init(isPresent: true, identity: "a"), "@b:x": .init(isPresent: true, identity: "b"),
                                                     "@c:x": .init(isPresent: true, identity: "c")]
        var stretch: UUID? = UUID(), signed: Bool? = true, now = ContinuousClock.now
        var onGive: (() -> Void)?
        var asked: [[String: Set<String>]] = []
    }

    private func keyring(_ room: Room) -> ChatKeyring {
        ChatKeyring(room: "!r", give: { room.given.append(($0, $1, $2)); room.onGive?(); return true },
                    member: { room.members[$0] }, areTrusted: { room.asked.append($0); return room.signed }, trust: { room.stretch }, clock: { room.now })
    }

    @Test func signedOutDeviceEndsTheKey() async throws {
        let room = Room(), a = keyring(room)
        let first = try #require(await a.current())
        #expect(await a.share(with: "@b:x", device: "B"))
        #expect(await a.share(with: "@b:x", device: "B2"))
        room.now = room.now.advanced(by: .seconds(100))
        #expect(await a.current() == first)
        #expect(room.asked.last == ["@b:x": ["B", "B2"]])
        // No answer: the last one counts for a while only.
        room.signed = nil
        room.now = room.now.advanced(by: .seconds(200))
        #expect(await a.current() == first)
        room.now = room.now.advanced(by: .seconds(150))
        let without = await a.current()
        #expect(without != nil && without != first)
        #expect(await a.share(with: "@b:x", device: "B") == false)
        // It is back.
        room.signed = true
        room.now = room.now.advanced(by: .seconds(10))
        #expect(await a.share(with: "@b:x", device: "B"))
        room.now = room.now.advanced(by: .seconds(100))
        // One is gone: everyone starts over.
        room.signed = false
        let next = await a.current()
        #expect(next != without)
        #expect(await a.share(with: "@b:x", device: "B2") == false)
    }

    @Test func oneUserCannotAskForManyDevices() async throws {
        let room = Room(), a = keyring(room)
        _ = await a.current()
        for index in 0..<40 { _ = await a.share(with: "@b:x", device: "D\(index)") }
        #expect(room.given.count == 16)
        #expect(await a.share(with: "@c:x", device: "C"))
    }

    @Test func unreachableServerIsNoAnswer() {
        let failed = Data(#"{"failures":{"x":{}},"device_keys":{}}"#.utf8)
        #expect(DeviceTrust.areSigned(["@b:x": ["B"]], masterKeys: ["@b:x": "k"], response: failed) == nil)
        #expect(DeviceTrust.areSigned(["@b:y": ["B"]], masterKeys: ["@b:y": "k"], response: failed) == false)
    }

    @Test func bothSidesPair() async throws {
        let room = Room(), a = keyring(room), b = keyring(room)
        let keyA = try #require(await a.current()), keyB = try #require(await b.current())
        #expect(await a.share(with: "@b:x", device: "B"))
        #expect(await b.share(with: "@a:x", device: "A"))
        #expect(room.given.map(\.device) == ["B", "A"])
        #expect(a.pair(with: "@b:x", key: keyB) == nil)
        a.receive(from: "@b:x", content: room.given[1].content)
        b.receive(from: "@a:x", content: room.given[0].content)
        let one = try #require(a.pair(with: "@b:x", key: keyB)), two = try #require(b.pair(with: "@a:x", key: keyA))
        let endA = ChatPair.End(sender: "@a:x", member: "1"), endB = ChatPair.End(sender: "@b:x", member: "2")
        let sealed = try #require(one.seal(["k": "v"], from: endA, to: endB))
        #expect(two.open(sealed, from: endA, to: endB) == ["k": "v"])
        #expect(two.open(sealed, from: endB, to: endA) == nil)
        #expect(two.open(sealed, from: endA, to: .init(sender: "@b:x", member: "3")) == nil)
        #expect(a.pair(with: "@c:x", key: keyB) == nil)
    }

    @Test func onlySignedDevicesOfMembersAreGivenKeys() async throws {
        let room = Room(), a = keyring(room)
        _ = await a.current()
        room.signed = false
        #expect(await a.share(with: "@b:x", device: "B") == false)
        room.signed = nil
        #expect(await a.share(with: "@b:x", device: "B2") == false)
        room.signed = true
        room.members["@c:x"]?.isPresent = false
        #expect(await a.share(with: "@c:x", device: "C") == false)
        #expect(await a.share(with: "@d:x", device: "D") == false)
        room.stretch = nil
        #expect(await a.share(with: "@b:x", device: "B3") == false)
        #expect(room.given.isEmpty)
    }

    @Test func leavingOrChangingRetiresTheSecret() async throws {
        let room = Room(), a = keyring(room)
        let first = try #require(await a.current())
        #expect(await a.share(with: "@b:x", device: "B"))
        #expect(await a.current() == first)
        // Someone who was given nothing does not matter.
        room.members["@c:x"]?.isPresent = false
        #expect(await a.current() == first)
        room.members["@b:x"]?.isPresent = false
        let second = try #require(await a.current())
        #expect(second != first)
        room.members["@b:x"] = .init(isPresent: true, identity: "b")
        #expect(await a.share(with: "@b:x", device: "B"))
        room.members["@b:x"]?.identity = "new"
        let third = try #require(await a.current())
        #expect(third != second)
        // Any member's change, even one accepted at once, starts over.
        room.stretch = nil
        #expect(await a.current() == nil && a.ready == nil)
        room.stretch = UUID()
        #expect(await a.current() != third)
    }

    @Test func identityFoundChangedBySending() async throws {
        let room = Room(), a = keyring(room)
        let first = try #require(await a.current())
        room.onGive = { room.members["@b:x"] = nil }
        #expect(await a.share(with: "@b:x", device: "B") == false)
        #expect(a.ready != first)
    }

    @Test func repeatsAreSpacedOut() async throws {
        let room = Room(), a = keyring(room)
        _ = await a.current()
        for _ in 0..<600 {
            _ = await a.share(with: "@b:x", device: "B")
            room.now += .seconds(1)
        }
        #expect(room.given.count <= 9)
    }

    @Test func pinsRememberTheAcceptedKey() throws {
        let name = "pins." + UUID().uuidString, store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let pins = IdentityPins(account: "@me:x", store: store)
        #expect(pins.matches("@b:x", "one"))
        #expect(!pins.matches("@b:x", "two"))
        let later = IdentityPins(account: "@me:x", store: store)
        #expect(!later.matches("@b:x", "two"))
        later.accept("@b:x", "two")
        #expect(later.matches("@b:x", "two") && !later.matches("@b:x", "one"))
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
        let one = LiveMessage(kind: .image, body: "", media: picture)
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
        let one = rows.merge(into: shown).count
        #expect(one == 1)
        // The same words sent again are another message.
        var again = LiveRows()
        _ = again.add(LiveMessage(body: "ok"), picture: Data(), from: "@a:x", after: shown)
        let two = again.merge(into: shown).count
        #expect(two == 2)
    }

    @Test func discardedMessageIsWithdrawn() {
        var rows = LiveRows()
        _ = rows.add(LiveMessage(kind: .image, body: "", media: picture), picture: Data([1]), from: "@a:x", after: [])
        let name = picture.name
        let byAnother = rows.withdraw(name, from: "@b:x"), bySender = rows.withdraw(name, from: "@a:x")
        #expect(!byAnother && bySender)
        #expect(rows.isEmpty && rows.pictures.isEmpty)
    }

    // MARK: Every kind of event

    private func row(_ id: String, _ body: String, by sender: String = "@a:x", kind: TimelineMessage.Kind = .text) -> TimelineMessage {
        TimelineMessage(id: id, senderID: sender, body: body, timestamp: .now, isOutgoing: false, kind: kind)
    }

    @Test func everyKindBecomesARowAndGivesWay() throws {
        let all: [(LiveMessage, TimelineMessage.Kind)] = [
            (.init(body: "**b**", formattedBody: "<b>b</b>"), .text), (.init(kind: .emote, body: "waves"), .emote),
            (.init(kind: .notice, body: "n"), .notice), (.init(kind: .image, media: picture), .image),
            (.init(kind: .audio, media: .init(name: "v.ogg", mimetype: "audio/ogg", duration: 2, isVoice: true, waveform: [1, 2])), .audio),
            (.init(kind: .video, media: .init(name: "v.mp4", mimetype: "video/mp4")), .video),
            (.init(kind: .file, media: .init(name: "f.pdf", mimetype: nil)), .file),
            (.init(kind: .sticker, media: .init(name: "s", mimetype: nil, url: "mxc://x/s")), .sticker),
            (.init(kind: .location, body: "Here", geoURI: "geo:1,2"), .location),
            (.init(kind: .poll, body: "Q", poll: .init(answers: [.init(id: "1", text: "A")], maxSelections: 1, isDisclosed: true)), .poll),
        ]
        for (message, kind) in all {
            let data = message.kind.carriesData ? Data([1]) : nil
            let (back, bytes) = try #require(LiveFrame.unpack(try LiveFrame.pack(message, picture: data)))
            #expect(back == message && bytes == data ?? Data())
            var rows = LiveRows()
            let isNew = rows.add(back, picture: bytes, from: "@a:x", after: [])
            let shown = rows.merge(into: [])
            #expect(isNew && shown.count == 1 && shown.first?.kind == kind && shown.first?.isLive == true)
            // The event itself takes its place.
            var event = row("$1", shown[0].body, kind: kind)
            event.mediaInfo = shown[0].mediaInfo
            event.location = shown[0].location
            event.poll = shown[0].poll
            let after = rows.merge(into: [event])
            #expect(after == [event] && rows.isEmpty)
        }
    }

    @Test func changesShowAndAreConfirmedOrUndone() throws {
        var poll = row("$p", "Q", kind: .poll)
        poll.poll = .init(question: "Q", answers: [.init(id: "1", text: "A", voterIDs: []), .init(id: "2", text: "B", voterIDs: ["@b:x"])],
                          maxSelections: 1, isDisclosed: true, endedAt: nil)
        let base = [row("$1", "old"), poll]
        func shown(_ message: LiveMessage, by sender: String, moderates: Bool = false) -> [TimelineMessage] {
            var rows = LiveRows()
            _ = rows.add(message, picture: Data(), from: sender, moderates: moderates, after: base)
            let result = rows.merge(into: base)
            // Undone if the event never comes.
            #expect(rows.matrix(from: result) == base)
            _ = rows.expire(clock: .now.advanced(by: .seconds(31)))
            let later = rows.merge(into: rows.matrix(from: result))
            #expect(later == base)
            return result
        }
        let edit = LiveMessage(kind: .edit, body: "new", target: "$1")
        #expect(shown(edit, by: "@a:x")[0].body == "new" && shown(edit, by: "@a:x")[0].isEdited)
        #expect(shown(edit, by: "@b:x") == base)
        let like = LiveMessage(kind: .reaction, target: "$1", values: ["👍"])
        #expect(shown(like, by: "@b:x")[0].reactions.first?.senderIDs == ["@b:x"])
        let delete = LiveMessage(kind: .redaction, target: "$1")
        #expect(shown(delete, by: "@a:x")[0].kind == .redacted)
        #expect(shown(delete, by: "@b:x") == base)
        #expect(shown(delete, by: "@b:x", moderates: true)[0].kind == .redacted)
        let vote = shown(.init(kind: .vote, target: "$p", values: ["1"]), by: "@b:x")[1].poll
        #expect(vote?.answers.map(\.voterIDs) == [["@b:x"], []])
        #expect(shown(.init(kind: .vote, target: "$p", values: ["1", "2"]), by: "@b:x") == base)
        #expect(shown(.init(kind: .endPoll, target: "$p"), by: "@a:x")[1].poll?.hasEnded == true)
        #expect(shown(.init(kind: .endPoll, target: "$p"), by: "@b:x") == base)
        #expect(shown(.init(kind: .receipt, target: "$p"), by: "@b:x")[1].readByUserIds == ["@b:x"])

        // Once Matrix shows the same, nothing is left on top.
        var rows = LiveRows()
        _ = rows.add(edit, picture: Data(), from: "@a:x", after: base)
        var edited = base
        edited[0].body = "new"
        edited[0].isEdited = true
        let confirmed = rows.merge(into: edited)
        #expect(confirmed == edited && rows.isEmpty)
    }

    @Test func malformedEventsAreRefused() {
        let bad: [LiveMessage] = [
            .init(kind: .edit, body: "x"), .init(body: "x", target: "$1"), .init(kind: .reaction, target: "$1"),
            .init(kind: .edit, body: "x", target: "1"), .init(kind: .sticker, media: .init(name: "s", mimetype: nil, url: "https://x")),
            .init(kind: .image, media: .init(name: "s", mimetype: nil, url: "mxc://x/y")), .init(kind: .location, geoURI: "http://x"),
            .init(kind: .poll, body: "Q", poll: .init(answers: [], maxSelections: 1, isDisclosed: true)), .init(body: "x", thread: "t"),
            .init(kind: .audio, media: .init(name: "a", mimetype: nil, duration: -1)),
            .init(kind: .audio, media: .init(name: "a", mimetype: nil, duration: 1e30)),
            .init(kind: .image, media: .init(name: "a", mimetype: nil, width: .max, height: 1)),
            .init(kind: .image, media: .init(name: "a", mimetype: nil, width: 1, height: 0)),
            .init(kind: .file, media: .init(name: "a", mimetype: nil, size: .max)),
            .init(kind: .endPoll, target: "$1", sent: 1e300),
            .init(kind: .poll, body: "Q", poll: .init(answers: [.init(id: "1", text: "A"), .init(id: "1", text: "B")], maxSelections: 1, isDisclosed: true)),
        ]
        for message in bad { #expect(!message.isValid) }
    }

    @Test func withdrawalCanComeFirst() {
        var rows = LiveRows()
        let clock = ContinuousClock.now, message = LiveMessage(kind: .image, media: picture)
        let found = rows.withdraw(picture.name, from: "@a:x", clock: clock)
        let isShown = rows.add(message, picture: Data([1]), from: "@a:x", after: [], clock: clock)
        #expect(!found && !isShown && rows.isEmpty)
        let isNext = rows.add(LiveMessage(kind: .image, media: picture), picture: Data([1]), from: "@a:x", after: [], clock: clock)
        #expect(isNext)
    }

    /// A row can get a bridge status while a live change is shown on it.
    @Test func otherUpdatesKeepTheOriginal() {
        let base = [row("$1", "old")]
        var rows = LiveRows()
        _ = rows.add(.init(kind: .edit, body: "new", target: "$1"), picture: Data(), from: "@a:x", after: base)
        var shown = rows.merge(into: base)
        rows.note("$1") { $0.uploadProgress = 0.5 }
        shown[0].uploadProgress = 0.5
        let restored = rows.matrix(from: shown)
        #expect(restored[0].body == "old" && restored[0].uploadProgress == 0.5)
    }

    @Test func ownRowsAreCopied() throws {
        var poll = row("t", "Q", kind: .poll)
        poll.poll = .init(question: "Q", answers: [.init(id: "1", text: "A", voterIDs: [])], maxSelections: 1, isDisclosed: false, endedAt: nil)
        var file = row("t", "f.pdf", kind: .file)
        file.mediaInfo = .init(mxcURL: "", filename: "f.pdf", size: 5, caption: "c")
        var place = row("t", "geo", kind: .location)
        place.location = .init(geoURI: "geo:1,2", description: nil)
        for source in [row("t", "x"), row("t", "x", kind: .emote), poll, file, place] {
            let copy = try #require(TimelineViewModel.liveCopy(source, thread: "$t"))
            #expect(copy.isValid && copy.thread == "$t")
        }
        #expect(TimelineViewModel.liveCopy(row("t", "a.png", kind: .image), thread: nil) == nil)
    }

    @Test func picturesAndExpiry() throws {
        var rows = LiveRows()
        let message = LiveMessage(kind: .image, body: "", media: picture)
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
