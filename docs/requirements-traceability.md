# Requirements traceability

Requirement, contract, code, test and status for every ID of the two audits (iOS; Mac, sync, tests, diagnostics, CI, documents). Describes the branch `rtc-api`. The audits were made on an older commit; every row was brought up to the present code by reading it. No build or test was run to write this table, and nothing in it was verified on a device.

| Status | Meaning |
|---|---|
| met and tested | An automated test (or, for build rules and gates, CI) fails when the main behaviour of the row breaks |
| met but untested | The code is there; no test, or the test covers only a part (the note says which) |
| partly | Part of the requirement is not there |
| missing | Not there |
| needs a device | Only a run on hardware can accept it |
| not applicable | Does not apply to this app |

"Tested" does not say where the test runs. CI runs the macOS unit tests only; iOS tests, UI tests and tests that need a server are run by hand or skip ([test matrix](test-matrix.md)).

A name like `Suite.test` is the function `test` in `Suite.swift`; a file name without a path is the only file of that name. `scripts/check-traceability.py` checks that all of them exist.

## Summary

| Status | Rows |
|---|---|
| met and tested | 110 |
| met but untested | 104 |
| partly | 81 |
| missing | 17 |
| needs a device | 29 |
| not applicable | 7 |
| all | 348 |

Calls and media (sections 27, 28, 34) have no IDs of their own in the audits beyond `IOS-CK-*`; their rules and tests are in [CALL-AUDIO-001](contracts/CALL-AUDIO-001.md) and [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md). The tunnel is in [RTC-TUNNEL-001](contracts/RTC-TUNNEL-001.md). Reviewer and evidence of section 35 are not recorded per row: see [quality gates](quality-gates.md).

## Session and restoration (section 24)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| IOS-SES-01 | Session identity persistence | - | `KeychainService.swift`, `AuthenticationService.swift` | `KeychainSemanticsTests.firstSaveReadsBack` | met and tested | Keychain round trip |
| IOS-SES-02 | Matrix device identity persistence | - | `AuthenticationService.swift` | `StoreKeyTests.storeKeyIsStable` | met but untested | The test covers the store key, not the device ID |
| IOS-SES-03 | Sync token persistence | - | `AuthenticationService.swift`, `NotificationMessage.swift` | - | met but untested | Kept by the SDK |
| IOS-SES-04 | Pending transaction persistence | - | `MatrixService.swift`, `ScheduledMessages.swift` | `ScheduledMessagesTests.pendingQueueSurvivesRestartWithoutBecomingRetryable` | met but untested | The test covers scheduled messages, not the SDK send queue |
| IOS-SES-05 | Session restoration | - | `MatrixService.swift`, `AuthenticationService.swift` | `SessionDelegateTests.backgroundRecoveryUsesTheSameSessionAsColdStart` | met but untested | The test covers which saved session is read, not the whole restore |
| IOS-SES-06 | RTC session rejoin | [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md) | `CallViewModel.swift` | `CallReconnectTests.aReconnectReadsTheParticipantsAgain` | met and tested | From LiveKit's callback on |
| IOS-SES-07 | Session membership reconciliation | [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md) | `CallMembershipTracker.swift` | `CallMembershipTrackerTests.departureRemoves`, `CallMembershipTrackerTests.removalIsReported` | met and tested |  |
| IOS-SES-08 | Expired session cleanup | - | `AuthenticationService.swift`, `MatrixService.swift` | `SessionDelegateTests.activationRetriesOnlyTheRelevantSessionStep` | met but untested | The test covers the choice of step only |
| IOS-SES-09 | Stale participant cleanup | [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md) | `CallMembershipTracker.swift` | `CallMembershipTrackerTests.expiredIsExcluded` | met and tested |  |
| IOS-SES-10 | Session key renewal | [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md) | `CallEncryptionService.swift`, `CallViewModel.swift` | `CallKeyRotationTests.neitherRotationHappensUnlessTurnedOn`, `CallKeyRotationTests.removalRotatesAndHangingUpDoesNot` | partly | Rotation when someone leaves or is removed is off unless turned on |
| IOS-SES-11 | Session credential renewal | - | `AuthenticationService.swift`, `NotificationMessage.swift` | `SessionDelegateTests.newerTokensElsewhereWin` | met and tested |  |
| IOS-SES-12 | Logout cleanup | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `MatrixService.swift`, `PushRegistration.swift` | `PushDeliveryTests.signedOutOfPushAtOnce`, `PushDeliveryTests.signingOutForgetsEarlierVersions`, `ShareTargetCleanupTests.appGroupCleanup` | partly | Offline, the server keeps pusher and device; the sign-out as a whole is not tested |
| IOS-SES-13 | Account switching | - | `MatrixService.swift` | `SessionDelegateTests.otherAccountsTokensDropped` | partly | One account at a time |
| IOS-SES-14 | Multi-account isolation | - | `MatrixService.swift`, `NotificationCoordinator.swift` | `NotificationOwnerTests.requiresExplicitMatchingOwner`, `SessionDelegateTests.otherAccountsTokensDropped` | met and tested |  |
| IOS-SES-15 | Multi-device session coordination | - | `NotificationRouting.swift`, `CallCenter.swift` | `NotificationRoutingTests.alertOnExactlyOnePlatformWhenAgreed` | met and tested | Which device alerts |
| IOS-SES-16 | Duplicate session prevention | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `MatrixService.swift`, `SyncManager.swift` | `SyncRecoveryTests.hungStop`, `SessionDelegateTests.activationRespectsLogoutAndAccountTransitions` | met and tested | Never two sync services; one restore in flight is not tested |
| IOS-SES-17 | Crash-safe state restoration | - | `MetrixApp.swift`, `ScheduledMessages.swift` | `ScheduledMessagesTests.quarantineAllowsSchedulingWithoutRestart` | met but untested | The test covers the scheduled-message file only |

## iOS lifecycle (section 25)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| IOS-LIF-01 | ScenePhase handling | - | `iOS/Metrix/MetrixApp.swift` | - | met but untested |  |
| IOS-LIF-02 | UIApplication lifecycle integration | - | `StoreSuspension.swift`, `BackgroundFetch.swift` | `StoreSuspensionTests.returningToForegroundDuringPrepareAbortsPauseAndResumes` | met and tested | Against a stand-in for UIKit |
| IOS-LIF-03 | Foreground reconnection | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `MatrixService.swift`, `SyncManager.swift` | `StoreSuspensionTests.pauseForExpirationBypassesHoldAndResumesOnForeground`, `SyncManagerTests.sleeping` | met and tested |  |
| IOS-LIF-04 | Background transition handling | - | `StoreSuspension.swift` | `StoreSuspensionTests.prepareToPauseCompletesStrictlyBeforeClientPause` | met and tested |  |
| IOS-LIF-05 | Background task expiration handling | - | `BackgroundFetch.swift`, `StoreSuspension.swift` | `StoreSuspensionTests.expireWithStalledUnbackedHoldForcesPauseBeforeEndingTask` | met and tested |  |
| IOS-LIF-06 | Suspension-safe persistence | - | `StoreSuspension.swift`, `MatrixService.swift` | `StoreSuspensionTests.pauseRetriesTransientFailureAndTracksPersistentFailure` | met and tested |  |
| IOS-LIF-07 | Cold launch restoration | - | `ContentView.swift`, `MatrixService.swift` | `SessionDelegateTests.failedDeferredRestoreLeavesNextLoginReadyToSync` | met but untested | No test of a cold launch with a saved session |
| IOS-LIF-08 | Notification-triggered restoration | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationCoordinator.swift` | `SessionDelegateTests.backgroundLaunchResumesOnlyExistingSessions`, `PushDeliveryTests.aReplyThatWentNowhereSaysSo` | met but untested | A reply that cannot be sent now leaves a notice; the launch is not tested |
| IOS-LIF-09 | Protected data availability | - | `AuthenticationService.swift`, `ScheduledMessages.swift` | `SessionDelegateTests.backgroundRestorePreservesKeychainUnavailable` | met and tested |  |
| IOS-LIF-10 | Device lock handling | - | `KeychainService.swift`, `AppLock.swift` | `StoreKeyTests.storeKeyIsThisDeviceOnly` | met but untested | The app lock has no test |
| IOS-LIF-11 | Background URLSession for transfers | - | `UploadActivity.swift` | - | missing | Uploads use a background task; the SDK owns HTTP, see [known issues](known-issues.md) |
| IOS-LIF-12 | BGTaskScheduler integration | - | `BackgroundFetch.swift`, `iOS/Metrix/Info.plist` | `ScheduledMessagesTests.queuedItemsDoNotScheduleBackgroundWork` | met but untested | The test covers what is due, not the registration |
| IOS-LIF-13 | Low Power Mode | - | `BackgroundFetch.swift`, `HistoryFetcher.swift` | - | met but untested |  |
| IOS-LIF-14 | Low Data Mode | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SystemConditions.swift`, `NetworkMonitor.swift`, `TimelineView.swift`, `ApiLink.swift` | `SystemConditionsTests.lowDataModeLoadsNothingByItself`, `SystemConditionsTests.filesThatComeInWaitAndAreFetchedLater`, `HeldLoadingTests.whatIsHereShowsAndNothingIsFetched`, `HeldLoadingTests.aLinkIsNotFetchedWhileDataIsLow`, `ApiTunnelTests.withoutASessionRequestsGoStraightThere` | met but untested | The rules, the history, files, pictures, link previews and the tunnel are tested; the views and a real network are not. Avatars still load |
| IOS-LIF-15 | Memory pressure | - | `iOS/Metrix/Platform/TimelineTableView.swift`, `MediaService.swift` | - | partly | Row heights and caches only |
| IOS-LIF-16 | Thermal state | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SystemConditions.swift`, `HistoryFetcher.swift`, `VideoMessageView.swift` | `SystemConditionsTests.aHotDeviceWorksLess`, `SystemConditionsTests.onlySeriousHeatCounts`, `SystemConditionsTests.historyFetchedInTheBackgroundIsHeldBackToo` | met but untested | The rules and the held history are tested, with heat told by the test; that each place asks is code only |
| IOS-LIF-17 | Background resource cleanup | - | `MatrixService.swift`, `BackgroundFetch.swift` | `StoreSuspensionTests.drainBeforePauseWaitsForTasksAndBoundsHungWork` | met and tested |  |

## Push (section 26)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| IOS-PUSH-01 | APNs registration | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `PushRegistration.swift`, `NotificationCoordinator.swift` | - | met but untested |  |
| IOS-PUSH-02 | APNs token rotation | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `iOS/Metrix/MetrixApp.swift`, `MatrixService.swift` | - | met but untested |  |
| IOS-PUSH-03 | Matrix pusher registration | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `iOS/Metrix/MetrixApp.swift`, `MatrixService.swift` | `PushContractTests.missingRegistrationNeedsConfirmationAndBacksOff` | met but untested | The test covers the repair back-off only |
| IOS-PUSH-04 | Matrix pusher removal | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `MatrixService.swift` | - | partly | At sign-out it has 15 s and is not tried again |
| IOS-PUSH-05 | Per-account push registration | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `iOS/Metrix/MetrixApp.swift`, `PushRegistration.swift` | `PushContractTests.registrationRetainsOnlyCurrentAccountRules` | met and tested | iOS test, run by hand |
| IOS-PUSH-06 | Notification permission handling | - | `NotificationCoordinator.swift`, `SettingsNotificationsTab.swift` | - | met but untested |  |
| IOS-PUSH-07 | Foreground notification handling | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationCoordinator.swift`, `PushWait.swift` | `PushDeliveryTests.aMessageWhosePushDoesNotComeIsToldOf` | met but untested | The decision is tested, not the 5 s wait |
| IOS-PUSH-08 | Background notification handling | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `PushRegistration.swift`, `BackgroundFetch.swift` | `PushContractTests.visibleMatrixAlertsMayWakeWithoutSilentMarker` | met but untested | The test covers how a payload is classed |
| IOS-PUSH-09 | Notification service extension | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationService.swift` | `PushContractTests.visibleFallbackKeepsDeliveryAndRequiresVerifiedOwner` | met but untested | The extension itself is not run by a test |
| IOS-PUSH-10 | Notification content extension | - | `CommunicationBanner.swift` | - | not applicable | Communication banners are used |
| IOS-PUSH-11 | Notification action handling | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationCoordinator.swift`, `DeliveredNotifications.swift` | `PushDeliveryTests.aReplyThatWentNowhereSaysSo`, `PushDeliveryTests.anActionThatCannotBeDoneIsReported` | met but untested | Lost replies now leave a notice; a refusing server and a cold launch are untested |
| IOS-PUSH-12 | Notification deep linking | - | `NotificationCoordinator.swift`, `iOS/Metrix/MetrixApp.swift` | `MatrixURITests.matrixToKeepsTheEvent` | met but untested | Parsing only |
| IOS-PUSH-13 | Notification-triggered sync | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `BackgroundFetch.swift`, `MatrixService.swift` | `PushContractTests.pushDeadlineLeavesSharedRestoreRunning` | met but untested | The deadline only |
| IOS-PUSH-14 | Badge reconciliation | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationCoordinator.swift`, `UnreadBadge.swift` | `UnreadBadgeTests.latePushForAReadMessageIsNotCounted`, `PushDeliveryTests.oldRoomsDoNotLowerTheNumber` | partly | The reconcile after a sync never runs (see known issues) |
| IOS-PUSH-15 | Notification deduplication | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `MessageDelivery.swift`, `UnreadBadge.swift` | `PushDeliveryTests.neverTwoAlertsForOneMessage`, `PushDeliveryTests.aPushForAReadMessageIsKnown` | met but untested | Receipts and counts are tested, not the two processes |
| IOS-PUSH-16 | Stale notification removal | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `DeliveredNotifications.swift`, `MatrixService.swift` | `PushDeliveryTests.bannersOfReadRoomsGo`, `PushContractTests.readingRoomClearsOnlyItsBannersRegardlessOfGrouping` | partly | After a read on another device no banner goes: MatrixService.lastSyncAnswer is nil |
| IOS-PUSH-17 | Encrypted notification handling | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationMessage.swift` | - | met but untested |  |
| IOS-PUSH-18 | Privacy-safe preview | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationPreview.swift`, `NotificationService.swift` | `NotificationPreviewTests.finalDeliveryDropsPreviouslyPreparedContent` | met and tested |  |
| IOS-PUSH-19 | Extension timeout handling | - | `NotificationService.swift` | `NotificationPreviewTests.slowGroupPictureKeepsSender` | met but untested | Pictures only |
| IOS-PUSH-20 | Push token invalidation | - | `PushRegistration.swift`, `iOS/Metrix/MetrixApp.swift` | - | met but untested | The server drops rejected keys |
| IOS-PUSH-21 | Logout notification cleanup | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationCoordinator.swift`, `iOS/Metrix/MetrixApp.swift` | `PushDeliveryTests.signedOutOfPushAtOnce`, `PushDeliveryTests.onlyAMissingSessionIsSignedOut` | met but untested | Cleared at once and again; the clearing itself is untested |

## CallKit and PushKit (section 27)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| IOS-CK-01 | PKPushRegistry lifecycle | - | `PushRegistration.swift`, `CallPush.swift` | - | partly | Only in the CallKit build, which release.sh does not make |
| IOS-CK-02 | VoIP token management | - | `PushRegistration.swift` | - | not applicable | No VoIP pusher; the extension forwards rings |
| IOS-CK-03 | CallKit provider lifecycle | - | `CallCenter.swift`, `SystemCallState.swift` | `CallKitTests.missedAndReset` | met but untested | The state is tested, not CXProvider |
| IOS-CK-04 | Incoming call reporting | - | `CallCenter.swift` | `CallPushTests.duplicateVoIPReportPreservesActiveCall` | met but untested | The report ID is tested, not the report |
| IOS-CK-05 | Outgoing call transaction | - | `CallCenter.swift` | `CallKitTests.beginReportsRequestedCallMode` | met but untested |  |
| IOS-CK-06 | Accept / reject / end | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `CallCenter.swift` | `CallKitTests.answerDeclineAndSecondCall` | met but untested | A background decline now holds the stores; untested |
| IOS-CK-07 | Call UUID mapping | - | `CallPush.swift` | `CallPushTests.stableEventIdentity` | met and tested |  |
| IOS-CK-08 | Call session restoration | - | `CallCenter.swift`, `MatrixService.swift` | `CallKitTests.answerGetsFreshConnectionDeadline` | met but untested | The test covers the deadline |
| IOS-CK-09 | Duplicate incoming call prevention | - | `CallCenter.swift` | `CallPushTests.eitherDeliveryOrderAndLateSyncStayFinished` | met and tested |  |
| IOS-CK-10 | Cancelled call reconciliation | - | `CallCenter.swift`, `SystemCallState.swift` | `CallKitTests.ringSummaryMustHaveBeenPresent` | met and tested |  |
| IOS-CK-11 | Missed call handling | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `CallCenter.swift` | `CallKitTests.appAnswerSuppressesMissedBeforeSystemAction` | met but untested | A refused ring now leaves a missed call; untested |
| IOS-CK-12 | Multi-device acceptance | - | `CallCenter.swift` | `CallKitTests.ownMembershipMustDisappearBeforeAnsweringElsewhere` | met and tested |  |
| IOS-CK-13 | Answered elsewhere | - | `CallCenter.swift` | `CallKitTests.ownMembershipMustDisappearBeforeAnsweringElsewhere` | met and tested |  |
| IOS-CK-14 | Locked-screen incoming call | - | `CallCenter.swift`, `NotificationMessage.swift` | - | needs a device | CallKit build only |
| IOS-CK-15 | Cold-launch incoming call | - | `CallCenter.swift`, `iOS/Metrix/MetrixApp.swift` | - | needs a device |  |
| IOS-CK-16 | CallKit audio activation | [CALL-AUDIO-001](contracts/CALL-AUDIO-001.md) | `CallCenter.swift`, `CallAudio.swift` | `CallAudioTests.whatCallKitTakesOnlyCallKitGivesBack` | met and tested | Policy level |
| IOS-CK-17 | CallKit audio deactivation | [CALL-AUDIO-001](contracts/CALL-AUDIO-001.md) | `CallCenter.swift`, `CallAudio.swift` | `CallAudioTests.whatCallKitTakesOnlyCallKitGivesBack` | met and tested | Policy level |
| IOS-CK-18 | System call interruption | [CALL-AUDIO-001](contracts/CALL-AUDIO-001.md) | `CallCenter.swift`, `CallAudioPolicy.swift` | `CallAudioTests.anInterruptionPausesAndItsEndResumesOnce` | needs a device |  |
| IOS-CK-19 | Call timeout | - | `CallCenter.swift`, `SystemCallState.swift` | `CallKitTests.timeoutAndResetDoNotEndNextCall`, `CallKitTests.answerGetsFreshConnectionDeadline` | met and tested |  |
| IOS-CK-20 | Call state cleanup | - | `CallCenter.swift` | `CallKitTests.endExactlyOnce` | met and tested |  |

## Security and storage (section 30)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| IOS-SEC-01 | Keychain credential storage | - | `KeychainService.swift` | `KeychainSemanticsTests.secondSaveReplaces` | met and tested |  |
| IOS-SEC-02 | Secure accessibility policy | - | `KeychainService.swift`, `NearbyDevices.swift` | `StoreKeyTests.storeKeyIsThisDeviceOnly` | met and tested | The nearby secret syncs by design |
| IOS-SEC-03 | Data Protection on iOS | - | `ScheduledMessages.swift`, `MediaService.swift` | - | met but untested |  |
| IOS-SEC-04 | App Sandbox compatibility | - | `Metrix/Metrix.entitlements` | - | met but untested |  |
| IOS-SEC-05 | App Group isolation | - | `RelayKit/Core/AppGroup.swift` | - | met but untested |  |
| IOS-SEC-06 | Keychain access group isolation | - | `MetrixNotifications.entitlements`, `MetrixShare.entitlements` | - | met but untested |  |
| IOS-SEC-07 | Hardened Runtime | - | `project.pbxproj`, `scripts/release-mac.sh` | - | met but untested | Checked by the release script |
| IOS-SEC-08 | Entitlement validation | - | `scripts/verify-ios-push.py` | `scripts/test-ios-push-export.py` | met and tested | Runs in CI |
| IOS-SEC-09 | App Transport Security | - | `AuthenticationService.swift` | - | met but untested | No ATS exception |
| IOS-SEC-10 | Privacy manifest | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `iOS/Metrix/PrivacyInfo.xcprivacy`, `iOS/MetrixShare/PrivacyInfo.xcprivacy` | `PushDeliveryTests.manifestsDeclareWhatTheTargetsUse`, `CompliancePostureTests.manifestDeclaresNoTracking` | met and tested | For the API names the test searches, not the packages |
| IOS-SEC-11 | Required-reason API declaration | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `iOS/Metrix/PrivacyInfo.xcprivacy`, `ScrollStop.swift` | `PushDeliveryTests.manifestsDeclareWhatTheTargetsUse` | met and tested | Same limit |
| IOS-SEC-12 | Permission usage descriptions | - | `iOS/Metrix/Info.plist` | - | met but untested |  |
| IOS-SEC-13 | Secure database migration | - | `AuthenticationService.swift` | `StoreKeyLossTests.hasStoreKeyDoesNotCreate` | met but untested | No migration test; the SDK migrates |
| IOS-SEC-14 | Local database encryption | - | `AuthenticationService.swift`, `ContentArchive.swift`, `MessageRevisions.swift` | `SecurityPolicyTests.storeIsEncrypted` | partly | Archive and message versions are plain |
| IOS-SEC-15 | Secure account removal | - | `AuthenticationService.swift`, `MatrixService.swift` | `PushDeliveryTests.signingOutForgetsEarlierVersions` | partly | The content archive stays (the dialog says so) |
| IOS-SEC-16 | Sensitive cache cleanup | - | `MediaFileHelper.swift`, `MediaService.swift` | `DecryptedFileCleanupTests.removesOnlyDecryptedCopies` | partly |  |
| IOS-SEC-17 | Crash report redaction | - | `ActivityLog.swift` | - | not applicable | No crash reporter |
| IOS-SEC-18 | Code signing | - | `scripts/release.sh` | - | met but untested |  |
| IOS-SEC-19 | Notarization (macOS) | - | `scripts/release-mac.sh` | - | met but untested |  |
| IOS-SEC-20 | TestFlight compatibility | - | `ci_scripts/ci_post_clone.sh`, `scripts/release.sh` | - | partly | Not proven here |
| IOS-SEC-21 | App Store compatibility | - | `scripts/release.sh` | - | partly | Not proven here |

## Local data and interface (section 31)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| IOS-DATA-01 | Transactional local persistence | - | `ScheduledMessages.swift` | `ScheduledMessagesTests.persistenceAndIsolation` | met but untested | SDK SQLite; the test covers the scheduled store |
| IOS-DATA-02 | Schema versioning | - | `MessageRevisions.swift` | - | partly | The app's own table has no version |
| IOS-DATA-03 | Atomic state updates | - | `UnreadBadge.swift`, `KeychainService.swift` | `UnreadBadgeTests.eventHistoryIsBoundedAndSurvivesEncoding` | met but untested | No concurrent-write test |
| IOS-DATA-04 | Crash-safe writes | - | `ScheduledMessages.swift`, `UnreadBadge.swift` | `ContentArchiveTests.failedWriteRecoversPerAccount` | met but untested | A failed write is tested, not a crash |
| IOS-DATA-05 | Pending message restoration | - | `MatrixService.swift` | `SendQueueFaultTests.connectionFailure` | met but untested | No restart in the test |
| IOS-DATA-06 | Local echo reconciliation | - | `MatrixService.swift` | `SendQueueFaultTests.ambiguousAcceptance` | met and tested |  |
| IOS-DATA-07 | Timeline deduplication | [TIMELINE-REPEATS-001](contracts/TIMELINE-REPEATS-001.md) | `DiffEngine.swift`, `RepeatedEvents.swift` | `RepeatedEventsTests.anEventIsShownOnce`, `MessageGroupingIncrementalTests.duplicateIDsKeepTheLatestValueAtTheFirstPosition` | met and tested |  |
| IOS-DATA-08 | Stable message identity | - | `TimelineMessageMapper.swift`, `LiveRows.swift` | `LiveMessageTests.lateCopyMatchesItsEvent` | met and tested |  |
| IOS-DATA-09 | Pagination consistency | - | `TimelineViewModel.swift` | `TimelinePrefetchAndPositionTests.prefetcherDistinguishesNoProgressPauseFromTrueStartAndRecovers` | met and tested |  |
| IOS-DATA-10 | Optimistic UI rollback | - | `MatrixService.swift` | `MatrixHTTPFaultTests.rapidUnreadReversalBeforeEcho` | met but untested | The test covers the requests, not the rollback |
| IOS-DATA-11 | Offline UI | - | `OfflineBanner.swift` | - | met but untested |  |
| IOS-DATA-12 | Connection status UI | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `TimelineBottomBar.swift`, `RoomListView.swift` | `Sync.testSyncNowShowsWhatHappens`, `MacAccountKeeperTests.aStuckSyncIsToldInAnyState` | met and tested | The UI test is run by hand |
| IOS-DATA-13 | Retry UI | - | `TimelineViewModel.swift` | `SendStateDisplayTests.recoverableTransientOffersManualRetry` | met and tested |  |
| IOS-DATA-14 | Multi-window consistency | - | `iOS/Metrix/MetrixApp.swift`, `RoomWindow.swift` | `RoomWindowTests.windowsReuseOneSessionPerRoomAndRejectAnotherAccount` | met and tested |  |
| IOS-DATA-15 | Multi-account data isolation | - | `MatrixService.swift`, `ContentArchive.swift` | `ContentArchiveTests.retentionAndIsolation` | met and tested |  |
| IOS-DATA-16 | Large timeline rendering | - | `iOS/Metrix/Platform/TimelineTableView.swift` | `TimelineTableRefreshTests.aLongListIsOrderedAFewTimesASecond` | met but untested | Tests cover the Mac table only |
| IOS-DATA-17 | Attachment download resumption | - | `MediaService.swift` | `IncomingMediaTests.transientErrorRetriesWithoutAnotherEvent` | missing | Retry, not resume |
| IOS-DATA-18 | Attachment cache management | - | `MediaService.swift`, `ContentArchive.swift` | `ContentArchiveTests.avatarLimitAndExpiry` | met and tested |  |
| IOS-DATA-19 | Accessibility | - | - | - | partly | Labels exist; not reviewed in full |
| IOS-DATA-20 | Dynamic Type on iOS | - | `iOS/Metrix/Platform/TimelineTableView.swift` | `Flow.testAreaPagesLargest` | partly |  |
| IOS-DATA-21 | VoiceOver | - | - | `MessageDisplayTests.roomHighlightHasAccessibleName` | needs a device |  |
| IOS-DATA-22 | Keyboard navigation on macOS | - | `KeyboardShortcuts.swift` | `KeyboardNavigationTests.nextUnreadWrapsAndSkipsTheOpenOne`, `KeyboardShortcutsTests.noConflictsOnEitherPlatform` | met and tested |  |

## iOS lifecycle test conditions (section 39)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| TM-LIF-01 | Foreground to background | - | `StoreSuspension.swift` | `StoreSuspensionTests.countdownPausesEarlyWhenBackgroundTimeIsLow` | met and tested |  |
| TM-LIF-02 | Background to foreground | - | `StoreSuspension.swift` | `StoreSuspensionTests.pauseForExpirationBypassesHoldAndResumesOnForeground` | met and tested |  |
| TM-LIF-03 | Suspension and resume | - | `StoreSuspension.swift` | `StoreSuspensionTests.lateResumeWithActiveHoldAfterExpirationRepauses` | met and tested |  |
| TM-LIF-04 | OS termination and relaunch | - | `MatrixService.swift` | - | needs a device |  |
| TM-LIF-05 | Force quit and relaunch | - | `BackgroundFetch.swift` | - | needs a device |  |
| TM-LIF-06 | Cold launch | - | `ContentView.swift` | `Flow.testColdStart` | met but untested | Demo content, not a saved session |
| TM-LIF-07 | Device lock / unlock | - | `KeychainService.swift` | - | needs a device |  |
| TM-LIF-08 | Protected data unavailable | - | `AuthenticationService.swift` | `SessionDelegateTests.backgroundRestorePreservesKeychainUnavailable` | met and tested |  |
| TM-LIF-09 | Low Power Mode | - | `BackgroundFetch.swift` | - | met but untested |  |
| TM-LIF-10 | Low Data Mode | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SystemConditions.swift` | `SystemConditionsTests.lowDataModeLoadsNothingByItself` | needs a device | As IOS-LIF-14 |
| TM-LIF-11 | Memory pressure | - | `iOS/Metrix/Platform/TimelineTableView.swift` | - | partly | As IOS-LIF-15 |
| TM-LIF-12 | Notification permission denied | - | `SettingsNotificationsTab.swift` | - | met but untested |  |
| TM-LIF-13 | Microphone revoked | - | `CallControls.swift`, `VoiceRecorder.swift` | - | partly | A CallKit answer does not check |
| TM-LIF-14 | Camera revoked | - | `CallControls.swift`, `QrCodeViews.swift` | - | partly | A CallKit answer does not check |

## Push and calling test conditions (section 39)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| TM-PUSH-01 | Foreground message push | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationCoordinator.swift` | `PushDeliveryTests.aMessageWhosePushDoesNotComeIsToldOf` | met but untested | Decision tested only |
| TM-PUSH-02 | Background message push | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationService.swift`, `BackgroundFetch.swift` | `PushContractTests.partialPayloadAndRestylingRespectGatewayRestrictions` | needs a device |  |
| TM-PUSH-03 | Notification-triggered cold launch | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationCoordinator.swift` | - | needs a device |  |
| TM-PUSH-04 | Duplicate push | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `MessageDelivery.swift`, `UnreadBadge.swift` | `UnreadBadgeTests.repeatedPushCountsOnce` | met and tested |  |
| TM-PUSH-05 | Delayed push | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationService.swift`, `UnreadBadge.swift` | `PushDeliveryTests.aPushForAReadMessageIsKnown`, `UnreadBadgeTests.latePushForAReadMessageIsNotCounted` | met but untested | The count is tested, not the extension |
| TM-PUSH-06 | Missing push | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `NotificationCoordinator.swift`, `PushWait.swift` | `PushDeliveryTests.aMessageWhosePushDoesNotComeIsToldOf` | met but untested | Sync shows it after 5 s; the wait is untested |
| TM-PUSH-07 | APNs token rotation | - | `MatrixService.swift` | - | met but untested |  |
| TM-PUSH-08 | Locked-screen incoming call | - | `CallCenter.swift` | - | needs a device | CallKit build only |
| TM-PUSH-09 | Incoming during an active call | - | `CallCenter.swift` | `CallKitTests.busyRingPolicy` | met and tested |  |
| TM-PUSH-10 | Cancel before answer | - | `CallCenter.swift` | `CallKitTests.ringSummaryMustHaveBeenPresent` | met and tested |  |
| TM-PUSH-11 | Answer on another device | - | `CallCenter.swift` | `CallKitTests.ownMembershipMustDisappearBeforeAnsweringElsewhere` | met and tested |  |
| TM-PUSH-12 | Call during network migration | [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md) | `CallViewModel.swift` | `CallReconnectTests.aReconnectReadsTheParticipantsAgain` | needs a device |  |
| TM-PUSH-13 | Audio interruption | [CALL-AUDIO-001](contracts/CALL-AUDIO-001.md) | `CallAudio.swift` | `CallAudioTests.anInterruptionPausesAndItsEndResumesOnce` | needs a device |  |
| TM-PUSH-14 | Bluetooth disconnect | [CALL-AUDIO-001](contracts/CALL-AUDIO-001.md) | `CallAudio.swift` | `CallAudioTests.aLostHeadsetGoesToTheReceiverUntilTheCallEnds` | needs a device |  |
| TM-PUSH-15 | CallKit state reconciliation | - | `CallCenter.swift` | `CallKitTests.departureGraceResetsOnReturn` | met and tested |  |

## Cross-platform consistency (section 39)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| TM-X-01 | iOS to macOS messaging | - | `RealtimeChat.swift` | `LiveChatEndToEndTests.delivery` | met but untested | Needs a server; both ends run on a Mac |
| TM-X-02 | macOS to iOS messaging | - | `RealtimeChat.swift` | - | met but untested | Same code; never run across platforms |
| TM-X-03 | Simultaneous multi-device messaging | [TIMELINE-REPEATS-001](contracts/TIMELINE-REPEATS-001.md) | `TimelineViewModel.swift`, `RepeatedEvents.swift` | `ApiTunnelServerTests.messagesSentAtOnceAreListedOnce` | partly | One's own list can miss a message until reopened (SDK fault) |
| TM-X-04 | Read receipt synchronization | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `MatrixService.swift` | `MatrixServiceDeliveryTests.newerMessagesAreNotTakenForRead` | partly | Counts follow; delivered banners do not |
| TM-X-05 | Edit synchronization | - | `TimelineViewModel.swift` | `TimelineTableRefreshTests.anEditThatArrivesWithANewMessageIsDrawn` | met but untested | Drawing tested, sync is the SDK's |
| TM-X-06 | Redaction synchronization | - | `TimelineViewModel.swift`, `TimelineMessageMapper.swift` | `ContentArchiveTests.mergeAndRedaction` | met but untested | The test covers the archive |
| TM-X-07 | Reaction synchronization | - | `TimelineViewModel.swift` | `LiveMessageTests.everyKindBecomesARowAndGivesWay` | met but untested | The test covers live rows |
| TM-X-08 | Offline message recovery | - | `MatrixService.swift`, `RoomListManager.swift` | `CatchUpDigestTests.oldMessagesBecomeOneNotification` | met but untested | The test covers the digest |
| TM-X-09 | Cross-device call state | - | `CallCenter.swift` | `CallKitTests.ownMembershipMustDisappearBeforeAnsweringElsewhere` | met and tested |  |
| TM-X-10 | Device revocation | - | `MatrixService.swift` | `Sync.testExpiredSessionBlocksSync` | met but untested | The UI test fakes the expiry |
| TM-X-11 | Encryption key recovery | - | `AuthenticationService.swift`, `TuwunelExtensions.swift` | - | met but untested |  |
| TM-X-12 | Account logout propagation | - | `MatrixService.swift` | - | partly | A device signed out elsewhere keeps local data and banners |

## Architecture (section 22)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| ARCH-01 | Shared Swift Package | - | `Packages/RelayInterface/Package.swift` | - | partly | The interface is a package; RelayKit is an Xcode target |
| ARCH-02 | Swift Concurrency | - | `SyncManager.swift` | - | met but untested |  |
| ARCH-03 | Strict Concurrency Checking | - | `project.pbxproj`, `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | met and tested | Checked by the build |
| ARCH-04 | Actor Isolation | - | `SyncManager.swift` | `.github/workflows/ci.yml` | met and tested | Checked by the build |
| ARCH-05 | Sendable Compliance | - | `project.pbxproj` | `.github/workflows/ci.yml` | met and tested | Checked by the build |
| ARCH-06 | MainActor UI Isolation | - | `project.pbxproj` | `.github/workflows/ci.yml` | met and tested | Checked by the build |
| ARCH-07 | Structured Concurrency | - | `SyncManager.swift` | - | partly | Unstructured tasks with generations |
| ARCH-08 | Task Cancellation | - | `SyncManager.swift`, `StoreSuspension.swift` | `SyncManagerTests.repeatedRetryAndStop`, `StoreSuspensionTests.drainBeforePauseWaitsForTasksAndBoundsHungWork` | met and tested |  |
| ARCH-09 | AsyncSequence Event Streams | - | `SyncManager.swift` | `AuditFixesTests.orderedDiffBatches` | met and tested |  |
| ARCH-10 | Dependency Injection | - | `MatrixServiceProtocol.swift`, `MatrixService.swift` | - | partly | MatrixService builds its services itself |
| ARCH-11 | Platform-specific Adapter | - | `SyncManager.swift` | - | partly | Compile-time branches, no adapter type |
| ARCH-12 | SDK Lifecycle Ownership | [MACOS-LIFECYCLE-001](contracts/MACOS-LIFECYCLE-001.md) | `MatrixService.swift`, `MacAccountKeeper.swift`, `ContentView.swift` | `MacAccountKeeperTests.signingOutForgetsTheAccountWithoutAWindow` | partly | Mac cleanup no longer needs a window; restore is still also asked by a view |
| ARCH-13 | Public API Documentation | - | - | - | partly | No generated docs or check |
| ARCH-14 | API Availability Validation | - | `project.pbxproj` | `.github/workflows/ci.yml` | met and tested | Checked by the compiler |
| ARCH-15 | Deployment Target Compatibility | - | `project.pbxproj` | `.github/workflows/ci.yml` | met and tested | Checked by the build |

## Sync connection supervisor (section 23)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| CONN-01 | Explicit Connection State Machine | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.active`, `SyncRecoveryTests.everyDecision` | met and tested |  |
| CONN-02 | Independent Transport State | - | `SyncManager.swift`, `ApiLink.swift` | - | met but untested |  |
| CONN-03 | Connection Health Monitoring | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift`, `SyncAnswers.swift` | `SyncManagerTests.flapDetectionAndStableRecovery`, `SyncRecoveryTests.silentServer` | met and tested |  |
| CONN-04 | Network Path Monitoring | - | `NetworkMonitor.swift`, `SyncManager.swift` | - | met but untested | The system's report is not tested |
| CONN-05 | Reachability Changes | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.transientRouteChangesDoNotRestartLiveSync`, `SyncManagerTests.networkChangesOffline` | met and tested |  |
| CONN-06 | Connection Timeout | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | - | met but untested |  |
| CONN-07 | Handshake Timeout | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncRecoveryTests.hungRebuild`, `SyncRecoveryTests.slowServer` | met and tested | A rebuild now has a limit |
| CONN-08 | Heartbeat Timeout | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | - | partly | Only the SDK's long-poll limit |
| CONN-09 | Half-open Connection Detection | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncRecoveryTests.silentServer` | partly | Live needs an answer; a quiet live connection is left to the SDK |
| CONN-10 | Stale Connection Detection | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncRecoveryTests.routeChangeRestartsOnce` | partly | Same router address on another Wi-Fi is not seen |
| CONN-11 | Exponential Backoff | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.backoff` | met and tested |  |
| CONN-12 | Randomized Retry Jitter | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.boundedReconnects` | met and tested |  |
| CONN-13 | Maximum Retry Policy | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.boundedReconnects` | met and tested | Never gives up; window at most 64 s |
| CONN-14 | Retry Budget | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.retryAfterParsing` | partly | No budget over time |
| CONN-15 | Circuit Breaker | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.flapDetectionAndStableRecovery` | partly | Flap detection and the backoff window |
| CONN-16 | Connection Generation ID | - | `SyncManager.swift` | `StoreSuspensionTests.syncManagerStopForSuspensionSetsSuspendedAndBumpsGeneration` | met and tested |  |
| CONN-17 | Stale Callback Rejection | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.repeatedRetryAndStop`, `SyncRecoveryTests.hungRebuild`, `SyncRecoveryTests.overtakenRoomList` | met and tested |  |
| CONN-18 | Single-flight Reconnection | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncRecoveryTests.everyDecision`, `SyncRecoveryTests.hungStop` | met and tested |  |
| CONN-19 | Concurrent Reconnect Prevention | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift`, `MatrixService.swift` | `SyncRecoveryTests.randomEvents` | met and tested |  |
| CONN-20 | Session Recovery | - | `MatrixService.swift` | `SessionDelegateTests.failedDeferredRestoreLeavesNextLoginReadyToSync` | met but untested |  |
| CONN-21 | Credential Refresh Coordination | - | `MatrixService.swift` | `SessionDelegateTests.activationRetriesOnlyTheRelevantSessionStep` | met but untested | Choice of step only |
| CONN-22 | RTC Backend Rediscovery | [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md) | `RealtimeChat.swift`, `LiveKitCredentialService.swift` | `RealtimeChatTests.nativeTransportDiscovery` | met but untested | Asked for again for each connection; only parsing is tested |
| CONN-23 | Matrix Transport Fallback | [RTC-TUNNEL-001](contracts/RTC-TUNNEL-001.md) | `ApiLink.swift`, `ApiProxy.swift` | `ApiTunnelTests.withoutASessionRequestsGoStraightThere`, `ApiTunnelTests.aTunnelThatLeadsNowhereIsAvoided` | met and tested |  |
| CONN-24 | Recovery Metrics | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncDiagnostics.swift` | `SyncRecoveryTests.onlyTheFirstReasonOfAnOutageCounts` | partly | Last recovery only: reason, tries, seconds, signpost |

## macOS lifecycle (section 29)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| MAC-LIFE-01 | App Launch / Termination | [MACOS-LIFECYCLE-001](contracts/MACOS-LIFECYCLE-001.md) | `MetrixMacApp.swift`, `MacAccountKeeper.swift` | - | partly | No termination step of the sync |
| MAC-LIFE-02 | Window Open / Close | [MACOS-LIFECYCLE-001](contracts/MACOS-LIFECYCLE-001.md) | `MacAccountKeeper.swift`, `MacUpdates.swift` | `MacAccountKeeperTests.badgeAndVerificationFollowTheServiceWithoutAWindow`, `MacAccountKeeperTests.signingOutForgetsTheAccountWithoutAWindow` | met and tested | Some features still need a window |
| MAC-LIFE-03 | Multi-window Session Sharing | - | `MetrixMacApp.swift`, `MatrixService.swift` | `RoomWindowTests.windowsReuseOneSessionPerRoomAndRejectAnotherAccount` | met and tested |  |
| MAC-LIFE-04 | Menu Bar Application Support | - | `MetrixMacApp.swift`, `MacBackground.swift` | - | met but untested |  |
| MAC-LIFE-05 | Dock Visibility Configuration | - | - | - | not applicable | Optional; the Dock icon stays |
| MAC-LIFE-06 | App Nap Handling | - | `MacBackground.swift` | - | met but untested | Effect not shown on a Mac |
| MAC-LIFE-07 | System Sleep Notification | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.active`, `SyncRecoveryTests.sleepDuringFirstStart` | met and tested |  |
| MAC-LIFE-08 | System Wake Notification | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.sleeping` | met and tested |  |
| MAC-LIFE-09 | Screen Lock / Unlock | [MACOS-LIFECYCLE-001](contracts/MACOS-LIFECYCLE-001.md) | `ScreenAttendance.swift`, `TimelineView.swift`, `MacAccountKeeper.swift` | `ScreenAttendanceTests.nobodySeesALockedScreen`, `ScreenAttendanceTests.aMissedUnlockingIsMadeUpFor`, `ScreenAttendanceTests.bannersThatWaitGoToTheSystemWhenTheMacLocks`, `ScreenAttendanceTests.whatCameIntoViewUnseenIsReadLater` | met but untested | The answer, the banners that wait and the fully-read marker are tested; that the conversation and live chats ask is code only |
| MAC-LIFE-10 | Network Interface Change | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.transientRouteChangesDoNotRestartLiveSync` | met and tested |  |
| MAC-LIFE-11 | Wi-Fi / Ethernet Switching | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.transientRouteChangesDoNotRestartLiveSync` | met and tested |  |
| MAC-LIFE-12 | VPN Connection Change | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.transientRouteChangesDoNotRestartLiveSync` | partly | A split tunnel is not seen |
| MAC-LIFE-13 | DNS Change Recovery | - | `SyncManager.swift` | - | partly | A retry resolves again |
| MAC-LIFE-14 | Long-idle Connection Recovery | - | `SyncManager.swift` | - | partly | SDK long poll and backoff |
| MAC-LIFE-15 | Memory Pressure Handling | - | `MediaService.swift` | - | partly | No handler of its own |
| MAC-LIFE-16 | Thermal State Handling | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SystemConditions.swift`, `HistoryFetcher.swift` | `SystemConditionsTests.heldBackHistoryIsNotFetchedUnlessAskedFor`, `SystemConditionsTests.aHotDeviceWorksLess` | met but untested | As IOS-LIF-16 |
| MAC-LIFE-17 | User Session Switching | [MACOS-LIFECYCLE-001](contracts/MACOS-LIFECYCLE-001.md) | `ScreenAttendance.swift` | `ScreenAttendanceTests.nobodySeesASessionSwitchedAwayFrom` | met but untested | As MAC-LIFE-09 |
| MAC-LIFE-18 | Graceful Shutdown | - | `TimelineView.swift`, `NotificationPriority.swift` | - | partly | Drafts are kept; the sync is just ended |
| MAC-LIFE-19 | Crash Recovery | - | `MatrixService.swift` | - | partly | A crash is not noticed |
| MAC-LIFE-20 | Notification Center Integration | [MACOS-LIFECYCLE-001](contracts/MACOS-LIFECYCLE-001.md) | `MetrixMacApp.swift` | `MacAccountKeeperTests.aBannerWaitsForTheSavedSession`, `MessageAlertTests.appAndExtensionShareOneReceipt` | met and tested | A real click is untested |
| MAC-LIFE-21 | Login Item Integration | - | `MacBackground.swift` | - | met but untested |  |

## iOS connectivity test conditions (section 39)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| IOS-CONN-01 | Wi-Fi to Cellular | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.transientRouteChangesDoNotRestartLiveSync` | needs a device |  |
| IOS-CONN-02 | Cellular to Wi-Fi | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.transientRouteChangesDoNotRestartLiveSync` | needs a device |  |
| IOS-CONN-03 | Airplane Mode On / Off | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `NetworkMonitor.swift`, `SyncManager.swift` | `SyncManagerTests.offline` | needs a device |  |
| IOS-CONN-04 | Temporary Network Loss | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `NetworkMonitor.swift`, `SyncManager.swift` | `SyncManagerTests.active` | partly | Decision table only |
| IOS-CONN-05 | Long Network Loss | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.offline` | partly | Decision table only |
| IOS-CONN-06 | High Latency | - | `Tools/fault_proxy.py` | `MatrixHTTPFaultTests.latencyOccurrenceAndEmptyResponse` | partly |  |
| IOS-CONN-07 | Packet Loss | - | - | - | needs a device |  |
| IOS-CONN-08 | Path Available but Server Unreachable | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncRecoveryTests.silentServer`, `SyncRecoveryTests.blockedProbe` | met and tested | Run on macOS with a fake server |
| IOS-CONN-09 | VPN Connection Change | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | - | needs a device |  |
| IOS-CONN-10 | RTC Backend Unavailable | [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md) | `RealtimeChat.swift`, `ApiLink.swift` | `ApiTunnelTests.aSilentGatewayIsNoticed`, `LiveChatServerTests.theMediaServerRestarts` | partly | Live chat is checked only with a server |
| IOS-CONN-11 | Matrix Homeserver Unavailable | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.serverAvailability`, `SendQueueFaultTests.server500Retries` | partly |  |
| IOS-CONN-12 | Expired Authentication Token | - | `MatrixService.swift` | `SessionDelegateTests.activationRetriesOnlyTheRelevantSessionStep` | partly |  |
| IOS-CONN-13 | Repeated Reconnection | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.repeatedRetryAndStop`, `SyncManagerTests.boundedReconnects` | met and tested |  |

## macOS lifecycle test conditions (section 39)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| MAC-TEST-01 | Window Close / Reopen | [MACOS-LIFECYCLE-001](contracts/MACOS-LIFECYCLE-001.md) | `MetrixMacApp.swift`, `MacAccountKeeper.swift` | `MacAccountKeeperTests.badgeAndVerificationFollowTheServiceWithoutAWindow` | partly | No window is closed by a test |
| MAC-TEST-02 | Multiple Windows | - | `MetrixMacApp.swift`, `RoomWindow.swift` | `RoomWindowTests.windowsReuseOneSessionPerRoomAndRejectAnotherAccount` | met and tested |  |
| MAC-TEST-03 | App Hide / Show | - | `MacBackground.swift` | - | partly |  |
| MAC-TEST-04 | Screen Lock / Unlock | - | - | - | needs a device |  |
| MAC-TEST-05 | System Sleep / Wake | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.sleeping`, `SyncRecoveryTests.sleepDuringFirstStart` | partly | A real sleep is not tried |
| MAC-TEST-06 | Extended Idle | - | - | - | needs a device |  |
| MAC-TEST-07 | App Nap | - | `MacBackground.swift` | - | needs a device |  |
| MAC-TEST-08 | Network Interface Switching | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.transientRouteChangesDoNotRestartLiveSync` | partly |  |
| MAC-TEST-09 | VPN Reconnection | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | - | needs a device |  |
| MAC-TEST-10 | Audio Device Hot-plug | [CALL-AUDIO-001](contracts/CALL-AUDIO-001.md) | `CallAudio.swift` | `CallAudioTests.aRouteBeforeTheMicrophoneStartsIsNotChecked` | needs a device |  |
| MAC-TEST-11 | Camera Device Hot-plug | - | `CallViewModel.swift` | - | needs a device | No handler for a camera that goes away |
| MAC-TEST-12 | Graceful Termination | - | - | - | missing |  |
| MAC-TEST-13 | Unexpected Termination | - | - | - | missing |  |
| MAC-TEST-14 | Long-running Session | - | `Tools/synapse_churn.py` | - | missing | No soak test of the app |

## Testing strategy (section 40)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| TEST-01 | Contract Testing | [PUSH-DELIVERY-001](contracts/PUSH-DELIVERY-001.md) | `MetrixTests/PushContractTests.swift` | `PushContractTests.providerMapping`, `SyncRecoveryTests.silentServer` | met and tested |  |
| TEST-02 | Unit Testing | - | `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | met and tested |  |
| TEST-03 | Integration Testing | - | `FakeHomeserver.swift` | `SendQueueFaultTests.connectionFailure` | met and tested |  |
| TEST-04 | End-to-End Testing | [RTC-TUNNEL-001](contracts/RTC-TUNNEL-001.md) | `scripts/ios-ui/run.sh`, `scripts/mac-ui/run.sh` | `LiveChatEndToEndTests.delivery`, `ApiTunnelServerTests.matrixThroughTheTunnel` | partly | Need servers; not in CI |
| TEST-05 | State Machine Testing | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncManager.swift` | `SyncManagerTests.active`, `SyncRecoveryTests.everyDecision` | met and tested |  |
| TEST-06 | Property-based Testing | - | `MetrixTests/SettingsMergeTests.swift` | `SettingsMergeTests.seededThreeDeviceConvergence`, `SyncRecoveryTests.randomEvents` | partly | Seeded runs in a few places |
| TEST-07 | Model-based Testing | - | - | - | missing |  |
| TEST-08 | Serialization Round-trip Testing | - | `LiveFrame.swift` | `LiveMessageTests.sealedRoundTrip` | partly |  |
| TEST-09 | Concurrency Testing | - | `.github/workflows/weekly.yml` | `SyncRecoveryTests.randomEvents` | partly | Thread sanitizer weekly on a few suites |
| TEST-10 | Cancellation Testing | - | `StoreSuspension.swift` | `MatrixHTTPFaultTests.capsAndCancellation` | met and tested |  |
| TEST-11 | Deterministic Time Testing | - | `SyncManager.swift` | `SyncManagerTests.flapDetectionAndStableRecovery` | partly | SyncManager sleeps on the real clock |
| TEST-12 | Fault Injection | - | `FaultURLProtocol.swift`, `FakeHomeserver.swift`, `Tools/fault_proxy.py` | `MatrixHTTPFaultTests.serverErrors`, `SendQueueFaultTests.htmlGatewayFailure` | met and tested |  |
| TEST-13 | Network Condition Simulation | - | `Tools/fault_proxy.py` | `MatrixHTTPFaultTests.latencyOccurrenceAndEmptyResponse` | partly |  |
| TEST-14 | Database Migration Testing | - | `ContentArchive.swift` | `ContentArchiveTests.migratedWritersMergeInEitherOrder` | partly | The SDK's stores are the SDK's |
| TEST-15 | Snapshot Testing | - | - | - | not applicable | UI tours instead |
| TEST-16 | Performance Testing | - | `scripts/ios-ui/run.sh` | `DemoScaleTests.boundaryAndResume`, `Tour.testRoomSwitchTiming` | partly | Timings are printed, seldom asserted |
| TEST-17 | Long-running Soak Testing | - | - | - | missing | See [known issues](known-issues.md) |
| TEST-18 | Memory Leak Testing | - | `MetrixTests/LiveChatEndToEndTests.swift` | `LiveChatEndToEndTests.delivery` | partly | One weak-reference check |
| TEST-19 | Compatibility Testing | - | `.github/workflows/ci.yml` | - | partly | One OS version |
| TEST-20 | Mutation Testing | - | `scripts/mutate-contracts.sh` | `scripts/mutate-contracts.sh` | partly | Eight rules, by hand; not in CI |

## Observability (section 41)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| OBS-01 | Structured Logging | - | `ActivityLog.swift` | - | met but untested |  |
| OBS-02 | Correlation ID | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `AttemptLog.swift`, `SyncManager.swift`, `ApiLink.swift`, `RealtimeChat.swift` | `SyncRecoveryTests.eachTryHasItsOwnID`, `SessionFiguresTests.eachAttemptHasItsOwnID` | met and tested | Sync tested; tunnel and live chat use the same type |
| OBS-03 | Connection Generation ID | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `AttemptLog.swift`, `SyncManager.swift` | `SyncRecoveryTests.eachTryHasItsOwnID` | met and tested | The ID of the try stands for it in the log |
| OBS-04 | Session Lifecycle Metrics | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncDiagnostics.swift`, `SyncStatusSection.swift` | `SessionFiguresTests.outagesOfASessionAddUp`, `SessionFiguresTests.wakingIsAnOutageOnlyWhenTheFirstTryFails`, `SessionFiguresTests.anOutageThatBeginsWithWakingShowsWhileItLasts` | met and tested | How often and how long the sync was down |
| OBS-05 | Reconnection Reason | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncDiagnostics.swift`, `SyncStatusSection.swift` | `SyncRecoveryTests.onlyTheFirstReasonOfAnOutageCounts` | partly | Matrix sync only |
| OBS-06 | Transport Selection Reason | [RTC-TUNNEL-001](contracts/RTC-TUNNEL-001.md) | `ApiRoute.swift`, `ApiLink.swift` | `SessionFiguresTests.theRouteSaysWhyItLastChanged`, `ApiTunnelTests.withoutASessionRequestsGoStraightThere` | met but untested | A tunnel that comes up and goes needs a media server |
| OBS-07 | Delivery Latency | - | `SessionFigures.swift`, `SyncStatusSection.swift` | `SessionFiguresTests.deliveryIsMeasuredFromTheQueueToTheAnswer`, `SessionFiguresTests.onlyMessagesThatWereSentCount`, `SessionFiguresTests.messagesFromAnEarlierLaunchAreNotTimed` | met and tested | To the homeserver, not to the reader |
| OBS-08 | Queue Depth | - | `MatrixService.swift`, `SyncStatusSection.swift` | `SyncManagerTests.queueTransactionsAreScopedToExactRooms` | met and tested | The row itself is untested |
| OBS-09 | Sync Lag | - | `SyncManager.swift` | - | partly | Time of the last answer, not a lag |
| OBS-10 | Deduplication Count | [TIMELINE-REPEATS-001](contracts/TIMELINE-REPEATS-001.md) | `SessionFigures.swift`, `RepeatedEvents.swift` | `SessionFiguresTests.aRepeatedEventCountsOnce` | met and tested |  |
| OBS-11 | Retry Count | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncDiagnostics.swift` | - | partly | Tries of the last outage |
| OBS-12 | Notification Delivery Metrics | - | - | - | missing |  |
| OBS-13 | RTC Connection Quality | - | - | - | partly | Live chats and calls connected are counted; no loss, delay or bandwidth of a call |
| OBS-14 | Memory Metrics | - | `ProcessUsage.swift`, `SyncStatusSection.swift` | `SessionFiguresTests.theProcessKnowsWhatItUses` | met and tested | Read when shown |
| OBS-15 | CPU Metrics | - | `ProcessUsage.swift`, `SyncStatusSection.swift` | `SessionFiguresTests.theProcessKnowsWhatItUses` | met and tested | Processor time since the start |
| OBS-16 | OSLog Integration | - | `ActivityLog.swift` | - | met but untested |  |
| OBS-17 | Signpost Instrumentation | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `PerformanceSignposts.swift`, `SyncManager.swift` | - | partly | Timeline, rooms, media, sync rebuild; not calls or push |
| OBS-18 | MetricKit Integration | - | `ProcessUsage.swift` | `SessionFiguresTests.onlyCountsOfTheSystemsReportAreKept` | needs a device | Crash and hang counts of the last report; the system delivers it |
| OBS-19 | Privacy-safe Diagnostic Export | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `ActivityLogRedactor.swift`, `ActivityLogView.swift` | `MacAccountKeeperTests.namesAndAddressesStayBehind`, `MacAccountKeeperTests.whatTheAppLogs` | met and tested | Free text can still hold a name |
| OBS-20 | Shows Matrix connection state | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncStatusSection.swift` | - | met but untested |  |
| OBS-21 | Shows RTC connection state | [RTC-CONNECTION-001](contracts/RTC-CONNECTION-001.md) | `CallViewModel.swift` | `CallReconnectTests.reconnectingEndsWithTheCall` | partly | In a call only |
| OBS-22 | Shows logical session state | - | `SyncStatusSection.swift` | - | partly |  |
| OBS-23 | Shows current transport | [RTC-TUNNEL-001](contracts/RTC-TUNNEL-001.md) | `ApiLink.swift`, `SyncStatusSection.swift` | `SessionFiguresTests.theRouteSaysWhyItLastChanged` | met but untested | As OBS-06 |
| OBS-24 | Shows last successful sync | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncStatusSection.swift` | `SyncRecoveryTests.silentServer` | met and tested | Now needs a server answer |
| OBS-25 | Shows last reconnection reason | [SYNC-CONNECTION-001](contracts/SYNC-CONNECTION-001.md) | `SyncStatusSection.swift` | `SyncRecoveryTests.onlyTheFirstReasonOfAnOutageCounts` | met but untested | The row itself is untested |
| OBS-26 | Shows pending message count | - | `MatrixService.swift`, `SyncStatusSection.swift` | `SyncManagerTests.queueTransactionsAreScopedToExactRooms` | met and tested | The row itself is untested |
| OBS-27 | Shows active task count | - | - | - | missing |  |
| OBS-28 | Shows active RTC session count | - | `MatrixService.swift`, `SyncStatusSection.swift` | - | met but untested | Live chats and calls |
| OBS-29 | Shows active subscription count | - | - | - | missing |  |

## Budgets (section 42; targets are in performance-budgets.md, written separately)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| PERF-01 | Foreground Message Latency | [performance-budgets](performance-budgets.md) | - | `ApiTunnelServerTests.budgets` | met and tested | p95 24 to 110 ms on one Mac; run by hand |
| PERF-02 | Matrix Persistence Latency | [performance-budgets](performance-budgets.md) | - | `ApiTunnelServerTests.budgets` | met and tested | p95 10 to 21 ms on one Mac; run by hand |
| PERF-03 | RTC Fast Path Latency | [performance-budgets](performance-budgets.md) | - | `LiveChatEndToEndTests.delivery` | partly | 55 ms measured; the budget is not asserted |
| PERF-04 | Cold Launch Recovery Time | - | - | `Flow.testColdStart` | missing |  |
| PERF-05 | Foreground Recovery Time | - | - | - | needs a device |  |
| PERF-06 | RTC Reconnection Time | [performance-budgets](performance-budgets.md) | - | `LiveChatServerTests.theMediaServerRestarts` | partly | 11 to 26 s against 30 s; not asserted at the budget |
| PERF-07 | macOS Wake Recovery Time | [performance-budgets](performance-budgets.md) | - | `SyncRecoveryTests.recoveryTimes` | partly | 0.07 s with a simulated wake; real sleep needs a person |
| PERF-08 | Push-triggered Recovery Time | - | - | - | needs a device |  |
| PERF-09 | Idle CPU Usage | [performance-budgets](performance-budgets.md) | - | `ApiTunnelServerTests.budgets` | partly | SDK clients only, not the whole app |
| PERF-10 | Idle Network Usage | - | - | - | missing |  |
| PERF-11 | Memory Growth | [performance-budgets](performance-budgets.md) | - | `ApiTunnelServerTests.budgets` | partly | 200 room openings without windows |
| PERF-12 | Battery Consumption | - | - | - | needs a device |  |
| PERF-13 | Concurrent Session Capacity | - | - | - | not applicable | One account per app |

## Quality gates (section 43; met and tested means CI enforces it)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| CI-01 | Core SDK Build | - | `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | met and tested |  |
| CI-02 | iOS Build | - | `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | met and tested |  |
| CI-03 | macOS Build | - | `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | met and tested |  |
| CI-04 | Debug Build | - | `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | met and tested |  |
| CI-05 | Release Build | - | `.github/workflows/weekly.yml` | - | partly | Weekly, macOS only; releases on tags |
| CI-06 | Swift Strict Concurrency Check | - | `project.pbxproj` | `.github/workflows/ci.yml` | met and tested |  |
| CI-07 | Static Analysis | - | - | - | missing |  |
| CI-08 | Dependency Security Check | - | `.github/dependabot.yml` | - | partly | GitHub Actions only, not Swift packages |
| CI-09 | Secret Detection | - | `scripts/check-secrets.sh` | `.github/workflows/ci.yml` | met and tested |  |
| CI-10 | Unit Test | - | `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | met and tested | macOS only |
| CI-11 | Contract Test | - | `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | met and tested |  |
| CI-12 | Integration Test | - | `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | met and tested | Fake homeserver only |
| CI-13 | Regression Test | - | `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | met and tested |  |
| CI-14 | Database Migration Test | - | `ContentArchive.swift` | `ContentArchiveTests.migratedWritersMergeInEitherOrder` | partly |  |
| CI-15 | Address Sanitizer | - | `.github/workflows/weekly.yml` | - | met but untested | Weekly; 170 tests without a report by hand on 2026-12-26, not yet run on GitHub |
| CI-16 | Thread Sanitizer | - | `.github/workflows/weekly.yml` | - | partly | Weekly, six suites |
| CI-17 | Memory Leak Check | - | - | - | missing |  |
| CI-18 | API Compatibility Check | - | - | - | not applicable | No public SDK |
| CI-19 | Protocol Compatibility Check | [RTC-TUNNEL-001](contracts/RTC-TUNNEL-001.md) | `MetrixTests/matrixrtc-api-vectors.json` | `ApiTunnelTests.framesAreTheServers`, `LiveMessageTests.sealedRoundTrip` | partly |  |
| CI-20 | Documentation Consistency Check | - | `scripts/check-traceability.py` | - | partly | Run by hand |
| CI-21 | Signing and Entitlement Validation | - | `scripts/verify-ios-push.py` | `scripts/test-ios-push-export.py` | partly | The signed product is checked at release |

## Documents (section 45)

| ID | Requirement | Contract | Code | Test | Status | Note |
|---|---|---|---|---|---|---|
| DOC-01 | apple-platform-architecture | - | `docs/architecture.md` | - | met but untested | Combined |
| DOC-02 | ios-lifecycle | - | `docs/architecture.md` | - | met but untested | Combined |
| DOC-03 | macos-lifecycle | - | `docs/architecture.md` | - | met but untested | Combined |
| DOC-04 | connection-supervisor | - | `docs/architecture.md` | - | met but untested | Combined |
| DOC-05 | session-restoration | - | `docs/architecture.md` | - | met but untested | Combined |
| DOC-06 | push-notifications | - | `docs/architecture.md` | - | met but untested | Combined |
| DOC-07 | callkit-pushkit | - | `docs/architecture.md` | - | met but untested | Combined |
| DOC-08 | apple-media-engine | - | `docs/architecture.md` | - | met but untested | Combined |
| DOC-09 | apple-security | - | `docs/architecture.md` | - | met but untested | Combined |
| DOC-10 | agent-workflow | - | `docs/quality-gates.md` | - | met but untested | Combined |
| DOC-11 | quality-gates | - | `docs/quality-gates.md` | - | met but untested |  |
| DOC-12 | requirements-traceability | - | `docs/requirements-traceability.md` | `scripts/check-traceability.py` | met but untested | The script checks names, not statuses |
| DOC-13 | test-matrix | - | `docs/test-matrix.md` | - | met but untested |  |
| DOC-14 | performance-budgets | - | `docs/performance-budgets.md` | - | met but untested | Several metrics need a device or are not measured yet; the document lists them |
| DOC-15 | known-issues | - | `docs/known-issues.md` | - | met but untested |  |
| DOC-16 | contracts/ | - | `docs/contracts/RTC-CONNECTION-001.md`, `docs/contracts/SYNC-CONNECTION-001.md` | - | met but untested |  |
| DOC-17 | reviews/ | - | - | - | missing | Reviews are kept outside the repository |
| DOC-18 | test-evidence/ | - | - | - | missing |  |
| DOC-19 | benchmarks/ | - | - | - | missing |  |
