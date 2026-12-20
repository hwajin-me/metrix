// Copyright 2026 Denis Florent Media Group SRL
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import RelayInterface
import SwiftUI

/// Reports a message to the moderators of the sender's homeserver, optionally
/// blocking the sender at the same time.
///
/// App Store guideline 1.2 requires a reporting path for user-generated
/// content, and a client that federates with arbitrary servers needs one on its
/// own merits.
///
/// The sheet states plainly that moderators cannot read encrypted content. That
/// sentence is the whole ethical weight of this screen: someone reporting abuse
/// is entitled to know that the admin will see an event ID and their reason,
/// not the message. Hiding that would let them believe an intervention is
/// coming that cannot come.
struct ReportContentSheet: View {
    let message: TimelineMessage
    let roomId: String

    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @Environment(\.dismiss) private var dismiss

    @State private var reason = ""
    @State private var blockSender = false
    @State private var isSending = false

    var body: some View {
        SheetStack(
            title: "Report Message",
            action: SheetAction(
                title: "Send Report",
                isDisabled: reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                isBusy: isSending,
                perform: { Task { await send() } }
            )
        ) {
            Form {
                reasonField
                blockToggle
            }
            .formStyle(.grouped)
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
        .sheetFrame(width: 420, height: 440)
        .interactiveDismissDisabled(isSending)
    }

    // MARK: - Sections

    private var reasonField: some View {
        Section {
            TextField("Reason", text: $reason, prompt: Text("What is wrong with this message?"), axis: .vertical)
                .labelsHidden()
                .lineLimit(4...8)
        } footer: {
            Text("This message will be reported to your homeserver's administrator. They will not be able to read any encrypted message.")
        }
    }

    private var blockToggle: some View {
        Section {
            Toggle("Block Sender", isOn: $blockSender)
        } footer: {
            Text("Hides everything this person has sent and will send.")
        }
    }

    // MARK: - Actions

    private func send() async {
        guard !isSending else { return }
        isSending = true
        defer { isSending = false }

        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            try await matrixService.reportContent(
                roomId: roomId,
                eventId: message.eventID,
                reason: trimmed
            )
        } catch {
            errorReporter.report(.reportFailed(error.readableDescription))
            return
        }

        // Blocking is attempted only after the report lands. Reversing the
        // order would leave the user blocked with nothing filed if the report
        // failed — the opposite of what they asked for.
        if blockSender {
            do {
                try await matrixService.ignoreUser(userId: message.senderID)
            } catch {
                errorReporter.report(.reportFailed(error.readableDescription))
                return
            }
        }

        dismiss()
    }
}
