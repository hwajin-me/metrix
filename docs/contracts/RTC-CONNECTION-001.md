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

The tests are in `LiveChatServerTests` and need a LiveKit server (`METRIX_LIVEKIT`); those marked * also stop and
start it (`METRIX_LIVEKIT_CONTROL`). An ordinary run of the suite skips them.

| Rule | Test | Status |
|---|---|---|
| After a restart of the media server both sides hear each other again, also with much under way | `theMediaServerRestarts`* | tested with LiveKit 1.14.1: 11 to 26 s after its return (each side hears the other). Before each connection had a room of its own: not within 100 s |
| A reconnect that LiveKit reports but did not make counts as lost (`isHollow`) | none | untested: found by reading the SDK, not reproduced; the test above also passes without it |
| A packet that LiveKit keeps for 30 s ends the connection; whoever waits is released | `aStuckLaneCanBeClosed` | partly: the lane, not the connection |
| Callbacks of an earlier connection change nothing | none | untested; compared with the present room at each callback |
| New credentials for each connection | none | untested with an expired token |
| One connection at a time; the logical session stays | `theMediaServerRestarts`* | partly: one task does it all |
| Messaging goes on without RTC; nothing is shown twice | `eachEventReplacesOneRow`, `rejectsReplayTamperingAndWrongContext` | partly: the rows, not a whole outage |
| A removed member gets no messages, typing or event IDs, also when the removal happens during a reconnect | `messagesAndPictures`, `typingIsForMembersOnly`, `nobodyReturnsWhoMayNot`* | tested |
| Whoever stops live chat (sign-out, leaving the app) during a reconnect does not come back | `nobodyReturnsWhoMayNot`* | tested for the chat; that signing out stops it is untested |
| Others stop sending to a device that was signed out | `signedOutDeviceGetsNothingMore` | tested |
| Encryption stays as it was across a reconnect | `theMediaServerRestarts`*, `encryptionTurnedOn` | partly |
| Waits 3 s, doubling to 120 s, up to a quarter more at random; after 429 at least as long as the server asks | `waitsAsLongAsTheServerAsks` | partly: the reading of the answer |
| Network loss without a server restart, Wi-Fi to cellular, background, sleep and wake | none | untested; needs devices |

**Timeouts:** LiveKit's own for connecting and for its ping; one packet 30 s.
**Cancellation:** closing the room, leaving the app or signing out stops the task and closes the lane.
