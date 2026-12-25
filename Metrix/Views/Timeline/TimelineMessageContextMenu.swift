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
import SwiftUI

/// Ordered contextual-menu sections for a timeline bubble (SwiftUI + NSTextView).
enum TimelineMessageContextMenuEntry: Equatable {
    case reply
    case replyInThread
    case forward
    case selectText
    case copyMessage
    case copyLink
    case saveMedia
    case addReaction
    case togglePin
    case viewSource
    case edit
    case separatorBeforeReport
    case report
    case separatorBeforeDelete
    case delete
}

enum TimelineMessageContextMenu {
    /// Entries shown for a normal (non-system) timeline message row.
    ///
    /// - Parameters:
    ///   - message: The timeline message to build context menu entries for.
    ///   - permissions: The current user's room-level permissions. When `nil`
    ///     (e.g. in previews), actions default to standard user capabilities.
    static func entries(
        for message: TimelineMessage,
        permissions: RoomPermissions? = nil,
        inThread: Bool = false
    ) -> [TimelineMessageContextMenuEntry] {
        let canSend = permissions?.canSendMessages ?? true

        var result: [TimelineMessageContextMenuEntry] = []
        if message.kind != .redacted, !message.body.isEmpty {
            result.append(.copyMessage)
        }
        if message.kind != .redacted, !message.isSystemEvent, !message.body.isEmpty {
            result.insert(.selectText, at: 0)
        }
        // A local echo has no address yet.
        if message.kind != .redacted, message.eventID.hasPrefix("$") {
            result.append(.copyLink)
        }
        if message.mediaInfo != nil {
            result.append(.saveMedia)
        }
        if message.isLive { return result }
        // Only what the SDK can re-send as a message: text and media, not a
        // poll or a deleted message; and only once the server has it.
        if message.isForwardable {
            result.append(.forward)
        }
        if canSend {
            result.insert(.reply, at: 0)
            // A thread grows from a sent message; a reply in one is already
            // in its thread, and a local echo has no ID to root one on.
            if inThread == false, message.eventID.hasPrefix("$") {
                result.insert(.replyInThread, at: 1)
            }
            result.append(.addReaction)
        }
        if (permissions?.canPin ?? false) && message.eventID.hasPrefix("$") {
            result.append(.togglePin)
        }
        if message.isOutgoing && message.kind == .text && canSend {
            result.append(.edit)
        }
        #if os(macOS)
        if message.eventID.hasPrefix("$") {
            result.append(.viewSource)
        }
        #endif
        // Reporting your own message is meaningless, and a redacted one has
        // nothing left to report. Everything else is reportable — App Store
        // guideline 1.2 requires a reporting path for user-generated content,
        // and a client that federates with arbitrary servers needs one anyway.
        if !message.isOutgoing && message.kind != .redacted && message.eventID.hasPrefix("$") {
            result.append(.separatorBeforeReport)
            result.append(.report)
        }
        if (message.isOutgoing || (permissions?.canRedactOther ?? false))
            && message.kind != .redacted {
            result.append(.separatorBeforeDelete)
            result.append(.delete)
        }
        let priority = UserDefaults.standard.string(forKey: MessageMenuPriority.key)
            .flatMap(MessageMenuPriority.init(rawValue:)) ?? .standard
        return priority.ordered(result)
    }
}

/// Actions that timeline rows request via ``TimelineRowView/onContextAction``.
enum TimelineRowContextAction {
    case reply(TimelineMessage)
    case replyInThread(TimelineMessage)
    case forward(TimelineMessage)
    case selectText(String)
    case copy(String)
    case copyLink(String)
    case viewSource(String)
    case saveMedia(TimelineMessage)
    case togglePin(String)
    case edit(TimelineMessage)
    case report(TimelineMessage)
    case delete(TimelineMessage)
}

/// Capture the body once so incoming edits or scrolling cannot move the selection.
struct MessageSelection: Identifiable {
    let id = UUID()
    let text: String

    static func substring(_ text: String, range: NSRange) -> String? {
        // UIKit and AppKit report UTF-16 offsets. Never split a composed
        // character, including a skin tone or a joined emoji sequence.
        guard range.length > 0, range.location != NSNotFound,
              NSMaxRange(range) <= (text as NSString).length else { return nil }
        // A selection that ends inside a character takes the whole character.
        let range = (text as NSString).rangeOfComposedCharacterSequences(for: range)
        guard let bounds = Range(range, in: text),
              bounds.lowerBound.samePosition(in: text) != nil,
              bounds.upperBound.samePosition(in: text) != nil,
              NSRange(bounds, in: text) == range else { return nil }
        return String(text[bounds])
    }
}

struct MessageSelectionSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    @State private var selectedRange = NSRange()

    var body: some View {
        #if os(macOS)
        SheetStack(
            title: "Select Text",
            action: SheetAction(title: "Copy", isDisabled: selectedRange.length == 0, perform: copy)
        ) {
            SelectableMessageText(text: text, selection: $selectedRange)
                .padding(UIArea.message.gap(8))
                .background(.fill.quaternary, in: .rect(cornerRadius: Radius.large, style: .continuous))
                .padding(.horizontal, UIArea.message.gap(20))
                .padding(.top, UIArea.message.gap(8))
        }
        .sheetFrame(width: 500, height: 380)
        #else
        NavigationStack {
            SelectableMessageText(text: text, selection: $selectedRange)
                .padding(.horizontal, UIArea.message.gap(16))
                .padding(.vertical, UIArea.message.gap(8))
                .navigationTitle("Select Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                    }
                    ToolbarItem(placement: .bottomBar) {
                        Button("Copy", systemImage: "doc.on.doc", action: copy)
                            .labelStyle(.titleAndIcon)
                            .accessibilityIdentifier("selection.copy")
                            .disabled(selectedRange.length == 0)
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private func copy() {
        guard let value = MessageSelection.substring(text, range: selectedRange) else { return }
        PlatformActions.copy(value)
        dismiss()
    }
}

#if os(iOS)
private struct SelectableMessageText: UIViewRepresentable {
    let text: String
    @Binding var selection: NSRange

    final class Coordinator: NSObject, UITextViewDelegate {
        let selection: Binding<NSRange>
        init(_ selection: Binding<NSRange>) { self.selection = selection }
        func textViewDidChangeSelection(_ textView: UITextView) {
            selection.wrappedValue = textView.selectedRange
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($selection) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.isEditable = false
        view.isSelectable = true
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.text = text
        view.accessibilityIdentifier = "selection.text"
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}
}
#else
private struct SelectableMessageText: NSViewRepresentable {
    let text: String
    @Binding var selection: NSRange

    final class Coordinator: NSObject, NSTextViewDelegate {
        let selection: Binding<NSRange>
        init(_ selection: Binding<NSRange>) { self.selection = selection }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            selection.wrappedValue = view.selectedRange()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($selection) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.font = MessageTextScale.baseFont
            view.string = text
            view.setAccessibilityIdentifier("selection.text")
            view.delegate = context.coordinator
        }
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}
}
#endif
