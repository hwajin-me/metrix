import Foundation
import RelayInterface

/// In front, sync leaves a message to its push for a moment, then shows it
/// itself. By then the person may have read it, or silenced the room.
nonisolated enum PushWait {
    static let longest: Duration = .seconds(5)

    /// How long it was, less when Metrix is left. Nil when the person had the
    /// room in front of them meanwhile, also if they no longer do.
    @MainActor static func wait(isWatching: () -> Bool, hasLeft: () -> Bool) async -> Duration? {
        let start = ContinuousClock.now
        while true {
            if isWatching() || Task.isCancelled { return nil }
            if hasLeft() || ContinuousClock.now - start >= longest { return ContinuousClock.now - start }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// A wait much longer than asked for was a suspension: the message is
    /// from an earlier visit.
    static func tells(waited: Duration, isWatching: Bool, isDelivered: Bool, isRead: Bool,
                      mode: DefaultNotificationMode, isMention: Bool) -> Bool {
        waited < longest * 2 && !isWatching && !isDelivered && !isRead && lets(mode, isMention: isMention)
    }

    static func lets(_ mode: DefaultNotificationMode, isMention: Bool) -> Bool {
        switch mode {
        case .allMessages: true
        case .mentionsAndKeywordsOnly: isMention
        case .mute: false
        }
    }

    /// Whether the message was read since it `arrived`. Without a count that
    /// includes it (a thread, not decrypted, or left before the count came)
    /// it is unread: one alert too many is better than none.
    static func isRead(unread: UInt, clearedAt: Date?, arrived: Date, waited: Duration, isCounted: Bool) -> Bool {
        if let clearedAt { return clearedAt >= arrived }
        return isCounted && waited >= longest && unread == 0
    }
}
