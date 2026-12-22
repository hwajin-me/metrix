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
    var isThread = false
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
    private var scheduledPill: some View {
        let items = ScheduledMessages.shared.items.filter { item in
            guard case let .loggedIn(userId: account) = matrixService.authState else { return false }
            return item.accountUserId == account
        }.sorted { $0.sendAt < $1.sendAt }
        return Group {
            if !items.isEmpty {
                Button { showScheduled = true } label: {
                    Label("Scheduled on this device · \(items.count)", systemImage: "clock").font(.caption).padding(8)
                }
                .sheet(isPresented: $showScheduled) {
                    NavigationStack { List {
                    ForEach(items) { item in
                        Menu {
                            Text(String(item.text.prefix(60)))
                            if item.queuedAt != nil || item.deliveryUncertain == true { Text("It may have been sent. Check the conversation.") }
                            else if let reason = item.failureReason { Text(reason) }
                            else if (item.attempts ?? 0) >= 5 { Text(item.failureReason ?? "Delivery failed") }
                            Button(item.queuedAt != nil || item.deliveryUncertain == true ? "Send Again" : (item.attempts ?? 0) >= 5 ? "Retry" : "Send Now") {
                                guard let service = matrixService as? MatrixService else { return }
                                Task {
                                    do {
                                        try ScheduledMessages.shared.prepareSendAgain(item.id)
                                        await ScheduledMessages.shared.sendDue(service: service, only: item.id)
                                    } catch { scheduleError = error.localizedDescription }
                                }
                            }
                            .disabled(item.nonRetryable == true)
                            Button("Delete", role: .destructive) {
                                do { try ScheduledMessages.shared.cancel(item.id) } catch { scheduleError = error.localizedDescription }
                            }
                        } label: { Text(item.sendAt.formatted(date: .abbreviated, time: .shortened)) }
                    }
                    }.navigationTitle("Scheduled on this device")
                        .toolbar { Button("Done") { showScheduled = false } }
                    }
                }
                .glassEffect(in: .capsule)
                .accessibilityHint("Manage scheduled messages for this account")
            }
        }.alert("Scheduled Messages", isPresented: Binding(get: { scheduleError != nil }, set: { if !$0 { scheduleError = nil } })) {
            Button("OK") { scheduleError = nil }
        } message: { Text(scheduleError ?? "") }
    }
    @State private var scheduleError: String?
    #endif

    // MARK: - Compose Bar

    private var composeBarSection: some View {
        VStack(spacing: 0) {
            if errorReporter.needsSignIn { SessionExpiredNotice() } else { OfflineBanner() }
            #if os(iOS)
            scheduledPill
            #endif
            ComposeBar(
                compose: compose,
                onSend: {
                    compose.send(
                        using: viewModel,
                        matrixService: matrixService,
                        roomId: roomId,
                        keepsRoomDraft: !isThread
                    ) {
                        onSendWillScroll()
                    }
                },
                onSchedule: isThread ? nil : { date in
                    guard case let .loggedIn(userId: account) = matrixService.authState else { throw CocoaError(.userCancelled) }
                    let item = ScheduledMessage(accountUserId: account, roomId: roomId,
                        text: compose.markdownWithMentions().trimmingCharacters(in: .whitespacesAndNewlines),
                        inReplyTo: compose.replyingTo?.eventID, sendAt: date,
                        mentionedUserIds: Array(Set(compose.mentions.map(\.userId))))
                    try ScheduledMessages.shared.add(item)
                    compose.text = ""
                    compose.mentions = []
                    compose.replyingTo = nil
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
                    guard await viewModel.sendVoiceMessage(
                        url: recording.url,
                        duration: recording.duration,
                        waveform: recording.waveform,
                        mimeType: recording.mimeType,
                        inReplyTo: compose.replyingTo?.eventID
                    ) else { return false }
                    compose.replyingTo = nil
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
            .padding(.horizontal, 16)
            .padding(.top, TimelineMetrics.composeBarSpacing)
            .padding(.bottom, 8)
        }
    }

    // MARK: - Room Upgraded Banner

    private var roomUpgradedBanner: some View {
        HStack(spacing: 12) {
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
                HStack(spacing: 6) {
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
        .padding(.leading, 18)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}
