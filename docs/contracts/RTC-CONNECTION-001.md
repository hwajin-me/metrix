# RTC-CONNECTION-001 Automatic RTC reconnection

Requirement: section 34, with 23 to 25 and 29. Platforms: macOS, iOS. The tunnel has a contract of its own,
[RTC-TUNNEL-001](RTC-TUNNEL-001.md).

Status: **tested** = an automated test fails when the rule is broken; **partly** = see the note;
**untested** = code only.

## Live chat

Code: `RelayKit/Call/RealtimeChat.swift`, `PacketLane.swift`, `LiveKitRoom.swift`.

- **Precondition:** signed in, joined, the room is open and in front.
- **States:** connecting → connected → (LiveKit's own quick, then full reconnect) → lost → waiting → connecting.
- **Ownership:** each connection has a LiveKit room and a packet lane of its own; both go with it.
- **Idempotency:** a live message has an ID; the Matrix event replaces its row.
- **Failure:** nothing is lost: every message also goes through Matrix, which is the one that counts.

| Rule | Test | Status |
|---|---|---|
| After a restart of the media server both sides hear each other again, with much under way at the time | `theMediaServerRestarts` | tested with LiveKit 1.14.1: 23 to 26 s after its return; before the fix not within 100 s |
| A reconnect that LiveKit reports but did not make counts as lost | `theMediaServerRestarts` | tested through the same case |
| A packet that LiveKit keeps for 30 s ends the connection; whoever waits is released | `aStuckLaneCanBeClosed` | partly: the lane, not the connection |
| Callbacks of an earlier connection change nothing | none | untested; compared with the present room at each callback |
| New credentials for each connection | `theMediaServerRestarts` | partly: asked for again, not with an expired token |
| One connection at a time | none | untested; one task does it all |
| Encryption stays as it was; a removed member gets no messages, typing or event IDs | `messagesAndPictures`, `thirdPersonJoinsAndLeaves` | partly: not across a reconnect |
| Nothing after sign-out | `signedOutDeviceGetsNothingMore` | partly: a device signed out elsewhere |
| Waits 3 s, doubling to 120 s, up to a quarter more at random; after 429 at least as long as the server asks | none | untested |
| Network change, background, sleep and wake | none | untested; needs devices |

**Timeouts:** LiveKit's own for connecting and for its ping; one packet 30 s.
**Cancellation:** closing the room, leaving the app or signing out stops the task and closes the lane.
