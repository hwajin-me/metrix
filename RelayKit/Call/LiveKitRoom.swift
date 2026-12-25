import Darwin
import LiveKit

/// A LiveKit room for calls and live messages.
///
/// Writing to a connection the other end has closed raises `SIGPIPE`, which ends the app
/// unless it is ignored. The write then fails with an error instead.
func makeLiveKitRoom() -> LiveKit.Room {
    signal(SIGPIPE, SIG_IGN)
    return LiveKit.Room()
}

nonisolated extension LiveKit.Room {
    /// When a full reconnect fails and is tried again, the SDK (2.14.1) can
    /// report that it is connected although it has joined nothing. It has let
    /// go of the room's ID by then, and only joining gives it one.
    var isHollow: Bool { connectionState == .connected && sid == nil }
}
