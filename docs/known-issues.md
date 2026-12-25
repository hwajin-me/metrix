# Known issues and limits

Open on the branch `rtc-api`, taken from the contracts, the reviews and a reading of the code. Nothing here was checked on a device. Severity is given only where a review gave one.

## Messages and sync

| Limit | Effect on the user | Source |
|---|---|---|
| Matrix SDK 26.6.6 can list an event twice, swap two or drop one in the sender's own list after sending several at once. The app hides repeats and restores order; a missing one is not restored | Rarely a sent message is not shown until the conversation is opened again. Others and the server have it. An SDK update is made on another branch (`sdk-update`) | [TIMELINE-REPEATS-001](contracts/TIMELINE-REPEATS-001.md) |
| The SDK's stop can fail to return; no new sync is then started | A banner says the last connection has not ended; on a healthy network only quitting helps. Signing in and clearing data are refused meanwhile | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) |
| Signing out tells the server first and then removes the session. If Metrix is quit or closed within about 12 s, before that, it is signed in again at the next start | Leave Metrix open for about 20 s after signing out; if it is signed in again, sign out once more | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) |
| Another Wi-Fi with the same router address is not seen as a route change | The sync may take longer to notice | same |
| Send queues turned off late are meant to be turned on again; no test | A risk that a message waits to be sent | same |

## Notifications (iPhone and iPad)

| Limit | Effect on the user | Source |
|---|---|---|
| `MatrixService.lastSyncAnswer` is always nil. The sync part that can answer (`syncMark`, `hasAnswered`) is in the code but not connected to notifications | Banners of messages read on another device stay until the room is opened or marked read, or at sign-out. The icon number that the extension raised is not corrected by such a sync | [MatrixService.swift](../RelayKit/Services/MatrixService.swift), [NotificationCoordinator.swift](../iOS/Metrix/NotificationCoordinator.swift), [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) "To connect" (its text names a branch that is merged by now) |
| The server's count and the app's count differ (rules, encrypted rooms, threads) | The number on the icon can change once after a sync | same contract |
| Apple holds back silent pushes and sends none to a force-quit app | Cleanup waits until Metrix is opened | same |
| Signed out while offline, the server keeps the pusher and device | Another account signing in with the same token could see "New message" for the old one | same |
| Threads and messages not decrypted count as unread | They can still alert although read within 5 s | same |
| A message without a push, while Metrix is in front | It shows 5 s late | same |
| Without the CallKit build there is no PushKit | A closed app shows a ringing banner, not the call screen | [CallPush.swift](../Metrix/Models/CallPush.swift) |

## Calls and live chat

| Limit | Effect on the user | Source |
|---|---|---|
| Keys are not replaced when someone is removed or leaves, unless `call.rotateKeysOnRemoval` or `call.rotateKeysOnLeave` is set. Open for the owner | Someone removed could decrypt the call for as long as the media server lets them listen | [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md) |
| Removal is learnt from sync | Without sync it is learnt late | same |
| The server's removal from LiveKit is lost if LiveKit is unreachable then; other servers' tokens are not covered | The app's own reaction is the remaining protection | coordination with the server side |
| A refused call (429 or error) is not tried again by itself | The person has to start it again | coordination with the server side |
| Network loss, Wi-Fi to cellular, background, sleep and wake are untested | Behaviour unknown | [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md) |
| A paused call is not retried on a timer | Sound may need Resume or bringing the app to the front | [CALL-AUDIO-001](contracts/CALL-AUDIO-001.md) |
| An interruption that began before the app's first call is not known | Sound may stop without notice | same |
| A headset lost during a CallKit call that continues without CallKit | Sound starts on the loudspeaker | same |
| CallKit answer does not check microphone or camera permission | A call can be answered that cannot send sound or picture | [CallCenter.swift](../iOS/Metrix/Calls/CallCenter.swift) |
| No handler for a camera that goes away | Picture may stop; untried | [CallViewModel.swift](../RelayKit/Call/CallViewModel.swift) |
| The media server sees who takes part, when and how much; in unencrypted rooms it can read live messages | A privacy matter of where LiveKit runs | [live chat protocol](live-chat-protocol.md) |
| Live chat: 50 participants and 8 devices per user | Others get messages through Matrix only | same |

## Tunnel (off by default)

| Limit | Effect on the user | Source |
|---|---|---|
| `http` homeservers are not supported through the proxy | Only direct connections | [RTC-TUNNEL-001](contracts/RTC-TUNNEL-001.md) |
| Another program keeps the port after iOS closed it | The app is offline until that ends | same |
| A request that waits over 20 s can be cut when connections move to the tunnel | One request is repeated or fails once | same |
| Not tried on real devices, mobile networks, system proxies or VPNs | Behaviour unknown | same |

## Mac

| Limit | Effect on the user | Source |
|---|---|---|
| Nearby Devices, iCloud activity, device priority, room directory and first history fetch need a main window | They wait until one is open | [MACOS-LIFECYCLE-001](contracts/MACOS-LIFECYCLE-001.md) |
| With "Close windows when quitting" off and no earlier window, launch opens none | The app looks not started | same |
| A screen that is off or shows a screen saver, without a lock, counts as seen; Apple does not document how a lock is told | Messages may count as read there | same |
| Closing and opening windows, login and lock were not tried in the app | Behaviour unknown | same |

## Data, privacy and resources

| Limit | Effect on the user | Source |
|---|---|---|
| The content archive is kept at sign-out (the dialog says so) and is not encrypted by the app | Old content stays on the device | [ContentArchive.swift](../RelayKit/Services/ContentArchive.swift) |
| A device signed out elsewhere keeps its local data and banners | Data stays until signed out or removed on that device | traceability `TM-X-12` |
| The exported activity log can still hold a name in free text; a copy to the clipboard holds everything | Read it before sharing | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) |
| No Low Data Mode or thermal handling; attachments are not resumed | More mobile data and heat; a broken download starts again | traceability `IOS-LIF-14`, `IOS-LIF-16`, `IOS-DATA-17` |
| No crash or performance metrics, no soak test | Faults over long runs are not seen | traceability `OBS-*`, `TEST-17` |
| Uploads and downloads do not go on by themselves once iOS suspends the app, and a broken one starts again from the beginning. A background `URLSession` needs a request made of a URL and a file; the Matrix SDK makes its own HTTP requests, encrypts and decrypts on the way, and gives neither the request nor a place to resume from | A large file needs the app in front, or the short time iOS leaves it | [UploadActivity.swift](../iOS/Metrix/Uploads/UploadActivity.swift) |
| No soak test: days of running are not simulated. A test that runs for hours on a shared computer says little about a phone or a Mac that sleeps and changes networks | A slow leak shows only in use; the Sync Status has memory, processor time, and the crashes and hangs the system reported | [test matrix](test-matrix.md) |
| In Low Data Mode avatars still load, and a tunnel that is up stays | Some data is used without a tap | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) |
| The SDK does not say whether it has a thumbnail in its store | In Low Data Mode a picture seen only small, before the app was last opened, asks for a tap again | [MediaService.swift](../RelayKit/Services/MediaService.swift) |
| The send queue tells of messages left from an earlier launch as if they were new, and does not mark them. What it tells within 2 s of being followed is not timed | A message sent in that moment is missing in Delivery Time; an old one told of later would count from then | [SessionFigures.swift](../RelayKit/Services/SessionFigures.swift) |
| `scripts/mutate-contracts.sh` breaks eight rules only, and is run by hand | A test of another rule may prove nothing | [quality gates](quality-gates.md) |
