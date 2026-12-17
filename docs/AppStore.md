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

Each run takes the build number after the one in `BUILD_NUMBER` and writes
it back there before archiving. A new `VERSION` starts again at 1. Apple lets
only iOS do that: a Mac app's numbers must keep growing across versions, so
the Mac build is `<base>.<number>`, and the script raises the base in
`MAC_BUILD_BASE` by one with each version. Commit both files after a release. To retry one platform under the same number
(say iOS uploaded and Mac failed), delete its failed
`.release/<version>-<number>/<platform>.xcarchive` if present, then run
`BUILD_NUMBER=<number> scripts/release.sh mac --upload`.

The `VERSION` file is the version people see. Raise it for each release that
goes to review.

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

## App Review notes (fill in before submitting)

> Metrix is a client for Matrix, an open messaging network: the user signs
> in to a homeserver of their choice. To review, sign in with this test
> account:
>
> Matrix ID: `@<review account>:<homeserver>`
> Password: `<password>`
>
> It is in a room with a second test account, so messages, calls and
> reporting can be tried. Push notifications need a push server under
> Settings > Notifications > Push Server: `<gateway host>`.

The review account must stay valid during review; it should be on a server
whose operator agrees to it, with the push gateway configured for the app IDs
`us.myong.metrix.ios` and `.dev`.

## Screenshots

iPhone 6.9" (1320 x 2868), iPad 13" (2064 x 2752) and Mac (16:10: 1280 x 800,
1440 x 900, 2560 x 1600 or 2880 x 1800) are enough; App Store Connect scales them for other sizes.
Capture them from a test account with made-up conversations, never real ones.
