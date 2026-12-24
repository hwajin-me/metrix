// RoomActionsPreviewCard.swift
//
// What a conversation held down shows above its menu: who it is with, and
// the last thing said, larger than its row and without the row's chrome.

import RelayInterface
import SwiftUI

#if os(iOS)
struct RoomActionsPreviewCard: View {
    let room: RoomSummary

    private var unread: UInt { max(room.notificationCount, room.isMarkedUnread ? 1 : 0) }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// At the largest text sizes a name gets room to wrap rather than end
    /// after a few letters.
    private var lines: Int { dynamicTypeSize.isAccessibilitySize ? 3 : 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: UIArea.list.gap(14)) {
            HStack(spacing: UIArea.list.gap(12)) {
                ContactAvatarView(room: room, size: UIArea.list.size(40))
                VStack(alignment: .leading, spacing: UIArea.list.gap(3)) {
                    HStack(spacing: UIArea.list.gap(6)) {
                        Text(room.name)
                            .font(.headline)
                            .lineLimit(lines)
                        if room.isMuted {
                            Image(systemName: "bell.slash.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if room.isFavourite {
                            Image(systemName: "pin.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(lines)
                }
                Spacer(minLength: 0)
                if unread > 0 {
                    Text(unread, format: .number)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, UIArea.list.gap(7))
                        .frame(minWidth: 22, minHeight: 22)
                        .background(room.highlightCount > 0 ? Color.red : Color.accentColor, in: .capsule)
                }
            }

            if let message = room.lastMessage {
                VStack(alignment: .leading, spacing: UIArea.list.gap(4)) {
                    if !room.isDirect, let author = room.lastAuthor {
                        Text(author)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(message)
                        .font(.body)
                        .lineLimit(verticalSizeClass == .compact ? 4 : (dynamicTypeSize.isAccessibilitySize ? 6 : 9))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, UIArea.list.gap(14))
                .padding(.vertical, UIArea.list.gap(10))
                .background(.fill.tertiary, in: .rect(cornerRadius: Radius.large, style: .continuous))
            }
        }
        .padding(UIArea.list.gap(16))
        .frame(idealWidth: 300, maxWidth: 340)
        .background(.regularMaterial, in: .rect(cornerRadius: Radius.extraLarge, style: .continuous))
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.extraLarge))
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var parts: [String] = []
        if room.isDirect {
            parts.append(String(localized: "Direct Message"))
        } else if let alias = room.canonicalAlias {
            parts.append(alias)
        }
        if let time = room.lastMessageTimestamp {
            parts.append(time.formatted(.relative(presentation: .named)))
        }
        return parts.joined(separator: " · ")
    }
}
#endif
