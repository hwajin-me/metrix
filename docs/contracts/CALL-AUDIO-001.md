# CALL-AUDIO-001: a call's sound through interruptions, route changes and resets

- **Requirement**: 28 (Audio Session Interruption, Audio Route Change, Media Services Reset Recovery, Audio Device Hot-plug, Audio Capture Recovery) and 27 where it touches sound (CallKit Audio Activation and Deactivation, System Call Interruption)
- **Platforms**: iOS, macOS
- **Code**: `RelayKit/Call/CallAudioPolicy.swift` decides, `RelayKit/Call/CallAudio.swift` acts, `iOS/Metrix/Calls/CallCenter.swift` passes on CallKit
- **Tests**: `MetrixTests/CallAudioTests.swift`
- **Review**: none yet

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

1. At the end of an interruption, and at a reset, WebRTC sets the session *inactive*: it counts its own activations, and neither LiveKit nor CallKit goes through that count (`RTCAudioSession.mm`, `updateAudioSessionAfterEvent`). Nothing sets it active again.
2. WebRTC starts the engine again whether or not iOS says to resume (`audio_engine_device.mm`, `OnInterruptionEnd`).
3. A media services reset never reaches the engine (`audio_session_observer.h` has no such call), and iOS forgets the category that `SystemCallAudio.prepare` chose.
4. When rebuilding for a new route fails, WebRTC only logs it (`audio_engine_device.mm`, `ReconfigureEngine`).
5. Without a system call, LiveKit prefers the loudspeaker, so sound leaves a lost headset for the whole room.
6. Nothing tells the person.

## Preconditions

- LiveKit's audio manager exists before `CallAudio` listens, so that WebRTC hears each notification first.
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

| # | When | Then | Status |
| --- | --- | --- | --- |
| 1 | An interruption begins | The engine stops, the call stays joined, "Audio paused" shows | tested; on a device untested |
| 2 | It ends and iOS says to resume | The session is activated and the engine built again, once | tested; on a device untested |
| 3 | It ends and iOS does not say to resume | Stays paused until the app comes to the front or the person presses Resume | tested; on a device untested |
| 4 | It never ends, and the app comes to the front | As 2 | tested; on a device untested |
| 5 | CallKit takes the session | Paused. Only CallKit, or the person pressing Resume, brings it back: activating it anyway could cut off the call that took it | tested; on a device untested |
| 6 | CallKit gives the session back | The engine starts, once. If the interruption ends after that, the session is activated again, since WebRTC has just switched it off | tested; on a device untested |
| 7 | Media services are lost | Paused | tested; on a device untested |
| 8 | Media services are reset | Category, session and engine are set up again, once per reset. While CallKit has not given the session, only the category | tested; on a device untested |
| 9 | A headset is lost, in a call without CallKit | Sound goes to the receiver, not the loudspeaker, for the rest of the call. With CallKit the category never asks for the loudspeaker, so iOS does this | tested; on a device untested |
| 10 | The route or the devices change | Two seconds later the engine must run. If not it is built again, once; if it still does not run, paused | tested; with real devices untested |
| 11 | The chosen microphone disappears on macOS | WebRTC takes the default one; the list and its checkmark follow | the event is tested; with real devices untested |
| 12 | Sound cannot be started again | Paused, the call stays joined | tested |
| 13 | The person presses Resume | As 2 | tested |

## Invariants

- The policy has no action for the microphone's mute: what the person chose is never touched. WebRTC mutes the new engine's input like the old one's (`audio_engine_device.mm`, "Run-time mute toggling"). *Partly tested: the type has no such action; that a rebuilt engine is muted needs a device.*
- No action follows once the call has ended, also from a check that was waiting. *Tested.*
- An event that changes nothing causes nothing: a second beginning, a second pause, coming to the front while sound runs. *Tested.*
- Each end of an interruption and each reset causes one rebuild. A repeated one causes another, because WebRTC switches the session off each time. *Tested.*
- A call that has ended cannot end the sound of the one after it. *Tested.*

## Failure, timeout, retry

- A session or engine that does not start leaves the call paused. It is not tried again on a timer: the next event, the app coming to the front, or Resume tries it. *Tested.*
- The first activation of a system call is the exception: without it the call never had sound, so the call fails, as before. *Untested: `CallCenter` needs CallKit.*
- The check of rule 10 waits two seconds, longer than the second WebRTC spends starting an engine. A new event starts the wait anew.

## Concurrency, ownership

- Everything runs on the main actor. Notifications may come on any thread and are passed on in order, never waited for: LiveKit sets the category on its own thread while the main thread waits for it.
- `CallAudio` lives as long as the app and listens only during a call. It holds the call's closure until the call ends, and that closure holds the call weakly. *Tested.*
- Starting the engine blocks the main thread, up to about a second when it does not start, as `CallCenter` already does.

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

On a Mac: unplug the chosen microphone, then the headphones, during a call.

## Acceptance

`CallAudioTests` and the call suites pass on macOS, the iOS app builds, and the list above has been gone through on devices.
