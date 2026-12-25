# CALL-AUDIO-001: a call's sound through interruptions, route changes and resets

- **Requirement**: 28 (Audio Session Interruption, Audio Route Change, Media Services Reset Recovery, Audio Device Hot-plug, Audio Capture Recovery) and 27 where it touches sound (CallKit Audio Activation and Deactivation, System Call Interruption)
- **Platforms**: iOS, macOS
- **Code**: `RelayKit/Call/CallAudioPolicy.swift` decides, `RelayKit/Call/CallAudio.swift` acts, `iOS/Metrix/Calls/CallCenter.swift` passes on CallKit
- **Tests**: `MetrixTests/CallAudioTests.swift`
- **Review**: 88b422b was found not ready; this text and the code since answer it

"Tested" means the policy and what drives it, against a stand-in for LiveKit and the session. The code that reads iOS notifications and calls LiveKit is compiled, not tested.

## Who does what

One party switches the audio session on, and it is never this code alone.

| Part | Does |
| --- | --- |
| CallKit | Owns the session of a system call, from `prepare` to the end of the call |
| LiveKit | Owns the session when there is no system call; always owns the engine |
| WebRTC, inside LiveKit | Stops and starts the engine at an interruption, rebuilds it when the route changes its format, and on macOS goes to the default device when the chosen one is gone |
| `CallAudio` | Only what the others leave undone, below |

What they leave undone, as read in LiveKit 2.14.1 and WebRTC m144:

1. At the end of an interruption, at a reset, and when the app comes to the front while WebRTC still remembers an interruption (`handleApplicationDidBecomeActive`), WebRTC sets the session *inactive*: it counts its own activations, and neither LiveKit nor CallKit goes through that count (`RTCAudioSession.mm`, `updateAudioSessionAfterEvent`). Nothing sets it active again.
2. WebRTC starts the engine again whether or not iOS says to resume (`audio_engine_device.mm`, `OnInterruptionEnd`).
3. A media services reset never reaches the engine (`audio_session_observer.h` has no such call), and iOS forgets the category that `SystemCallAudio.prepare` chose.
4. When rebuilding for a new route fails, WebRTC only logs it, and by then has forgotten that anyone recorded or played: making the engine available again starts nothing (`audio_engine_device.mm`, `ReconfigureEngine`).
5. Without a system call, LiveKit prefers the loudspeaker, so sound leaves a lost headset for the whole room.
6. Nothing tells the person.

## Preconditions

- LiveKit's audio manager exists before `CallAudio` listens, so that WebRTC hears each notification first. `CallAudio` listens from the first call on, also between calls.
- There is at most one call; `CallManager` sees to it.

## Inputs, outputs, states

Inputs are the events and outputs the actions of `CallAudioPolicy`. The call's sound is in one of these states:

| State | Meaning |
| --- | --- |
| idle | No call. Every event but the start of one is ignored |
| waiting | CallKit has the call and has not switched the session on, or has taken it back |
| on | Sound runs |
| paused | The call goes on without sound, and the person is told so |

## Behaviour

"Tested" in this table: the policy asks for the right actions, once. "Partly": it also depends on LiveKit, WebRTC or iOS doing what they are asked, which no test shows.

| # | When | Then | Status |
| --- | --- | --- | --- |
| 1 | An interruption begins, from connecting on | The engine stops, the call stays joined, "Audio paused" shows once it is connected | partly |
| 2 | It ends and iOS says to resume | The session is activated and the engine built again, once | partly |
| 3 | It ends and iOS does not say to resume | Stays paused until the app comes to the front or the person presses Resume | partly: tested as actions only |
| 4 | The app comes to the front while WebRTC remembers an interruption, or while paused | As 2, also when the sound is long back: WebRTC has just switched the session off. Not while CallKit has taken the session (5). Otherwise CallKit still counts it as this call's, so iOS has not given it to another call; LiveKit's own session mixes with others | partly: tested as actions only |
| 5 | CallKit takes the session | Paused. Only CallKit, or the person pressing Resume, brings it back: activating it anyway could cut off the call that took it | partly |
| 6 | CallKit gives the session back | The engine starts, once. If the interruption ends after that, the session is activated again, since WebRTC has just switched it off | partly |
| 7 | Media services are lost | Paused | partly |
| 8 | Media services are reset | Category, session and engine are set up again, once per reset. While CallKit has not given the session, only the category | partly |
| 9 | A headset is lost, in a call without CallKit | Sound goes to the receiver, not the loudspeaker, until the next call begins: the room still plays for a moment after this one has ended. With CallKit the category never asks for the loudspeaker, so iOS does this | partly |
| 10 | The route or the devices change, the microphone goes live, or the sound was started again in a call whose microphone is live | Two seconds later the engine must run. If not it is built again, recording included; if it still does not run, paused. Once it has run, it may be built again | partly: that a rebuild revives a dead engine is untested |
| 11 | The chosen microphone disappears on macOS | WebRTC takes the default one; the list and its checkmark follow | partly: only that the list is read again |
| 12 | Sound cannot be started again | Paused, the call stays joined | tested |
| 13 | The person presses Resume | As 2, and looked at as in 10 | partly: tested as actions only |
| 14 | A call begins to connect | The engine may run and the loudspeaker preference is LiveKit's own again, whatever the last call left | tested |
| 15 | LiveKit does not take the session back after CallKit | A call that goes on is paused, and Resume tries again | tested |

## Invariants

- The policy has no action for the microphone's mute: what the person chose is never touched. WebRTC mutes the new engine's input like the old one's (`audio_engine_device.mm`, "Run-time mute toggling"). *Partly tested: the type has no such action; that a rebuilt engine is muted needs a device.*
- Between calls nothing acts, also no check that was waiting. Only one thing is remembered: an interruption that has not ended, as WebRTC remembers it, so that the next call can be repaired when the app comes to the front (4). *Tested.*
- An event that changes nothing causes nothing: a second beginning, a second pause, coming to the front when nothing was interrupted. *Tested.*
- Each end of an interruption and each reset causes one rebuild. A repeated one causes another, because WebRTC switches the session off each time. *Tested.*
- A call that has ended cannot end the sound of the one after it. *Tested.*

- The microphone is never live by accident. Asking WebRTC to record again also unmutes, so it is asked only while the engine may not run, only once the call has published its microphone, and it is muted as the call is now before the engine may run. LiveKit sets the same mute when the person toggles it (WebRTC `MuteStream`), so it is undone by unmuting. *Partly tested: when it is asked and with which mute, not that WebRTC obeys.*

## Postconditions

After a call the engine may still be stopped and the receiver preferred, so that nothing is heard until the room has let go. Rule 14 undoes both before the next call uses them; after a CallKit call `SystemCallAudio.restore` makes the engine available at once.

## Limits

- An interruption that began before the app's first call, while something else in it already used WebRTC, is not known. Should the app then come to the front during that call, its sound may stop unnoticed.

- iOS says to resume, but after CallKit has taken the session, and CallKit never gives it back: the call stays paused until the person presses Resume (5).
- A headset lost during a CallKit call that then goes on without CallKit: the loss was CallKit's to handle and is not remembered, so LiveKit's session starts on the loudspeaker.

## Failure, timeout, retry

- A session or engine that does not start leaves the call paused. It is not tried again on a timer: the next event, the app coming to the front, or Resume tries it. *Tested.*
- The first activation of a system call is the exception: without it the call never had sound, so the call fails, as before. *Untested: `CallCenter` needs CallKit.*
- The check of rule 10 waits two seconds, for WebRTC to begin a rebuild of its own, and then for the thread that does it. A new event starts the wait anew.

## Concurrency, ownership

- The call asks for the microphone before it connects, without blocking. WebRTC asks too, but on the thread that the main thread waits for, so the app would stand still until the person has answered. A refusal, or a hang-up meanwhile, ends the call before it connects. The check of rule 10 waits for the answer too. *Tested, except that the system's own question looks right.*
- Everything runs on the main actor. Notifications may come on any thread and are passed on in order (one main queue), never waited for: LiveKit sets the category on its own thread while the main thread waits for it.
- `CallAudio` lives as long as the app and listens from the first call on. It holds the call's closure until the call ends, and that closure holds the call weakly. *Tested.*
- Starting the engine blocks the main thread, as `CallCenter` already does: usually a fraction of a second, but WebRTC tries ten times a tenth of a second apart, each try takes what the hardware takes, and Bluetooth can take seconds.

## Persistence, security, privacy

Nothing is stored or sent. The log names events and actions, never devices, rooms or people.

## Compatibility

A nearby test call (`InternalRTC`) has its own engine and is not covered: CallKit taking its session ends it, as before.

## Needs a real device

The simulator has neither CallKit calls nor interruptions worth the name. By hand, on an iPhone, muted and not muted:

1. Call, then Siri; dismiss Siri. Sound comes back, mute is unchanged.
2. Call, then an incoming phone call, declined; and an alarm.
3. Call with a wired headset and with Bluetooth; take each away. Sound goes to the receiver.
4. Settings, Developer, Reset Media Services during a call. Sound comes back.
5. Another app's VoIP call answered during the call.
6. Answer on the lock screen, then open the app. Sound goes on.
7. An interruption without an end: Resume, send the app to the background, bring it back. Sound goes on.

On a Mac: unplug the chosen microphone, then the headphones, during a call. After a rebuild that failed, hang up and call again: the next call has sound.

## Acceptance

`CallAudioTests` and the call suites pass on macOS, the iOS app builds, and the list above has been gone through on devices.
