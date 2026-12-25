# Test matrix

Which test covers which condition of section 39, how to run each group, and what only a device can show. Status words are those of [requirements-traceability.md](requirements-traceability.md). This file records no test run.

## How to run

All commands from the top of the repository, after copying `Secrets.xcconfig.example` to `Secrets.xcconfig`. Variables for tests are passed to `xcodebuild` with the prefix `TEST_RUNNER_`. Use disposable servers and accounts only.

| Group | Command | Needs |
|---|---|---|
| Unit (macOS) | `xcodebuild test -project Metrix.xcodeproj -scheme Metrix -destination 'platform=macOS'` | Mac. CI runs timing suites and `SendQueueFaultTests` apart ([ci.yml](../.github/workflows/ci.yml)) |
| iOS simulator, unit | `xcodebuild test -project Metrix.xcodeproj -scheme 'Metrix iOS' -destination 'platform=iOS Simulator,name=<device>'` | only the push and badge suites |
| iOS UI | `scripts/ios-ui/run.sh <simulator UDID>` (add `tour`, `demo`, `load`, or `only <test>`) | a dedicated signed-out simulator with the app installed, XcodeGen |
| macOS UI | `scripts/mac-ui/run.sh <path to Debug Metrix.app>` | XcodeGen |
| Live chat on LiveKit | unit command with `-only-testing:MetrixTests/LiveChatServerTests` and `TEST_RUNNER_METRIX_LIVEKIT=ws://127.0.0.1:7880` | `livekit-server --dev`; these tests make their own tokens |
| Live chat through a homeserver | `LiveChatEndToEndTests` with `METRIX_HOMESERVER`, `METRIX_LIVEKIT`, `METRIX_REGISTRATION_TOKEN` | homeserver with LiveKit configured |
| Media server restart | `LiveChatServerTests` with also `METRIX_LIVEKIT_CONTROL` | a program that takes `stop` and `start` |
| 50 devices | `-only-testing:MetrixTests/LiveChatServerTests/manyDevices` with `METRIX_LIVE_DEVICES=50` | LiveKit; `METRIX_LIVE_PART=0/4` and `METRIX_LIVE_FOLDER` split it over processes |
| Tunnel through a gateway | `ApiTunnelTests` with `METRIX_RTC_API=http://mx.invalid:PORT` | a gateway |
| Tunnel on a real homeserver | `ApiTunnelServerTests` with `METRIX_API_HOME`, `METRIX_API_TLS`, `METRIX_API_CA`, `METRIX_REGISTRATION_TOKEN` | homeserver, gateway, LiveKit, HTTPS |
| Restart under the gateway | the same with `METRIX_API_LIVEKIT_CONTROL` | a program that takes `stop` and `start` |

Without their variables the server tests skip: a green run does not mean they ran.

## Coverage of section 39

### iOS lifecycle

| ID | Condition | Test | Status |
|---|---|---|---|
| TM-LIF-01 | Foreground to background | `StoreSuspensionTests.countdownPausesEarlyWhenBackgroundTimeIsLow` | met and tested |
| TM-LIF-02 | Background to foreground | `StoreSuspensionTests.pauseForExpirationBypassesHoldAndResumesOnForeground` | met and tested |
| TM-LIF-03 | Suspension and resume | `StoreSuspensionTests.lateResumeWithActiveHoldAfterExpirationRepauses` | met and tested |
| TM-LIF-04 | OS termination and relaunch | - | needs a device |
| TM-LIF-05 | Force quit and relaunch | - | needs a device |
| TM-LIF-06 | Cold launch | `Flow.testColdStart` | met but untested |
| TM-LIF-07 | Device lock / unlock | - | needs a device |
| TM-LIF-08 | Protected data unavailable | `SessionDelegateTests.backgroundRestorePreservesKeychainUnavailable` | met and tested |
| TM-LIF-09 | Low Power Mode | - | met but untested |
| TM-LIF-10 | Low Data Mode | - | missing |
| TM-LIF-11 | Memory pressure | - | partly |
| TM-LIF-12 | Notification permission denied | - | met but untested |
| TM-LIF-13 | Microphone revoked | - | partly |
| TM-LIF-14 | Camera revoked | - | partly |

### iOS connectivity

| ID | Condition | Test | Status |
|---|---|---|---|
| IOS-CONN-01 | Wi-Fi to Cellular | `SyncManagerTests.transientRouteChangesDoNotRestartLiveSync` | needs a device |
| IOS-CONN-02 | Cellular to Wi-Fi | `SyncManagerTests.transientRouteChangesDoNotRestartLiveSync` | needs a device |
| IOS-CONN-03 | Airplane Mode On / Off | `SyncManagerTests.offline` | needs a device |
| IOS-CONN-04 | Temporary Network Loss | `SyncManagerTests.active` | partly |
| IOS-CONN-05 | Long Network Loss | `SyncManagerTests.offline` | partly |
| IOS-CONN-06 | High Latency | `MatrixHTTPFaultTests.latencyOccurrenceAndEmptyResponse` | partly |
| IOS-CONN-07 | Packet Loss | - | needs a device |
| IOS-CONN-08 | Path Available but Server Unreachable | `SyncRecoveryTests.silentServer`, `SyncRecoveryTests.blockedProbe` | met and tested |
| IOS-CONN-09 | VPN Connection Change | - | needs a device |
| IOS-CONN-10 | RTC Backend Unavailable | `ApiTunnelTests.aSilentGatewayIsNoticed`, `LiveChatServerTests.theMediaServerRestarts` | partly |
| IOS-CONN-11 | Matrix Homeserver Unavailable | `SyncManagerTests.serverAvailability`, `SendQueueFaultTests.server500Retries` | partly |
| IOS-CONN-12 | Expired Authentication Token | `SessionDelegateTests.activationRetriesOnlyTheRelevantSessionStep` | partly |
| IOS-CONN-13 | Repeated Reconnection | `SyncManagerTests.repeatedRetryAndStop`, `SyncManagerTests.boundedReconnects` | met and tested |

### iOS push and calling

| ID | Condition | Test | Status |
|---|---|---|---|
| TM-PUSH-01 | Foreground message push | `PushDeliveryTests.aMessageWhosePushDoesNotComeIsToldOf` | met but untested |
| TM-PUSH-02 | Background message push | `PushContractTests.partialPayloadAndRestylingRespectGatewayRestrictions` | needs a device |
| TM-PUSH-03 | Notification-triggered cold launch | - | needs a device |
| TM-PUSH-04 | Duplicate push | `UnreadBadgeTests.repeatedPushCountsOnce` | met and tested |
| TM-PUSH-05 | Delayed push | `PushDeliveryTests.aPushForAReadMessageIsKnown`, `UnreadBadgeTests.latePushForAReadMessageIsNotCounted` | met but untested |
| TM-PUSH-06 | Missing push | `PushDeliveryTests.aMessageWhosePushDoesNotComeIsToldOf` | met but untested |
| TM-PUSH-07 | APNs token rotation | - | met but untested |
| TM-PUSH-08 | Locked-screen incoming call | - | needs a device |
| TM-PUSH-09 | Incoming during an active call | `CallKitTests.busyRingPolicy` | met and tested |
| TM-PUSH-10 | Cancel before answer | `CallKitTests.ringSummaryMustHaveBeenPresent` | met and tested |
| TM-PUSH-11 | Answer on another device | `CallKitTests.ownMembershipMustDisappearBeforeAnsweringElsewhere` | met and tested |
| TM-PUSH-12 | Call during network migration | `CallReconnectTests.aReconnectReadsTheParticipantsAgain` | needs a device |
| TM-PUSH-13 | Audio interruption | `CallAudioTests.anInterruptionPausesAndItsEndResumesOnce` | needs a device |
| TM-PUSH-14 | Bluetooth disconnect | `CallAudioTests.aLostHeadsetGoesToTheReceiverUntilTheCallEnds` | needs a device |
| TM-PUSH-15 | CallKit state reconciliation | `CallKitTests.departureGraceResetsOnReturn` | met and tested |

### macOS lifecycle

| ID | Condition | Test | Status |
|---|---|---|---|
| MAC-TEST-01 | Window Close / Reopen | `MacAccountKeeperTests.badgeAndVerificationFollowTheServiceWithoutAWindow` | partly |
| MAC-TEST-02 | Multiple Windows | `RoomWindowTests.windowsReuseOneSessionPerRoomAndRejectAnotherAccount` | met and tested |
| MAC-TEST-03 | App Hide / Show | - | partly |
| MAC-TEST-04 | Screen Lock / Unlock | `ScreenAttendanceTests.nobodySeesALockedScreen` | needs a device |
| MAC-TEST-05 | System Sleep / Wake | `SyncManagerTests.sleeping`, `SyncRecoveryTests.sleepDuringFirstStart` | partly |
| MAC-TEST-06 | Extended Idle | - | needs a device |
| MAC-TEST-07 | App Nap | - | needs a device |
| MAC-TEST-08 | Network Interface Switching | `SyncManagerTests.transientRouteChangesDoNotRestartLiveSync` | partly |
| MAC-TEST-09 | VPN Reconnection | - | needs a device |
| MAC-TEST-10 | Audio Device Hot-plug | `CallAudioTests.aRouteBeforeTheMicrophoneStartsIsNotChecked` | needs a device |
| MAC-TEST-11 | Camera Device Hot-plug | - | needs a device |
| MAC-TEST-12 | Graceful Termination | - | missing |
| MAC-TEST-13 | Unexpected Termination | - | missing |
| MAC-TEST-14 | Long-running Session | - | missing |

### Cross-platform consistency

| ID | Condition | Test | Status |
|---|---|---|---|
| TM-X-01 | iOS to macOS messaging | `LiveChatEndToEndTests.delivery` | met but untested |
| TM-X-02 | macOS to iOS messaging | - | met but untested |
| TM-X-03 | Simultaneous multi-device messaging | `ApiTunnelServerTests.messagesSentAtOnceAreListedOnce` | partly |
| TM-X-04 | Read receipt synchronization | `MatrixServiceDeliveryTests.newerMessagesAreNotTakenForRead` | partly |
| TM-X-05 | Edit synchronization | `TimelineTableRefreshTests.anEditThatArrivesWithANewMessageIsDrawn` | met but untested |
| TM-X-06 | Redaction synchronization | `ContentArchiveTests.mergeAndRedaction` | met but untested |
| TM-X-07 | Reaction synchronization | `LiveMessageTests.everyKindBecomesARowAndGivesWay` | met but untested |
| TM-X-08 | Offline message recovery | `CatchUpDigestTests.oldMessagesBecomeOneNotification` | met but untested |
| TM-X-09 | Cross-device call state | `CallKitTests.ownMembershipMustDisappearBeforeAnsweringElsewhere` | met and tested |
| TM-X-10 | Device revocation | `Sync.testExpiredSessionBlocksSync` | met but untested |
| TM-X-11 | Encryption key recovery | - | met but untested |
| TM-X-12 | Account logout propagation | - | partly |

## Device checklist

Mark the box with date, device, OS version and app commit; write what differed. Also go through the lists in [CALL-AUDIO-001](contracts/CALL-AUDIO-001.md) and [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) ("Only a device can show").

### iPhone and iPad: lifecycle

| Done | ID | Steps | Expected |
|---|---|---|---|
| [ ] | TM-LIF-04 | Send a message while offline, let iOS end the app (open several heavy apps), open it | Signed in without asking; the message is sent once |
| [ ] | TM-LIF-05 | Force quit, send a message to the account from elsewhere, wait, open | A visible push still arrives; after opening, the room and badge are right |
| [ ] | TM-LIF-07 | Lock the device, send a message to it, unlock | Banner on the lock screen follows the preview setting; no sign-out after unlock |
| [ ] | TM-LIF-08 | Restart the phone and send a message before the first unlock | At most a "New message" banner; signed in after unlock |
| [ ] | TM-LIF-10 | Turn on Low Data Mode and open a room with media | Known gap: behaves as usual |
| [ ] | TM-LIF-11 | Simulator: simulate a memory warning in a long room | No crash; rows lay out again |
| [ ] | TM-LIF-12 | Deny notifications, open Settings | The app says notifications are off |
| [ ] | TM-LIF-13 | Revoke the microphone, then start a call, and answer one from CallKit | The app says it is not allowed; the CallKit answer is a known gap |
| [ ] | TM-LIF-14 | The same with the camera, also on the QR scanner | As above |

### iPhone: network

| Done | ID | Steps | Expected |
|---|---|---|---|
| [ ] | IOS-CONN-01 | On Wi-Fi with the app open, turn Wi-Fi off; send a message | Status shows reconnecting, then synced; the message arrives once |
| [ ] | IOS-CONN-02 | Turn Wi-Fi on again | As above |
| [ ] | IOS-CONN-03 | Airplane Mode on, send two messages, off | Both sent once, in order |
| [ ] | IOS-CONN-07 | Network Link Conditioner: 10% loss, chat and call | Messages arrive; call recovers or says why |
| [ ] | IOS-CONN-09 | Turn a VPN on and off during sync | Synced again without restarting the app |
| [ ] | IOS-CONN-10 | Stop LiveKit during live chat and a call, start it | Messages keep arriving through Matrix; live chat returns; the call reconnects or ends with a reason |
| [ ] | TM-PUSH-12 | Call, then move from Wi-Fi to cellular | "Reconnecting…", then sound again; same call |

### iPhone: push and calls

| Done | ID | Steps | Expected |
|---|---|---|---|
| [ ] | TM-PUSH-01 | App in front on another room, send a message | One banner |
| [ ] | TM-PUSH-02 | App in background, send a message in an encrypted room | One banner with the text, right badge |
| [ ] | TM-PUSH-03 | App closed, tap a banner; also type a reply, with "Keep Me Signed In" on and off | Opens at the message; the reply is sent, or a notice says it was not |
| [ ] | TM-PUSH-04 | Send one message while the app is in front and behind | Never two alerts |
| [ ] | TM-PUSH-05 | Read a message on another device while the phone is offline, reconnect | No new alert for it; old banner stays (known gap) |
| [ ] | TM-PUSH-06 | Block APNs (network filter) with the app in front | The message shows from sync after about 5 s |
| [ ] | TM-PUSH-07 | Reinstall or restore the app, sign in, send | Push arrives; the old pusher is gone |
| [ ] | IOS-PUSH-21 | Sign out in Airplane Mode, then send to the account | No push arrives; signing in again brings them back |
| [ ] | TM-PUSH-08 | CallKit build: call a locked phone, and a closed app | System call screen; answer joins with sound (IOS-CK-14, IOS-CK-15) |
| [ ] | IOS-CK-06 | Decline from the lock screen | The caller stops ringing |
| [ ] | IOS-CK-11 | Call a phone in Focus | A "Missed call" notice |
| [ ] | TM-PUSH-13 | During a call: Siri, a phone call, an alarm | Sound comes back, mute unchanged |
| [ ] | TM-PUSH-14 | Take away a Bluetooth and a wired headset | Sound goes to the receiver |
| [ ] | IOS-CK-18 | Developer settings, Reset Media Services during a call | Sound comes back |

### Mac

| Done | ID | Steps | Expected |
|---|---|---|---|
| [ ] | MAC-TEST-01 | Close all windows, receive a message, reopen | Notification and Dock badge while closed; windows show current state |
| [ ] | MAC-TEST-03 | Hide the app, receive, show | As above |
| [ ] | MAC-TEST-04 | Lock the screen with a conversation in front, receive there, unlock; the same after switching to another user | A system notification; unread on another device until unlocked, read after |
| [ ] | MAC-TEST-05 | Sleep 10 minutes, wake | Synced again by itself |
| [ ] | MAC-TEST-06 | Leave running for some hours, then send to it | Message arrives without a click |
| [ ] | MAC-TEST-07 | On battery with the window hidden for 30 minutes | Notifications arrive promptly |
| [ ] | MAC-TEST-08 | Switch between Wi-Fi and Ethernet | Synced again |
| [ ] | MAC-TEST-09 | Connect and drop a VPN | Synced again |
| [ ] | MAC-TEST-10 | Unplug the chosen microphone and headphones during a call | Default device takes over |
| [ ] | MAC-TEST-11 | Unplug the camera during a video call | Note what happens (no handler of its own) |
| [ ] | MAC-TEST-12 | Quit while a message is being sent; open | Sent once |
| [ ] | MAC-TEST-13 | Force quit during sync; open | Signed in, no lost or doubled messages |
| [ ] | MAC-TEST-14 | Run for days; watch memory and CPU in Activity Monitor | No steady growth |

### Both together

| Done | ID | Steps | Expected |
|---|---|---|---|
| [ ] | TM-X-01 | Send text, media and encrypted messages from iPhone to Mac | Arrive once, decrypted |
| [ ] | TM-X-02 | From Mac to iPhone | As above |
| [ ] | TM-X-03 | Send several at once from both | Same order on both; none missing (known SDK fault: reopen the room) |
| [ ] | TM-X-04 | Read on one | Count clears on the other; banner removal is a known gap |
| [ ] | TM-X-05 | Edit, delete and react on one (TM-X-06, TM-X-07) | Same on the other |
| [ ] | TM-X-09 | Ring both, answer on one | The other stops ringing |
| [ ] | TM-X-10 | Remove one device from the other | It asks to sign in again |
| [ ] | TM-X-11 | Sign in a new device and restore with the recovery key | Old encrypted messages readable |
| [ ] | TM-X-12 | Sign out one everywhere | Note what local data and banners remain |
