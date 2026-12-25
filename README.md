<div align="center">
  <img src=".github/assets/logo.png" width="104" alt="Metrix app icon">
  <h1>Metrix</h1>
  <p>A Matrix client for iPhone, iPad, and Mac.</p>
  <p>iOS or iPadOS 26 · macOS 26.5 or later · <a href="https://github.com/hwajin-me/homebrew-tap/releases?q=metrix-v">GitHub Releases</a></p>
  <img src=".github/assets/screenshots/ipad.png" width="640" alt="Metrix on iPad showing the room list and a conversation with sample messages">
</div>

## Get started

- **Mac** — See [GitHub Releases](https://github.com/hwajin-me/homebrew-tap/releases?q=metrix-v) for Mac downloads. Extract the ZIP and move Metrix to Applications.
- **iPhone and iPad** — Install through TestFlight when you have access to a Metrix beta.

Sign in with an account on your Matrix homeserver, or open the demo from the sign-in screen to explore Metrix with sample conversations.

## Features

- Chat in Matrix rooms and direct messages, including end-to-end encrypted conversations.
- Search messages, reply in threads, and react with emoji.
- Organize rooms into lists and customize the interface with appearance profiles.
- Use the split view on iPad and Mac to keep your room list beside the conversation.

## Live chat

Metrix uses native Sliding Sync (MSC4186). On homeservers with native MatrixRTC LiveKit token support, opening a conversation also connects to a separate data channel while the app is active. No microphone or camera is required. Matrix still delivers and stores messages if the channel is unavailable.

The LiveKit service can see typing activity, participant identifiers and event IDs. In unencrypted rooms it can also see short text previews as soon as Matrix queues them, even if delivery later fails. These previews expire after four seconds. In encrypted rooms Metrix retrieves message content through the Matrix SDK and sends no message body over the live channel.

## Support and license

[Support](https://metrix.myong.us/support/) · [Privacy policy](https://metrix.myong.us/privacy/)

Metrix is based on [Plic](https://github.com/denisflorentmediagroup/plic), a fork of [Relay](https://github.com/subpop/Relay). See [LICENSE](LICENSE) and [NOTICE](NOTICE) for licensing and attribution.

Published downloads, Homebrew versions and release notes are managed in the [central distribution repository](https://github.com/hwajin-me/homebrew-tap). Install with `brew install --cask hwajin-me/tap/metrix`.
