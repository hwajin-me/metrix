# Architecture

How Metrix's parts work together, on the branch `rtc-api`. Rules and their tests are in the [contracts](contracts/); the status of each requirement is in [requirements-traceability.md](requirements-traceability.md), open limits in [known-issues.md](known-issues.md).

## apple-platform-architecture

| Part | Where | What it is |
|---|---|---|
| Interface | `Packages/RelayInterface` | Protocols and value types the views use |
| Core | `RelayKit/` | Matrix SDK (Rust, through its Swift bindings), sync, storage, calls, live chat; built for both platforms |
| Mac app | `Metrix/` | SwiftUI views; most views are shared with iOS |
| iPhone and iPad | `iOS/Metrix`, `iOS/MetrixNotifications`, `iOS/MetrixShare`, `iOS/MetrixWidgets` | App, notification service extension, share extension, widgets |

- [MatrixService.swift](../RelayKit/Services/MatrixService.swift) owns the SDK client and the services around it.
- Swift 6 language mode; UI code on the main actor. Platform differences are `#if os(...)` branches.
- Deployment targets: iOS 26.0, macOS 26.5.

## connection-supervisor

- [SyncManager.swift](../RelayKit/Services/SyncManager.swift) is the only owner of the Matrix sync (native sliding sync). Contract: [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md).
- States: idle, active, sleeping, offline, rebuilding, pending restore. Inputs: network path, sleep and wake, the SDK's state, a retry timer.
- "Live" needs an answer from the server, not only a running service. Never two sync services at once.
- Retries: from 1 s, the window doubling to 64 s with random spread; `Retry-After` up to 60 s is honoured.
- A rebuild has a limit (60 s, growing to 240 s); stopping has 10 s.
- The sync, live chat, calls and the tunnel each keep their own connection state.
- Optional: Matrix HTTPS through a LiveKit data channel to a gateway, off by default, with fallback to direct HTTPS ([ApiLink.swift](../RelayKit/Call/ApiLink.swift), [RTC-TUNNEL-001](contracts/RTC-TUNNEL-001.md)). TLS stays end to end with the homeserver.
- Show-once rule for the sender's own list while the SDK has its fault: [TIMELINE-REPEATS-001](contracts/TIMELINE-REPEATS-001.md).

## session-restoration

- The session (tokens, device ID) is in the Keychain ([KeychainService.swift](../RelayKit/Services/KeychainService.swift)); the SDK's encrypted stores hold the sync position, keys and send queue.
- [AuthenticationService.swift](../RelayKit/Services/AuthenticationService.swift) rebuilds the client on the same stores; `MatrixService.restoreSession` allows one restore at a time.
- A Keychain that cannot be read (before the first unlock) is not treated as signed out.
- A 401 with `soft_logout` keeps the session, device and keys (read in the code, not run).
- Tokens refreshed by another process win over older unsaved ones.
- Sign-out stops push at once, gives the server 15 s, clears the session, then erases drafts, banners, share targets and earlier message versions.
- "Keep Me Signed In" off asks for confirmation at restore.

## ios-lifecycle

- [MetrixApp.swift](../iOS/Metrix/MetrixApp.swift) follows the scene phase; [BackgroundFetch.swift](../iOS/Metrix/BackgroundFetch.swift) runs background tasks and silent pushes.
- [StoreSuspension.swift](../RelayKit/Services/StoreSuspension.swift) closes the databases before iOS suspends the app, also when background time expires, and reopens them in front.
- Work that must finish in the background holds the stores open (`withStores`): fetch, send, declining a call, sign-out.
- Low Power Mode reduces background work. Low Data Mode and thermal state are not read.
- Rows: `IOS-LIF-*` and `TM-LIF-*` in the traceability table. No contract of its own.

## macos-lifecycle

- [MetrixMacApp.swift](../Metrix/MetrixMacApp.swift) holds one `MatrixService` for all windows.
- [MacAccountKeeper.swift](../Metrix/Features/MacAccountKeeper.swift) restores the session and keeps badge, verification notices and sign-out cleanup going without a window. Contract: [MACOS-LIFECYCLE-001](contracts/MACOS-LIFECYCLE-001.md).
- [MacBackground.swift](../Metrix/Features/MacBackground.swift): menu bar item, login item, activity against App Nap. [MacUpdates.swift](../Metrix/Features/MacUpdates.swift): daily update check that blocks nothing.
- System sleep tears the sync down, waking rebuilds it.
- Screen lock, user switching and termination have no handling of their own.

## push-notifications

- Path: homeserver, then a Matrix push gateway (by default the homeserver's own `/_matrix/push/v1/notify`), then APNs. Contract: [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md).
- [PushRegistration.swift](../iOS/Metrix/PushRegistration.swift) registers the token and the pusher.
- [NotificationService.swift](../iOS/MetrixNotifications/NotificationService.swift) opens the encrypted store, decrypts and shows the banner.
- [MessageDelivery.swift](../Metrix/Models/MessageDelivery.swift) lets push or sync show a message, not both. In front, push has 5 s, then sync shows it.
- Counts for the icon are shared through the app group ([UnreadBadge.swift](../RelayKit/Core/UnreadBadge.swift)).
- A push that says "read elsewhere" starts a sync. Removing the banners after it is not connected yet ([known issues](known-issues.md)).
- The Mac has no APNs path in this code: it notifies from sync while it runs.

## callkit-pushkit

- [CallCenter.swift](../iOS/Metrix/Calls/CallCenter.swift) owns CallKit: report, answer, decline, end, timeout, answered elsewhere.
- Pure decisions are in [SystemCallState.swift](../Metrix/Views/Call/SystemCallState.swift) and [CallPush.swift](../Metrix/Models/CallPush.swift), which the tests cover.
- PushKit is compiled in only with `METRIX_CALLKIT_PUSH` ([CallKitPush.xcconfig](../scripts/CallKitPush.xcconfig)); the normal release script does not set it.
- Without it, a closed app shows a ringing banner instead of the system call screen.
- There is no VoIP pusher: the notification extension forwards decrypted rings.

## apple-media-engine

- Calls use the LiveKit Swift SDK (WebRTC). [CallViewModel.swift](../RelayKit/Call/CallViewModel.swift) owns the call; [CallWidgetBridge.swift](../RelayKit/Call/CallWidgetBridge.swift) speaks MatrixRTC through the SDK's widget driver; media keys: [CallEncryptionService.swift](../RelayKit/Call/CallEncryptionService.swift).
- Reconnection and membership: [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md). Departures are withdrawn until the server has them ([CallDepartures.swift](../RelayKit/Call/CallDepartures.swift)).
- Sound through interruptions, route changes and resets: [CallAudioPolicy.swift](../RelayKit/Call/CallAudioPolicy.swift) decides, [CallAudio.swift](../RelayKit/Call/CallAudio.swift) acts ([CALL-AUDIO-001](contracts/CALL-AUDIO-001.md)).
- Live chat is a second use of LiveKit: a data-only room per open conversation ([RealtimeChat.swift](../RelayKit/Call/RealtimeChat.swift), [protocol](live-chat-protocol.md)). Every message also goes through Matrix, which is the copy that counts.

## apple-security

- Secrets: Keychain, this device only, readable after first unlock. The Nearby Devices secret syncs by design.
- SDK stores and search index are encrypted. The content archive and the optional store of earlier message versions are not encrypted by the app.
- Room keys go only to devices their owner has signed (identity-based strategy).
- App sandbox, one app group, a shared Keychain group for app and notification extension only; the share extension has none. Hardened runtime on the Mac.
- No App Transport Security exception. Server certificates are checked as usual, also inside the tunnel.
- Notification previews can be limited; an exported activity log replaces known names, IDs and addresses unless asked otherwise.
- Privacy manifests are checked against the sources by `PushDeliveryTests.manifestsDeclareWhatTheTargetsUse`.
