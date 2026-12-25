# Live chat over MatrixRTC, version 2

How two Metrix clients show each other's messages before the Matrix events arrive. It adds nothing that
counts: every message is also sent as an ordinary Matrix event, and that event replaces the live one.
A client that does not know this protocol misses nothing.

Code: `RelayKit/Call/LiveFrame.swift` (format), `RealtimeChat.swift` (connection), `ChatKeyring.swift` and
`ChatKeyBridge.swift` (keys), `RelayKit/Services/LiveRows.swift` (display).
The other protocol, Matrix requests through a tunnel, is described in tuwunel-ext, `docs/matrixrtc-api.md`.

## Connection

- A LiveKit room of its own per conversation, apart from calls. Media server and token come from the homeserver:
  `rtc/transports` and `rtc/livekit/get_token` with slot `us.myong.metrix.chat.v1#ROOM` and a random member ID.
- A participant's LiveKit identity is the unpadded base64 of SHA-256 over the canonical JSON array
  `[user ID, member ID]` (MSC4195). Both IDs in every packet must give the identity that sent it, which the media
  server vouches for. In encrypted rooms the media server is not trusted: see Keys.
- Packets are reliable, named to their receivers, and leave one at a time.

## Packets

Topic `us.myong.metrix.chat.v1`: JSON of at most 8192 bytes, `{sender, member, event}` or `{sender, member, typing}`.
It says that an event was sent, or that someone types. It holds no content.

Topic `us.myong.metrix.chat.v2`: a frame. `uint32 BE length | JSON header (at most 4096) | payload`. Up to 14336 bytes in
one packet; longer ones as a LiveKit byte stream in pieces of that size, with the SHA-256 of the whole as an attribute.

| Header field | In | Meaning |
|---|---|---|
| `kind` | all | `hello`, `key` or `message` |
| `sender`, `member` | all | as above |
| `device`, `key` | hello | where to send the other half of the pairing; this device's public key |
| `asks`, `missing` | hello | wants one back; the other half has not arrived |
| `epoch`, `counter` | message | set when the payload is sealed |

A message's payload is `uint32 BE length | JSON message | bytes of the picture or voice message`. Kinds that make a row:
`text emote notice image video audio file sticker location poll`; kinds that change an event: `edit reaction redaction
vote endPoll receipt`, with `target`. Only `image` and `audio` carry their bytes. Limits: body 64 KiB, picture 10 MiB; the rest is
in `LiveMessage.isValid`. A receiver drops what breaks a limit.

## Who may take part

Each side checks for itself, before it sends to or accepts from a participant: the user is joined to the room, and in
encrypted rooms also that the device is signed by its owner's identity and that no member's identity change is unaccepted.
At most 50 participants and 8 devices per user; others are served by Matrix alone. Whoever hides read receipts takes no part.

## Keys, in encrypted rooms

1. **Pairing.** Each device has an X25519 key pair and a random 32-byte secret per room. It sends
   `{key, secret, room_id}` to one device at a time as an Olm-encrypted to-device message `us.myong.metrix.chat.key.v1`.
2. **Pair key.** `HKDF-SHA256(X25519(own, other) | secret A | secret B, info = "metrix chat pair v1|room|key A|key B", 32 bytes)`,
   with the halves in the order of their public keys. Only two devices that got each other's Olm message have it.
3. **Challenge.** Each side sends `{challenge}` in a `key` frame sealed with the pair key (AES-256-GCM; the additional data names
   room, sender and receiver).
4. **Sender key.** The answer is `{echo, epoch, after, key}`: the other's challenge, and the key with which this
   participant seals its messages. Frames up to counter `after` stay closed to the newcomer.
5. **Messages** are sealed with AES-256-GCM under the sender's key. The additional data is topic, room, kind, sender, member, epoch and
   counter. A counter that was seen, or is more than 1024 behind, is refused; so is an older epoch.
6. **New keys.** The sender key changes when someone comes or goes. The pairing starts over when anyone who was given the secret leaves
   the room, changes identity or signs the device out. Devices are checked again after 30 s, and before use after 90 s.

## Display

A live row is replaced by the Matrix event with the same sender, kind and content; each event replaces one row, so two
equal messages stay two. A live row that no event follows disappears after 30 s, with media after 90 s, and a live change is
undone after 30 s. Nothing live is stored.

## Limits against abuse

150 packets a second and 2 MiB waiting per participant; bounded rows, changes and picture bytes per sender and in total
(`LiveRows`); repeated hellos of refused devices are ignored for up to 20 s.

## What it does not hide

The media server sees who takes part, when, and how much. In rooms without encryption it can read the messages, as the
homeserver can.

## Changes

A change that old clients would misread needs a new topic. New optional fields may be added: unknown ones are ignored.
