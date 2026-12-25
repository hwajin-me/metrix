import CryptoKit
import Foundation

/// A message or picture sent over the chat data channel. Matrix still delivers
/// and stores the real event, which replaces this one when it arrives.
nonisolated struct LiveMessage: Codable, Sendable, Equatable {
    struct Picture: Codable, Sendable, Equatable {
        let name: String
        let mimetype: String?
        let width: UInt64?
        let height: UInt64?
    }

    static let maximumBody = 64 * 1024
    static let maximumPicture = 10 * 1024 * 1024

    var id = UUID().uuidString
    let body: String
    var replyTo: String?
    var picture: Picture?
    /// By the sender's clock, in seconds. It only helps to find the event this
    /// message became, when that arrived first.
    var sent = Date.now.timeIntervalSince1970
    /// The sender discarded the message with this text, or picture of this name.
    var withdrawn: Bool?

    var isValid: Bool {
        UUID(uuidString: id) != nil && body.utf8.count <= Self.maximumBody
            && (picture != nil || !body.isEmpty)
            && (replyTo.map { $0.hasPrefix("$") && $0.utf8.count <= 255 } ?? true)
            && (picture.map { !$0.name.isEmpty && $0.name.utf8.count <= 512 } ?? true)
    }
}

/// Wire format: a big-endian UInt32 header length, a JSON header, then the
/// payload. The payload has the same framing: a JSON ``LiveMessage``, then the
/// picture's bytes.
nonisolated struct LiveFrame: Sendable {
    struct Header: Codable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable { case hello, key, message }
        let kind: Kind
        let sender: String
        let member: String
        /// In a hello only: where to send the other half of the pairing.
        var device: String?
        /// In a hello only: this device's public key.
        var key: String?
        /// In a hello only: the other side's half has not arrived.
        var missing: Bool?
        /// In a hello only: the sender wants one back.
        var asks: Bool?
        /// Set when the payload is sealed.
        var epoch: UInt32?
        var counter: UInt64?
    }

    static let topic = "us.myong.metrix.chat.v2"
    /// LiveKit advises at most 15 KiB in one packet. Longer frames are streamed.
    static let maximumPacket = 14 * 1024
    static let maximumSize = LiveMessage.maximumPicture + LiveMessage.maximumBody * 2 + 8192

    let header: Header
    let payload: Data

    func encoded() throws -> Data { Self.join(try JSONEncoder().encode(header), payload) }

    init(header: Header, payload: Data = Data()) {
        self.header = header
        self.payload = payload
    }

    init?(_ data: Data) {
        guard data.count <= Self.maximumSize, let (head, rest) = Self.split(data, limit: 4096),
              let header = try? JSONDecoder().decode(Header.self, from: head) else { return nil }
        self.header = header
        payload = rest
    }

    static func join(_ head: Data, _ rest: Data) -> Data {
        var out = Data(capacity: 4 + head.count + rest.count)
        withUnsafeBytes(of: UInt32(head.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(head)
        out.append(rest)
        return out
    }

    static func split(_ data: Data, limit: Int) -> (Data, Data)? {
        guard data.count >= 4 else { return nil }
        let count = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard count <= limit, data.count >= 4 + count else { return nil }
        return (Data(data.dropFirst(4).prefix(count)), Data(data.dropFirst(4 + count)))
    }

    static func pack(_ message: LiveMessage, picture: Data?) throws -> Data {
        join(try JSONEncoder().encode(message), picture ?? Data())
    }

    static func unpack(_ payload: Data) -> (LiveMessage, Data)? {
        // JSON can escape one byte of text as six.
        guard let (head, picture) = split(payload, limit: LiveMessage.maximumBody * 6 + 8192),
              let message = try? JSONDecoder().decode(LiveMessage.self, from: head), message.isValid,
              (message.picture != nil) == !picture.isEmpty, picture.count <= LiveMessage.maximumPicture
        else { return nil }
        return (message, picture)
    }

    /// Everything the receiver relies on outside the ciphertext.
    static func context(room: String, header: Header) throws -> Data {
        try JSONEncoder().encode([
            topic, room, header.kind.rawValue, header.sender, header.member,
            header.epoch.map(String.init) ?? "", header.counter.map(String.init) ?? "",
        ])
    }
}

/// This device's sending key. Each epoch has a fresh random key, so a counter
/// restarting never repeats a key and nonce. AES-GCM nonces are random.
nonisolated struct LiveSealer: Sendable {
    private(set) var epoch: UInt32 = 0
    private(set) var key = SymmetricKey(size: .bits256)
    private(set) var counter: UInt64 = 0

    mutating func rotate() {
        epoch += 1
        key = SymmetricKey(size: .bits256)
        counter = 0
    }

    mutating func seal(_ payload: Data, room: String, sender: String, member: String) throws -> LiveFrame {
        counter += 1
        let header = LiveFrame.Header(kind: .message, sender: sender, member: member, epoch: epoch, counter: counter)
        let box = try AES.GCM.seal(payload, using: key, authenticating: LiveFrame.context(room: room, header: header))
        guard let combined = box.combined else { throw CryptoKitError.incorrectParameterSize }
        return LiveFrame(header: header, payload: combined)
    }
}

/// One participant's receiving keys. A replayed or altered frame opens to nil.
nonisolated struct LiveOpener: Sendable {
    private static let window: UInt64 = 1024
    private(set) var epoch: UInt32?
    private var key: SymmetricKey?
    private var floor: UInt64 = 0
    private var highest: UInt64 = 0
    private var seen = Set<UInt64>()

    var isReady: Bool { key != nil }

    /// `counter` is the last frame sent before this key was shared. That one
    /// and earlier ones are refused, so they cannot be replayed to a newcomer.
    mutating func install(_ key: SymmetricKey, epoch: UInt32, after counter: UInt64) {
        // An older key arriving late must not bring back a retired epoch.
        if let current = self.epoch, epoch <= current { return }
        self.epoch = epoch
        self.key = key
        floor = counter
        highest = counter
        seen.removeAll()
    }

    mutating func open(_ frame: LiveFrame, room: String) -> Data? {
        guard let key, let counter = frame.header.counter, frame.header.epoch == epoch,
              counter > floor, !seen.contains(counter), highest < Self.window || counter > highest - Self.window,
              let context = try? LiveFrame.context(room: room, header: frame.header),
              let box = try? AES.GCM.SealedBox(combined: frame.payload),
              let payload = try? AES.GCM.open(box, using: key, authenticating: context) else { return nil }
        seen.insert(counter)
        if counter > highest {
            highest = counter
            if highest > Self.window { seen = seen.filter { $0 > highest - Self.window } }
        }
        return payload
    }
}
