# RTC-CONNECTION-001 Keeping and ending a media server connection

Requirement: section 34, and 27 (Call State Cleanup). Platforms: macOS, iOS.

Status: **tested** = an automated test fails when the rule is broken; **partly** = see the note;
**untested** = code only.

## Calls

Code: `RelayKit/Call/CallViewModel.swift`, `CallDepartures.swift`, `CallMembershipTracker.swift`,
`CallWidgetBridge.swift`, `LiveKitRoom.swift`. Tests: `CallReconnectTests`, `CallDeparturesTests`,
`CallMembershipTrackerTests`. They start where LiveKit's callbacks reach `CallViewModel`; the callbacks
themselves need a server.

LiveKit reconnects by itself: first quickly (ICE restart), then by joining again, one attempt at a time,
and ends the connection when it gives up. This contract covers what it gets wrong and what it cannot know.

- **Precondition:** signed in, joined in the room, call credentials received.
- **Input:** LiveKit's connection and reconnect callbacks, the room's state events, the person.
- **Output:** the call's state, "Reconnecting…", the media key's recipients, the call membership event.
- **States:** idle → connecting → connected → disconnected or failed. Reconnecting is a note on a
  connected call, not a state: the call, its membership and its key stay the same.
- **Ownership:** `CallViewModel` owns the LiveKit room. `CallDepartures` outlives it and owns only the
  withdrawal of its membership.
- **Persistence:** none. A withdrawal still being tried is lost when the app quits; the membership then
  lapses by itself, at most four hours after it was last renewed.
- **Privacy:** the log gets no key and no token.

| Rule | Test | Status |
|---|---|---|
| A connection LiveKit reports as up without having joined (`isHollow`) ends the call, as a lost one does | `aHollowReconnectEndsTheCall` | partly: ending it, not `isHollow` on a failed rejoin |
| A real reconnect keeps the call and reads the participants again | `aReconnectReadsTheParticipantsAgain` | tested |
| A connection lost while the call was being set up fails the call instead of showing it as connected | `aConnectionLostMeanwhileIsNotACall` | partly: the check, not `connect()` as a whole |
| "Reconnecting…" shows from the start of a quick or full reconnect to its end | `reconnectingEndsWithTheCall` | partly: that it ends with the call |
| Who is kicked, banned or gone gets no more keys, and counts as having left the call | `whoLeavesTheRoomGetsNoKeys`, `aLeaverIsADeparture` | tested |
| Their later call events do not bring them back; joining the room again does, in any order of the two events | `aLeaversCallEventsWait`, `aRejoinWorks` | tested |
| When this account is no longer joined in the room, the call ends | `removalEndsTheCall` | partly: that the SDK reports it needs a server |
| Leaving withdraws the membership, tried again after 2, 4, 8 … seconds, at most 5 minutes apart | `aLostWithdrawalIsTriedAgain`, `waitsGrow` | tested |
| It stops once the membership has lapsed, when the server refuses for good, and at sign-out | `stopsWhenLapsed`, `stopsWhenRefused`, `signOutStopsAll` | partly: not that sign-out calls it |
| A new call in the room stops it before announcing itself, so it cannot be withdrawn by the old one | `aNewCallStopsIt`, `aNewCallWaitsForARequestOnItsWay` | tested |

| Hanging up while the call is being announced withdraws it once more afterwards | `hangingUpTwiceWithdrawsAfterTheFirst` | partly: not the race itself |
| Losing the connection ends a connected call only once, and a connecting one through `connect()` | `aLostConnectionEndsOnlyAConnectedCall` | tested |

**Invariants**

- A callback from a call that has ended changes nothing: the state is checked when it arrives.
- Encryption is the same before and after a reconnect: the key and its index are kept, and the new
  cryptors are moved to that index.
- After signing out nothing reconnects: the call ends first (`willSignOut`).

**Failure and limits**

- `isHollow` sees a rejoin that failed before the server answered. One that failed after that, while the
  media connection was being made, still has the room's ID; LiveKit notices the dead media connection
  itself and reconnects. Untested.
- Someone removed keeps the key they were given. It is replaced only with `call.rotateKeysOnLeave`, which is
  off by default. The media server also decides itself when it disconnects them.
- Removal is learnt from sync: without sync it is learnt late.
- A new call waits three seconds at most for a withdrawal already on its way. Should that one arrive
  later still, the next renewal, within 30 minutes, announces the device again.
- While iOS suspends the app nothing is tried; it goes on when the app runs again.

**Needs a server or devices:** network loss and return, Wi-Fi to cellular, server restart, sleep and wake,
the app in the background, removal from the room by someone else.
