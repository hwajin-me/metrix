# RTC-CONNECTION-001 Automatic RTC reconnection

Requirement: section 34, with 23 to 25, 27 (call clean-up) and 29. Platforms: macOS, iOS. The tunnel has a contract of its own,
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
| So is who was removed before the call but is still announced in it. The widget driver does not show that: the room list asks for the memberships of recent senders only (matrix-rust-sdk `room_list_service`, `$LAZY`). So each recipient is looked up through the SDK. All are looked up at once, within 3 s together. Who cannot be told by then gets the key, so that a slow member list never silences a call; a later "not in the room" counts as a removal | `membershipIsLookedUp`, `aLookUpThatNeverEndsDoesNotHoldTheCall`, `aLateAnswerIsPassedOn`, `lookedUpRemovalHolds` | partly: not the look-up itself |
| With `call.rotateKeysOnRemoval`, the key is replaced when someone who was sent it leaves the room, also if they had hung up before, and also when nobody else is left. Hanging up alone does not do it | `removalIsReported`, `removalRotatesAndHangingUpDoesNot` | partly: the decision, not a rotation in a call |
| An answer older than someone's join does not shut them out | `anOlderAnswerDoesNotUndoAJoin` | tested |
| A key that could not be sent is tried again after 2, 5, 15 and 30 s, then every minute until the call ends | `aFailedSendIsTriedOnAndOn` | partly: the waits |
| Someone on record as outside who announces a device again is looked up again | `whoComesBackIsLookedUpAgain` | partly: the decision |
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
