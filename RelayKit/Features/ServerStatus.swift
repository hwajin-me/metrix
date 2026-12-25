import Foundation
import RelayInterface

/// What the homeserver answered, and how fast.
public nonisolated struct ServerStatus: Sendable, Equatable {
    public enum Session: Sendable, Equatable { case valid, expired, signedOut, unknown }

    public var latency: Duration
    /// The newest version of the Matrix specification it speaks.
    public var newestVersion: String?
    public var software: String?
    public var session: Session
    public var checkedAt = Date.now

    public init(latency: Duration, newestVersion: String? = nil, software: String? = nil, session: Session) {
        self.latency = latency
        self.newestVersion = newestVersion
        self.software = software
        self.session = session
    }
}

/// A bridge the user's conversations come through.
public nonisolated struct BridgeInfo: Sendable, Identifiable, Equatable {
    /// What its accounts' IDs start with, such as `whatsapp`.
    public let id: String
    public var name: String
    public var botID: String?
    /// The bot's account answers on the server; nil when it was not asked.
    public var botExists: Bool?
    public var conversations: Int
    /// When a message last came in through it.
    public var lastReceived: Date?
    /// The conversation with the bot, where it tells of problems.
    public var botRoomID: String?
    public var botMessage: String?
    public var botMessageAt: Date?

    public init(
        id: String, name: String, botID: String? = nil, botExists: Bool? = nil, conversations: Int, lastReceived: Date? = nil,
        botRoomID: String? = nil, botMessage: String? = nil, botMessageAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.botID = botID
        self.botExists = botExists
        self.conversations = conversations
        self.lastReceived = lastReceived
        self.botRoomID = botRoomID
        self.botMessage = botMessage
        self.botMessageAt = botMessageAt
    }
}

/// Finds the bridges in the room list. Matrix has no list of them for a
/// client: a bridge's accounts are of the user's own server and share a prefix
/// (`@whatsapp_4915…`), and its conversations name it in a state event.
nonisolated enum BridgeFinder {
    static func merge(_ observed: [BridgeInfo], advertised: [String]) -> [BridgeInfo] {
        var result = observed
        var seen = Set(observed.map { $0.id.lowercased() })
        for id in advertised {
            let label = BridgeDeliveryStatus.safeLabel(id)
            guard !label.isEmpty, seen.insert(id.lowercased()).inserted else { continue }
            // A catalog entry alone never authorizes sending commands or changing room rules.
            result.append(BridgeInfo(id: id, name: label, conversations: 0))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The part of a bridge account's ID before its number or name.
    static func prefix(of userID: String?, ownServer: String) -> String? {
        guard let userID, userID.hasPrefix("@"), let colon = userID.firstIndex(of: ":"),
              userID[userID.index(after: colon)...].lowercased() == ownServer.lowercased() else { return nil }
        let name = userID[userID.index(after: userID.startIndex)..<colon].lowercased()
        guard let underscore = name.firstIndex(of: "_") else { return nil }
        let prefix = name[..<underscore]
        let rest = name[name.index(after: underscore)...]
        guard prefix.count >= 2, !rest.isEmpty, prefix.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        return String(prefix)
    }

    struct Found: Equatable {
        var bridge: BridgeInfo
        /// Rooms to ask for the bridge's own description, the likeliest first.
        var samples: [String]
    }

    static func find(in rooms: [RelayInterface.RoomSummary], ownUser: String, ownServer: String) -> [Found] {
        var found: [String: Found] = [:]
        for room in rooms where !room.isSpace && room.membership == .joined {
            let direct = room.directUserId == ownUser ? nil : prefix(of: room.directUserId, ownServer: ownServer)
            let sender = room.lastSenderId == ownUser ? nil : prefix(of: room.lastSenderId, ownServer: ownServer)
            guard let id = direct ?? sender else { continue }
            var entry = found[id] ?? Found(bridge: BridgeInfo(id: id, name: id.capitalized, conversations: 0), samples: [])
            entry.bridge.conversations += 1
            if sender == id, let date = room.lastMessageTimestamp { entry.bridge.lastReceived = max(entry.bridge.lastReceived ?? .distantPast, date) }
            // A direct conversation has the least state to send.
            if direct != nil { entry.samples.insert(room.id, at: 0) } else { entry.samples.append(room.id) }
            found[id] = entry
        }
        // One conversation is as likely a person with `_` in their name:
        // the bridge must then name itself.
        return found.values.sorted { $0.bridge.name < $1.bridge.name }
    }

    /// The bot and the network's name in a conversation's state.
    static func describe(_ state: [[String: Any]], ownServer: String) -> (bot: String, network: String?)? {
        for type in ["m.bridge", "uk.half-shot.bridge"] {
            for event in state where event["type"] as? String == type {
                guard let content = event["content"] as? [String: Any],
                      let bot = content["bridgebot"] as? String, bot.hasPrefix("@"),
                      let colon = bot.firstIndex(of: ":"),
                      bot[bot.index(after: colon)...].lowercased() == ownServer.lowercased() else { continue }
                let named = (content["protocol"] as? [String: Any])?["displayname"] as? String
                return (bot, named.map(BridgeDeliveryStatus.safeLabel).flatMap { $0.isEmpty ? nil : $0 })
            }
        }
        return nil
    }
}

extension MatrixService {
    /// Asks the homeserver whether it answers, and whether it still takes
    /// this session.
    public func serverStatus() async throws -> ServerStatus {
        guard let address = homeserverAddress() else { throw RoomToolError.unavailable }
        let open = try MatrixHTTP(homeserver: address, token: nil)
        let clock = ContinuousClock()
        let start = clock.now
        let versions = try await open.call("GET", ["versions"])
        var status = ServerStatus(latency: clock.now - start, session: userId() == nil ? .signedOut : .unknown)
        status.newestVersion = (versions["versions"] as? [String])?.last { $0.hasPrefix("v") }
        async let software = Self.software(of: open)
        if userId() != nil {
            do {
                _ = try await http { try await $0.call("GET", ["v3", "account", "whoami"]) }
                status.session = .valid
            } catch let error as MatrixHTTPError where error.status == 401 {
                status.session = .expired
            } catch {
                status.session = .unknown
            }
        }
        status.software = await software
        return status
    }

    /// The server's name and version, unless it keeps them to itself: many
    /// answer this elsewhere only, so it is not waited for long.
    nonisolated private static func software(of http: MatrixHTTP) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask {
                var federation = http
                federation.root = "/_matrix/federation/"
                guard let server = try? await federation.call("GET", ["v1", "version"])["server"] as? [String: Any] else { return nil }
                return [server["name"], server["version"]].compactMap { ($0 as? String).map(BridgeDeliveryStatus.safeLabel) }
                    .joined(separator: " ")
            }
            group.addTask { try? await Task.sleep(for: .seconds(3)); return nil }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    /// The bridges behind the user's conversations, and what can be told of
    /// each: its bot, and when it last brought a message.
    public func bridges() async -> [BridgeInfo] {
        guard let user = userId(), let colon = user.firstIndex(of: ":") else { return [] }
        let ownServer = String(user[user.index(after: colon)...])
        let rooms = rooms
        let found = BridgeFinder.find(in: rooms, ownUser: user, ownServer: ownServer)
        // Fetch identifiers independently of the push policy schema and device registration.
        let advertised = try? await http { http -> [String] in
            let json = try await http.call("GET", ["unstable", "us.myong.metrix", "push"])
            return json["bridge_ids"] as? [String] ?? []
        }
        let protocols = try? await http { http -> [String] in
            let json = try await http.call("GET", ["v3", "thirdparty", "protocols"])
            return json.compactMap { $0.value is [String: Any] ? $0.key : nil }
        }
        guard userId() == user, !Task.isCancelled else { return [] }
        let catalog = (advertised ?? []) + (protocols ?? [])
        let known = Set(catalog.map { $0.lowercased() })
        var result: [BridgeInfo] = []
        // One after another, two rooms for each at most: a page to look at,
        // not a load on the server.
        for entry in found {
            guard !Task.isCancelled else { break }
            var bridge = entry.bridge
            for room in entry.samples.prefix(2) {
                let bot = try? await http { http -> (bot: String, network: String?)? in
                    BridgeFinder.describe(try await http.list(["v3", "rooms", room, "state"]), ownServer: ownServer)
                }
                if let described = bot ?? nil {
                    bridge.botID = described.bot
                    if let network = described.network { bridge.name = network }
                    break
                }
            }
            if let bot = bridge.botID {
                do {
                    _ = try await http { try await $0.call("GET", ["v3", "profile", bot]) }
                    bridge.botExists = true
                } catch let error as MatrixHTTPError where error.status == 404 {
                    bridge.botExists = false
                } catch {}
                if let room = rooms.first(where: { $0.directUserId == bot && $0.membership == .joined }) {
                    bridge.botRoomID = room.id
                    if room.lastSenderId == bot {
                        bridge.botMessage = room.lastMessage.map { String($0.characters.prefix(200)) }
                        bridge.botMessageAt = room.lastMessageTimestamp
                    }
                }
            } else if bridge.conversations < 3 && !known.contains(bridge.id.lowercased()) {
                continue
            }
            result.append(bridge)
        }
        guard userId() == user else { return [] }
        return BridgeFinder.merge(result, advertised: catalog)
    }
}

extension MatrixService {
    /// Prefixes select candidates only. A local account with an underscore
    /// is not evidence enough to change a room's server notification rules.
    public func bridgeCandidates(owner: String) -> [String: [String]] {
        guard userId() == owner, let colon = owner.firstIndex(of: ":") else { return [:] }
        let server = String(owner[owner.index(after: colon)...])
        let found = BridgeFinder.find(in: rooms, ownUser: owner, ownServer: server)
        return Dictionary(uniqueKeysWithValues: found.map { ($0.bridge.id, $0.samples) })
    }

    public func verifiedBridgeBot(roomID: String, owner: String) async throws -> String? {
        guard userId() == owner, let colon = owner.firstIndex(of: ":"), room(id: roomID) != nil else {
            throw RoomToolError.unavailable
        }
        let server = String(owner[owner.index(after: colon)...])
        return try await http { http in
            let state = try await http.list(["v3", "rooms", roomID, "state"])
            return BridgeFinder.describe(state, ownServer: server)?.bot
        }
    }
}

/// A bridge's formatting declaration is not a remote delivery receipt.
public nonisolated struct RoomMentionSupport: Sendable, Equatable {
    public enum Level: Int, Sendable {
        case rejected = -2, dropped = -1, unsupported = 0, partial = 1, supported = 2
    }
    public let userLink: Level?
    public let everyone: Level?

    static func parse(_ state: [[String: Any]], server: String) -> Self? {
        let bots = Set(state.compactMap { BridgeFinder.describe([$0], ownServer: server)?.bot })
        guard bots.count == 1, let bot = bots.first else { return nil }
        let events = state.filter {
            $0["type"] as? String == "com.beeper.room_features" && $0["sender"] as? String == bot
        }
        guard events.count == 1, let content = events.first?["content"] as? [String: Any],
              !content.isEmpty else { return nil }
        let formatting = content["formatting"] as? [String: Any]
        func level(_ key: String) -> Level? {
            guard let value = formatting?[key] else {
                return formatting == nil && content["formatting"] != nil ? nil : .unsupported
            }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let integer = value as? Int else { return nil }
            return Level(rawValue: integer)
        }
        return Self(userLink: level("user_link"), everyone: level("at_room_mention"))
    }
}

extension MatrixService {
    public func bridgeMentionSupport(roomID: String, owner: String) async throws -> RoomMentionSupport? {
        guard userId() == owner, let colon = owner.firstIndex(of: ":"), room(id: roomID) != nil else {
            throw RoomToolError.unavailable
        }
        let server = String(owner[owner.index(after: colon)...])
        return try await http { http in
            RoomMentionSupport.parse(try await http.list(["v3", "rooms", roomID, "state"]), server: server)
        }
    }
}
