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

#if os(iOS)
import PhotosUI
import UIKit
#endif
import RelayInterface
import SwiftUI
import UniformTypeIdentifiers

/// The message composition bar at the bottom of the timeline.
///
/// ``ComposeBar`` presents the text field with inline mention pills,
/// attachment staging, reply/edit banners, and action buttons (attach, emoji).
/// All compose state lives in a ``ComposeViewModel`` passed via `@Bindable`.
struct ComposeBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var compose: ComposeViewModel

    /// Called when the user submits a message.
    var onSend: () -> Void
    var onSchedule: ((Date) throws -> Void)? = nil

    /// Called when the user stages files (from file picker, drag, or paste).
    var onAttach: ([URL]) -> Void

    /// Starts a poll: question, answers, how many one may pick, whether
    /// results show while it runs.
    var onCreatePoll: (String, [String], Int, Bool) async -> Bool = { _, _, _, _ in false }

    /// Called when the user finishes recording a voice message.
    var onSendVoice: (VoiceRecorder.Recording) async -> Bool

    @Environment(\.errorReporter) private var errorReporter
    #if os(macOS)
    @State private var pasteHandler = PasteHandler()
    #endif
    @State private var mentionSuggestionsHeight: CGFloat = 0
    @State private var recorder = VoiceRecorder()
    /// A recording that could not be sent, kept to send again.
    @State private var unsentVoice: VoiceRecorder.Recording?
    @State private var isSendingVoice = false
    /// Says whether this bar is still there when a send comes back.
    @State private var voiceOwner = VoiceOwner()
    #if os(iOS)
    @State private var photoSelection: [PhotosPickerItem] = []
    #endif

    @AppStorage(ConversationGround.BarShadow.key)
    private var barShadowOpacity = ConversationGround.BarShadow.standard

    var body: some View {
        GlassEffectContainer {
            // Closer than this, the glass of the two runs together.
            HStack(alignment: .bottom, spacing: max(6, UIArea.compose.gap(8))) {
                if let unsentVoice {
                    unsentVoiceStrip(unsentVoice)
                } else if recorder.isEncoding {
                    encodingStrip
                } else if recorder.isRecording {
                    recordingStrip
                } else {
                    #if os(iOS)
                    ComposeAttachButton(compose: compose, onVoice: startVoice)
                    composeContent
                    #else
                    composeContent
                    actionButtons
                    #endif
                }
            }
        }
        // On the container rather than its parts, so the field and the buttons
        // cast one shadow and each glass shape keeps its own outline.
        .shadow(
            color: .black.opacity(barShadowOpacity),
            radius: ConversationGround.BarShadow.radius,
            y: ConversationGround.BarShadow.yOffset
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: recorder.isRecording)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: recorder.isEncoding)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: compose.mentionQuery != nil)
        .animation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.15), value: compose.replyingTo != nil)
        .animation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.15), value: compose.editingMessage != nil)
        // A recording is a plaintext file: not left behind with the room.
        .onAppear { voiceOwner.isGone = false }
        .onDisappear {
            voiceOwner.isGone = true
            recorder.cancel()
            if let unsentVoice, !isSendingVoice { try? FileManager.default.removeItem(at: unsentVoice.url) }
            if !isSendingVoice { unsentVoice = nil }
        }
        .sheet(isPresented: $compose.isShowingPollComposer) {
            PollComposerSheet { question, answers, maxSelections, isDisclosed in
                await onCreatePoll(question, answers, maxSelections, isDisclosed)
            }
        }
        .fileImporter(
            isPresented: $compose.isShowingFilePicker,
            allowedContentTypes: ComposeViewModel.supportedTypes,
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result, !urls.isEmpty {
                onAttach(urls)
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $compose.isShowingCamera) {
            ComposeCamera { result in
                compose.isShowingCamera = false
                switch result {
                case .success(let url): if let url { onAttach([url]) }
                case .failure(let error):
                    errorReporter.report(.fileCopyFailed(filename: "Camera", reason: error.localizedDescription))
                }
            }.ignoresSafeArea()
        }
        .photosPicker(
            isPresented: $compose.isShowingPhotoPicker,
            selection: $photoSelection,
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: photoSelection) { _, items in
            guard !items.isEmpty else { return }
            photoSelection = []
            Task {
                var urls: [URL] = []
                for item in items {
                    if let media = try? await item.loadTransferable(type: PickedMedia.self) {
                        urls.append(media.url)
                    }
                }
                if !urls.isEmpty { onAttach(urls) }
                let missing = items.count - urls.count
                if missing > 0 {
                    errorReporter.report(.fileCopyFailed(filename: "Photo Library",
                        reason: "Could not import \(missing) of \(items.count) items. Select the missing items again."))
                }
            }
        }
        #endif
        .onDrop(
            of: ComposeViewModel.dropTypes,
            isTargeted: Binding(
                get: { compose.isDropTargeted },
                set: { targeted in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                        compose.isDropTargeted = targeted
                    }
                }
            )
        ) { providers in
            guard !providers.isEmpty else { return false }
            compose.handleDropProviders(providers, errorReporter: errorReporter)
            return true
        }
        #if os(macOS)
        .onChange(of: ObjectIdentifier(compose), initial: true) {
            // The room draft can replace a temporary composer after appearance.
            pasteHandler.stopMonitoring()
            let current = compose
            pasteHandler.startMonitoring { [weak current] in current?.inputView }
        }
        .onDisappear { pasteHandler.stopMonitoring() }
        .onChange(of: pasteHandler.pastedURLs) { _, urls in
            guard let urls else { return }
            pasteHandler.pastedURLs = nil
            onAttach(urls)
        }
        #endif
        .onChange(of: compose.mentionQuery) {
            compose.mentionSelectedIndex = 0
        }
    }

    // MARK: - Compose Content

    private var composeContent: some View {
        ComposeBarContent(
            compose: compose,
            mentionSuggestionsHeight: $mentionSuggestionsHeight,
            onAttach: onAttach,
            onSend: onSend
        ) {
            #if os(iOS)
            // In the field, as in Messages.
            actionButtons
            #endif
        }
    }

    // MARK: - Action Buttons

    private var actionButtons: some View {
        ComposeBarActions(compose: compose, onSchedule: onSchedule, onSend: onSend, onStartRecording: startVoice)
    }

    private func startVoice() {
        if !recorder.start() {
            errorReporter.report(
                .attachmentSendFailed(
                    filename: "voice message",
                    reason: "Could not start recording. Check microphone access in System Settings."
                )
            )
        }
    }

    // MARK: - Recording

    /// Shown between pressing send and the message appearing in the timeline.
    ///
    /// Encoding a minute of speech takes a moment, and without this the app
    /// simply looked stalled. Reuses the audio bubble's shape so it reads as the
    /// message being prepared, with the waveform filling left to right against
    /// real encoder progress rather than an indeterminate spinner.
    /// Sends a recording; one that fails stays in the bar.
    private func sendVoice(_ recording: VoiceRecorder.Recording) async {
        isSendingVoice = true
        defer { isSendingVoice = false }
        let owner = voiceOwner
        let sent = await onSendVoice(recording)
        if !sent, owner.isGone {
            // Nobody is left to send it again: a plaintext file, not kept.
            try? FileManager.default.removeItem(at: recording.url)
            return
        }
        unsentVoice = sent ? nil : recording
    }

    /// Stands in the bar for a recording that was not sent.
    private func unsentVoiceStrip(_ recording: VoiceRecorder.Recording) -> some View {
        HStack(spacing: UIArea.compose.gap(10)) {
            Button("Discard Recording", systemImage: "trash") {
                try? FileManager.default.removeItem(at: recording.url)
                unsentVoice = nil
            }
            .labelStyle(VoiceIconLabelStyle())
            .buttonStyle(.plain)
            .foregroundStyle(.red)
            .help("Discard recording")
            .accessibilityLabel("Discard Recording")
            .disabled(isSendingVoice)

            Label("Voice message not sent", systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(recording.duration.formattedDuration)
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)

            if isSendingVoice {
                ProgressView().controlSize(.small)
            } else {
                Button("Send Again", systemImage: "arrow.clockwise.circle.fill") {
                    Task { await sendVoice(recording) }
                }
                .labelStyle(VoiceIconLabelStyle())
                .font(.system(size: UIArea.compose.size(26)))
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .help("Send again")
                .accessibilityLabel("Send Again")
            }
        }
        .padding(.horizontal, VoiceStrip.inset)
        .padding(.vertical, VoiceStrip.verticalInset)
        .glassEffect(in: .rect(cornerRadius: Radius.large, style: .continuous))
    }

    private var encodingStrip: some View {
        HStack(spacing: UIArea.compose.gap(10)) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.15))
                    .frame(width: UIArea.compose.size(40), height: UIArea.compose.size(40))
                ProgressView()
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: UIArea.compose.gap(4)) {
                Text("Encoding…")
                    .font(.callout)
                    .fontWeight(.medium)

                WaveformView(
                    amplitudes: recorder.levels,
                    progress: recorder.encodingProgress,
                    usesWhiteText: false,
                    onSeek: { _ in }
                )
                .frame(height: UIArea.compose.size(22))
            }

            Spacer(minLength: 0)

            Text(recorder.duration.formattedDuration)
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, UIArea.compose.gap(12))
        .padding(.vertical, UIArea.compose.gap(8))
        .glassEffect(in: .rect(cornerRadius: Radius.large, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Encoding voice message")
        .accessibilityValue("\(Int(recorder.encodingProgress.isFinite ? recorder.encodingProgress * 100 : 0)) percent")
    }

    /// Replaces the whole compose row while a voice message is being recorded.
    ///
    /// Takes over rather than sitting alongside the text field: the two actions
    /// are mutually exclusive, and a live waveform needs the width.
    private var recordingStrip: some View {
        let level = CGFloat(recorder.levels.last ?? 0) / CGFloat(WaveformExtractor.maximumAmplitude)
        return HStack(spacing: UIArea.compose.gap(10)) {
            Button {
                recorder.cancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: UIArea.compose.size(14), weight: .medium))
                    .frame(width: UIArea.compose.size(32), height: UIArea.compose.size(32))
                    .voiceTouchTarget()
            }
            .buttonStyle(.plain)
            .help("Discard recording")
            .accessibilityLabel("Discard Recording")
            .disabled(isSendingVoice)

            // All bars accent-coloured: during capture there is no played and
            // unplayed portion, only what has been heard so far.
            WaveformView(
                amplitudes: recorder.levels.suffix(60).map { $0 },
                progress: 1,
                usesWhiteText: false,
                onSeek: { _ in }
            )
            .frame(height: UIArea.compose.size(24))
            .frame(maxWidth: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            Text(recorder.duration.formattedDuration)
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)

            Button {
                Task {
                    if let recording = await recorder.finish() {
                        await sendVoice(recording)
                    }
                }
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: UIArea.compose.size(26)))
                    .foregroundStyle(Color.accentColor)
                    .scaleEffect(reduceMotion ? 1 : 1 + 0.28 * level)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: level)
                    .voiceTouchTarget()
            }
            .buttonStyle(.plain)
            .help("Send voice message")
            .accessibilityLabel("Send Voice Message")
        }
        .padding(.horizontal, VoiceStrip.inset)
        .padding(.vertical, VoiceStrip.verticalInset)
        .glassEffect(in: .rect(cornerRadius: Radius.large, style: .continuous))
    }
}

/// Margins of the voice strips: smaller on iOS, where the buttons bring
/// their own room for a finger, so the strips stay as tall as they were.
private enum VoiceStrip {
    #if os(iOS)
    static let inset: CGFloat = 6
    static let verticalInset: CGFloat = 2
    #else
    static let inset: CGFloat = 12
    static let verticalInset: CGFloat = 8
    #endif
}

private extension View {
    func voiceTouchTarget() -> some View {
        #if os(iOS)
        frame(minWidth: 44, minHeight: 44).contentShape(Circle())
        #else
        contentShape(Circle())
        #endif
    }
}

private struct VoiceIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.icon.voiceTouchTarget()
    }
}

/// The main content area of the compose bar (text field, banners, attachments, mention suggestions).
private struct ComposeBarContent<Accessory: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var compose: ComposeViewModel
    @Binding var mentionSuggestionsHeight: CGFloat
    var onAttach: ([URL]) -> Void
    @State private var textViewHeight: CGFloat = MessageTextScale.baseFontSize * 1.2 + 20
    @AppStorage(ConversationGround.FieldDepth.key)
    private var fieldGroundDepth = ConversationGround.FieldDepth.standard
    private var fieldRadius: CGFloat {
        let radius = AppearanceLayout.shared[.fieldRadius]
        return Radius.scaled(compose.attachments.isEmpty ? radius : min(radius, 16))
    }
    var onSend: () -> Void
    /// What stands in the field's trailing end.
    @ViewBuilder var accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if compose.text == "/notifyroom" || compose.text.hasPrefix("/notifyroom ") {
                Label("Notifies this room only, if permitted.", systemImage: "at")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, UIArea.compose.gap(10))
                    .padding(.vertical, UIArea.compose.gap(4))
                    .accessibilityHint("Other rooms in the Space are not included")
            }
            if !compose.attachments.isEmpty {
                AttachmentStagingView(compose: compose)
            }

            if let replyMessage = compose.replyingTo {
                ReplyEditBanner(
                    label: "Replying to \(replyMessage.senderDisplayName ?? replyMessage.senderID)",
                    systemImage: "arrowshape.turn.up.left",
                    excerpt: String(replyMessage.body.prefix(160))
                ) {
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.15)) {
                        compose.cancelReply()
                    }
                }
            }

            if compose.editingMessage != nil {
                ReplyEditBanner(
                    label: "Editing Message",
                    systemImage: "pencil"
                ) {
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.15)) {
                        compose.cancelEdit()
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 0) {
                ComposeTextView(
                    text: Binding(get: { compose.text }, set: { compose.userEditedText($0) }),
                    mentions: $compose.mentions,
                    mentionQuery: $compose.mentionQuery,
                    insertMentionHandler: $compose.insertMentionHandler,
                    insertTextHandler: $compose.insertTextHandler,
                    focusHandler: $compose.focusHandler,
                    onSubmit: {
                        if compose.hasContent {
                            onSend()
                        }
                    },
                    onCancel: compose.editingMessage != nil || compose.replyingTo != nil ? {
                        withAnimation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.15)) {
                            if compose.editingMessage != nil {
                                compose.cancelEdit()
                            } else {
                                compose.cancelReply()
                            }
                        }
                    } : nil,
                    onEditLast: {
                        compose.attachments.isEmpty && compose.editingMessage == nil && compose.editLastHandler?() == true
                    },
                    onHeightChange: { textViewHeight = $0 },
                    onMentionNavigateUp: {
                        compose.mentionSelectedIndex = max(
                            0, compose.mentionSelectedIndex - 1
                        )
                    },
                    onMentionNavigateDown: {
                        compose.mentionSelectedIndex = max(0, min(
                            compose.filteredMentionMembers.count - 1, compose.mentionSelectedIndex + 1
                        ))
                    },
                    onMentionConfirm: {
                        return compose.confirmSelectedMention()
                    }
                )
                #if os(macOS)
                .onInputReady { [weak compose] in compose?.inputView = $0 }
                #endif
                .onMediaPaste(onAttach)
                .frame(height: textViewHeight)
                #if os(iOS)
                // One line is a little lower than the button beside it, and
                // stands level with it.
                .padding(.bottom, max(0, (UIArea.compose.size(44) - textViewHeight) / 2))
                #endif
                // Starting a reply or an edit means typing next.
                .onChange(of: compose.replyingTo?.eventID) { _, eventID in
                    if eventID != nil { compose.focusHandler?() }
                }
                .onChange(of: compose.editingMessage?.eventID) { _, eventID in
                    if eventID != nil { compose.focusHandler?() }
                }
                accessory
            }
            // Snapping between line counts reads as a glitch. A spring with no
            // bounce settles quickly without drawing attention to itself —
            // Signal animates the same transition with the same shape.
            .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 1), value: textViewHeight)
        }
        // Tints the field on top of the glass rather than replacing it: at zero
        // the material shows through untouched, and above zero the fill takes
        // over progressively. The shape follows the same corner radius so the
        // tint never escapes the field's outline.
        .background {
            if fieldGroundDepth > 0 {
                ConversationGround(depth: fieldGroundDepth)
                    .clipShape(
                        RoundedRectangle(
                            cornerRadius: fieldRadius,
                            style: .continuous
                        )
                    )
            }
        }
        .glassEffect(
            in: .rect(cornerRadius: fieldRadius)
        )
        // A hairline so the field reads as somewhere to type. The glass
        // material alone gives no edge, and against a light conversation it
        // was indistinguishable from the bar around it.
        #if os(macOS)
        .overlay(
            RoundedRectangle(
                cornerRadius: fieldRadius,
                style: .continuous
            )
            .strokeBorder(.separator, lineWidth: 1)
        )
        #endif
        .overlay(
            RoundedRectangle(
                cornerRadius: fieldRadius + 2,
                style: .continuous
            )
            .strokeBorder(Color.accentColor, lineWidth: 2)
            .padding(-4)
            .opacity(compose.isDropTargeted ? 1 : 0)
        )
        .overlay(alignment: .topLeading) {
            if compose.mentionQuery != nil {
                MentionSuggestionView(compose: compose) { member in
                    compose.selectMention(member)
                }
                .padding(.horizontal, UIArea.compose.gap(4))
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    mentionSuggestionsHeight = height
                }
                .offset(y: -(mentionSuggestionsHeight + 4))
            }
        }
    }
}

/// The buttons on the right side of the compose bar: on the Mac attach,
/// record and emoji; on iOS the microphone or native send menu.
private struct ComposeBarActions: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var compose: ComposeViewModel

    /// Sends the draft. The Mac sends on Return; a touch keyboard's Return
    /// breaks the line, so iOS shows a send button instead.
    var onSchedule: ((Date) throws -> Void)? = nil
    var onSend: () -> Void

    /// Called when the user presses the microphone button.
    var onStartRecording: () -> Void

    private var recordButton: some View {
        Button(action: onStartRecording) {
            #if os(iOS)
            Image(systemName: "mic")
                .font(.system(size: UIArea.compose.size(18)))
                .foregroundStyle(.secondary)
                .frame(width: UIArea.compose.size(44), height: UIArea.compose.size(40))
                .contentShape(Rectangle())
            #else
            Image(systemName: "mic.fill")
                .font(.system(size: UIArea.compose.size(15), weight: .regular))
                .frame(width: UIArea.compose.size(36), height: UIArea.compose.size(36))
                .contentShape(Circle())
            #endif
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .glassEffect(.regular.interactive(), in: .circle)
        #endif
        .help("Record a voice message")
        .accessibilityLabel("Record a voice message")
    }

    var body: some View {
        #if os(iOS)
        ComposeSendOptions(compose: compose, onSend: onSend, onVoice: onStartRecording, onSchedule: onSchedule)
        #else
        ComposeAttachButton(compose: compose)
        recordButton
        ComposeEmojiButton(compose: compose)
        #endif
    }
}

/// Opens the menu of what can go into a message: photos, files, a poll.
private struct ComposeAttachButton: View {
    @Bindable var compose: ComposeViewModel
    var onVoice: (() -> Void)? = nil

    @ViewBuilder
    private var attachMenuItems: some View {
        if compose.editingMessage == nil && compose.text.isEmpty {
            Button("Mention Everyone in This Room", systemImage: "at") {
                compose.text = "/notifyroom "
                compose.focusHandler?()
            }
        }
        Button("Attach File…", systemImage: "paperclip") {
            compose.isShowingFilePicker = true
        }
        Button("Create Poll…", systemImage: "chart.bar") {
            compose.isShowingPollComposer = true
        }
        Button("Send Sticker…", systemImage: "face.smiling") {
            compose.isShowingStickers = true
        }
        Button("Send Location…", systemImage: "location") {
            compose.isShowingLocationComposer = true
        }
    }

    private var attachLabel: some View {
        #if os(iOS)
        // As tall as a one-line field beside it.
        Image(systemName: "plus")
            .font(.system(size: UIArea.compose.size(20), weight: .medium))
            .frame(width: UIArea.compose.size(44), height: UIArea.compose.size(44))
            .contentShape(Circle())
        #else
        Image(systemName: "paperclip")
            .font(.system(size: UIArea.compose.size(15), weight: .regular))
            .frame(width: UIArea.compose.size(36), height: UIArea.compose.size(36))
            .contentShape(Circle())
        #endif
    }

    var body: some View {
        Group {
            #if os(iOS)
            // A tap opens the menu: a touch screen has no right click to
            // find it by, and the photo library comes first there.
            Menu {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button("Camera", systemImage: "camera") { compose.isShowingCamera = true }
                }
                Button("Photo Library", systemImage: "photo.on.rectangle") {
                    compose.isShowingPhotoPicker = true
                }
                if let onVoice { Button("Voice Message", systemImage: "waveform", action: onVoice) }
                attachMenuItems
            } label: {
                attachLabel
            }
            #else
            // A click attaches a file, as before; the menu holds what else
            // can go into a message.
            Menu {
                attachMenuItems
            } label: {
                attachLabel
            } primaryAction: {
                compose.isShowingFilePicker = true
            }
            #endif
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Attach")
        .help("Attach a file; hold for a poll")
        .glassEffect(.regular.interactive(), in: .circle)
    }
}

/// Opens the emoji picker, which inserts at the caret. On iOS the keyboard
/// has its own.
private struct ComposeEmojiButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var compose: ComposeViewModel

    @Environment(\.recentEmojiStore) private var recentEmojiStore

    var body: some View {
        Button {
            compose.isShowingEmojiPicker = true
        } label: {
            Image(systemName: "face.smiling")
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                .font(.system(size: UIArea.compose.size(15), weight: .regular))
                .frame(width: UIArea.compose.size(36), height: UIArea.compose.size(36))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .help("Emoji")
            .accessibilityLabel("Emoji")
        // Anchored to the button rather than calling orderFrontCharacterPalette
        // directly: the system palette places itself near the insertion point,
        // which puts it beside the text field instead of above the button that
        // opened it, and there is no public API to move it. The capsule's own
        // trailing button still reaches the full system catalogue.
        .popover(isPresented: $compose.isShowingEmojiPicker, arrowEdge: .top) {
            ReactionPickerCapsule { emoji in
                // Insert at the caret rather than appending: the text view keeps
                // its selection while the popover is up, so a mid-sentence caret
                // still gets the emoji in the right place.
                compose.insertTextHandler?(emoji)
                recentEmojiStore.recordUsage(emoji)
                compose.isShowingEmojiPicker = false
            }
            .padding(UIArea.compose.gap(6))
        }
    }
}

// MARK: - Previews

private let previewMembers: [RoomMemberDetails] = [
    RoomMemberDetails(
        userId: "@alice:matrix.org", displayName: "Alice Smith", role: .administrator
    ),
    RoomMemberDetails(
        userId: "@bob:matrix.org", displayName: "Bob Chen", role: .moderator
    ),
    RoomMemberDetails(userId: "@charlie:matrix.org", displayName: "Charlie Davis"),
    RoomMemberDetails(userId: "@diana:matrix.org", displayName: "Diana Evans"),
]

#Preview("Empty") {
    ComposeBar(
        compose: {
            let vm = ComposeViewModel()
            vm.members = previewMembers
            return vm
        }(),
        onSend: {},
        onAttach: { _ in },
        onSendVoice: { _ in true },
    )
    .frame(width: 400)
    .environment(\.matrixService, PreviewMatrixService())
}

#Preview("With Text") {
    ComposeBar(
        compose: {
            let vm = ComposeViewModel()
            vm.text = "Hello, world!"
            vm.members = previewMembers
            return vm
        }(),
        onSend: {},
        onAttach: { _ in },
        onSendVoice: { _ in true },
    )
    .frame(width: 400)
    .environment(\.matrixService, PreviewMatrixService())
}

#Preview("With Attachments") {
    ComposeBar(
        compose: {
            let vm = ComposeViewModel()
            vm.text = "Check these out"
            vm.members = previewMembers
            vm.attachments = [
                StagedAttachment(
                    url: URL(fileURLWithPath: "/tmp/photo.jpg"),
                    filename: "photo.jpg",
                    thumbnail: nil
                ),
                StagedAttachment(
                    url: URL(fileURLWithPath: "/tmp/document.pdf"),
                    filename: "document.pdf",
                    thumbnail: nil,
                    caption: "Project brief"
                ),
            ]
            return vm
        }(),
        onSend: {},
        onAttach: { _ in },
        onSendVoice: { _ in true },
    )
    .frame(width: 500)
    .environment(\.matrixService, PreviewMatrixService())
}

#Preview("With Mention Suggestions") {
    VStack {
        Spacer()
        ComposeBar(
            compose: {
                let vm = ComposeViewModel()
                vm.text = "Hey @ali"
                vm.members = previewMembers
                vm.mentionQuery = "ali"
                return vm
            }(),
            onSend: {},
            onAttach: { _ in },
            onSendVoice: { _ in true },
        )
        .frame(width: 400)
    }
    .frame(height: 350)
    .environment(\.matrixService, PreviewMatrixService())
}

/// Outlives the bar's own state for the length of a send.
@MainActor
private final class VoiceOwner {
    var isGone = false
}

#if os(iOS)
private struct ComposeCamera: UIViewControllerRepresentable {
    let finish: (Result<URL?, Error>) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let finish: (Result<URL?, Error>) -> Void
        init(_ finish: @escaping (Result<URL?, Error>) -> Void) { self.finish = finish }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(.success(nil)) }
        func imagePickerController(_ picker: UIImagePickerController,
                  didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            do {
                let base = URL.temporaryDirectory.appending(path: UUID().uuidString + "-Camera")
                if let video = info[.mediaURL] as? URL {
                    let url = base.appendingPathExtension(video.pathExtension)
                    try FileManager.default.copyItem(at: video, to: url)
                    finish(.success(url))
                } else if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.91) {
                    let url = base.appendingPathExtension("jpg")
                    try data.write(to: url, options: .completeFileProtection)
                    finish(.success(url))
                } else { finish(.failure(CocoaError(.fileReadCorruptFile))) }
            } catch { finish(.failure(error)) }
        }
    }
}
#endif
