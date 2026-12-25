# RTC-CONNECTION-001 Keeping and ending a media server connection

Requirement: section 34, and 27 (Call State Cleanup). Platforms: macOS, iOS.

Status: **tested** = an automated test fails when the rule is broken; **partly** = see the note;
**untested** = code only.

## Calls

Code: `RelayKit/Call/CallViewModel.swift`, `CallDepartures.swift`, `CallMembershipTracker.swift`,
`CallWidgetBridge.swift`, `LiveKitRoom.swift`. Tests: `CallReconnectTests`, `CallDeparturesTests`,
`CallMembershipTrackerTests`, `CallKeyRotationTests`, `CallKitTests`. They start where LiveKit's callbacks reach `CallViewModel`; the callbacks
themselves need a server.

LiveKit reconnects by itself: first quickly (ICE restart), then by joining again, one attempt at a time,
and ends the connection when it gives up. This contract covers what it gets wrong and what it cannot know.

- **Precondition:** signed in, joined in the room, call credentials received.
- **Input:** LiveKit's connection and reconnect callbacks, the room's state events, the person.
- **Output:** the call's state, "Reconnecting…", the media key's recipients, the call membership event.
- **States:** idle → connecting → connected → disconnected or failed. Reconnecting is a note on a
  connected call, not a state: the call, its membership and its key stay the same.
- **Ownership:** `CallViewModel` owns the LiveKit room. `CallDepartures` outlives it and owns the
  membership event: each call claims it, and only the latest claim may announce or withdraw.
- **Persistence:** none. A withdrawal still being tried is lost when the app quits; the membership then
  lapses by itself, at most four hours after it was last renewed.
- **Privacy:** the log gets no key and no token.

| Rule | Test | Status |
|---|---|---|
| A connection LiveKit reports as up without having joined (`isHollow`) ends the call, as a lost one does | `aHollowReconnectEndsTheCall` | partly: ending it, not `isHollow` on a failed rejoin |
| A real reconnect keeps the call and reads the participants again | `aReconnectReadsTheParticipantsAgain` | tested |
| A connection lost while the call was being set up fails the call instead of showing it as connected | `aConnectionLostMeanwhileIsNotACall` | partly: the check, not `connect()` as a whole |
| "Reconnecting…" shows from the start of a quick or full reconnect to its end | `reconnectingEndsWithTheCall` | partly: that it ends with the call |
| Who is kicked, banned or gone is sent no more keys, and counts as having left the call | `whoLeavesTheRoomGetsNoKeys`, `aLeaverIsADeparture` | partly: the recipients, not the sending |
| So is who was removed before the call but is still announced in it. The widget driver does not show that: the room list asks for the memberships of recent senders only (matrix-rust-sdk `room_list_service`, `$LAZY`). So each recipient is looked up through the SDK. Who cannot be looked up gets the key later, when it is tried again | `membershipIsLookedUp`, `lookedUpRemovalHolds` | partly: not the look-up itself |
| With `call.rotateKeysOnRemoval`, the key is replaced when someone who was sent it leaves the room, also if they had hung up before, and also when nobody else is left. Hanging up alone does not do it | `removalIsReported`, `removalRotatesAndHangingUpDoesNot` | partly: the decision, not a rotation in a call |
| A rotation that failed is tried again although nobody moved, and stays due until one has succeeded | `aDueRotationIsTriedAgainThoughNobodyMoved` | partly: the decision |
| Their later call events do not bring them back; joining the room again does, in any order of the two events | `aLeaversCallEventsWait`, `aRejoinWorks` | tested |
| When this account is no longer joined in the room, the call ends and the person is told why, once | `removalEndsTheCall`, `whyACallEndedIsToldOnce` | partly: that the SDK reports it needs a server |
| Leaving withdraws the membership, tried again after 2, 4, 8 … seconds, at most 5 minutes apart | `aLostWithdrawalIsTriedAgain`, `waitsGrow` | tested |
| It stops once the membership has lapsed, when the server refuses for good, and at sign-out | `stopsWhenLapsed`, `stopsWhenRefused`, `signOutStopsAll` | partly: not that sign-out calls it |
| A new call in the room stops it before announcing itself, waiting three seconds at most for a request on its way | `aNewCallStopsIt`, `aNewCallWaitsForARequestOnItsWay` | tested |
| A request of an earlier call that arrives late, announcing or withdrawing, does not decide: what the latest call last said is said again | `anAbandonedCallCannotWithdrawTheNext`, `aWithdrawalThatArrivesTooLateIsMadeGood`, `anAnnouncementAfterBothCallsHaveEndedIsWithdrawn` | tested; `CallViewModel`'s use of it untested |

| Hanging up while the call is being announced withdraws it once more afterwards | `hangingUpWhileAnnouncingWithdrawsAfterwards`, `hangingUpTwiceWithdrawsAfterTheFirst` | tested |
| Losing the connection ends a connected call only once, and a connecting one through `connect()` | `aLostConnectionEndsOnlyAConnectedCall` | tested |

**Invariants**

- A callback from a call that has ended changes nothing: the state is checked when it arrives.
- Encryption is the same before and after a reconnect: the key and its index are kept, and the new
  cryptors are moved to that index.
- After signing out nothing reconnects: the call ends first (`willSignOut`). *Untested.* Nor is a membership
  announced or withdrawn any more: `nothingIsSentAfterSignOut`.

**Failure and limits**

- `isHollow` sees a rejoin that failed before the server answered. One that failed after that, while the
  media connection was being made, still has the room's ID; LiveKit notices the dead media connection
  itself and reconnects. Untested.
- **Open, for the owner to decide:** someone removed keeps the key they were given, and can use it for as long
  as the media server lets them listen. `call.rotateKeysOnRemoval` replaces it. It is off because it has not been
  tried with Element Call and other clients: a change of key that goes wrong silences the call for everyone. The
  same holds for `call.rotateKeysOnLeave`, which also rotates when someone hangs up.
- Removal is learnt from sync: without sync it is learnt late.
- Saying it again after a late request is tried once; should that fail, the next renewal, within 30 minutes,
  announces the device.
- While iOS suspends the app nothing is tried; it goes on when the app runs again.

**Needs a server or devices:** network loss and return, Wi-Fi to cellular, server restart, sleep and wake,
the app in the background, removal from the room by someone else.
