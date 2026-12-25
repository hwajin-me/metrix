# MACOS-LIFECYCLE-001 Metrix on the Mac without a window

Requirement: sections 23 (connection) and 30 (security). Platform: macOS.
Code: `Metrix/Features/MacAccountKeeper.swift`, `MacUpdates.swift`, `MacBackground.swift`, `Metrix/MetrixMacApp.swift`;
`RelayKit/Services/ScreenAttendance.swift`.

Status: **tested** = an automated test fails when the rule is broken; **partly** = see the note;
**untested** = code only.

- **Precondition:** the app runs; its windows may be hidden, closed, or never have been opened.
- **Ownership:** the app owns `MacAccountKeeper` and `MacUpdates`. Views show state and start nothing that must outlive them.
- **Persistence:** the time of the last update check and the release last told of.

| Rule | Test | Status |
|---|---|---|
| The session is restored and synced without a window | none | partly: the need is shown with a small app, the fix is code only |
| Signing out forgets banners, drafts, searches, per-room settings and the last room, before the next sign-in may start, and again once the client is gone | `theSignOutPathForgetsBeforeItEnds`, `signingOutForgetsTheAccountWithoutAWindow` | partly: that both hooks forget, not that the sign-out calls them, nor each store |
| While signing out nothing is announced, though the client still reports | `nothingIsAnnouncedWhileSigningOut` | partly: the condition, not each place that asks it |
| A click on a banner, or a reply in it, that launches the app waits for the saved session | `aBannerWaitsForTheSavedSession` | partly: the delegate and the wait, not a click |
| The Dock badge follows the unread messages without a window | `badgeAndVerificationFollowTheServiceWithoutAWindow`, `badgeCountsByRule` | tested |
| A request to verify a device is announced without a window | `badgeAndVerificationFollowTheServiceWithoutAWindow` | tested up to the notification |
| The daily update check waits for nobody: a notification, once for each release, and an item in the app menu | `theDailyCheckTellsOnceAndWaitsForNobody`, `nothingNewIsNotMentioned` | tested up to the notification |
| Asked for in the menu, the answer is a sheet; without a window, a notification | none | untested |
| Behind a locked screen, or while another person uses the Mac, nothing is marked as read, no typing is told, live chats are left, no device priority is claimed, and a message is announced by the system, not inside the app, and stays in Notification Center | `nobodySeesALockedScreen`, `whatComesBehindTheLockStaysInTheList`, `nobodySeesASessionSwitchedAwayFrom`, `aChangeIsToldOnce` | partly: the answer to "does anybody see it", with injected notifications; not each place that asks |
| An app started behind a lock knows it; an unlocking that was missed is made up for when the app or a window comes to the front, or somebody clicks or types in it, but not in the 3 s after the locking, when the window server may lag | `anAppStartedBehindALockKnowsIt`, `aMissedUnlockingIsMadeUpFor`, `whoeverTypesOrTakesAWindowIsThere` | tested with an injected window server and input |
| When the Mac locks, or no window is left to show them, banners become the system's, each once, except those read meanwhile. A thread's message, or one not decrypted yet, is in no room's count and is always handed over. The one that showed goes into Notification Center alone, without a banner or sound, unless the pointer or a finger was on it | `bannersGoToTheSystemWhenTheMacLocks`, `theBannerThatShowsIsNotLostWithItsWindow`, `aBannerHandedOverReachesTheList`, `aBannerOutsideTheRoomsCountIsNotTakenForRead`, `aBannerHandedOverPassesTheFocusItPassed` | tested up to the options the system is given, for both platforms |
| Messages that came into view behind a lock, or in a window not in front, are fully read once somebody is back; the same behind the app lock on iOS | `whatCameIntoViewUnseenIsReadLater` | tested up to the view that asks; the app lock only in the view, untested |
| The fully-read marker never goes back: where the order cannot be told, as after a jump to an old message, only the newest row moves it | `aJumpToAnOldMessageDoesNotMoveTheMarkerBack`, `eventsWithoutARowDoNotHideTheEnd`, `aRowThatIsFoldedAwayTakesNothingBack` | tested |
| Only a release number becomes part of an address | `onlyAVersionBecomesAnAddress` | tested |
| A failed start of the sync shows in the banner and Sync Status, not in an alert | none | untested |
| Nearby Devices and iCloud activity do nothing while they are off | `waitingForASwitchDoesNotPoll` | partly: the waiting, not the two features |

## Limits

1. macOS opens no window at launch when "Close windows when quitting an application" is off and there was none before.
2. Nearby Devices, iCloud activity, device priority, the room directory and the first fetch of history still need a main window.
3. The lock is told by `com.apple.screenIsLocked` and `CGSSessionScreenIsLocked`, which Apple does not document. Without them the app
   falls back to what it did before: the key window of the active app counts as seen. A screen that is only off, or shows a screen saver
   without a lock, counts as seen too.
4. Closing and opening windows, logging in and a locked screen have not been tried in the app itself.
