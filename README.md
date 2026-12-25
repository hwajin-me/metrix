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

Everything you do in a conversation also travels over this channel, to other Metrix users who have the same conversation open: messages, formatted text, replies, threads, edits, reactions, deletions, stickers, locations, polls and votes, typing and public read receipts. Pictures and voice messages up to 10 MB are sent whole. Videos and other files are only announced, and open once Matrix delivers them. This works the same in encrypted and unencrypted rooms. Matrix sends every one of these too, and its copy replaces the live one, which otherwise disappears after 30 seconds (90 for media). Settings of the room, membership, verification and calls go through Matrix alone, because the homeserver has to authorise them. Slash commands that act on the room are not sent this way. A live message can therefore be seen even if Matrix later fails to deliver it.

In encrypted rooms these messages are sealed with AES-256-GCM. Each device makes its own key and shares it only with devices connected to the conversation that belong to joined members and are signed by their owner's identity. The keys travel in Olm-encrypted messages from device to device. Metrix accepts the first identity it sees for each member. While any member's identity has changed and the change has not been accepted, live messages stop in that room. Devices are checked again while the conversation is in use, so one that was signed out stops receiving within about 90 seconds, or five minutes if the homeserver does not answer. The homeserver supplies the keys these checks rely on, so a malicious homeserver that also controls the LiveKit service could read live messages or forge them. Members share the keys they read with, so a member working together with the LiveKit service could forge a live message from another member; it disappears when Matrix delivers no such message. A new key is made whenever someone joins or leaves. The LiveKit service can see typing activity, participant and device identifiers, event IDs, and message sizes and times. In unencrypted rooms it can also see message contents, as the homeserver can, and could forge live messages. People connected to a conversation can tell who else has it open; with read receipts turned off, Metrix takes no part and uses Matrix alone for messages. Typing follows its own setting.

## Support and license

[Support](https://metrix.myong.us/support/) · [Privacy policy](https://metrix.myong.us/privacy/)

Metrix is based on [Plic](https://github.com/denisflorentmediagroup/plic), a fork of [Relay](https://github.com/subpop/Relay). See [LICENSE](LICENSE) and [NOTICE](NOTICE) for licensing and attribution.

Published downloads, Homebrew versions and release notes are managed in the [central distribution repository](https://github.com/hwajin-me/homebrew-tap). Install with `brew install --cask hwajin-me/tap/metrix`.
