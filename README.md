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

Messages and pictures up to 10 MB also travel over this channel, to other Metrix users who have the same conversation open. Commands, thread replies, edits, reactions, videos and other files are not sent this way. Matrix sends every message too, and its copy replaces the live one, which otherwise disappears after 30 seconds (90 for a picture). A live message can therefore be seen even if Matrix later fails to deliver it.

In encrypted rooms these messages are sealed with AES-256-GCM. Each device makes its own key and shares it with the other devices connected to the conversation. To recognise each other, devices post a public key and a secret in an encrypted room event, which only devices signed by their owner's identity can read. Clients leave these events out of the conversation, but a device that is not signed shows each one as a message it cannot decrypt, and they can wake a device for a notification that is then not shown. Metrix accepts the first identity it sees for each member. Rooms with more than 200 members use Matrix alone when encrypted. While any member's identity has changed and the change has not been accepted, live messages stop in that room. The Matrix SDK can miss such a change if the homeserver hides it, so a malicious homeserver that also controls the LiveKit service could read live messages or forge them. A member working together with the homeserver could also pass as another member in live messages, which disappear unless the Matrix event follows. A new key is made whenever someone joins or leaves. The LiveKit service can see typing activity, participant and device identifiers, event IDs, and message sizes and times. In unencrypted rooms it can also see message contents, as the homeserver can, and could forge live messages. People connected to a conversation can tell who else has it open; with read receipts turned off, Metrix does not introduce itself and uses Matrix alone for messages.

## Support and license

[Support](https://metrix.myong.us/support/) · [Privacy policy](https://metrix.myong.us/privacy/)

Metrix is based on [Plic](https://github.com/denisflorentmediagroup/plic), a fork of [Relay](https://github.com/subpop/Relay). See [LICENSE](LICENSE) and [NOTICE](NOTICE) for licensing and attribution.

Published downloads, Homebrew versions and release notes are managed in the [central distribution repository](https://github.com/hwajin-me/homebrew-tap). Install with `brew install --cask hwajin-me/tap/metrix`.
