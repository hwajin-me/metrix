import Foundation

/// Classifies sync history against the start of the live session.
public enum RoomNotificationTiming: Sendable {
    case baseline
    case catchUp
    case live

    nonisolated public static func classify(
        timestampMilliseconds: UInt64, sessionStarted: Date, hasEarlierEvent: Bool
    ) -> Self {
        let historical = Double(timestampMilliseconds) / 1000 < sessionStarted.timeIntervalSince1970 - 5
        if !historical { return .live }
        return hasEarlierEvent ? .catchUp : .baseline
    }
}
