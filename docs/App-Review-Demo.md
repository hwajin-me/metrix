# Metrix App Review demo

## Review notes for App Store Connect

Open Metrix while signed out. Tap **Try the Demo** on the welcome screen. No live server or credentials are available for this review. The demo is the app itself, signed in to a sample account kept in memory. It requires no camera, contact or photo access.

- Open **Busan Trip**, type a message and send it. The message stays on this device for this demo session. A sample participant reads it, types and answers.
- Touch and hold a message (right-click on Mac) to react, reply, edit or delete. Vote in the poll.
- Open the conversation's info for its members, media, threads, notifications and appearance.
- In **서울 디자인 회의**, open the thread under the poster.
- In **Release Planning**, retry the message that could not be sent.
- Accept or decline the **Book Club** invitation.
- Select a Space, such as **Project Atlas**, to see only its conversations. On Mac this also opens the Space's dashboard.
- Search for **coffee**, **성수동** or **コーヒー** and open a result. Under **Media**, choose **Busan Trip** and turn on **Text in images** to find **PLATFORM** in a picture.
- **Build Log** has a longer history to scroll.
- Tap **Exit** at the foot of the conversation list to return to sign-in. Reopening the demo creates a fresh set of conversations.

No messages are delivered to other users. The demo does not exercise a live Matrix session, server sync, encryption key exchange, calls, creating or joining rooms, remote attachment transfer or push notifications.

## Release checklist

[Apple App Review Guidelines §2.1](https://developer.apple.com/app-store/review/guidelines/#app-completeness) requires reviewer access to account features. This release has no live review server. Confirm the review arrangement with Apple before submitting. If legal or security obligations prevent providing an account, obtain prior approval from Apple and cover all features before relying on a built-in demo alone. Keep credentials out of this file.

Run the demo UI tests on a dedicated signed-out simulator installed with the Release app. The other UI tests use a Debug-only launch flag.

`scripts/ios-ui/run.sh <simulator-UDID> demo`
