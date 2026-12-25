# SYNC-CONNECTION-001 Keeping the sync connected

Requirement: section 23 (connection). Platforms: macOS, iOS; on iOS the databases also close in the background,
which `StoreSuspension` decides and this contract does not cover.
Code: `RelayKit/Services/SyncManager.swift`, `SyncDiagnostics.swift`; `Metrix/Utilities/ActivityLogRedactor.swift`.

Status: **tested** = an automated test fails when the rule is broken; **partly** = see the note;
**untested** = code only.

- **Precondition:** signed in, and the server has not refused the session.
- **Input:** network state, route, sleep and waking, the SDK's sync state, the room list's state, a retry timer.
- **States:** idle → active ⇄ sleeping, active → offline → rebuilding → active. Every input is handled in turn.
- **Ownership:** `SyncManager` owns the one sync service there is, and at most one rebuild.
- **Persistence:** none of its own; the SDK keeps its position.
- **Privacy:** the Sync Status shows a reason, a count and times. An exported log has no names or IDs unless asked for.

| Rule | Test | Status |
|---|---|---|
| Live and "last synced" need an answer of the server, not only a service that says it runs | `silentServer`, `silentFirstStart`, `onlyStatesAfterAnAnswerCount` | tested |
| Until then a rebuild stays "reconnecting", and send queues stay off after an outage | `silentServer` | partly: not the queues |
| A failed probe of `/versions` does not keep the sync away | `blockedProbe` | tested |
| A route that changes during a rebuild restarts the sync once when that ends; one still without an answer ends at once | `routeChangeRestartsOnce`, `routeChangeDuringRebuild`, `active` | tested |
| The same during the first start | none | untested |
| A rebuild ends within 60 s: torn down, and tried again after the usual wait | `hungRebuild` | tested with 1 s |
| Never two rebuilds; one that was given up changes nothing when it goes on | `hungRebuild`, `randomEvents`, `randomDecisions` | tested |
| Some event leaves every state; whatever came before, waking brings the sync back | `randomDecisions`, `randomEvents` | tested with three seeds |
| The Mac sleeping during the first start begins it again on waking | `sleepDuringFirstStart` | tested with the notification, not a sleeping Mac |
| Signing out forgets failures, reason and times | `stopForgetsFailures` | tested |
| The SDK stopping is waited for 10 s at most | none | untested |
| The first reason of an outage counts, and time asleep does not | `onlyTheFirstReasonOfAnOutageCounts` | tested |
| An exported log names no room, person, device or server | `namesAndAddressesStayBehind`, `aFormerNameIsKnownToo` | partly: names of people outside direct chats, in free text, are not known |

**Timeouts:** probe 2 s, running 15 s, rebuild 60 s in all, stopping 10 s.
**Retry:** after 1 s, the window doubling to 64 s, at random within its upper half; at least as long as the server asks, up to 60 s.
Back to the start after 30 s of answers.
**Signposts:** subsystem `us.myong.metrix.performance`, category `Sync`: interval `rebuild`, event `firstAnswer`.

## Limits

1. The first start shows what is on disk before there is an answer; it says "Connecting" until then.
2. After waking, the state stays live while the rebuild runs, with "reconnecting" beside it, so that no banner flashes.
3. A call into the SDK cannot be ended from outside: one that hangs is left behind and may hold on to memory.
4. Another Wi-Fi with the same router address is not seen as another route.
5. Recovery on one Mac with the server beside it (`recoveryTimes`): 0.07 s after waking, 1.1 s after the server's
   return, nearly all of it the wait before the first retry. A real network adds its own.
