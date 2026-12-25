# TIMELINE-REPEATS-001: each message once, in one's own list as well

Requirement: no message is presented twice, and none that the server has is missing.

**Fault.** Matrix SDK 26.6.6 can list one event twice, drop another or swap two, when several
messages are sent while a sync brings them back. Seen on a direct connection with the app's
encrypted store in 8 of 60 tries, and with the in-memory store, where the SDK also ends in a panic
("Remove an unknown item"). Who receives the messages sees them right. Neither the tunnel nor live
chat is needed for it.

| Rule | Test | State |
|---|---|---|
| Rows with one event ID are shown as one; equal texts of different events stay | `anEventIsShownOnce`, `equalTextsStay` | tested |
| A repeated event makes the app empty the SDK's store of that room, which then loads again from the server | `messagesSentAtOnceAreListedOnce`, `messagesSurviveARestartOfTheMediaServer` | tested with a real server |
| Not while a message is being sent or the list changes, as the SDK then keeps only part of the room. It waits up to 30 s for that, else until the next change | `messagesSurviveARestartOfTheMediaServer` | tested with a real server |
| Until the room is loaded again, what was shown stays | same | partly: seen in the result only |
| Afterwards the last 20 events shown before must be there, else once more: after 0.3 s, then four times as long each time, five times at most in a row | `repairsWaitLongerAndEnd` | partly: the waits |

**Limits.** An event that is missing or out of place without another being listed twice is not
noticed. Who has scrolled far back loads those pages again.

**Remove this** once the app uses an SDK in which the server test passes without it. 26.12.21 was
tried on 2026-12-26: it needs changes to the app's sync, backup and timeline code first.
