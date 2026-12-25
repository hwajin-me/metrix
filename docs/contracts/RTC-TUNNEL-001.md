# RTC-TUNNEL-001 Matrix API through the tunnel (app end)

Requirement: sections 23 and 34 (connection), 30 (security). Platforms: macOS, iOS. The wire format and
the server's side are in tuwunel-ext, `docs/matrixrtc-api.md` and `docs/contracts/matrixrtc.md`.
Code: `RelayKit/Call/ApiLink.swift`, `ApiProxy.swift`, `ApiTunnel.swift`, `PacketLane.swift`.

Status: **tested** = an automated test fails when the rule is broken; **partly** = see the note;
**untested** = code only.

- **Precondition:** the person turned it on (`network.apiOverRTC`, off by default) and is signed in.
- **Input, output:** `CONNECT host:port` on a loopback port, with a password; then the bytes of that
  connection. TLS runs from the caller to the homeserver: the tunnel sees ciphertext only.
- **States:** no session → connecting → up → lost → connecting. Only one session at a time.
- **Ownership:** `ApiLink` owns the session and the proxy, the proxy its connections, the tunnel its streams.
- **Persistence:** none. Nothing is resumed or replayed: HTTP clients ask again.
- **Privacy:** no URL, token or address is logged, only that a try began, came up or failed, with a random ID. The proxy's password lives in memory.

| Rule | Test | Status |
|---|---|---|
| Off: no proxy, no request changes its way | `SecurityPolicyTests` | partly: the sessions, not the whole app |
| Only the homeserver's own host and port, `wss` media server, protocol version 1 | `onlyTheHomeserverItself` | tested |
| Without the password nothing is dialled | `proxyRoutes` | tested |
| Any answer but 200 to the session request: HTTPS | `withoutASessionRequestsGoStraightThere` | tested for 503 |
| A stream that is refused or not opened within 5 s goes straight there, and so does everything for 30 s | `aTunnelThatLeadsNowhereIsAvoided`, `aStreamThatIsNeverOpenedGoesAround` | tested |
| The Sync Status names the way requests go and why it last changed: while a tunnel is up and avoided that is HTTPS; tries that fail later do not hide why it went | `theRouteSaysWhyItLastChanged`, `withoutASessionRequestsGoStraightThere` | partly: not with a real tunnel |
| In Low Data Mode no tunnel is started, the server is not asked, and no timer tries again; it starts when that ends. One that is up stays | `withoutASessionRequestsGoStraightThere` | partly: not that one stays |
| Health is judged by the gateway's answers, never by LiveKit's state; a packet that LiveKit keeps holds nothing up | `aStuckPacketHoldsNothingUp`, `aSilentGatewayIsNoticed` | tested |
| PING until PONG before the first stream; stream numbers start at random | `asksAgainUntilTheGatewayAnswers`, `startsAtAnotherNumberEachTime` | tested |
| Every PING is answered although nobody reads | `pingsAreAnsweredWhileNobodyReads` | tested; behind the app's own upload it can be late |
| After RESET 6 new streams in the same session | `newStreamsAfterTheGatewayCameBack` | tested |
| Credit is kept in both directions; too much data ends the stream with reason 4 | `aReaderThatStopsHoldsTheSender`, `moreThanAllowedEndsTheStream` | tested |
| Packets leave one at a time, in order; one that fails does not stop the next | `oneAtATimeInOrder` | tested |
| When a tunnel comes up, direct connections to that host move after 20 s of silence; others stay | `onlySilentConnectionsMove` | tested; a request that waits 20 s for its answer is cut (the SDK gives up after 30 s) |
| That time doubles with each failure in a row; several at once are one | `aTunnelThatFailsAgainAndAgainIsGivenUp` | partly: the count, not the time |
| A tunnel that fails to open streams three times in a row is given up | `aTunnelThatFailsAgainAndAgainIsGivenUp` | tested |
| The port comes back after a stop, once, also with several callers | `startsOnceAndComesBack` | tested on macOS; iOS suspension needs a device |
| A quick or full LiveKit reconnect ends the session | none | untested |
| The server ends the session when the device is signed out; the app then leaves the tunnel | `matrixThroughTheTunnel` | tested against Tuwunel `dda5113` |
| Before the app signs out it leaves the tunnel, so that the answer is not lost | none | untested |
| HTTPS, sync, encrypted messages and media of the Matrix SDK through the tunnel | `matrixThroughTheTunnel` | tested against Tuwunel, rtc-gateway `dda5113` and LiveKit 1.14.1 on one Mac |

**Timeouts:** session request 10 s, gateway present 12 s, first PONG 10 s, OPENED 5 s, silence 15 s and then
10 s for an answer (3 s after waking), LiveKit taking nothing 8 s.
**Retry:** 5 s, doubling to 1 h; back to 5 s after a session of 2 min. A server without the route: 1 h. After 429 at least as
long as the server asks (`waitsAsLongAsTheServerAsks`). Up to a quarter more at random.
**Cancellation:** signing out cancels the session and closes every stream. Turning it off takes effect at the next start.

## Open gaps

1. `http` homeservers are not supported through the proxy (405); they are allowed only on this computer.
2. If another program holds the port for good after iOS closed it, the SDK stays offline until that ends: its proxy
   address cannot be changed. The app keeps trying, at most 30 s apart.
3. Real devices, mobile networks, system proxies and VPNs: not tested.
