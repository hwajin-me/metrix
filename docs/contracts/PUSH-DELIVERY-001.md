# PUSH-DELIVERY-001 Alerts, badge and push on iPhone and iPad (app end)

Requirement: one alert for each message, none for what was read or for an account that left, and no
action of the person lost without a word. Platform: iOS and iPadOS. The gateway's side is in tuwunel-ext.
Code: `iOS/Metrix/NotificationCoordinator.swift`, `BackgroundFetch.swift`, `PushRegistration.swift`,
`iOS/MetrixNotifications/`, `Metrix/Utilities/DeliveredNotifications.swift`,
`Metrix/Models/MessageDelivery.swift`, `RelayKit/Core/UnreadBadge.swift`.

Status: **tested** = an automated test fails when the rule is broken; **partly** = see the note;
**untested** = code only. Tests are in `MetrixTests/PushDeliveryTests.swift` unless another file is named.
They run on macOS in the scheme `Metrix`, and with those of `PushContractTests` that need iOS in the scheme
`Metrix iOS`: `xcodebuild test -scheme "Metrix iOS" -destination "platform=iOS Simulator,name=…"`. That target
(`MetrixMobileTests`) has no files of its own: it takes the ones named for it from `MetrixTests`.

- **Precondition:** notifications are allowed and someone is signed in.
- **Input:** `{"aps":{"alert":…},"room_id":…,"event_id":…}` for a message; `{"aps":{"content-available":1},
  "com.tuwunel.sync":1}` to sync; `{"aps":{"badge":N,"content-available":1},"com.tuwunel.read":1}` when
  something was read on another device. The last is sent as push type `alert`, priority 5, without alert
  or sound, and names no room: the sync says which were read.
- **Output:** a banner, the number on the icon, the counts the extension goes on from.
- **Ownership:** the push shows a message once its route has proven itself, sync shows it otherwise.
  `MessageDelivery` decides between the two, across processes.
- **Persistence:** receipts (hashes, 120 s), counts and event IDs in the app group; whether the device
  is signed out of push in the app's settings. No message text.
- **Privacy:** what is said of a failed action holds neither the text typed nor the message.

| Rule | Test | Status |
|---|---|---|
| **Alerts** | | |
| Whoever claims a message first shows it, the other stays quiet | `neverTwoAlertsForOneMessage`, `PushContractTests` | tested |
| In front, the push has 5 s; then sync claims the message and shows it | `aMessageWhosePushDoesNotComeIsToldOf` | partly: the decision, not the wait |
| Not after that wait: another app in front, the room on screen, its push in Notification Center, or Metrix suspended meanwhile | `aMessageWhosePushDoesNotComeIsToldOf` | tested |
| A push the extension cannot read is quiet when sync showed the message | `neverTwoAlertsForOneMessage` | partly: the receipt, not the extension |
| A push for a message the app has, in a room with nothing unread, is quiet; calls and threads are not judged so | `aPushForAReadMessageIsKnown` | partly: the count, not the extension |
| **Read elsewhere** | | |
| The push that says so starts a sync, and is neither a message nor a request to sync | `readElsewhereIsAPushOfItsOwn` | tested |
| After a sync in the background the icon and the counts are the app's own | none | untested |
| Banners go when their room has no unread message, no mention and no unread mark | `bannersOfReadRoomsGo`, `aRoomIsReadOnceNothingSaysOtherwise` | tested |
| A banner that came after the sync began stays | `aBannerNewerThanTheSyncStays` | tested |
| Calls, missed calls, replies not sent, verification requests and invites stay | `whatIsNoMessageStays`, `aRoomIsReadOnceNothingSaysOtherwise` | tested |
| Threads, messages not decrypted yet and other accounts stay: the room's count does not speak for them | `whatTheCountLeavesOutStays` | tested |
| The same 5 s after coming to the front, and after a room is read in the list | none | untested |
| No number on the icon before the rooms are known | none | untested |
| **Actions in a banner** | | |
| A reply or Mark as Read that finds no account to act for leaves a notice | `aReplyThatWentNowhereSaysSo` | partly: the notice, not the launch |
| **Signing out** | | |
| Apple stops delivering to the device, also when the server could not be told; the next sign-in asks again | none | untested |
| The extension says nothing when the Keychain holds no session; when it cannot be read, "New message" | `onlyAMissingSessionIsSignedOut` | partly: the decision |
| Banners and the number go at once, and again once the session is gone | none | untested |
| Earlier and deleted versions of messages are erased, and the dialog says so | `signingOutForgetsEarlierVersions` | partly: the erasure, not the sign-out |
| **Calls** (build with CallKit) | | |
| Declining with Metrix in the background holds the stores open until it is sent | none | untested |
| A call iOS does not let ring leaves "Missed call" | none | untested |
| **Privacy manifests** | | |
| App, notification and share extension declare the APIs they use | `manifestsDeclareWhatTheTargetsUse` | tested |

## Two counts

iOS puts the server's N on the icon by itself. Metrix replaces it with its own count after the sync, and
the extension goes on from that one, not from N. Both count messages, not conversations, and neither
counts muted rooms. They differ here:

| | Server's N | Metrix |
|---|---|---|
| A room set to all messages | what notifies under the push rules | every unread message, also those a rule silences, such as a bot's notice |
| Encrypted rooms | cannot tell a reaction, an edit or a keyword from a message | decrypted first: no reactions or edits; mentions and keywords in rooms set to them |
| Threads | not known here | left out by the SDK |
| A room replaced by another | while joined | left out |
| Largest number | 99,999 | none |

So the number can change once when the sync is done, with nothing new or read. If iOS gives Metrix no time
for the sync, N stays until the next message; the extension then adds one to the count Metrix left
earlier, and the number is too high until Metrix next syncs.

## Limits

- Apple holds silent pushes back when there are many, and gives none to an app that was force quit. The
  banners then go the next time Metrix comes to the front.
- "Fetch in the Background" off: nothing is done on such a push; iOS itself still shows its number.
- That the SDK leaves threads out of a room's unread count, as Metrix turns threads on, is how it is
  understood to work, not something tested here. A thread's banner goes when its room is opened.
- A push the extension could not read does not say that it was a thread or a call. Its "New message"
  goes with the others when the room has nothing unread.
- Signed out while offline, the server keeps the pusher and the device until it notices that Apple turns
  the token away. If another account signs in first and Apple gives the same token, a push for the old
  account can show "New message".
- A message that comes while Metrix is in front and has no push shows 5 s late.

## Only a device can show

- That iOS wakes Metrix for `com.tuwunel.read`, and how often.
- That a passive, empty notification from the extension shows nothing without Apple's filtering entitlement.
- That no push arrives after signing out in Airplane Mode, and that signing in again brings a token.
- What the extension finds in the Keychain before the first unlock.
- A reply typed into a banner of a closed app with "Keep Me Signed In" off.
- Declining a call from the Lock Screen, and a call refused by a Focus.
