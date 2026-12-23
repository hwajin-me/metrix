// ThreadList.swift
//
// The conversation's overflow menu: its threads, media and widgets

import RelayInterface
import RelayKit
import SwiftUI

extension View {
    /// Offers the room's threads in the toolbar, unless this already is one.
    func threadList(roomId: String, isThread: Bool, onOpenThread: ((String) -> Void)?) -> some View {
        modifier(ThreadListModifier(roomId: roomId, onOpen: isThread ? nil : onOpenThread))
    }
}

private struct ThreadListModifier: ViewModifier {
    let roomId: String
    let onOpen: ((String) -> Void)?
    @Environment(AppActions.self) private var appActions: AppActions?

    func body(content: Content) -> some View {
        #if os(macOS)
        if onOpen != nil, let appActions {
            content.toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Threads", systemImage: "bubble.left.and.text.bubble.right") { appActions.roomPanel = .threads }
                        Button("Photos and Videos", systemImage: "photo.on.rectangle.angled") { appActions.roomPanel = .media }
                        Button("Widgets", systemImage: "square.grid.2x2") { appActions.roomPanel = .widgets }
                    }
                    .menuIndicator(.hidden)
                    .help("Threads, photos and widgets")
                }
            }
        } else {
            content
        }
        #else
        // On iOS they are in the conversation's info.
        content
        #endif
    }
}

struct ThreadListSheet: View {
    let roomId: String
    var onClose: (() -> Void)?
    let onSelect: (String) -> Void

    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @State private var threads: [ThreadRow]?
    @State private var failure: String?

    var body: some View {
        RoomPanelFrame(title: "Threads", onClose: onClose ?? { dismiss() }) {
            EmptyView()
        } content: {
            if let failure {
                ContentUnavailableView("Threads Could Not Be Loaded", systemImage: "exclamationmark.triangle",
                                       description: Text(failure))
            } else if let threads, threads.isEmpty {
                ContentUnavailableView(
                    "No Threads", systemImage: "bubble.left.and.text.bubble.right",
                    description: Text("Reply in a thread to keep a side conversation together. It will be listed here.")
                )
            } else if let threads {
                List(threads) { thread in
                    Button { onSelect(thread.id) } label: { ThreadListRow(thread: thread) }
                        .buttonStyle(.plain)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            do {
                threads = try await matrixService.roomThreads(roomId)
            } catch is CancellationError {
            } catch {
                failure = error.readableDescription
            }
        }
    }
}

private struct ThreadListRow: View {
    let thread: ThreadRow

    var body: some View {
        HStack(spacing: UIArea.search.gap(12)) {
            AvatarView(name: MatrixName.short(thread.sender), mxcURL: nil, size: UIArea.search.size(32))
            VStack(alignment: .leading, spacing: 2) {
                Text(MatrixName.short(thread.sender))
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text("^[\(thread.replies) reply](inflect: true)")
                    .font(.subheadline)
                    .foregroundStyle(.tint)
            }
            Spacer(minLength: 8)
            Text(thread.latest, format: .relative(presentation: .named))
                .font(.caption)
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, UIArea.search.gap(6))
        .contentShape(.rect)
    }
}
