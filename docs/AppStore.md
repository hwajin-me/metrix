# Metrix on the App Store

One app record for iPhone, iPad and Mac: both use the bundle ID
`us.myong.metrix`, so one purchase covers both. The version is the `VERSION`
file; the icon is `Metrix/AppIcon.icon`. Plic's and Relay's names stay in the
acknowledgements and NOTICE, as their license asks.

## Once

1. App Store Connect > Apps > New App: platforms iOS and macOS, primary
   language English, bundle ID `us.myong.metrix`, a SKU such as `metrix`.
   The store name must be unique, and **Metrix** alone was taken, so the
   listing is **Metrix Messenger for Matrix**; the name under the icon stays
   Metrix (`APP_DISPLAY_NAME`). The record exists: Apple ID 6848524560.
2. App Information: category Social Networking (secondary: Productivity);
   privacy policy URL `https://metrix.myong.us/privacy/`; support URL
   `https://metrix.myong.us/support/`.
3. Agreements, tax and banking only matter for a paid app.

## Each release

```
scripts/release.sh                 # archive and export iOS and Mac, signed
scripts/release.sh --upload        # and upload to App Store Connect
```

Preview the next numbers without signing, uploading or reserving them with
`scripts/release.sh --numbers`. Run `scripts/test-release-numbers.sh` to
exercise the counters in an isolated checkout with a mock archiver.

`BUILD_NUMBER` stores the release sequence. iOS uses it directly and starts
at 1 when VERSION changes. macOS increments an independent integer only
when a new Mac build is reserved. For the migration from 20261217104004.11,
the next Mac build is 20261217104005. The app and its extension receive
the same number. Never reset this integer on a marketing version change.

`MAC_BUILD_BASE` records the last Mac integer, the active VERSION and the
release sequence that reserved that integer (0 if none for this version).
The old two-field file is read as a migration floor. Keep both counter files
together after each reservation. Serialize releases. For a split release, use
`BUILD_NUMBER=$(cat BUILD_NUMBER) scripts/release.sh mac --upload` to add
the Mac build to the same release. Do not upload a number already accepted by
Apple. An existing archive prevents accidental overwrites.

## Private beta (TestFlight, no review)

```
scripts/release.sh --internal      # upload for internal testing only
```

TestFlight's internal testing needs no Beta App Review: builds reach testers
as soon as App Store Connect has processed them. Internal testers are members
of the App Store Connect team (up to 100), added under Users and Access with
any role. `--internal` marks the builds internal-only, so they can never go to
external testers or the App Store by mistake; external testing would need a
review, and an App Store release needs a build uploaded with `--upload`.

Once, in App Store Connect > TestFlight: create an internal group (such as
*Beta*), add the testers, and turn on *Automatically distribute builds*, so
each `--internal` upload reaches them without another step. The export
compliance question does not come up: the app declares
`ITSAppUsesNonExemptEncryption` NO.

## Answers for App Store Connect

**App Privacy.** Data collection: *No, we do not collect data from this app.*
The developer runs no server the app talks to by default: messages, profile
and contacts go to the homeserver the user chooses, and notifications to the
push server the user enters, neither run by the developer. No analytics, no
crash reporting, no tracking (`NSPrivacyTracking` is false in every manifest).

**Export compliance.** Upstream declares `ITSAppUsesNonExemptEncryption` NO:
the app uses only standard encryption (TLS; Matrix's Olm and Megolm for
end-to-end messages), which US export rules treat as exempt for mass-market
software. This is a legal statement the team makes: confirm it holds for the
team and the countries it ships to before the first submission.

In App Store Connect (App Information > App Encryption Documentation) the
answers are: standard encryption algorithms instead of, or in addition to, the
operating system's; not available in France. With those answers App Store
Connect asks for no documents and points to the Info.plist key above, so no
build asks again. Distributing in France would need the French encryption
declaration first.

**Age rating.** Unrestricted web access: yes (widgets open web pages).
User-generated content and messaging with strangers: yes. That gives 17+ on the
current questionnaire, as other Matrix clients have.

**User-generated content (guideline 1.2).** Reporting a message (Report
Content in its menu), reporting a room (room details > Report Room), ignoring
a user (member details > Ignore User), leaving and blocking rooms. Moderation
of what servers carry is up to each homeserver's operator.

**Account deletion (5.1.1(v)).** Settings > Account > Delete Account
(password accounts); OAuth accounts open the server's own deletion page.

**Sign in with Apple (4.8).** Not required: sign-in is with the user's
homeserver account, not a third-party social login.

## App Review and listing

Use the [offline review walkthrough](App-Review-Demo.md). No live review
account is provisioned. Confirm eligibility with App Review before relying on
the demo alone. Do not enter placeholder credentials.

[Store package](store/README.md) contains localized descriptions, subtitles,
keywords, promotional text, update notes, and iPhone, iPad and Mac screenshots.
Use release notes for updates only. Check the live app record before submitting.
