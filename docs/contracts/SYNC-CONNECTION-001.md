# SYNC-CONNECTION-001 Keeping the sync connected

Requirement: section 23 (connection). Platforms: macOS, iOS; on iOS the databases also close in the background,
which `StoreSuspension` decides and this contract does not cover.
Code: `RelayKit/Services/SyncManager.swift`, `SyncAnswers.swift`, `SyncDiagnostics.swift`, `AttemptLog.swift`,
`SystemConditions.swift`; `Metrix/Utilities/ActivityLogRedactor.swift`.

Status: **tested** = an automated test fails when the rule is broken; **partly** = see the note;
**untested** = code only.

- **Precondition:** signed in, and the server has not refused the session.
- **Input:** network state, route, sleep and waking, the SDK's sync state, the room list's state, a retry timer.
- **States:** idle → active ⇄ sleeping, active → offline → rebuilding → active. Every input is handled in turn.
- **Ownership:** `SyncManager` owns every sync service started until it has stopped, never more than one, and at most one rebuild.
- **Persistence:** none of its own; the SDK keeps its position.
- **Privacy:** the Sync Status shows a reason, a count and times. An exported log has known names, IDs and addresses replaced unless asked otherwise.

| Rule | Test | Status |
|---|---|---|
| Live and "last synced" need an answer of the server, not only a service that says it runs | `silentServer`, `silentFirstStart`, `onlyStatesAfterAnAnswerCount` | tested |
| Until then a rebuild stays "reconnecting", and send queues stay off after an outage | `silentServer` | partly: not the queues |
| Queues turned off late, after the recovery, are turned on again | none | untested |
| A probe of `/versions` that is refused does not keep the sync away | `blockedProbe` | tested |
| Never two services at once: the next is built once the last has really stopped, also one that hung while starting | `hungStop`, `hungRebuild`, `hungStopAtSignOut`, `randomEvents` | tested; the hanging is put before the SDK's calls |
| The databases are not deleted, nor opened by another client, while a service lives: clearing local data and signing out stop first and wait, at most 10 s | `storesInUse`, `clearWithHungStop`, `signOutOrder` | tested, without real files |
| The same for newer tokens from the Keychain, which are tried again once the service has ended | `recoverWithHungStop` | partly: not the retry |
| Every sign-in, and every client on disk, waits for it as well | `clearWithHungStop`, `builderWaitsForStores` | partly: the wait, not each way to sign in |
| Signing out during the wait, and starting to sign in: the wait's end changes nothing for that sign-in, nor does one with a code delete its databases | `signInDuringClear`, `qrDuringSignIn` | tested |
| The room list counts as whole once the SDK has asked for all of it since the service was started | `wholeList` | tested with the SDK, 1 to 250 rooms |
| The banner says so, in any state, and offers no retry | `aStuckSyncIsToldInAnyState` | partly: that it shows, on the Mac |
| `hasAnswered(since:)` holds at the second answer after the mark, or the first of a service started after it; not once stopped, nor for another account | `markBeforeColdLaunch`, `markDuringRequest`, `markAcrossPause`, `markAcrossRebuild`, `markAcrossStop`, `answersOfServices`, `markOfAnotherAccount` | tested with the SDK |
| The SDK tells of every answer, also an empty one, and of none on attaching | `everyAnswerIsTold` | tested with the SDK |
| A stop never follows a start within 250 ms, which the SDK can lose | `sleepDuringFirstStart` | tested with the SDK |
| Signing out ends after 10 s at most, stopped or not | `hungStopAtSignOut` | tested with 0.5 s |
| A route that changes during a rebuild or the first start restarts the sync once; a rebuild still without an answer ends at once | `routeChangeRestartsOnce`, `routeChangeDuringRebuild`, `routeChangeDuringFirstStart`, `active` | partly: from the reported route on, not the system's report |
| The rooms of a service that was replaced do not replace the newer ones | `overtakenRoomList` | partly: the room list, not the whole first set-up |
| A rebuild ends within its limit: torn down, and tried again after the usual wait | `hungRebuild` | tested with 1 s |
| One that was given up starts no service and changes nothing when it goes on | `hungRebuild` | tested before the start, in it, and in the callback |
| A server slower than the limit is reached: each rebuild in a row that is too slow doubles it, up to four times | `slowServer`, `rebuildLimits` | tested with 1 s; the SDK's own time limits still apply |
| No decision starts a rebuild beside another, and something leaves every state | `everyDecision`, `randomEvents` | tested: every decision, and six seeds with the SDK |
| The Mac sleeping during the first start begins it again on waking | `sleepDuringFirstStart` | tested with the notification, not a sleeping Mac |
| Signing out forgets failures, reason and times | `stopForgetsFailures` | tested |
| The first reason of an outage counts, and time asleep does not | `onlyTheFirstReasonOfAnOutageCounts`, `earlyAnswerRecovers` | tested |
| Outages of a session add up, without the time asleep; waking counts only when the first try fails, or takes over 10 s | `outagesOfASessionAddUp`, `wakingIsAnOutageOnlyWhenTheFirstTryFails`, `anOutageThatBeginsWithWakingShowsWhileItLasts` | tested |
| Each line of the log carries the ID of its try: random, new for each, made of nothing about the account | `eachTryHasItsOwnID`, `eachAttemptHasItsOwnID` | tested for the sync; the tunnel and live chats use the same type |
| In Low Data Mode, or on a hot device (serious, critical), history nobody asked for is not fetched, and nothing wakes to look; a fetch asked for goes on | `lowDataModeLoadsNothingByItself`, `aHotDeviceWorksLess`, `onlySeriousHeatCounts`, `theNetworkSaysWhetherDataIsLow`, `heldBackHistoryIsNotFetchedUnlessAskedFor`, `historyFetchedInTheBackgroundIsHeldBackToo` | tested, without a real network or heat |
| A fetch of the history stopped for that, or for the background, is no failure: the next does not wait longer. One a person joins goes on; asked for while a stopped one ends, another begins after it, but not in the background | `aFetchStoppedByTheSystemIsNoFailure`, `aFetchSomebodyJoinsIsTheirs`, `aFetchAskedForWhileAStoppedOneEndsBeginsAfterIt`, `whatWasAskedForIsForgottenInTheBackground` | tested |
| In Low Data Mode no picture, poster, link preview or banner's photo is downloaded without a tap, nor the viewer's next picture before it is moved to; what is on the device shows as ever, and what is held back says why | `aPictureNobodyTappedOnIsHeldBack`, `theViewerLoadsNoNeighbourAhead`, `whatIsHereShowsAndNothingIsFetched`, `theLittlePictureOfAReplyIsHeldBack`, `thePhotoOfABannerIsHeldBack`, `aLinkIsNotFetchedWhileDataIsLow` | tested up to the views |
| Afterwards the conversation's older messages and the rooms made ready go on by themselves (iOS) | none | untested: only in views |
| Files that come in meanwhile are fetched later, and nothing wakes for them until then | `filesThatComeInWaitAndAreFetchedLater`, `nothingWakesForFilesWhileTheyAreHeld` | tested |
| Messages, calls and notifications wait for neither | none | untested: no code of theirs asks |
| An exported log has stand-ins for the names, IDs and addresses the app knows or recognizes | `whatTheAppLogs`, `namesAndAddressesStayBehind`, `aRoomsNameInItsTextsIsKeptBesideThem`, `aFormerNameIsKnownToo` | tested for the texts listed there |
| A long text without a break does not hold up the export, and the cut through it leaves no part of a name or ID | `aLongTextTakesNoTime`, `theCutLeavesNoPart` | tested with 40,000 characters of 15 kinds, under 1 s each |
| Exporting does not hold up the app | `aFullLogIsExportedBesideTheMainActor` | tested with 10,000 events |

**Timeouts:** probe 2 s, running 15 s, rebuild 60 s in all (then 120 s, 240 s), stopping 10 s, waiting for a stop before a build 10 s.
**Retry:** after 1 s, the window doubling to 64 s, at random within its upper half; at least as long as the server asks, up to 60 s.
Back to the start after 30 s of running.
**Signposts:** subsystem `us.myong.metrix.performance`, category `Sync`: interval `rebuild`, event `firstAnswer`.

## When the SDK's stop never returns

The app goes on, but starts no other service: two on one client share a position and the databases, so messages could be
lost or keys used twice. Nor does it delete those databases or open them with another client, so clearing local data and
signing in are refused. Each try ends after 10 s. The banner and the Sync Status say that the last connection has not
ended and that quitting helps.

It clears by itself when the old service ends, which one request of it failing is enough for, as when the network goes.
On a healthy network that can last until the app is quit. Tried with the SDK on services that had lost their stop, none
of these ended one within a few seconds: a second `stop()` (10 services), `start()` and `stop()` (10), `expireSessions()`, pausing
and resuming the client, cancelling the call, turning off the send queues (4 each). Dropping the connections of the
optional API link would, but only for who uses it, and is not done.

## Has the server answered since?

`MatrixService.syncMark()` and `hasAnswered(since:)`, for notifications. No clock and no main actor: answers are counted on
the thread the SDK calls. The room list has one request out at a time, so the second answer after a mark is to a request
made after it. An answer the SDK has but has not told of yet, for a moment, counts as after the mark:
a mark taken just then can hold one answer early. Two answers told of as one only make it hold later. A mark taken before
the session is restored holds for whichever account that is.

It says nothing of which rooms were asked about: a new service begins with the top of the list. `hasWholeRoomList` says
when all of it has been asked for and answered. The rooms get an answer a moment later still, so wait a little after both.

## Limits

1. The first start shows what is on disk before there is an answer; it says "Connecting" until then.
2. After waking, the state stays live while the rebuild runs, with "reconnecting" beside it, so that no banner flashes.
3. While a service is still stopping, a second one that is never started may be built to show the rooms kept on disk.
4. Another Wi-Fi with the same router address is not seen as another route.
5. The exported log is not free of personal details for certain: a name in free text that nothing says is one stays, such
   as a display name of someone without a direct chat, or a file named only in another program's words. The menu says so.
   A log copied to the clipboard has everything. Of a text over 4,000 characters only the start is exported. A host is
   also left if it is written like a class ("Example.org"), if its last part has capitals, or if it begins with `m.` and
   ends in more than two letters that are no common ending. A bundle ID of an unknown maker is replaced as if it were a host.
6. Recovery on one Mac with the server beside it (`recoveryTimes`): 0.06 to 0.3 s after waking, 1.1 s after the server's
   return, nearly all of it the wait before the first retry. A real network adds its own.
