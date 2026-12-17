<p align="center">
  <img src="site/icon-256.png" alt="The Metrix app icon: a speech bubble holding a grid of dots" width="128" height="128">
</p>

<h1 align="center">Metrix</h1>

<p align="center">
  A <a href="https://matrix.org">Matrix</a> client for iPhone, iPad and Mac, for any homeserver.
</p>

<p align="center">
  <a href="https://metrix.myong.us/">Site</a> ·
  <a href="https://metrix.myong.us/privacy/">Privacy policy</a> ·
  <a href="https://metrix.myong.us/support/">Support</a>
</p>

Metrix is a fork of [Plic](https://github.com/denisflorentmediagroup/plic) by
Denis Florent Media Group, itself a fork of [Relay](https://github.com/subpop/Relay)
by Link Dupont, Andrew Hunter and Lukas Frias Santos. It keeps their SwiftUI
interface over the [Matrix Rust SDK](https://github.com/matrix-org/matrix-rust-sdk)
and their security-first choices, adds an iPhone and iPad app, and fills in
Matrix features. It is not published by Denis Florent Media Group.

## What it does differently

- **Message keys go only to verified devices.** Room keys are shared only with
  devices signed by their owner's cross-signing identity, and there is no
  setting to turn this off. Call keys go to every device that joins the call.
- **What it keeps is encrypted.** The SDK's stores and the message search index
  are encrypted with a key held in the Keychain, readable only on this Mac and
  never backed up. If the Keychain cannot supply that key, Metrix opens nothing.
- **Attachments stay in memory.** Received images, videos, PDFs and voice
  messages are decrypted in memory and shown or played by Metrix itself. Nothing
  reaches the disk unless you save it.
- **Links are vetted.** One policy decides which links in a message are
  clickable, and checks again on click. Link previews are off by default.
- **You choose what notifications show.** macOS keeps notifications outside
  Metrix's encryption, so they can be limited to the sender's name, or to nothing.
- **Nothing of ours in between.** No analytics, no crash reporting, no
  telemetry, and no server run by us.

[SECURITY.md](SECURITY.md) explains these choices and lists what is still open.

## Requirements

- iOS and iPadOS 26 or later; macOS 26.5 or later, on Apple Silicon
- A Matrix account, on any homeserver

## What Metrix adds

- An iPhone and iPad app (`iOS/`), in the style of Messages.
- Pinned conversations above the list, in the Messages layout or 1 × 16,
  4 × 4, 3 × 3, or 1 × 1 with details.
- Mark as unread, low priority, slash commands (`/me`, `/notice`, `/plain`, ...),
  threads list, media timeline, stickers (MSC2545), location, widgets, room
  upgrade, verifying other people by emoji.
- Sign in with a QR code (MSC4108), create an account, single sign-on when a
  server has no OAuth, change the password, set a status, delete the account.
- Settings and pinned conversations in step through iCloud.
- Server administration (Synapse Admin API; Tuwunel and tuwunel-ext's
  extensions) for administrators.
- "Hide Encryption Warnings" for servers that keep rooms unencrypted on purpose.
- A push server of your choosing (Settings > Notifications); none is built in.

## Building

1. Copy the build settings template, then set `DEVELOPMENT_TEAM` in it to your
   Apple Developer Team ID:

   ```
   cp Secrets.xcconfig.example Secrets.xcconfig
   ```

2. Mac: open `Metrix.xcodeproj` in Xcode 27 and build the **Metrix** scheme.
3. iPhone and iPad: `brew install xcodegen`, then
   `cd iOS && xcodegen generate` and open `iOS/MetrixMobile.xcodeproj`.

The `RelayKit` and `RelayInterface` modules keep Relay's names.
[CONTRIBUTING.md](CONTRIBUTING.md) covers the tests, a local homeserver for
development, and debugging with the Activity Log.

## Releasing

`scripts/release.sh` archives the App Store builds for iOS and the Mac, signed
with your team, and `--upload` sends them to App Store Connect.
[docs/AppStore.md](docs/AppStore.md) has the one-time setup and the answers App
Store Connect asks for. The site (`site/`: the privacy policy and support
pages the OAuth consent screen and the App Store link to) is published with
GitHub Pages on `metrix.myong.us`.

## Publishing your own build

Metrix identifies itself to homeservers and to Apple. A build you distribute
must use identifiers of its own:

- `BUNDLE_ID_PREFIX` and `APP_DISPLAY_NAME` in `Secrets.xcconfig`;
- the app group, in the `.entitlements` files and in the two `AppGroup.swift`
  files;
- the OAuth client identity in `OAuthClientIdentity.swift`, and the matching URL
  scheme in `Metrix/Info.plist`. An OAuth client must name a domain you control.

## Following Plic

Plic stays a remote, for changes worth bringing over by hand:

```
git remote add plic https://github.com/denisflorentmediagroup/plic.git
git fetch plic && git merge plic/main     # then resolve, build and test
```

## License

Metrix's code is licensed under the [Apache License 2.0](LICENSE). Artwork that
comes from Relay, such as the sample avatars in `scripts/profiles`, is licensed
under [CC BY-SA 4.0](LICENSE-CC-BY-SA). [NOTICE](NOTICE) lists the third-party
software Metrix includes.
