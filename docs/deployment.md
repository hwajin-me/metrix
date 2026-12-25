# Deployment

What the server side and the app need for MatrixRTC. All names below are placeholders (`matrix.example.org`, `sfu.example.org`). The server is built and documented in the tuwunel-ext repository; its contracts and wire protocol are the authority. Nothing here has been deployed or verified from this repository.

## Server

| Part | Needed for | What to set up |
|---|---|---|
| Tuwunel with the `rtc_api` extension | tunnel session route, call token limits, push read badge | HTTPS homeserver; native LiveKit configuration (media server and credentials); native sliding sync (keep both the `unstable` and `stable` endpoints for the coming SDK update) |
| LiveKit server | calls, live chat, tunnel | reachable as `wss://sfu.example.org`; the homeserver must be able to remove participants (used on leave, kick and ban) |
| RTC gateway (`tuwunel-rtc-gateway`), beside the homeserver | tunnel only | one fixed homeserver host and port; control secret shared with the homeserver; secrets in protected files |
| Push gateway with APNs credentials | iPhone and iPad alerts | the homeserver's `/_matrix/push/v1/notify` or another Matrix push gateway |

The server repository has an installer for LiveKit and the gateway (it can be repeated, rolls back on failure and has a remove option) and an operator page that edits only the MatrixRTC settings. It was tested in containers, not in the target kind of guest.

### Limits of the gateway (configurable)

| Limit | Default |
|---|---|
| Streams per session / sessions per user / sessions in all | 64 / 4 / 200 |
| Buffer per session | 8 MiB |
| Stream idle | 120 s |
| Session requests per user | 10 a minute |
| Call tokens per local user | 30 a minute |

### Network and privacy

- TLS runs from the app to the homeserver's normal HTTPS address, also inside the tunnel. The gateway holds no Matrix token and logs counts only.
- Login, registration, SSO, token refresh and the session request stay on ordinary HTTPS.
- A homeserver without the session route, or any answer but 200, leaves the app on HTTPS.

## App

| Setting | Where | Default | Effect |
|---|---|---|---|
| Homeserver | sign-in screen | none | `https://matrix.example.org` |
| Send Matrix Requests over MatrixRTC | Settings, Connection | off | tunnel; takes effect at the next start |
| Live chat | automatic when the homeserver offers native LiveKit tokens | on | [protocol](live-chat-protocol.md) |
| Push Notifications, gateway URL | Settings (iOS) | on, the homeserver's gateway | pusher registration |
| Fetch in the Background | Settings (iOS) | | background sync and cleanup |
| Keep Me Signed In | Settings, Account | on | off asks to confirm at restore |
| `call.rotateKeysOnRemoval`, `call.rotateKeysOnLeave` | `defaults write` | off | replace the call key (see [known issues](known-issues.md)) |
| APNs provider key | Settings, administrators | | uploaded to the homeserver's push gateway |

### Building

Copy `Secrets.xcconfig.example` to `Secrets.xcconfig` (not committed) and fill in your own team and bundle prefix. The CallKit and PushKit path needs [CallKitPush.xcconfig](../scripts/CallKitPush.xcconfig) and the matching Apple capability; `scripts/release.sh` does not set it.

## Approvals

| Step | Who |
|---|---|
| Protocol change | both sides agree first |
| Release, publishing a server version, deployment | owner |
| Any send to real people (real pushes, messages) | owner |
| TestFlight and macOS release (version tag) | owner |
| Turning on call key rotation by default | owner (open) |
