# Local Matrix fault lab

Use a disposable local account and homeserver. Start the project's local server
with `scripts/seed-homeserver.sh` (see that script's prerequisites/options), then:

```sh
python3 Tools/fault_proxy.py --upstream http://127.0.0.1:8008 --listen 8448 --scenario Tools/fault_scenarios/slow.json
```

Sign Metrix into `http://127.0.0.1:8448`. The app allows loopback HTTP. The
proxy always binds IPv4 loopback; an iOS device needs the server running on that
device or a separately configured tunnel. Restart the proxy to reset occurrence
counters. Stop with Ctrl-C. Do not use production credentials.

```sh
python3 Tools/fault_proxy.py --selftest
```

Selftest uses only temporary loopback listeners and a tiny local upstream. It
checks forwarding, delay/held responses, status/headers, HTML, reset, hang,
truncation, sync drop, throttling, rule selection and queued bridge status.
Swift tests are `MatrixHTTPFaultTests` in the existing MetrixTests target; the
parent build should run these. They inject URLProtocol, with no real homeserver.

## Scenario schema

`{"rules":[{"match":{"method":"GET","path":"/sync","occurrence":1,
"probability":1},"action":{"delay_ms":1000}}]}`

Method is optional, path is a Python regex against the encoded request target
including query, occurrence is one-based (integer or list), probability is 0–1.
Counters increment for matching method/path; first eligible rule wins. Rules
without occurrence repeat. Actions: `delay_ms` before forwarding,
`hold_response_ms` after forwarding, `status` + `body` + `headers`, `html`,
`reset`, `hang`, `truncate_bytes`, `drop_sync_after_bytes`, and
`throttle_bytes_per_sec`. Truncation preserves the original Content-Length so
clients detect an incomplete response. Hang ends on client disconnect.

For bridges, set `room_id` and either `inject_events` on a sync rule or
`queue_events` on a send rule. Queue templates replace `$SENT_EVENT` with the
actual upstream send response's event_id; `echo_delay_ms` gates their delivery
in the next sync. Edit the encoded room regex in bridge_delay.json and room_id
in all bridge scenarios to match the seeded room. MSS scenario emits all three
statuses in order for exercising status transitions, not independent sends.
Fixtures under MetrixTests/Fixtures/Bridge are standalone timeline events;
replace the placeholder reference before future parser tests.

## Manual checks and expected behavior

- Baseline without scenario: sign in, load rooms, send text and upload media.
- slow: loading remains responsive; cancellation/navigation can stop requests.
- overload_429: show rate limiting, avoid retry storms. MatrixHTTP currently
  preserves status/errcode but does not parse Retry-After or retry_after_ms.
- flaky_5xx: surface failure; retry should recover after the fourth matched
  request. Confirm send queues resume after server recovery.
- reset_upload: upload fails visibly, retry works after removing scenario.
- hanging_sync: UI remains responsive; sign-out/cancel stops the long poll.
- captive_portal: HTML is rejected, never interpreted as successful JSON.
- soft_logout: surface expired session and reauthentication; no endless retry.
- bridge_delay: pending send stays visible until delivery/late echo; no duplicate
  message or premature delivery claim. This delays forwarding and synthesizes a
  delayed echo; it does not suppress a real upstream echo.
- bridge_notice_error: notice error appears once in the chosen room; unrelated
  messages still arrive.
- bridge_mss_fail: verify retriable, permanent failure and success transitions
  attach to the referenced send; inspect whether the current app supports MSS.
- Custom truncate/drop/throttle: recover on retry, preserve partial drafts,
  avoid crashes and runaway memory. MatrixHTTP caps decoded bodies at 4 MiB.

This is a buffered HTTP/1.1 lab proxy (32 MiB input cap), not a general production
proxy: no WebSocket/CONNECT, HTTP/2, streaming upload faults or TLS interception.
Upstream HTTPS uses normal certificate validation. Sync drops happen after the
upstream response is buffered; byte throttling applies to the downstream body.
Bridge rewrites require JSON sync responses. The harness exposes missing app
behavior; the checklist describes desired behavior, not verified app results.
