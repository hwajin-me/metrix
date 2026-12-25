# Performance and reliability budgets

Requirement: section 42. Measured on 2026-12-26 on one Mac (Apple silicon, macOS 27.3) that was busy
with other work, with Tuwunel, the gateway and LiveKit 1.14.1 **on the same Mac**. So these numbers hold the app, the SDK and
the server, and nothing of a real network. They are a baseline to notice a change by, not a
promise for every network.

| Metric | Budget | Measured | Test |
|---|---|---|---|
| Message to the other side's list (HTTPS sync) | p95 500 ms | p50 19 to 24 ms, p95 24 to 110 ms | `budgets` |
| Message kept by the server | p95 500 ms | p50 7 to 10 ms, p95 10 to 21 ms | `budgets` |
| The same through the tunnel | median 500 ms | median 25 to 94 ms, slowest 190 ms | `matrixThroughTheTunnel` (printed, not asserted) |
| Live chat, first message after connecting | 500 ms | 55 ms | `LiveChatEndToEndTests` (printed, not asserted) |
| Opening a room that was loaded before | p95 200 ms | p50 28 ms, p95 35 ms | `budgets` (printed, not asserted) |
| Sync back after sleep and wake, simulated | p95 3 s | 0.07 s | `SyncRecoveryTests` |
| Sync back after the server returns | p95 5 s | 1.07 s | `SyncRecoveryTests` |
| Tunnel back after a media server restart | 15 s | 5.0 to 6.4 s | `messagesSurviveARestartOfTheMediaServer` (limit in the test: 90 s) |
| Live chat back after a media server restart | 30 s | 11 to 26 s | `theMediaServerRestarts` |
| Memory after 200 room openings | below 50 MB more | 4.4 to 4.6 MB | `budgets` |
| Processor when idle, two connected SDK clients | below 1 % of a core | 0.35 % | `budgets` |
| Devices in one live chat | 50, no loss | 7,350 of 7,350, then 2,450 of 2,450 | `manyDevices` |

**Not measured**

| Metric | Why |
|---|---|
| Cold launch, idle processor and memory of the whole app | the tests run the SDK and the view models, not the app with its windows and a real account |
| Idle network use | no counter in the test yet; the sync asks again about every 30 s |
| Foreground and push-triggered recovery, battery | need an iPhone; the time Apple takes to deliver a push is to be noted apart from the app's own |
| Mobile networks, Wi-Fi to mobile | need devices |

To run: `METRIX_API_BUDGETS=1` and the variables at the top of `MetrixTests/ApiTunnelServerTests.swift`,
only this test in the process.
