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

    // MARK: Pairing

    private final class Room { var present: Set<String> = ["@a:x", "@b:x"], left: Set<String> = [], events: [[String: String]] = [], now = ContinuousClock.now
        var stretch: UUID? = UUID(), answers = true, identities: [String: String]? = [:], onPost: (() -> Void)? }

    private func keyring(_ room: Room, id: String = "!r") -> ChatKeyring {
        ChatKeyring(room: id) { room.events.append($0); room.onPost?(); return room.answers } members: { 
            room.identities.map { .init(present: room.present, left: room.left, identities: $0) }
        } trust: { room.stretch } clock: { room.now }
    }

    @Test func bothSidesPair() async throws {
        let room = Room(), a = keyring(room), b = keyring(room)
        let keyA = try #require(await a.current()), keyB = try #require(await b.current())
        #expect(a.pair(with: "@b:x", key: keyB) == nil)
        a.receive(from: "@b:x", content: room.events[1])
        b.receive(from: "@a:x", content: room.events[0])
        let one = try #require(a.pair(with: "@b:x", key: keyB)), two = try #require(b.pair(with: "@a:x", key: keyA))
        let endA = ChatPair.End(sender: "@a:x", member: "1"), endB = ChatPair.End(sender: "@b:x", member: "2")
        let sealed = try #require(one.seal(["k": "v"], from: endA, to: endB))
        #expect(two.open(sealed, from: endA, to: endB) == ["k": "v"])
        #expect(two.open(sealed, from: endB, to: endA) == nil)
        #expect(two.open(sealed, from: endA, to: .init(sender: "@b:x", member: "3")) == nil)
        // An event names its sender; another user's key cannot be passed off.
        #expect(a.pair(with: "@c:x", key: keyB) == nil)
    }

    /// A device made up by the homeserver knows its own secret and every
    /// public key, but not the secret of the device it talks to.
    @Test func bothSecretsAreNeeded() async throws {
        let room = Room(), a = keyring(room), fake = keyring(Room())
        let keyA = try #require(await a.current()), keyFake = try #require(await fake.current())
        fake.receive(from: "@a:x", content: ["key": keyA, "secret": Data(count: 32).base64EncodedString()])
        let secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        a.receive(from: "@b:x", content: ["key": keyFake, "secret": secret])
        let one = try #require(a.pair(with: "@b:x", key: keyFake)), two = try #require(fake.pair(with: "@a:x", key: keyA))
        let end = ChatPair.End(sender: "@a:x", member: "1")
        #expect(two.open(try #require(one.seal(["k": "v"], from: end, to: end)), from: end, to: end) == nil)
    }

    /// The SDK shares room keys even with a replaced identity, so nothing may
    /// be posted or used until the change is accepted, and then all is new.
    @Test func unsettledIdentitiesStopEverything() async throws {
        let room = Room(), a = keyring(room)
        let first = try #require(await a.current())
        a.receive(from: "@b:x", content: ["key": keyData(), "secret": keyData()])
        room.stretch = nil
        room.now += .seconds(100)
        #expect(await a.current() == nil)
        #expect(await a.repeatPost() == false)
        #expect(await a.isCurrent() == false)
        #expect(room.events.count == 1)
        room.stretch = UUID()
        #expect(a.posted == nil)
        #expect(try #require(await a.current()) != first)
    }

    /// The SDK reported nothing, but sending showed another identity key.
    @Test func identityFoundChangedByPosting() async throws {
        let room = Room(), a = keyring(room)
        room.onPost = { room.identities = nil }
        #expect(await a.current() == nil)
        room.onPost = nil
        room.identities = ["@b:x": "new"]
        room.now += .seconds(3)
        #expect(await a.current() != nil)
        #expect(room.events[0]["secret"] != room.events[1]["secret"])
        // Accepted elsewhere: the old identity's devices could read the last.
        room.identities = ["@b:x": "newer"]
        room.now += .seconds(10)
        #expect(await a.current() != nil)
        #expect(room.events.count == 3 && room.events[1]["secret"] != room.events[2]["secret"])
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

    /// A post that was not confirmed may have been read all the same.
    @Test func unconfirmedPostIsNotReused() async throws {
        let room = Room(), a = keyring(room)
        room.answers = false
        #expect(await a.current() == nil)
        room.answers = true
        room.now += .seconds(3)
        #expect(await a.current() != nil)
        #expect(room.events[0]["secret"] != room.events[1]["secret"])
    }

    @Test func postsAreLimitedEachHour() async throws {
        let room = Room(), a = keyring(room)
        _ = await a.current()
        for _ in 0..<50 {
            room.now += .seconds(61)
            _ = await a.repeatPost()
        }
        #expect(room.events.count == 11)
    }

    private func keyData() -> String { Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString() }

    @Test func leavingRetiresTheSecret() async throws {
        let room = Room(), a = keyring(room)
        let first = try #require(await a.current())
        room.present.insert("@c:x")
        #expect(await a.current() == first)
        #expect(room.events.count == 1)
        room.present.remove("@c:x")
        // Not at once: posts are spaced out. Until then there is no key to use.
        #expect(await a.current() == nil)
        room.now += .seconds(3)
        let second = try #require(await a.current())
        #expect(second != first)
        #expect(room.events.count == 2 && room.events[0]["secret"] != room.events[1]["secret"])
        // Someone who joined and left between two checks counts as well.
        room.left.insert("@d:x")
        #expect(await a.current() == nil)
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
        _ = rows.add(LiveMessage(body: "", picture: picture), picture: Data([1]), from: "@a:x", after: [])
        let name = picture.name
        let byAnother = rows.withdraw(name, from: "@b:x"), bySender = rows.withdraw(name, from: "@a:x")
        #expect(!byAnother && bySender)
        #expect(rows.isEmpty && rows.pictures.isEmpty)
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
