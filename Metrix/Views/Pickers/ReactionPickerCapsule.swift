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

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftUI

/// A horizontally scrollable capsule of recently used emoji for quick reactions.
///
/// Displays emoji from ``RecentEmojiStore`` with a trailing button to open the
/// system Character Palette for the full emoji catalog. A glass
/// capsule intended to float above a message bubble inside ``ReactionPickerOverlay``.
struct ReactionPickerCapsule: View {
    var availableWidth: CGFloat = 360

    /// Called with the selected emoji string when the user taps an emoji.
    let onSelect: (String) -> Void

    @Environment(\.recentEmojiStore) private var recentEmojiStore
    @State private var openCharacterPalette = false


    private var choices: [String] {
        let expanded = recentEmojiStore.expandedEmoji
        #if os(iOS)
        let count = MenuAppearance.reactions()
        return Array(expanded.dropFirst(count)) + expanded.prefix(count)
        #else
        return expanded
        #endif
    }

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal) {
                LazyHGrid(rows: Array(repeating: GridItem(.fixed(reactionTarget), spacing: 0), count: 3), spacing: 0) {
                    // swiftlint:disable:next identifier_name
                    ForEach(choices, id: \.self) { e in
                        EmojiCell(emoji: e) { onSelect(e) }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .frame(width: max(reactionTarget, min(6 * reactionTarget,
                availableWidth - reactionTarget - 2 * UIArea.reactions.gap(4) - 16)), height: reactionTarget * 3)

            Button {
                openCharacterPalette = true
            } label: {
                Image(systemName: "face.smiling")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: reactionTarget, height: reactionTarget)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More Emoji")
        }
        .padding(.horizontal, UIArea.reactions.gap(4))
        .padding(.vertical, UIArea.reactions.gap(4))
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .fixedSize(horizontal: true, vertical: true)
        .background {
            EmojiCaptureField(activate: $openCharacterPalette) { text in
                onSelect(text)
            }
            .frame(width: 1, height: 1)
            .opacity(0.01)
        }
    }
}

#if os(macOS)
// MARK: - Character Palette Capture

private struct EmojiCaptureField: NSViewRepresentable {
    @Binding var activate: Bool
    var onInput: (String) -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.isEditable = true
        field.stringValue = ""
        field.focusRingType = .none
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.onInput = onInput
        if activate {
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
                NSApp.orderFrontCharacterPalette(nil)
                activate = false
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onInput: onInput)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var onInput: (String) -> Void

        init(onInput: @escaping (String) -> Void) {
            self.onInput = onInput
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                onInput(text)
                field.stringValue = ""
            }
        }
    }
}
#endif

/// The room each emoji takes: a finger's on iOS, a pointer's on the Mac.
#if os(iOS)
private let reactionTarget: CGFloat = 44
#else
private let reactionTarget: CGFloat = 32
#endif

private struct EmojiCell: View {
    let emoji: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(emoji)
                .font(.title2)
                .frame(width: reactionTarget, height: reactionTarget)
                .background(
                    Circle()
                        .fill(isHovering ? Color.primary.opacity(0.1) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

#Preview {
    ReactionPickerCapsule { emoji in
        print("Selected: \(emoji)")
    }
    .padding()
}
