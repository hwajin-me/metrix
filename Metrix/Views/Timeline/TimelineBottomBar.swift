// Copyright 2026 Link Dupont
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
import RelayKit
import SwiftUI

/// The bottom bar for the timeline, showing either the compose bar or a
/// room-upgraded banner. Reports its rendered height via `onHeightChanged`
/// so the parent can adjust content insets for the underlying scroll view.
struct TimelineBottomBar: View {
    @Bindable var compose: ComposeViewModel
    let viewModel: any TimelineViewModelProtocol
    let roomId: String
    /// Whether this is a thread's compose bar rather than the room's.
    var threadRootEventId: String?
    private var isThread: Bool { threadRootEventId != nil }
    var successorRoomId: String?
    var onRoomTap: ((MatrixURI) -> Void)?
    var onSendWillScroll: () -> Void
    var onHeightChanged: (CGFloat) -> Void

    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter


    @State private var isJoiningSuccessor = false

    var body: some View {
        Group {
            if successorRoomId != nil {
                roomUpgradedBanner
            } else {
                composeBarSection
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            onHeightChanged(height)
        }
    }

    #if os(iOS)
    @State private var showScheduled = false
    private var account: String? {
        guard case let .loggedIn(userId: account) = matrixService.authState else { return nil }
        return account
    }

    private var scheduledPill: some View {
        let count = ScheduledMessages.shared.items.count { $0.accountUserId == account }
        // The sheet is on what stays, so that it outlives its last message.
        return VStack(spacing: 0) {
            if count > 0 {
                Button { showScheduled = true } label: {
                    Label("\(count) Scheduled", systemImage: "clock").font(.footnote.weight(.medium))
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .padding(.vertical, UIArea.message.gap(4))
                .accessibilityHint("Shows the messages waiting on this device")
                .accessibilityIdentifier("scheduled.open")
            }
        }
        .sheet(isPresented: $showScheduled) {
            if let account { ScheduledMessagesList(account: account) }
        }
    }
    #endif

    // MARK: - Compose Bar

    private var composeBarSection: some View {
        VStack(spacing: 0) {
            if errorReporter.needsSignIn {
                SessionExpiredNotice().padding(.bottom, UIArea.banners.gap(6))
            } else {
                OfflineBanner()
            }
            #if os(iOS)
            scheduledPill
            #endif
            if !compose.mentions.isEmpty || compose.text.hasPrefix("/notifyroom") {
                MentionSupportCheck(roomID: roomId).id(roomId)
            }
            ComposeBar(
                compose: compose,
                onSend: {
                    compose.send(
                        using: viewModel,
                        matrixService: matrixService,
                        roomId: roomId,
                        keepsRoomDraft: !isThread,
                        threadRootEventId: threadRootEventId
                    ) {
                        onSendWillScroll()
                    }
                },
                onSchedule: isThread ? nil : { date in
                    guard case let .loggedIn(userId: account) = matrixService.authState else { throw CocoaError(.userCancelled) }
                    let outgoing = compose.outgoingMessage()
                    let item = ScheduledMessage(accountUserId: account, roomId: roomId,
                        text: outgoing.text,
                        inReplyTo: compose.replyingTo?.eventID, sendAt: date,
                        mentionedUserIds: outgoing.recipients)
                    try ScheduledMessages.shared.add(item)
                    compose.clearDraft()
                    if !isThread { compose.persistDraft(roomId: roomId, matrixService: matrixService) }
                },
                onAttach: { urls in
                    compose.stageAttachments(urls, errorReporter: errorReporter)
                },
                onCreatePoll: { question, answers, maxSelections, isDisclosed in
                    await viewModel.createPoll(
                        question: question, answers: answers,
                        maxSelections: maxSelections, isDisclosed: isDisclosed
                    )
                },
                onSendVoice: { recording in
                    let reply = compose.replyingTo?.eventID
                    guard await viewModel.sendVoiceMessage(
                        url: recording.url,
                        duration: recording.duration,
                        waveform: recording.waveform,
                        mimeType: recording.mimeType,
                        inReplyTo: reply
                    ) else { return false }
                    // Another reply, begun while it was sent, stays.
                    if compose.replyingTo?.eventID == reply { compose.replyingTo = nil }
                    onSendWillScroll()
                    return true
                }
            )
            .sheet(isPresented: Binding(
                get: { compose.isShowingLocationComposer },
                set: { compose.isShowingLocationComposer = $0 }
            )) {
                LocationComposerSheet { geoURI, description in
                    guard let sender = viewModel as? any LocationSending else { throw RoomToolError.unavailable }
                    try await sender.sendLocation(geoURI: geoURI, description: description)
                    onSendWillScroll()
                }
            }
            .background {
                // On a view of its own: one view presents one sheet.
                Color.clear.sheet(isPresented: Binding(
                    get: { compose.isShowingStickers },
                    set: { compose.isShowingStickers = $0 }
                )) {
                    StickerPicker(roomId: roomId) { sticker in
                        guard let sender = viewModel as? any StickerSending else { throw RoomToolError.unavailable }
                        try await sender.send(sticker)
                        onSendWillScroll()
                    }
                }
            }
            .padding(.horizontal, UIArea.message.gap(16))
            .padding(.top, TimelineMetrics.composeBarSpacing)
            .padding(.bottom, UIArea.message.gap(8))
        }
    }

    // MARK: - Room Upgraded Banner

    private var roomUpgradedBanner: some View {
        HStack(spacing: UIArea.message.gap(12)) {
            Label("This room has been upgraded.", systemImage: "arrow.up.circle.fill")
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                guard let successorRoomId, !isJoiningSuccessor else { return }
                isJoiningSuccessor = true
                Task {
                    defer { isJoiningSuccessor = false }
                    do {
                        try await matrixService.joinRoom(idOrAlias: successorRoomId)
                        // Wait briefly for the room list to sync so the
                        // successor appears in the sidebar before we navigate.
                        try? await Task.sleep(for: .milliseconds(500))
                        onRoomTap?(.roomId(id: successorRoomId, via: []))
                    } catch {
                        errorReporter.report(.roomJoinFailed(error.readableDescription))
                    }
                }
            } label: {
                HStack(spacing: UIArea.message.gap(6)) {
                    if isJoiningSuccessor {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("Continue the conversation")
                }
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .disabled(isJoiningSuccessor)
        }
        .padding(.leading, UIArea.message.gap(18))
        .padding(.trailing, UIArea.message.gap(10))
        .padding(.vertical, UIArea.message.gap(10))
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.scaled(24)))
        .padding(.horizontal, UIArea.message.gap(16))
        .padding(.bottom, UIArea.message.gap(8))
    }
}

private struct MentionSupportCheck: View {
    let roomID: String
    @Environment(\.matrixService) private var service
    @State private var checking = false
    @State private var result: String?

    private func label(_ level: RoomMentionSupport.Level?) -> String {
        switch level {
        case .supported: String(localized: "Supported")
        case .partial: String(localized: "Partial")
        case .rejected: String(localized: "Message may be rejected")
        case .unsupported, .dropped: String(localized: "Unsupported")
        case nil: String(localized: "Unknown")
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "at.badge.exclamationmark")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(result ?? String(localized: "Mentions may not notify people on a bridged network."))
                    .foregroundStyle(.secondary)
                Button(checking ? "Checking…" : "Check Bridge Mention Support") { checking = true }
                    .fontWeight(.semibold)
                    .disabled(checking)
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.thinMaterial, in: .rect(cornerRadius: 12))
        .padding(.horizontal, 8)
        .task(id: checking) {
            guard checking else { return }
            defer { checking = false }
            result = nil
            guard let matrix = service as? MatrixService, case let .loggedIn(owner) = service.authState else { return }
            do {
                let info = try await matrix.bridgeMentionSupport(roomID: roomID, owner: owner)
                guard !Task.isCancelled, case .loggedIn(owner) = service.authState else { return }
                result = info.map { String(localized: "User links: \(label($0.userLink)) · @room: \(label($0.everyone))") }
                    ?? String(localized: "No verified bridge declaration for this room.")
            } catch {
                result = String(localized: "Could not check this room. Try again.")
            }
        }
    }
}
