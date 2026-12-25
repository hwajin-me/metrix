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
