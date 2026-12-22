import Foundation

public enum RoomOutagePolicy {
    nonisolated public static func shouldAnnounceCall(hasCall: Bool, hadCall: Bool, hasReceivedLiveInfo: Bool, isInitialFetch: Bool, sessionAge: TimeInterval) -> Bool {
        hasCall && !hadCall && hasReceivedLiveInfo && !isInitialFetch && sessionAge >= 15
    }

    nonisolated public static func notificationDescription(eventType: String?) -> String? {
        switch eventType {
        case "m.sticker": "Sent a sticker"
        case "m.poll.start", "org.matrix.msc3381.poll.start": "Started a poll"
        default: nil
        }
    }
}
