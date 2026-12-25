# TIMELINE-REPEATS-001: each message once and in order, in one's own list as well

Requirement: no message is presented twice, and none that the server has is missing.

**Fault.** Matrix SDK 26.6.6 can list one event twice, swap two or drop one when several messages are
sent while a sync brings them back, above all after a broken connection. Only the sender's own list
is wrong; the server and everyone else have it right. Neither the tunnel nor live chat is needed for it.

Measured on 2026-12-26 with a small program on the SDK alone, encrypted SQLite store, direct
connection, six messages a round:

| SDK | sent at once | connection cut meanwhile |
|---|---|---|
| 26.6.6 | 5 of 30 rounds wrong | 7 of 90 rounds wrong, 1 of them with a message missing |
| 26.12.21 | 0 of 60 | 0 of 60 |

**The cure is the newer SDK.** Until then:

| Rule | Test | State |
|---|---|---|
| Rows with one event ID are shown as one, at the last place; equal texts of different events stay | `anEventIsShownOnce`, `equalTextsStay`, `theLastPlaceIsTheRightOne`, `messagesSentAtOnceAreListedOnce` | tested, also with a real server |
| One's own confirmed messages that follow each other stand in the order of the server's times, within the last 60 rows | `onesOwnMessagesFollowTheServersTimes` | tested |
| No message is missing from one's own list | `messagesSurviveARestartOfTheMediaServer` | **not met** with 26.6.6, rarely; opening the conversation again showed it in the one case tried |

**Not done on purpose:** emptying the SDK's store of the room and loading it again. It was tried and
left conversations empty or partly shown, which is worse than the fault.
