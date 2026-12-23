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

/// The reactions to a message. On the Mac a row of capsules at the foot of the
/// bubble, each with its emoji and how many sent it; a click adds or takes back
/// one's own. On iPhone and iPad one capsule that opens them as a menu.
struct MessageReactionBadges: View {
    let reactions: [TimelineMessage.ReactionGroup]

    /// Called with the emoji key when the user taps a badge.
    let onToggle: (String) -> Void


    var body: some View {
        #if os(iOS)
        Menu {
            ForEach(reactions) { reaction in
                Button {
                    onToggle(reaction.key)
                } label: {
                    if reaction.highlightedByCurrentUser {
                        Label("\(reaction.key)  \(reaction.count)", systemImage: "checkmark")
                    } else {
                        Text("\(reaction.key)  \(reaction.count)")
                    }
                }
            }
        } label: {
            HStack(spacing: UIArea.reactions.gap(3)) {
                Text(reactions.prefix(2).map(\.key).joined())
                Text(reactions.reduce(0) { $0 + $1.count }, format: .number)
                    .font(.caption2.bold()).monospacedDigit()
                if reactions.contains(where: \.highlightedByCurrentUser) {
                    Image(systemName: "checkmark").font(.caption2.bold())
                }
            }
            .font(.caption)
            .padding(.horizontal, UIArea.reactions.gap(6)).padding(.vertical, UIArea.reactions.gap(3))
            .background(.regularMaterial, in: .capsule)
            .fixedSize()
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
        }
        .accessibilityLabel("Reactions")
        .accessibilityValue(reactions.map {
            $0.highlightedByCurrentUser ? String(localized: "\($0.key) \($0.count), selected") : "\($0.key) \($0.count)"
        }.joined(separator: ", "))
        // Each reaction its own action, so VoiceOver need not open the menu.
        .accessibilityActions {
            ForEach(reactions) { reaction in
                Button(String(localized: "React with \(reaction.key)")) { onToggle(reaction.key) }
            }
        }
        #else
        FlowLayout(spacing: UIArea.reactions.gap(4)) {
            ForEach(reactions) { reaction in
                ReactionChip(reaction: reaction) { onToggle(reaction.key) }
            }
        }
        #endif
    }


}

#if os(macOS)
/// One reaction and its count, tinted when the user is among those who sent it.
private struct ReactionChip: View {
    let reaction: TimelineMessage.ReactionGroup
    let onToggle: () -> Void
    @State private var isHovering = false

    private var isOwn: Bool { reaction.highlightedByCurrentUser }

    private var fill: AnyShapeStyle {
        if isOwn { return AnyShapeStyle(.tint.opacity(isHovering ? 0.35 : 0.25)) }
        return isHovering ? AnyShapeStyle(.fill.secondary) : AnyShapeStyle(.fill.tertiary)
    }

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: UIArea.reactions.gap(4)) {
                Text(reaction.key)
                if reaction.count > 1 {
                    Text(reaction.count, format: .number)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(isOwn ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
            }
            .font(.callout)
            .padding(.horizontal, UIArea.reactions.gap(8))
            .frame(minWidth: 32, minHeight: 24)
            .background(fill, in: .capsule)
            // Solid below, since it lies on the edge of the bubble.
            .background(GlassAdaptiveFill(solid: Color(PlatformColor.windowBackground), glass: Color(PlatformColor.windowBackground).opacity(0.5)), in: .capsule)
            .overlay { if isOwn { Capsule().strokeBorder(.tint.opacity(0.6), lineWidth: 1) } }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel(String(localized: "\(reaction.key), \(reaction.count) reactions"))
        .accessibilityHint(isOwn ? String(localized: "Removes your reaction") : String(localized: "Adds your reaction"))
        .accessibilityAddTraits(isOwn ? .isSelected : [])
        // Who reacted, on hover: the IDs' local parts, as the SDK gives no names here.
        .help(reaction.senderIDs.map { id in
            String(id.dropFirst().split(separator: ":").first ?? Substring(id))
        }.joined(separator: ", "))
    }
}
#endif

// MARK: - Previews

private let sampleReactions: [TimelineMessage.ReactionGroup] = [
    .init(key: "\u{1F389}", count: 3,
          senderIDs: ["@alice:matrix.org", "@bob:matrix.org", "@charlie:matrix.org"],
          highlightedByCurrentUser: false),
    .init(key: "\u{1F680}", count: 1,
          senderIDs: ["@alice:matrix.org"],
          highlightedByCurrentUser: false),
    .init(key: "\u{1F44D}", count: 2,
          senderIDs: ["@bob:matrix.org", "@me:matrix.org"],
          highlightedByCurrentUser: true),
    .init(key: "\u{1F44E}", count: 1,
          senderIDs: ["@alice:matrix.org"],
          highlightedByCurrentUser: false)
]

#Preview("Outgoing") {
    VStack {
        Text("Check out this new feature!")
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.accentColor)
            .foregroundStyle(.white)
            .clipShape(.rect(cornerRadius: Radius.large, style: .continuous))
            .overlay(alignment: .topLeading) {
                MessageReactionBadges(
                    reactions: sampleReactions,
                    onToggle: { _ in }
                )
                .offset(x: -4, y: -11)
            }
            .padding(.top, 11)
    }
    .padding(40)
}

#Preview("Incoming") {
    VStack {
        Text("Nice, rooms are loading way faster now.")
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(PlatformColor.unemphasizedSelection))
            .clipShape(.rect(cornerRadius: Radius.large, style: .continuous))
            .overlay(alignment: .bottomLeading) {
                MessageReactionBadges(
                    reactions: sampleReactions,
                    onToggle: { _ in }
                )
            }
            .padding(.top, 11)
    }
    .padding(40)
}

#Preview("Single Reaction") {
    VStack {
        Text("Hello!")
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(PlatformColor.unemphasizedSelection))
            .clipShape(.rect(cornerRadius: Radius.large, style: .continuous))
            .overlay(alignment: .bottomLeading) {
                MessageReactionBadges(
                    reactions: [
                        .init(key: "\u{2764}\u{FE0F}", count: 1,
                              senderIDs: ["@me:matrix.org"],
                              highlightedByCurrentUser: true),
                    ],
                    onToggle: { _ in }
                )
            }
            .padding(.top, 11)
    }
    .padding(40)
}

