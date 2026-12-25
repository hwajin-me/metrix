// RoomPanelView.swift

import RelayInterface
import SwiftUI

/// The threads, media or widgets of the open room, beside its conversation.
struct RoomPanelView: View {
    let roomId: String
    let panel: RoomPanel
    let onOpenThread: (String) -> Void
    let onScrollToMessage: (String) -> Void
    let onClose: () -> Void

    @Environment(\.matrixService) private var matrixService
    @AppStorage(MediaPreviewMode.key) private var mediaPreviewMode = MediaPreviewMode.standard

    /// As the conversation does, hidden media stays hidden here.
    private var revealsMedia: Bool {
        MediaPreviewMode.shows(RoomBehaviorStore.shared.overrides(for: roomId).showMediaPreviews
            ?? (matrixService is DemoMatrixService
                || mediaPreviewMode.reveals(isPrivate: matrixService.rooms.first { $0.id == roomId }?.isOneToOne == true)))
    }

    var body: some View {
        switch panel {
        case .threads: ThreadListSheet(roomId: roomId, onClose: onClose, onSelect: onOpenThread)
        case .media: MediaGallery(roomId: roomId, onClose: onClose, onScrollToMessage: onScrollToMessage).environment(\.mediaAutoReveal, revealsMedia)
        case .widgets: WidgetList(roomId: roomId, onClose: onClose)
        }
    }
}

/// The frame around what a room lists: a sheet with a navigation bar on
/// iPhone and iPad, a titled column beside the conversation on the Mac.
struct RoomPanelFrame<Content: View, Action: View>: View {
    let title: LocalizedStringKey
    var onBack: (() -> Void)?
    let onClose: () -> Void
    @ViewBuilder let action: Action
    @ViewBuilder let content: Content

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            HStack(spacing: UIArea.info.gap(8)) {
                if let onBack {
                    Button("Back", systemImage: "chevron.left", action: onBack)
                        .help("Back")
                }
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                action
                Button("Close", systemImage: "xmark", action: onClose)
                    .help("Close")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, UIArea.info.gap(16))
            .frame(height: UIArea.info.size(40))
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #else
        NavigationStack {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done", action: onClose) }
                    ToolbarItem(placement: .primaryAction) { action }
                }
        }
        #endif
    }
}
