import Foundation
import CoreFoundation
import CryptoKit

/// The extension sends only the caller label allowed by notification previews.
nonisolated struct CallPush: Equatable, Sendable {
    static let version = 1
    // The extension may suppress a forwarded banner only in builds
    // provisioned with Apple's notification filtering entitlement.
    #if METRIX_CALLKIT_PUSH
    static let ringsClosedApp = true
    #else
    static let ringsClosedApp = false
    #endif

    static func reportID(proposed: UUID?, active: UUID?) -> UUID {
        guard let proposed, proposed != active else { return UUID() }
        return proposed
    }
    static let longestRing: TimeInterval = 110
    let eventId: String
    let roomId: String
    let expiresAt: Date
    let isVideo: Bool
    let callerName: String

    var callUUID: UUID { Self.callUUID(eventId: eventId) }

    static func callUUID(eventId: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(eventId.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    var dictionary: [String: Any] {
        ["version": Self.version, "eventId": eventId, "roomId": roomId,
         "expiresAt": expiresAt.timeIntervalSince1970, "isVideo": isVideo, "callerName": callerName]
    }

    init(eventId: String, roomId: String, expiresAt: Date, isVideo: Bool, callerName: String) {
        self.eventId = eventId
        self.roomId = roomId
        self.expiresAt = expiresAt
        self.isVideo = isVideo
        self.callerName = callerName
    }

    init?(dictionary: [AnyHashable: Any], now: Date = .now, allowExpired: Bool = false) {
        guard let versionNumber = dictionary["version"] as? NSNumber,
              CFGetTypeID(versionNumber) != CFBooleanGetTypeID(),
              versionNumber.doubleValue == Double(Self.version),
              let event = dictionary["eventId"] as? String, event.hasPrefix("$"), event.count <= 1024,
              let room = dictionary["roomId"] as? String, room.hasPrefix("!"), room.count <= 1024,
              let expiryNumber = dictionary["expiresAt"] as? NSNumber,
              CFGetTypeID(expiryNumber) != CFBooleanGetTypeID(),
              case let expiry = expiryNumber.doubleValue, expiry.isFinite,
              (allowExpired || expiry > now.timeIntervalSince1970), expiry <= now.timeIntervalSince1970 + 120,
              let videoNumber = dictionary["isVideo"] as? NSNumber,
              CFGetTypeID(videoNumber) == CFBooleanGetTypeID(),
              let name = dictionary["callerName"] as? String, !name.isEmpty, name.count <= 1024
        else { return nil }
        self.init(eventId: event, roomId: room, expiresAt: Date(timeIntervalSince1970: expiry),
                  isVideo: videoNumber.boolValue, callerName: name)
    }
}

/// Keeps either delivery route from reopening a finished ring.
nonisolated struct CallRingHistory {
    private var events: [String: Date] = [:]
    private var rooms: [String: Date] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = { .now }) { self.now = now }

    func contains(_ eventId: String) -> Bool { events[eventId].map { $0 > now() } ?? false }

    mutating func remember(_ ring: CallPush) {
        events = events.filter { $0.value > now() }
        events[ring.eventId] = ring.expiresAt
    }

    mutating func noteRoom(_ roomId: String) {
        rooms = rooms.filter { now().timeIntervalSince($0.value) < 60 }
        rooms[roomId] = now()
    }

    /// The start of the same call is seen apart from its ring.
    func rangLately(in roomId: String) -> Bool {
        rooms[roomId].map { now().timeIntervalSince($0) < 60 } ?? false
    }
}
