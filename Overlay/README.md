# Overlay: this fork on top of upstream

This fork follows
[denisflorentmediagroup/plic](https://github.com/denisflorentmediagroup/plic)
and never changes a file upstream owns. What it adds lives in `Overlay/` and
`.github/workflows/myong-*.yml`, so merging upstream does not conflict.

`Overlay/overlay.py apply` makes `Overlay/.tree`: a copy of upstream with the
three layers below on it. Everything is built from that copy: the iPhone and
iPad app, the Mac app and the push gateway.

| Layer | Where | What it is for |
|---|---|---|
| Patches | `Patches/*.patch` | The few lines that hook our code into upstream's files |
| Files | `Files/<path in the repository>` | New files of ours |
| Settings | `overlay.conf` | Identity: bundle, app group, OAuth, push, team |

Settings are replaced across the whole tree, so a file upstream adds gets them
too. If a setting no longer matches anything, or upstream's identity is left
somewhere, the build stops and says where.

## Building

```
brew install xcodegen
cp Secrets.xcconfig.example Secrets.xcconfig   # then set DEVELOPMENT_TEAM
Overlay/build.sh                 # iOS, Mac and gateway, unsigned
Overlay/build.sh test            # the Mac app's unit tests
Overlay/build.sh prepare         # only make the projects, to open in Xcode:
open Overlay/.tree/iOS/PlicMobile.xcodeproj
open Overlay/.tree/Relay.xcodeproj
```

`.tree` is made again by each build: do not edit there.

## Following upstream

`Upstream sync` runs every day. It merges upstream, replays the patches with a
three-way merge, applies the settings, builds and tests the result, then moves
`main` to it and deploys the gateway. When something does not fit, `main`
stays as it is and a pull request from `upstream-sync` says what.

By hand: `Overlay/sync-upstream.sh --build`.

If it says `CONFLICT in 000N-name`:

```
cd Overlay/.series               # a Git repository with one commit per patch
# resolve the files, git add them, then
git rebase --continue
cd ../.. && Overlay/overlay.py save
```

Commit `Overlay/Patches`, and run the sync again.

### Repository settings

| Kind | Name | For |
|---|---|---|
| Variable | `DEVELOPMENT_TEAM` | The Apple team ID, for the gateway |
| Variable | `SYNC_MODE` | `pr` to get a pull request instead of a push |
| Secret | `SYNC_TOKEN` | Merges that change upstream's workflows: a fine-grained token with Contents, Pull requests and Workflows read and write |
| Secret | `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` | Deploying the gateway |
| Secret | `APNS_KEY_ID`, `APNS_PRIVATE_KEY` | The APNs key (`APNS_SANDBOX_*` and `APNS_PRODUCTION_*` for one each) |

GitHub keeps scheduled workflows off in a fork until they are enabled in its
Actions tab.

## Changing the patches

```
Overlay/overlay.py series        # opens Overlay/.series
# edit upstream's files in Overlay/.series
Overlay/overlay.py save 0008-what-it-does
```

`save` with an existing name adds to that patch. Put new code in `Files/` and
keep a patch to the lines that call it.

| Patch | What it adds |
|---|---|
| `0001-room-list-flags` | Mark as unread (MSC2867), low priority |
| `0002-slash-commands` | `/me`, `/notice`, `/plain`, `/shrug`, `/tableflip`, `/unflip`, `/lenny`, `/topic`, `/roomname`, `/myroomnick`, `/invite`, `/kick`, `/ban`, `/unban` |
| `0003-bubble-tail` | Messages' tail under the last bubble of a run |
| `0004-room-tools` | In the room's Security tab: turn on encryption, answer requests to join, unban, report the room |
| `0005-thread-list` | The room's threads, from the conversation's menu |
| `0006-account-tools` | Turn off recovery, reset the identity, ignored people |
| `0007-send-location` | Send where you are, from the attachment menu |
| `0008-user-verification` | Verify another person by emoji, and their status, in their profile |
| `0009-media-timeline` | A timeline of a room's media only, for "Media" in the conversation's menu |
| `0010-stickers` | Send stickers (MSC2545 packs), add your own, from the attachment menu |
| `0011-sign-in` | Sign in and link a device with a QR code (MSC4108), create an account |
| `0012-account-forms` | Change the password, set a status |
| `0013-pinned-layouts` | Pinned conversations above the list: Messages, 1 × 16, 4 × 4, 3 × 3, 1 × 1 with details, or upstream's list, from the sort menu |
| `0014-encryption-warnings` | "Hide Encryption Warnings" in the Encryption settings |
| `0015-critical-alerts` | Critical alerts for chosen rooms, on both platforms and in the push extension |
| `0016-icloud-sync` | Settings in step through iCloud, and the sign-in page filled in on a new device |
| `0017-fixes` | Bugs found in upstream: hanging up waits for a slow server; a second share before the app opens is lost; a failed share looks done; a saved draft replaces new typing; a finished upload deletes the next draft; a reply from a banner passes the app lock; new messages stay uncounted after a room was marked read; reading around an old message marks the whole room read; the push gateway drops notifications when Apple is busy |
| `0018-server-encryption` | New rooms are honest about a server that takes encryption out (`io.element.e2ee.force_disable`) |

Critical alerts need Apple's permission for the bundle ID. Once it is granted,
set `CRITICAL_ALERTS = YES` in `overlay.conf`. Until then the switch explains why
it cannot be turned on.

Server administration (users, rooms, registration tokens) appears in the Account
settings when the homeserver answers this account on the Synapse Admin API, as
Synapse and Tuwunel do for administrators.

iCloud sync is off until someone turns it on in the Behavior settings. It uses
iCloud's key-value store, so the App ID needs the iCloud capability; set
`ICLOUD_SYNC = NO` in `overlay.conf` to sign without it.

On a Tuwunel with tuwunel-ext, the Encryption settings show the server-kept
recovery key, and Server Administration gains accounts' keys and recovery,
profile sources, room settings, members and messages, files, and the search
index. Not covered: `us.myong.backfill` (application service tokens only) and
opening a session as another user.

Widgets and room upgrade need no patch of their own: they sit in the views that
`0005` and `0004` hook in. The QR code signs in a new device; the SDK offers no
QR verification for a device that is signed in already, only emoji.

## Push and OAuth

One Cloudflare Worker on `PLIC_HOST` (`plic.myong.us`) is the push gateway and
also serves the pages the OAuth consent screen links to. The OAuth redirect
scheme is that host reversed, `us.myong.plic`, as the Matrix authentication
service requires.

To set it up once:

1. In the Apple Developer account, register `us.myong.plic`,
   `us.myong.plic.NotificationService`, `us.myong.plic.ShareExtension` and the
   app group `group.us.myong.plic`, and create an APNs key.
2. Deploy, with `myong.us` on the Cloudflare account:

   ```
   npx wrangler login
   APNS_KEY_ID=… APNS_PRIVATE_KEY="$(cat AuthKey_….p8)" Overlay/deploy-gateway.sh
   ```

   or set the secrets above and run the `Deploy gateway` workflow.
